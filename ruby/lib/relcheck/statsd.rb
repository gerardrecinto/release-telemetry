# frozen_string_literal: true

require "socket"

module Relcheck
  # The two DogStatsD messages a release needs: a gauge, and a deploy event to line up with graphs.
  # UDP is fire and forget, so a missing Agent never fails a release.
  class Statsd
    def self.open(address, tags: [])
      host, port = address.split(":", 2)
      raise ArgumentError, "--statsd wants HOST:PORT, got #{address}" unless host && port&.match?(/\A\d+\z/)

      client = new(host, Integer(port, 10), tags: tags)
      yield client
    ensure
      client&.close
    end

    def initialize(host, port, tags: [])
      @socket = UDPSocket.new
      @socket.connect(host, port)
      @tags = tags
    end

    def gauge(name, value) = deliver("#{name}:#{value}|g")

    # Lengths are bytes, not characters.
    def event(title, text)
      text = text.gsub("\n", "\\n")
      deliver("_e{#{title.bytesize},#{text.bytesize}}:#{title}|#{text}")
    end

    def close = @socket.close

    private

    def deliver(payload)
      payload += "|##{@tags.join(',')}" if @tags.any?
      @socket.send(payload, 0)
    rescue Errno::ECONNREFUSED
      warn "relcheck: no Agent listening, metric dropped"
    end
  end
end
