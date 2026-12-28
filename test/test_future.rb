# frozen_string_literal: true

require_relative 'helper'
require_relative 'stalling_proxy'
require 'timeout'

class FutureTest < Minitest::Test
  def test_await
    count = 0
    uuids = {}

    prepare_future = Ilios::Cassandra.session.prepare_async(<<~CQL)
      INSERT INTO ilios.test (
        id,
        tinyint,
        smallint,
        int,
        bigint,
        float,
        double,
        boolean,
        text,
        timestamp,
        uuid
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
    CQL

    prepare_future.on_success do |statement|
      futures = []

      # Regression test for a use-after-free in the cpp driver (issue#12):
      # re-binding the same prepared statement while previous asynchronous
      # executions are still in flight must not crash nor corrupt values.
      50.times do |i|
        uuids[i] = SecureRandom.uuid
        statement.bind(
          {
            id: i,
            tinyint: i,
            smallint: i,
            int: i,
            bigint: i,
            float: i,
            double: i,
            boolean: true,
            text: 'hello',
            timestamp: Time.now,
            uuid: uuids[i]
          }
        )
        result_future = Ilios::Cassandra.session.execute_async(statement)
        result_future.on_success do
          count += 1
        end
        futures << result_future
      end
      futures.each(&:await)
    end
    prepare_future.await

    assert_equal(50, count)

    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      SELECT id, uuid FROM ilios.test WHERE id IN (#{(0...50).to_a.join(', ')});
    CQL
    rows = Ilios::Cassandra.session.execute(statement).to_a

    assert_equal(50, rows.size)
    rows.each do |row|
      assert_kind_of(String, row['uuid'])
      assert_equal(uuids[row['id']], row['uuid'])
    end
  end

  def test_await_again_after_timeout
    StallingProxy.open do |proxy|
      session = proxy.cluster.connect
      statement = session.prepare('SELECT * FROM system.local;')
      proxy.stall
      events = Queue.new
      future = session.execute_async(statement)
      future_with_callback = session.execute_async(statement)
      future_with_callback.on_success do
        sleep(0.1)
        events << :callback
      end

      [future, future_with_callback].each do |f|
        assert_raises(Timeout::Error) { Timeout.timeout(0.2) { f.await } }
      end

      threads = { future => :awaited, future_with_callback => :awaited_callback }.flat_map do |f, event|
        Array.new(2) do
          Thread.new do
            f.await
            events << event
          end
        end
      end
      sleep(0.2)

      assert_empty(events)

      proxy.resume
      threads.each(&:join)

      events = Array.new(events.size) { events.pop }

      assert_equal({ awaited: 2, callback: 1, awaited_callback: 2 }, events.tally)
      assert_equal(%i[callback awaited_callback awaited_callback], events - [:awaited])
    end
  end

  def test_await_after_gc_while_creating_future
    session = Ilios::Cassandra.session
    statement = session.prepare('SELECT * FROM ilios.test;')
    # A major GC would mark the mutex and hide a missing write barrier. Run one
    # now so that none is due soon. 0x01 keeps GC.stress from forcing them. With
    # `true`, this test passes without the write barrier on Ruby 3.4 and 4.0.
    GC.start
    GC.stress = 0x01
    future = session.execute_async(statement)
    GC.stress = false
    GC.start(full_mark: false)

    assert_same(future, future.await)
  ensure
    GC.stress = false
  end

  def test_await_in_own_callback
    statement = Ilios::Cassandra.session.prepare('SELECT * FROM ilios.test;')
    future = Ilios::Cassandra.session.execute_async(statement)
    errors = Queue.new
    future.on_success do
      future.await
    rescue ThreadError => e
      errors << e
    end
    future.await

    assert_equal(1, errors.size)
  end

  def test_await_while_other_thread_runs_callback
    StallingProxy.open do |proxy|
      session = proxy.cluster.connect
      statement = session.prepare('SELECT * FROM system.local;')
      proxy.stall
      events = Queue.new
      entered = Queue.new
      started = Queue.new
      # Keep the main thread in #await until the callback has started.
      handler = trap(:USR1) do
        entered << true
        started.pop
      end
      future = session.execute_async(statement)
      thread = Thread.new do
        Thread.pass until Thread.main.stop?
        Process.kill(:USR1, Process.pid)
        entered.pop
        proxy.resume
        # The callback runs in this thread once the response has arrived.
        future.await
        future.on_failure {}
        future.on_success do
          events << Thread.current
          started << true
          sleep(0.05)
          events << :finished
        end
      ensure
        started.close
      end
      future.await
      events << :awaited
      thread.join

      assert_equal([thread, :finished, :awaited], Array.new(3) { events.pop })
    ensure
      trap(:USR1, handler || 'DEFAULT')
    end
  end

  def test_await_after_interrupted_registration
    with_full_callback_queue do |gate|
      StallingProxy.open do |proxy|
        session = proxy.cluster.connect
        statement = session.prepare('SELECT * FROM system.local;')
        proxy.stall

        futures, futures_registered_again = Array.new(2) do
          %i[on_success on_failure].map do |method|
            future = session.execute_async(statement)

            assert_raises(Timeout::Error) { Timeout.timeout(0.1) { future.public_send(method) {} } }
            future
          end
        end
        gate.close
        finished = futures_registered_again.map do |future|
          queue = Queue.new
          future.on_success do
            sleep(0.05)
            queue << true
          end
          queue
        end
        proxy.resume

        Timeout.timeout(10) do
          futures_registered_again.zip(finished) do |future, queue|
            future.await

            assert_equal(1, queue.size)
          end
          futures.each(&:await)
        end
      end
    end
  end

  def test_await_returns_when_registration_in_other_thread_is_interrupted
    with_full_callback_queue do
      StallingProxy.open do |proxy|
        session = proxy.cluster.connect
        statement = session.prepare('SELECT * FROM system.local;')
        proxy.stall
        future = session.execute_async(statement)
        awaiting = Thread.new { future.await }
        Thread.pass until awaiting.stop?
        registering = Thread.new { future.on_success {} }
        Thread.pass until registering.stop?
        proxy.resume
        sleep(0.1)

        assert_predicate(awaiting, :alive?)

        registering.kill

        assert_same(awaiting, awaiting.join(10))
      end
    end
  end

  def test_concurrent_registrations_of_same_callback
    with_full_callback_queue do |gate|
      StallingProxy.open do |proxy|
        session = proxy.cluster.connect
        statement = session.prepare('SELECT * FROM system.local;')
        proxy.stall
        future = session.execute_async(statement)
        called = Queue.new
        # This waits for the queue, so the other threads wait for this one.
        registering = Thread.new { future.on_failure {} }
        Thread.pass until registering.stop?
        threads = Array.new(2) do
          Thread.new do
            future.on_success { called << true }
          rescue Ilios::Cassandra::ExecutionError => e
            e.message
          end
        end
        Thread.pass until threads.all?(&:stop?)
        gate.close
        results = threads.map(&:value)
        proxy.resume
        future.await

        assert_equal(1, results.count(future))
        assert_equal(1, results.count('It should not call twice'))
        assert_equal(1, called.size)
      end
    end
  end

  def test_on_success
    statement = Ilios::Cassandra.session.prepare('SELECT * FROM ilios.test;')
    future = Ilios::Cassandra.session.execute_async(statement)

    assert_raises(ArgumentError) { future.on_success }

    future.on_success {}

    assert_raises(Ilios::Cassandra::ExecutionError) { future.on_success {} }
  end

  def test_on_failure
    statement = Ilios::Cassandra.session.prepare('SELECT * FROM ilios.test;')
    future = Ilios::Cassandra.session.execute_async(statement)

    assert_raises(ArgumentError) { future.on_failure }

    future.on_failure {}

    assert_raises(Ilios::Cassandra::ExecutionError) { future.on_failure {} }
  end

  def test_complex_case
    statement = Ilios::Cassandra.session.prepare('SELECT * FROM ilios.test;')
    future = Ilios::Cassandra.session.execute_async(statement)

    count = 0

    future.on_failure do
      count += 1
    end

    sleep(2)

    future.on_success do
      count += 1
    end

    future.await

    assert_equal(1, count)
  end

  def test_on_failure_yields_execution_error
    # invalid query, registered before the future is ready, so the callback
    # runs on the thread pool path (future_result_yielder_synchronize).
    future = Ilios::Cassandra.session.prepare_async('foo')

    error = nil
    future.on_failure do |err|
      error = err
    end
    future.await

    assert_kind_of(Ilios::Cassandra::ExecutionError, error)
    assert_kind_of(Integer, error.code)
    assert_match(/foo/, error.message)
    assert_equal(Encoding::UTF_8, error.message.encoding)
  end

  def test_on_failure_yields_execution_error_when_already_ready
    # invalid query; #await it first so the future is already ready by the
    # time on_failure is registered, exercising the inline path
    # (future_on_failure_synchronize's cass_future_ready branch) rather than
    # the thread pool.
    future = Ilios::Cassandra.session.prepare_async('foo')
    future.await

    error = nil
    future.on_failure do |err|
      error = err
    end
    future.await

    assert_kind_of(Ilios::Cassandra::ExecutionError, error)
    assert_kind_of(Integer, error.code)
    assert_match(/foo/, error.message)
  end

  def test_on_failure_with_zero_arity_block_still_works
    # invalid query so the failure path actually runs; a lambda instead of a
    # block so that passing the error to a zero-arity callback raises
    # ArgumentError instead of being silently ignored
    future = Ilios::Cassandra.session.prepare_async('foo')

    count = 0
    zero_arity_callback = -> { count += 1 }
    future.on_failure(&zero_arity_callback)
    future.await

    assert_equal(1, count)
  end

  def test_callback_exceptions_do_not_stop_queued_futures
    all_registered = Queue.new

    capture_io do
      futures = Array.new(20) do
        execute_with_pooled_callback do
          all_registered.pop
          raise(StandardError, 'error in callback')
        end
      end
      all_registered.close

      waiter = Thread.new { futures.each(&:await) }

      assert(waiter.join(30), 'Future#await did not return')
      # #await can return before the exception is reported.
      Timeout.timeout(30) { sleep(0.01) until $stderr.string.scan('error in callback').size == 20 }
    ensure
      all_registered.close
    end
  end

  def test_killed_pool_thread_terminates_even_if_ensure_raises
    started = Queue.new

    capture_io do
      execute_with_pooled_callback do
        started << Thread.current
        sleep
      ensure
        raise(StandardError, 'error in ensure')
      end
      thread = started.pop
      thread.kill

      assert_raises(StandardError) { thread.join(30) }
    end
  end

  def test_exit_in_callback_reaches_main_thread
    error = assert_raises(SystemExit) do
      sleep_with_pooled_callback { exit(3) }
    end

    assert_equal(3, error.status)
  end

  def test_abort_on_exception_in_callback_reaches_main_thread
    assert_raises(StandardError) do
      sleep_with_pooled_callback do
        Thread.current.report_on_exception = false
        Thread.current.abort_on_exception = true
        raise(StandardError, 'error in callback')
      end
    end
  end

  private

  def with_full_callback_queue
    gate = Queue.new
    StallingProxy.open do |proxy|
      session = proxy.cluster.connect
      statement = session.prepare('SELECT * FROM system.local;')
      proxy.stall
      # 5 futures for the pool threads and 100 for the queue.
      futures = Array.new(105) { session.execute_async(statement).on_success { gate.pop } }
      proxy.resume
      yield(gate)
    ensure
      gate.close
      futures&.each(&:await)
    end
  end

  # A future that is already completed runs its callback in the registering
  # thread, so register again until the callback is left to the thread pool.
  def execute_with_pooled_callback
    @statement ||= Ilios::Cassandra.session.prepare('SELECT * FROM ilios.test;')
    registering_thread = Thread.current

    100.times do
      ran_inline = false
      future = Ilios::Cassandra.session.execute_async(@statement)
      future.on_success do
        if Thread.current == registering_thread
          ran_inline = true
        else
          yield
        end
      end
      return future unless ran_inline
    end

    flunk('Every future was completed before its callback was registered')
  end

  def sleep_with_pooled_callback(&)
    execute_with_pooled_callback(&)
    sleep(30)
  end
end
