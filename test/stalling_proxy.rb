# frozen_string_literal: true

require 'socket'

# Forwards connections to Cassandra. It can hold back the responses to act like
# a server that does not answer.
class StallingProxy
  def self.open
    proxy = new
    yield(proxy)
  ensure
    proxy&.close
  end

  def initialize
    @server = TCPServer.new('127.0.0.1', 0)
    @mutex = Mutex.new
    @resumed = ConditionVariable.new
    @stalled = false
    @sockets = []
    @thread = Thread.new { accept_connections }
  end

  def port
    @server.local_address.ip_port
  end

  def cluster
    cluster = Ilios::Cassandra::Cluster.new
    cluster.hosts(['127.0.0.1'])
    cluster.port(port)
    cluster.connect_timeout(20_000)
    cluster.request_timeout(20_000)
    cluster
  end

  def stall
    @mutex.synchronize { @stalled = true }
  end

  def resume
    @mutex.synchronize do
      @stalled = false
      @resumed.broadcast
    end
  end

  def close
    @thread.kill
    @thread.join
    @server.close
    @mutex.synchronize { @sockets.each(&:close) }
    resume
  end

  private

  def accept_connections
    loop do
      client = @server.accept
      cassandra = TCPSocket.new(CASSANDRA_HOST, 9042)
      @mutex.synchronize { @sockets.push(client, cassandra) }
      forward(client, cassandra)
      forward(cassandra, client) { wait_while_stalled }
    end
  end

  def forward(from, to)
    Thread.new do
      # Closing the sockets can raise other errors than IOError here.
      Thread.current.report_on_exception = false
      loop do
        data = from.readpartial(65_536)
        yield if block_given?
        to.write(data)
      end
    rescue IOError, SystemCallError
      from.close
      to.close
    end
  end

  def wait_while_stalled
    @mutex.synchronize { @resumed.wait(@mutex) while @stalled }
  end
end
