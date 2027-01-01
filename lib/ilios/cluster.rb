# frozen_string_literal: true

module Ilios
  module Cassandra
    # Configures how to connect to Cassandra. Most of the methods are defined in ext/ilios/cluster.c.
    class Cluster
      # Enables TLS for the connections to all nodes.
      # Without this, everything, including the credentials, is sent in plain text.
      #
      # Calling this again replaces all of the TLS settings. Sessions that are
      # already connected keep the previous settings.
      #
      # @param ca_cert [String] Trusted CA certificates in PEM format.
      #   Concatenate them if the nodes use certificates issued by different CAs.
      # @param cert [String] A client certificate in PEM format, which can be followed by
      #   intermediate certificates. Requires +private_key+.
      # @param private_key [String] A private key of the client certificate in PEM format.
      # @param private_key_password [String] A password of the private key.
      # @param verify_identity [Boolean] Whether to check that the certificate of each node
      #   contains the IP address that the driver connects to. Only +false+ disables it.
      # @return [Cassandra::Cluster] self.
      # @raise [ArgumentError] If a certificate or the private key cannot be loaded, the private key
      #   does not match the certificate, or only one of +cert+ and +private_key+ was given.
      def ssl(ca_cert:, cert: nil, private_key: nil, private_key_password: nil, verify_identity: true)
        raise(ArgumentError, 'cert and private_key must be given together') if cert.nil? != private_key.nil?

        require('openssl')

        ca_cert = load_certificates('ca_cert', ca_cert).map(&:to_pem).join
        if cert
          certs = load_certificates('cert', cert)
          cert = certs.map(&:to_pem).join
          private_key = load_private_key(private_key, private_key_password, certs.first)
        end

        set_ssl(ca_cert, cert, private_key, verify_identity != false)
      end

      private

      # The driver ignores a broken certificate if it can load the first one.
      def load_certificates(name, pem)
        OpenSSL::X509::Certificate.load(pem)
      rescue OpenSSL::OpenSSLError => e
        raise(ArgumentError, "Invalid #{name}: #{e.message}")
      end

      # The driver does not report a private key that does not match the certificate.
      def load_private_key(pem, password, cert)
        # OpenSSL asks for a password on the terminal if it is nil.
        key = OpenSSL::PKey.read(pem, password || '')
        raise(ArgumentError, 'Invalid private_key: does not match cert') unless cert.check_private_key(key)

        key.private_to_pem
      rescue OpenSSL::OpenSSLError => e
        raise(ArgumentError, "Invalid private_key: #{e.message}")
      end
    end
  end
end
