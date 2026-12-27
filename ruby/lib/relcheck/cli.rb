# frozen_string_literal: true

require "json"
require "optparse"
require_relative "drift"
require_relative "health"
require_relative "log_triage"
require_relative "statsd"

module Relcheck
  # Exit codes: 0 all good, 1 found a problem, 2 could not run.
  class CLI
    OK = 0
    FOUND = 1
    USAGE = 2

    HELP = <<~TEXT
      relcheck: three checks to run around a release

        relcheck logs FILE...            group errors from logs (- reads stdin)
        relcheck health URL...           wait for each URL to answer 200
        relcheck drift PLAN.json         list changes made outside Terraform

      Add --json for machines, --statsd HOST:PORT to send counts to a Datadog Agent.
      Exit code: 0 all good, 1 found a problem, 2 could not run.
    TEXT

    def initialize(out: $stdout, err: $stderr, input: $stdin)
      @out = out
      @err = err
      @input = input
    end

    def run(argv)
      options = { top: 5, attempts: 5, timeout: 3.0, tags: [] }
      args = parser(options).parse(argv)
      command = args.shift

      case command
      when "logs"   then logs(args, options)
      when "health" then health(args, options)
      when "drift"  then drift(args, options)
      when nil, "help" then usage(OK)
      else usage(USAGE, "unknown command: #{command}")
      end
    rescue OptionParser::ParseError, ArgumentError, SystemCallError, JSON::ParserError => e
      @err.puts "relcheck: #{e.message}"
      USAGE
    end

    private

    def parser(options)
      OptionParser.new do |o|
        o.on("--json") { options[:json] = true }
        o.on("--top N", Integer) { |n| options[:top] = n }
        o.on("--version-is VERSION") { |v| options[:version] = v }
        o.on("--attempts N", Integer) { |n| options[:attempts] = n }
        o.on("--timeout SECONDS", Float) { |s| options[:timeout] = s }
        o.on("--statsd HOST:PORT") { |a| options[:statsd] = a }
        o.on("--tag KEY:VALUE") { |t| options[:tags] << t }
        o.on("-h", "--help") { options[:help] = true }
      end
    end

    def usage(code, message = nil)
      @err.puts "relcheck: #{message}" if message
      (code == OK ? @out : @err).puts HELP
      code
    end

    def logs(paths, options)
      return usage(USAGE, "logs needs a file, or - for stdin") if paths.empty?

      triage = LogTriage.new
      paths.each { |path| read(path) { |io| triage.consume(io) } }
      report(triage.summary(top: options[:top]), options) { |s| LogTriage.render(s) }
      send_metric(options, "relcheck.log.errors", triage.errors)
      triage.errors.zero? ? OK : FOUND
    end

    def health(urls, options)
      return usage(USAGE, "health needs a URL") if urls.empty?

      checker = Health.new(attempts: options[:attempts], timeout: options[:timeout], version: options[:version])
      results = checker.check_all(urls)
      report(results.map(&:to_h), options) { results.join("\n") }
      failed = results.count { |r| !r.ok }
      send_metric(options, "relcheck.health.failed", failed)
      send_deploy_event(options, urls) if failed.zero? && options[:version]
      failed.zero? ? OK : FOUND
    end

    def drift(paths, options)
      return usage(USAGE, "drift needs one file from: terraform show -json tfplan") unless paths.size == 1

      changes = read(paths.first) { |io| Drift.from_plan(JSON.parse(io.read)) }
      report(changes.map(&:to_h), options) { Drift.render(changes) }
      send_metric(options, "relcheck.drift.resources", changes.size)
      changes.empty? ? OK : FOUND
    end

    def read(path, &block)
      path == "-" ? block.call(@input) : File.open(path, encoding: "UTF-8", &block)
    end

    def report(data, options)
      @out.puts(options[:json] ? JSON.pretty_generate(data) : yield(data))
    end

    def send_metric(options, name, value)
      return unless options[:statsd]

      Statsd.open(options[:statsd], tags: options[:tags]) { |s| s.gauge(name, value) }
    end

    # Marks the moment the new version answered, so graphs show which release a spike belongs to.
    def send_deploy_event(options, urls)
      return unless options[:statsd]

      tags = options[:tags] + ["version:#{options[:version]}", "event_type:deploy"]
      Statsd.open(options[:statsd], tags: tags) { |s| s.event("Deployed #{options[:version]}", urls.join("\n")) }
    end
  end
end
