# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require_relative "retry"

module Relcheck
  # Waits for URLs to answer 200. With a version, also waits for the new release to be the one answering.
  class Health
    class NotReady < StandardError; end

    Result = Struct.new(:url, :ok, :attempts, :detail) do
      def to_s = "#{ok ? 'ok  ' : 'FAIL'}  #{url}  #{detail} (tries: #{attempts})"
    end

    NETWORK_ERRORS = [NotReady, SocketError, SystemCallError, Timeout::Error, EOFError, OpenSSL::SSL::SSLError, Net::ProtocolError].freeze

    def initialize(attempts: 5, timeout: 3.0, version: nil, retrier: nil)
      @timeout = timeout
      @version = version
      @retrier = retrier || Retry.new(attempts: attempts, on: NETWORK_ERRORS)
    end

    # One thread per URL. Threads fit because each one waits on the network.
    def check_all(urls)
      uris = urls.map { |url| parse(url) }
      uris.map { |uri| Thread.new { check(uri) } }.map(&:value)
    end

    private

    def parse(url)
      uri = URI.parse(url)
      raise ArgumentError, "not an http(s) URL: #{url}" unless uri.is_a?(URI::HTTP) && uri.host

      uri
    rescue URI::InvalidURIError
      raise ArgumentError, "not an http(s) URL: #{url}"
    end

    def check(uri)
      tries = 0
      detail = @retrier.call do
        tries += 1
        probe(uri)
      end
      Result.new(uri.to_s, true, tries, detail)
    rescue *NETWORK_ERRORS => e
      Result.new(uri.to_s, false, tries, e.message)
    end

    def probe(uri)
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                                     open_timeout: @timeout, read_timeout: @timeout) do |http|
        http.get(uri.request_uri)
      end
      raise NotReady, "HTTP #{response.code}" unless response.code == "200"
      return "HTTP 200" unless @version

      running = version_in(response.body)
      raise NotReady, "running version #{running || 'unknown'}, want #{@version}" unless running == @version

      "HTTP 200, version #{running}"
    end

    def version_in(body)
      data = JSON.parse(body)
      data["version"] if data.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end
  end
end
