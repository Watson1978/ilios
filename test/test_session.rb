# frozen_string_literal: true

require_relative 'helper'
require_relative 'stalling_proxy'
require 'English'
require 'timeout'

class SessionTest < Minitest::Test
  class Interrupted < StandardError; end
  private_constant :Interrupted

  def test_prepare
    # invalid query
    error = assert_raises(Ilios::Cassandra::ExecutionError) { Ilios::Cassandra.session.prepare('foo') }
    assert_match(/\AUnable to prepare query: /, error.message)
    assert_match(/foo/, error.message)
    assert_kind_of(Integer, error.code)
    assert_equal(Encoding::UTF_8, error.message.encoding)

    assert_raises(TypeError) { Ilios::Cassandra.session.prepare(Object.new) }

    # valid query
    assert_kind_of(Ilios::Cassandra::Statement, Ilios::Cassandra.session.prepare('SELECT * FROM ilios.test;'))
  end

  def test_prepare_with_invalid_utf8_query
    error = assert_raises(Ilios::Cassandra::ExecutionError) { Ilios::Cassandra.session.prepare("SELECT * FROM ilios.\xFF\xFE;") }

    assert_equal(Encoding::UTF_8, error.message.encoding)
    assert_predicate(error.message, :valid_encoding?)
  end

  def test_prepare_with_deeply_nested_type
    # The metadata of a response has the name and the type IDs of each column.
    column = ->(name, *types) { [name.bytesize, name, *types].pack('na*n*') }
    type = column.call('list', 0x20, 0x09)
    nested_type = column.call('list', *Array.new(200_000, 0x20), 0x09)

    StallingProxy.open do |proxy|
      proxy.rewrite_responses do |frame|
        next frame unless frame.include?(type)

        body = frame.byteslice(9..).sub(type, nested_type)
        frame.byteslice(0, 5) + [body.bytesize].pack('N') + body
      end
      session = proxy.cluster.connect

      assert_raises(Ilios::Cassandra::ExecutionError) do
        session.prepare('INSERT INTO ilios.test (id, list) VALUES (?, ?);')
      end
    end
  end

  def test_execute
    # invalid statement
    assert_raises(TypeError) { Ilios::Cassandra.session.execute(Object.new) }

    # valid statement
    statement = Ilios::Cassandra.session.prepare('SELECT * FROM ilios.test;')

    assert_kind_of(Ilios::Cassandra::Result, Ilios::Cassandra.session.execute(statement))
  end

  def test_execute_with_invalid_partition_key_index
    StallingProxy.open do |proxy|
      session = proxy.cluster.connect

      [[0], [0, 1]].each do |indices|
        proxy.rewrite_responses do |frame|
          next frame unless frame.getbyte(4) == 8 && frame.unpack1('@9N') == 4

          # The indices follow the statement ID, the flags and the number of the parameters.
          offset = frame.unpack1('@13n') + 23
          body = frame.byteslice(9...offset) + [indices.size, *indices].pack('Nn*') + frame.byteslice((offset + 4)..)
          frame.byteslice(0, 5) + [body.bytesize].pack('N') + body
        end
        statement = session.prepare('SELECT key FROM system.local;')

        assert_equal('local', session.execute(statement).first['key'])
      end
    end
  end

  def test_prepare_async
    # invalid query
    assert_raises(TypeError) { Ilios::Cassandra.session.prepare_async(Object.new) }

    # valid query
    future = Ilios::Cassandra.session.prepare_async('SELECT * FROM ilios.test;')

    assert_kind_of(Ilios::Cassandra::Future, future)

    success_count = 0
    failure_count = 0
    future.on_success do |statement|
      assert_kind_of(Ilios::Cassandra::Statement, statement)
      success_count += 1
    end
    future.on_failure do
      failure_count += 1
    end

    future.await

    assert_equal(1, success_count)
    assert_equal(0, failure_count)

    # invalid query
    future = Ilios::Cassandra.session.prepare_async('foo')

    success_count = 0
    failure_count = 0
    future.on_success do |_statement|
      success_count += 1
    end
    future.on_failure do
      failure_count += 1
    end

    future.await

    assert_equal(0, success_count)
    assert_equal(1, failure_count)
  end

  def test_execute_async
    # invalid statement
    assert_raises(TypeError) { Ilios::Cassandra.session.execute_async(Object.new) }

    # valid statement
    statement = Ilios::Cassandra.session.prepare('SELECT * FROM ilios.test;')
    future = Ilios::Cassandra.session.execute_async(statement)

    assert_kind_of(Ilios::Cassandra::Future, future)

    success_count = 0
    failure_count = 0
    future.on_success do |result|
      assert_kind_of(Ilios::Cassandra::Result, result)
      success_count += 1
    end
    future.on_failure do
      failure_count += 1
    end

    future.await

    assert_equal(1, success_count)
    assert_equal(0, failure_count)
  end

  def test_async
    success_count = 0

    prepare_future = Ilios::Cassandra.session.prepare_async('SELECT * FROM ilios.test;')
    prepare_future.on_success do |statement|
      result_future = Ilios::Cassandra.session.execute_async(statement)
      result_future.on_success do |result|
        assert_kind_of(Ilios::Cassandra::Result, result)
        success_count += 1
      end
      result_future.await
    end

    prepare_future.await

    assert_equal(1, success_count)
  end

  # The Valgrind job reports a leak when an interrupted call does not free its request.
  def test_interrupted_while_waiting
    cluster = Ilios::Cassandra::Cluster.new
    cluster.hosts([CASSANDRA_HOST])
    session = cluster.connect
    2.times { |i| session.execute(session.prepare("INSERT INTO ilios.test (id) VALUES (#{i});")) }
    statement = session.prepare('SELECT * FROM ilios.test;')
    statement.page_size = 1

    assert_interrupted_while_waiting { -> { cluster.connect } }
    assert_interrupted_while_waiting { -> { session.prepare('SELECT * FROM ilios.test;') } }
    assert_interrupted_while_waiting { -> { session.execute(statement) } }
    assert_interrupted_while_waiting do
      results = session.execute(statement)
      -> { results.next_page }
    end
  end

  def test_interrupts_while_server_does_not_respond
    StallingProxy.open do |proxy|
      cluster = proxy.cluster
      session = cluster.connect
      statement = session.prepare('SELECT * FROM system_schema.columns;')
      statement.page_size = 10
      results = session.execute(statement)
      second_page = session.execute(statement).next_page.to_a
      proxy.stall

      [
        -> { cluster.connect },
        -> { session.prepare('SELECT * FROM system_schema.tables;') },
        -> { session.execute(statement) },
        -> { results.next_page },
        -> { session.execute_async(statement).await }
      ].each do |call|
        assert_stops_waiting(Interrupted) { call_with_pending_interrupt(&call) }
        assert_stops_waiting(Timeout::Error) { Timeout.timeout(0.2) { call.call } }
      end

      proxy.resume
      sleep(0.5)

      # The response has arrived, but the page must not change if next_page raises.
      assert_raises(Interrupted) { call_with_pending_interrupt { results.next_page } }
      assert_equal(second_page, results.next_page.to_a)
    end
  end

  def test_next_page_after_interrupted_request_failed
    StallingProxy.open do |proxy|
      session = proxy.cluster.request_timeout(1000).connect
      statement = session.prepare('SELECT * FROM system_schema.columns;')
      statement.page_size = 10
      results = session.execute(statement)
      second_page = session.execute(statement).next_page.to_a

      proxy.stall
      assert_raises(Timeout::Error) { Timeout.timeout(0.1) { results.next_page } }
      sleep(1.5)
      proxy.resume

      assert_equal(second_page, results.next_page.to_a)
    end
  end

  # Unsent writes would be lost if the exit did not wait. at_exit handlers can
  # run before that, and the GC must not wait in them.
  def test_exit_waits_for_unanswered_requests
    StallingProxy.open do |proxy|
      load_paths = $LOAD_PATH.map { |path| "-I#{path}" }
      IO.popen([RbConfig.ruby, *load_paths, '-e', <<~RUBY, proxy.port.to_s], 'r+') do |io|
        $stdout.sync = true

        at_exit do
          cluster = Ilios::Cassandra::Cluster.new
          cluster.hosts(['127.0.0.1'])
          cluster.port(Integer(ARGV[0]))
          sessions = Array.new(3) { cluster.connect }
          statements = sessions.map { |session| session.prepare('SELECT * FROM system.local;') }
          $stdout.puts('ready')
          $stdin.gets
          sessions.zip(statements) { |session, statement| session.execute_async(statement) }
          sessions = statements = nil
          GC.start
          $stdout.puts('GC finished')
        end

        require 'ilios'
      RUBY
        assert_equal("ready\n", io.gets)

        proxy.stall
        io.puts

        assert(io.wait_readable(10))
        assert_equal("GC finished\n", io.gets)
        assert_nil(io.wait_readable(1))

        proxy.resume

        assert_nil(io.gets)
      end

      assert_predicate($CHILD_STATUS, :success?)
    end
  end

  def test_gc_does_not_wait_for_unanswered_requests
    StallingProxy.open do |proxy|
      discard_sessions_with_unanswered_requests(proxy)

      assert_operator(elapsed_time { GC.start }, :<, 10)
    end
  end

  def test_interrupted_before_sending
    session = Ilios::Cassandra.session
    insert_statement = session.prepare('INSERT INTO ilios.test (id) VALUES (?);')
    select_statement = session.prepare('SELECT id FROM ilios.test WHERE id = ?;')

    %i[execute execute_async].each do |name|
      id = SecureRandom.random_number(2**60) # Random.rand repeats the IDs of other test classes
      insert_statement.bind({ id: id })

      assert_raises(Interrupted) do
        call_with_pending_interrupt { session.public_send(name, insert_statement) }
      end

      select_statement.bind({ id: id })

      assert_empty(session.execute(select_statement).to_a, name.to_s)
    end
  end

  private

  def elapsed_time
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
  end

  def discard_sessions_with_unanswered_requests(proxy)
    sessions = Array.new(5) { proxy.cluster.connect }
    statements = sessions.map { |session| session.prepare('SELECT * FROM system.local;') }
    proxy.stall
    sessions.zip(statements) { |session, statement| session.execute_async(statement) }
  end

  def assert_stops_waiting(error, &)
    elapsed = elapsed_time { assert_raises(error, &) }

    assert_operator(elapsed, :<, 10)
  end

  def call_with_pending_interrupt
    Thread.handle_interrupt(Interrupted => :on_blocking) do
      Thread.current.raise(Interrupted)
      yield
    end
  end

  # Yields to get the call to interrupt. The interrupt can arrive too late, so try again then.
  def assert_interrupted_while_waiting
    interrupted = 100.times.any? do
      call = yield
      target = Thread.current
      queue = Queue.new
      thread = Thread.new do
        queue.pop
        target.raise(Interrupted)
      end
      returned = false

      begin
        Thread.handle_interrupt(Interrupted => :on_blocking) do
          queue << true
          call.call
          returned = true
          thread.join
        end
      rescue Interrupted
        !returned
      end
    end

    assert(interrupted)
  end
end
