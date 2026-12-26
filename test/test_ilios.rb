# frozen_string_literal: true

require_relative 'helper'
require_relative 'stalling_proxy'

class IliosTest < Minitest::Test
  def test_ractor
    r = Ractor.new do
      cluster = Ilios::Cassandra::Cluster.new
      cluster.keyspace('ilios')
      cluster.hosts([CASSANDRA_HOST])
      session = cluster.connect

      statement = Ilios::Cassandra.session.prepare(<<~CQL)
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

      statement.bind(
        {
          id: 1,
          tinyint: 2,
          smallint: 3,
          int: 4,
          bigint: 5,
          float: 6.78,
          double: 9.10,
          boolean: true,
          text: 'hello world',
          timestamp: Time.now
        }
      )
      session.execute(statement)
    end

    assert_kind_of(Ilios::Cassandra::Result, ractor_value(r))
  end

  def test_callback_runs_in_ractor_that_registered_it
    Array.new(10) { Ilios::Cassandra.session.prepare_async('SELECT * FROM system.local;').on_success {} }.each(&:await)

    r = Ractor.new do
      callback_ractors = []
      futures =
        Array.new(10) do
          Ilios::Cassandra.session.prepare_async('SELECT * FROM system.local;').on_success { callback_ractors << Ractor.current }
        end
      futures.each(&:await)
      callback_ractors == [Ractor.current] * 10
    end

    assert(ractor_value(r))
  end

  # Ruby 3.4 can hang if several Ractors join their own threads, so each Ractor
  # uses a single thread here.
  def test_callbacks_in_multiple_ractors
    ractors =
      Array.new(4) do
        Ractor.new do
          session = Ilios::Cassandra.session
          statement = session.prepare('SELECT * FROM system.local;')
          called = 0

          5.times do
            futures = Array.new(50) { session.execute_async(statement).on_success { called += 1 } }
            futures.each(&:await)
          end
          called
        end
      end

    assert_equal([250] * 4, ractors.map { |r| ractor_value(r) })
  end

  def test_threads_register_more_callbacks_than_queue_size_in_ractor
    r = Ractor.new do
      session = Ilios::Cassandra.session
      statement = session.prepare('SELECT * FROM system.local;')
      called = Thread::Queue.new

      threads =
        Array.new(6) do
          Thread.new do
            futures = Array.new(50) { session.execute_async(statement).on_success { called << sleep(0.001) } }
            futures.each(&:await)
          end
        end
      threads.each(&:join)
      called.size
    end

    assert_equal(300, ractor_value(r))
  end

  def test_await_raises_if_ractor_ended_before_callback_was_called
    StallingProxy.open do |proxy|
      session = proxy.cluster.connect
      statement = session.prepare('SELECT * FROM system.local;')
      proxy.stall

      r = Ractor.new(*Ractor.make_shareable([session, statement])) do |session, statement|
        future = session.execute_async(statement).on_success {}
        # Let a pool thread wait for the response.
        sleep(0.1)
        future
      end
      future = ractor_value(r)
      # Ractor#value can return before the pool threads have ended.
      sleep(0.1)
      proxy.resume

      assert_raises(Ilios::Cassandra::ExecutionError) { future.await }
    end
  end

  def test_use_future_with_callback_registered_in_other_ractor
    StallingProxy.open do |proxy|
      session = proxy.cluster.connect
      statement = session.prepare('SELECT * FROM system.local;')
      proxy.stall

      r = Ractor.new(*Ractor.make_shareable([session, statement])) do |session, statement|
        session.execute_async(statement).on_failure {}
      end
      future = ractor_value(r)

      assert_raises(Ilios::Cassandra::ExecutionError) { future.on_success {} }
      proxy.resume

      assert_same(future, future.await)
    end
  end

  private

  def ractor_value(ractor)
    if ractor.respond_to?(:take)
      ractor.take
    else
      ractor.value
    end
  end
end
