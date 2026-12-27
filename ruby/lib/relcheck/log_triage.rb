# frozen_string_literal: true

require "json"
require "time"

module Relcheck
  # Reads logs one line at a time and groups errors that are the same problem.
  # Takes JSON lines, or plain "TIME LEVEL service message" lines.
  class LogTriage
    ERROR_LEVELS = %w[ERROR FATAL CRITICAL].freeze
    PLAIN = /\A(?<time>\S+)\s+(?<level>[A-Z]+)\s+(?<service>\S+)\s+(?<message>.+)\z/

    # Strips the parts that change on every line, so repeats land in one group.
    NOISE = [
      [/\b\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\b/, "<uuid>"],
      [/\b\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b/, "<ip>"],
      [/\b(?=\h*\d)\h{12,}\b/, "<hex>"],
      [/\d+(?:\.\d+)?/, "<n>"]
    ].freeze

    # Never let a credential from a log reach a report or a ticket.
    SECRET = /\b(password|passwd|token|secret|api_?key|authorization)(["']?\s*[=:]\s*)(?:bearer\s+)?["']?[^\s"',}]+/i

    Group = Struct.new(:service, :pattern, :hits, :first_seen, :last_seen, :versions, :trace_id, :sample)

    attr_reader :lines, :errors, :skipped

    def initialize
      @lines = @errors = @skipped = 0
      @groups = {}
    end

    def consume(io)
      io.each_line do |raw|
        line = raw.scrub("?").strip
        next if line.empty?

        @lines += 1
        entry = parse(line)
        next @skipped += 1 unless entry

        add(entry) if ERROR_LEVELS.include?(entry[:level])
      end
      self
    end

    def summary(top: 5)
      groups = @groups.values.sort_by { |g| [-g.hits, g.service, g.pattern] }
      { lines: @lines, errors: @errors, unreadable: @skipped, groups: groups.first(top).map(&:to_h) }
    end

    def self.render(summary)
      head = "#{summary[:errors]} errors in #{summary[:lines]} lines"
      head += ", #{summary[:unreadable]} lines not understood" if summary[:unreadable].positive?
      body = summary[:groups].map do |g|
        detail = ["first #{g[:first_seen]}", "last #{g[:last_seen]}"]
        detail << "version #{g[:versions].join(', ')}" if g[:versions].any?
        detail << "trace #{g[:trace_id]}" if g[:trace_id]
        format("%<hits>5d  %<service>s: %<sample>s\n       %<detail>s", **g.slice(:hits, :service, :sample), detail: detail.join(" | "))
      end
      [head, *body].join("\n")
    end

    private

    def parse(line)
      line.start_with?("{") ? parse_json(line) : parse_plain(line)
    end

    def parse_json(line)
      data = JSON.parse(line)
      message = data["message"] || data["msg"]
      level = data["level"] || data["status"]
      return unless message && level

      { time: data["timestamp"] || data["time"], level: level.to_s.upcase, service: (data["service"] || "unknown").to_s,
        message: message.to_s, version: data["version"], trace_id: data["trace_id"] || data["dd.trace_id"] }
    rescue JSON::ParserError
      nil
    end

    def parse_plain(line)
      match = PLAIN.match(line)
      match&.named_captures&.transform_keys(&:to_sym)
    end

    def add(entry)
      @errors += 1
      message = entry[:message].gsub(SECRET, '\1\2[hidden]')
      pattern = NOISE.reduce(message) { |text, (regex, label)| text.gsub(regex, label) }
      group = @groups[[entry[:service], pattern]] ||=
        Group.new(entry[:service], pattern, 0, entry[:time], entry[:time], [], nil, message)
      group.hits += 1
      group.last_seen = entry[:time]
      group.trace_id ||= entry[:trace_id]
      group.versions |= [entry[:version]].compact
    end
  end
end
