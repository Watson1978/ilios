# frozen_string_literal: true

require 'openssl'
require 'securerandom'

class CertificateAuthority
  attr_reader :cert

  def initialize
    @key = OpenSSL::PKey::EC.generate('prime256v1')
    @cert = create_cert(@key, basicConstraints: 'CA:TRUE')
  end

  # Returns a certificate and its private key.
  def issue(extensions = {})
    key = OpenSSL::PKey::EC.generate('prime256v1')
    [create_cert(key, extensions), key]
  end

  # Returns a context of a server whose certificate has the IP address.
  def server_context(ip_address)
    context = OpenSSL::SSL::SSLContext.new
    context.cert, context.key = issue(subjectAltName: "IP:#{ip_address}")
    context
  end

  private

  def create_cert(key, extensions)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = SecureRandom.random_number(1 << 64)
    cert.subject = OpenSSL::X509::Name.parse("/CN=#{SecureRandom.uuid}")
    cert.issuer = @cert ? @cert.subject : cert.subject
    cert.public_key = key
    cert.not_before = Time.now - 3600
    cert.not_after = Time.now + 3600
    extensions.each { |name, value| cert.add_extension(OpenSSL::X509::ExtensionFactory.new.create_extension(name.to_s, value)) }
    cert.sign(@key, 'SHA256')
  end
end
