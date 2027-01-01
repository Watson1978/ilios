# frozen_string_literal: true

require_relative 'helper'
require_relative 'stalling_proxy'

class ResultTest < Minitest::Test
  def setup
    @insert_statement = Ilios::Cassandra.session.prepare(<<~CQL)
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
  end

  def test_each
    # setup
    3.times do |i|
      @insert_statement.bind(
        {
          id: i,
          tinyint: i,
          smallint: i,
          int: i,
          bigint: i,
          float: i,
          double: i,
          boolean: true,
          text: "hello #{i}",
          timestamp: Time.now,
          uuid: SecureRandom.uuid
        }
      )
      Ilios::Cassandra.session.execute(@insert_statement)
    end

    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      SELECT * FROM ilios.test WHERE id IN (0, 1, 2);
    CQL
    results = Ilios::Cassandra.session.execute(statement)

    results.each.with_index do |row, index|
      assert_kind_of(Hash, row)
      assert_equal(index, row['id'])
      assert_equal(index, row['tinyint'])
      assert_equal(index, row['smallint'])
      assert_equal(index, row['int'])
      assert_equal(index, row['bigint'])
      assert_equal(index, row['float'])
      assert_equal(index, row['double'])
      assert(row['boolean'])
      assert_equal("hello #{index}", row['text'])
      assert_kind_of(Time, row['timestamp'])
      assert_kind_of(String, row['uuid'])
    end

    assert_kind_of(Enumerator, results.each)
  end

  def test_next_page
    # setup
    10.times do |i|
      @insert_statement.bind(
        {
          id: i,
          tinyint: i,
          smallint: i,
          int: i,
          bigint: i,
          float: i,
          double: i,
          boolean: true,
          text: "hello #{i}",
          timestamp: Time.now,
          uuid: SecureRandom.uuid
        }
      )
      Ilios::Cassandra.session.execute(@insert_statement)
    end

    # specify page_size
    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      SELECT * FROM ilios.test;
    CQL
    statement.page_size = 5

    results = Ilios::Cassandra.session.execute(statement)

    assert_equal(5, results.to_a.size)
    assert_kind_of(Ilios::Cassandra::Result, results.next_page)
    assert_equal(5, results.to_a.size)

    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      SELECT * FROM ilios.test WHERE id = -1;
    CQL
    statement.page_size = 5

    results = Ilios::Cassandra.session.execute(statement)

    assert_equal(0, results.to_a.size)
    assert_nil(results.next_page) # no more pages
  end

  def test_next_page_inside_each
    statement = prepare_paging_statement
    pages = read_pages(statement)

    result = Ilios::Cassandra.session.execute(statement)
    rows =
      result.map do |row|
        result.next_page
        row
      end

    assert_equal(pages.first, rows)
    assert_equal(pages.last, result.to_a)
  end

  def test_next_page_while_enumerator_is_running
    statement = prepare_paging_statement
    pages = read_pages(statement)

    result = Ilios::Cassandra.session.execute(statement)
    enumerator = result.each
    rows = [enumerator.next]
    3.times { result.next_page }
    GC.start
    rows << enumerator.next while rows.size < pages.first.size

    assert_equal(pages.first, rows)
    assert_equal(pages[3], result.to_a)
  end

  # The Valgrind job reports a leak when a discarded Enumerator does not free its iterator.
  # Valgrind cannot find the leak while the stack of the old fiber has the pointer.
  # Run the GC each time, so that the next fiber overwrites the stack.
  def test_discarded_enumerator
    result = Ilios::Cassandra.session.execute(prepare_paging_statement)
    rows = result.to_a

    10.times do
      assert_equal(rows.first, result.each.next)
      GC.start
    end

    assert_equal(rows, result.to_a)
  end

  def test_next_page_from_multiple_threads
    statement = prepare_paging_statement
    pages = read_pages(statement)

    20.times do
      result = Ilios::Cassandra.session.execute(statement)
      threads = Array.new(4) { Thread.new { try_next_page(result) } }
      loaded, errors = threads.map(&:value).partition { |outcome| outcome == :loaded }

      refute_empty(loaded)
      assert_equal(pages[loaded.size], result.to_a)
      assert_empty(errors.uniq - ['Another thread is loading the next page'])
    end
  end

  def test_next_page_frozen_result
    2.times do
      @insert_statement.bind({ id: Random.rand(2**60) })
      Ilios::Cassandra.session.execute(@insert_statement)
    end

    statement = Ilios::Cassandra.session.prepare('SELECT * FROM ilios.test;')
    statement.page_size = 1
    results = Ilios::Cassandra.session.execute(statement)
    rows = results.to_a
    results.freeze

    assert_raises(FrozenError) { results.next_page }
    assert_equal(rows, results.to_a)
  end

  def test_shareable_result_keeps_others_modifiable
    cluster = Ilios::Cassandra::Cluster.new
    cluster.hosts([CASSANDRA_HOST])
    session = cluster.connect
    statement = session.prepare('SELECT * FROM ilios.test WHERE id = ?;')
    statement.bind({ id: 1 })

    results = [session.execute(statement)]
    session.execute_async(statement).on_success { |result| results << result }.await

    results.each { |result| Ractor.make_shareable(result) }

    assert_equal(2, results.size)
    refute_predicate(statement, :frozen?)
    refute_predicate(cluster, :frozen?)
  end

  def test_next_page_failure
    # setup
    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      CREATE TABLE IF NOT EXISTS ilios.paging_failure (id bigint, PRIMARY KEY (id));
    CQL
    Ilios::Cassandra.session.execute(statement)

    insert_statement = Ilios::Cassandra.session.prepare(<<~CQL)
      INSERT INTO ilios.paging_failure (id) VALUES (?);
    CQL
    10.times do |i|
      insert_statement.bind(id: i)
      Ilios::Cassandra.session.execute(insert_statement)
    end

    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      SELECT * FROM ilios.paging_failure;
    CQL
    statement.page_size = 5

    results = Ilios::Cassandra.session.execute(statement)

    assert_equal(5, results.to_a.size)

    # dropping the table makes the paging query fail
    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      DROP TABLE ilios.paging_failure;
    CQL
    Ilios::Cassandra.session.execute(statement)

    error = assert_raises(Ilios::Cassandra::ExecutionError) { results.next_page }
    assert_match(/\AUnable to wait executing: /, error.message)
    assert_kind_of(Integer, error.code)

    # the page fetched before the failure is still readable
    assert_equal(5, results.to_a.size)
  end

  def test_each_with_short_value
    # setup
    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      CREATE TABLE IF NOT EXISTS ilios.short_value (id bigint, int int, PRIMARY KEY (id));
    CQL
    Ilios::Cassandra.session.execute(statement)

    # Cassandra accepts a zero-length value for a fixed-width column, and it is
    # not null. The driver cannot decode it, so the value must not be returned.
    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      INSERT INTO ilios.short_value (id, int) VALUES (?, blobAsInt(textAsBlob('')));
    CQL
    statement.bind(id: 1)
    Ilios::Cassandra.session.execute(statement)

    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      SELECT * FROM ilios.short_value;
    CQL
    results = Ilios::Cassandra.session.execute(statement)

    # the driver logs the decoding failure at ERROR level
    Ilios::Cassandra.log_level(Ilios::Cassandra::LOG_DISABLED)
    begin
      error = assert_raises(Ilios::Cassandra::ExecutionError) { results.to_a }
      assert_kind_of(Integer, error.code)
    ensure
      # rubocop:disable-next Style/GlobalVars
      Ilios::Cassandra.log_level($default_test_log_level)
    end

    # teardown
    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      DROP TABLE ilios.short_value;
    CQL
    Ilios::Cassandra.session.execute(statement)
  end

  def test_each_with_collections
    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      INSERT INTO ilios.test (id, list, "set", map, nested_list, nested_map)
      VALUES (?, [1, 2, 3], {'a', 'b'}, {'k1': 1, 'k2': 2}, [[1, 2], [3]], {'x': {1, 2}});
    CQL
    id = Random.rand(2**60)
    statement.bind(id: id)
    Ilios::Cassandra.session.execute(statement)

    select_statement = Ilios::Cassandra.session.prepare(<<~CQL)
      SELECT * FROM ilios.test WHERE id = ?;
    CQL
    select_statement.bind(id: id)
    row = Ilios::Cassandra.session.execute(select_statement).first

    # rubocop:disable Style/StringHashKeys
    assert_equal([1, 2, 3], row['list'])
    assert_equal(Set['a', 'b'], row['set'])
    assert_equal({ 'k1' => 1, 'k2' => 2 }, row['map'])
    assert_equal([[1, 2], [3]], row['nested_list'])
    assert_equal({ 'x' => Set[1, 2] }, row['nested_map'])
    # rubocop:enable Style/StringHashKeys
  end

  def test_each_with_unknown_element_type
    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      INSERT INTO ilios.test (id, int, list, "set", map, nested_list, nested_map)
      VALUES (?, 1, [1, 2, 3], {'a', 'b'}, {'k1': 1, 'k2': 2}, [[1, 2], [3]], {'x': {1, 2}});
    CQL
    id = Random.rand(2**60)
    statement.bind(id: id)
    Ilios::Cassandra.session.execute(statement)

    # The metadata of a response has the name and the type IDs of each column.
    column = ->(name, *types) { [name.bytesize, name, *types].pack('na*n*') }
    unknown = 0x99
    replacements = {
      column.call('list', 0x20, 0x09) => column.call('list', 0x20, unknown),
      column.call('set', 0x22, 0x0d) => column.call('set', 0x22, unknown),
      column.call('map', 0x21, 0x0d, 0x02) => column.call('map', 0x21, 0x0d, unknown),
      column.call('nested_list', 0x20, 0x20, 0x09) => column.call('nested_list', 0x20, 0x20, unknown),
      column.call('nested_map', 0x21, 0x0d, 0x22, 0x09) => column.call('nested_map', 0x21, unknown, 0x22, 0x09)
    }

    StallingProxy.open do |proxy|
      proxy.rewrite_responses { |data| data.gsub(Regexp.union(replacements.keys), replacements) }
      session = proxy.cluster.connect
      statement = session.prepare(<<~CQL)
        SELECT int, list, "set", map, nested_list, nested_map FROM ilios.test WHERE id = ?;
      CQL
      statement.bind(id: id)
      row = nil
      capture_io { row = session.execute(statement).first }

      assert_equal(1, row['int'])
      assert_equal(:unsupported_column_type, row['list'])
      assert_equal(:unsupported_column_type, row['set'])
      assert_equal(:unsupported_column_type, row['map'])
      assert_equal(%i[unsupported_column_type unsupported_column_type], row['nested_list'])
      assert_equal(:unsupported_column_type, row['nested_map'])
    end
  end

  def test_each_with_null_collections
    statement = Ilios::Cassandra.session.prepare(<<~CQL)
      INSERT INTO ilios.test (id) VALUES (?);
    CQL
    id = Random.rand(2**60)
    statement.bind(id: id)
    Ilios::Cassandra.session.execute(statement)

    select_statement = Ilios::Cassandra.session.prepare(<<~CQL)
      SELECT * FROM ilios.test WHERE id = ?;
    CQL
    select_statement.bind(id: id)
    row = Ilios::Cassandra.session.execute(select_statement).first

    assert_nil(row['list'])
    assert_nil(row['set'])
    assert_nil(row['map'])
  end

  private

  def prepare_paging_statement
    session = Ilios::Cassandra.session
    session.execute(session.prepare('CREATE TABLE IF NOT EXISTS ilios.paging_in_use (id bigint PRIMARY KEY, text text)'))

    insert_statement = session.prepare('INSERT INTO ilios.paging_in_use (id, text) VALUES (?, ?)')
    50.times do |i|
      insert_statement.bind({ id: i, text: "text #{i} " * 20 })
      session.execute(insert_statement)
    end

    session.prepare('SELECT * FROM ilios.paging_in_use').tap { |statement| statement.page_size = 10 }
  end

  def try_next_page(result)
    result.next_page
    :loaded
  rescue Ilios::Cassandra::ExecutionError => e
    e.message
  end

  def read_pages(statement)
    result = Ilios::Cassandra.session.execute(statement)
    pages = [result.to_a]
    pages << result.to_a while result.next_page
    pages
  end
end
