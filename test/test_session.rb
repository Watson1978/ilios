# frozen_string_literal: true

require_relative 'helper'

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

  def test_execute
    # invalid statement
    assert_raises(TypeError) { Ilios::Cassandra.session.execute(Object.new) }

    # valid statement
    statement = Ilios::Cassandra.session.prepare('SELECT * FROM ilios.test;')

    assert_kind_of(Ilios::Cassandra::Result, Ilios::Cassandra.session.execute(statement))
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

  def test_interrupted_before_sending
    session = Ilios::Cassandra.session
    insert_statement = session.prepare('INSERT INTO ilios.test (id) VALUES (?);')
    select_statement = session.prepare('SELECT id FROM ilios.test WHERE id = ?;')

    %i[execute execute_async].each do |name|
      id = SecureRandom.random_number(2**60) # Random.rand repeats the IDs of other test classes
      insert_statement.bind({ id: id })

      assert_raises(Interrupted) do
        Thread.handle_interrupt(Interrupted => :on_blocking) do
          Thread.current.raise(Interrupted)
          session.public_send(name, insert_statement)
        end
      end

      select_statement.bind({ id: id })

      assert_empty(session.execute(select_statement).to_a, name.to_s)
    end
  end

  private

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
