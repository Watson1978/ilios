# frozen_string_literal: true

require 'openssl'
require 'socket'

# Forwards connections to Cassandra. It can hold back the responses to act like
# a server that does not answer, or change them to act like a broken server.
class StallingProxy
  def self.open(ssl_context: nil)
    proxy = new(ssl_context)
    yield(proxy)
  ensure
    proxy&.close
  end

  # Uses TLS for the connections from the driver when ssl_context is given.
  def initialize(ssl_context)
    @ssl_context = ssl_context
    @server = TCPServer.new('127.0.0.1', 0)
    @mutex = Mutex.new
    @resumed = ConditionVariable.new
    @stalled = false
    @rewriter = nil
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

  # The block receives a whole response frame and returns the data to send.
  def rewrite_responses(&block)
    @mutex.synchronize { @rewriter = block }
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
      client = accept_client
      next unless client

      cassandra = TCPSocket.new(CASSANDRA_HOST, 9042)
      @mutex.synchronize { @sockets.push(cassandra) }
      forward(client, cassandra) { client.readpartial(65_536) }
      forward(cassandra, client) do
        response = read_response(cassandra)
        wait_while_stalled
        rewriter = @mutex.synchronize { @rewriter }
        rewriter ? rewriter.call(response) : response
      end
    end
  end

  def accept_client
    client = @server.accept
    if @ssl_context
      client = OpenSSL::SSL::SSLSocket.new(client, @ssl_context)
      client.sync_close = true
    end
    @mutex.synchronize { @sockets.push(client) }
    client.accept if @ssl_context
    client
  rescue OpenSSL::SSL::SSLError, SystemCallError
    client&.close
    nil
  end

  def forward(from, to)
    Thread.new do
      # Closing the sockets can raise other errors than IOError here.
      Thread.current.report_on_exception = false
      loop { to.write(yield) }
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      from.close
      to.close
    end
  end

  # A frame has a header of 9 bytes, which ends with the length of the body.
  def read_response(socket)
    header = socket.read(9)
    raise(EOFError) if header&.bytesize != 9

    header + socket.read(header.unpack1('@5N'))
  end

  def wait_while_stalled
    @mutex.synchronize { @resumed.wait(@mutex) while @stalled }
  end
end
