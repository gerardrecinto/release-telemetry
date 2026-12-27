# frozen_string_literal: true

require "stringio"
require "socket"
require_relative "../lib/relcheck/cli"

FIXTURES = File.expand_path("fixtures", __dir__)

RSpec.describe Relcheck::LogTriage do
  def triage(text) = described_class.new.consume(StringIO.new(text))

  it "puts the same failure with different numbers in one group" do
    summary = described_class.new.consume(File.open("#{FIXTURES}/orders-api.log")).summary
    expect(summary.slice(:lines, :errors, :unreadable)).to eq(lines: 7, errors: 4, unreadable: 1)
    expect(summary[:groups].first).to include(service: "orders-api", hits: 3, versions: ["1.4.2"], trace_id: "7f3a9c",
                                              pattern: "timeout after <n> ms calling <ip>")
  end

  it "hides credentials" do
    text = ["password=hunter2", 'api_key: "abc123"', "Authorization: Bearer eyJhbGci"].map { |s| "t ERROR svc failed #{s}\n" }.join
    out = triage(text).summary.to_s
    %w[hunter2 abc123 eyJhbGci].each { |secret| expect(out).not_to include(secret) }
  end

  it "survives broken JSON, non-UTF-8 bytes and empty input" do
    expect(triage("{oops\n\xFF\xFE\n").summary).to include(lines: 2, errors: 0, unreadable: 2)
    expect(triage("").summary).to include(lines: 0, errors: 0)
  end
end

RSpec.describe Relcheck::Retry do
  it "stops at the limit, waits longer each time and respects the cap" do
    waits = []
    retrier = described_class.new(attempts: 5, base: 1, cap: 4, sleeper: ->(s) { waits << s }, random: double(rand: 1.0))
    calls = 0
    expect { retrier.call { calls += 1; raise "down" } }.to raise_error("down")
    expect(calls).to eq(5)
    expect(waits).to eq([1, 2, 4, 4])
  end

  it "does not retry an error it was not told about" do
    calls = 0
    expect { described_class.new(on: [IOError]).call { calls += 1; raise ArgumentError } }.to raise_error(ArgumentError)
    expect(calls).to eq(1)
  end
end

RSpec.describe Relcheck::Health do
  # A real local server that gives one canned answer per request.
  def serve(*answers)
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      answers.each do |code, body|
        client = server.accept
        client.readpartial(4096)
        client.write "HTTP/1.1 #{code} X\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
        client.close
      end
    end
    yield "http://127.0.0.1:#{server.addr[1]}/health"
  ensure
    thread&.kill
    server&.close
  end

  def checker(attempts, **options)
    retrier = Relcheck::Retry.new(attempts: attempts, on: described_class::NETWORK_ERRORS, sleeper: ->(_) {})
    described_class.new(retrier: retrier, timeout: 0.5, **options)
  end

  it "keeps trying until the new version is the one answering" do
    serve([503, ""], [200, '{"version":"1.4.1"}'], [200, '{"version":"1.4.2"}']) do |url|
      result = checker(5, version: "1.4.2").check_all([url]).first
      expect(result).to have_attributes(ok: true, attempts: 3, detail: "HTTP 200, version 1.4.2")
    end
  end

  it "fails when the old version never goes away" do
    serve([200, '{"version":"1.4.1"}'], [200, '{"version":"1.4.1"}']) do |url|
      result = checker(2, version: "1.4.2").check_all([url]).first
      expect(result).to have_attributes(ok: false, detail: "running version 1.4.1, want 1.4.2")
    end
  end

  it "times out on a server that accepts and never answers" do
    server = TCPServer.new("127.0.0.1", 0)
    result = checker(1).check_all(["http://127.0.0.1:#{server.addr[1]}/"]).first
    expect(result.ok).to be(false)
  ensure
    server.close
  end

  it "refuses a URL that is not http" do
    expect { checker(1).check_all(["file:///etc/passwd"]) }.to raise_error(ArgumentError, /not an http/)
  end
end

RSpec.describe Relcheck::Statsd do
  it "sends the DogStatsD wire format, with byte lengths for events" do
    agent = UDPSocket.new
    agent.bind("127.0.0.1", 0)
    described_class.open("127.0.0.1:#{agent.addr[1]}", tags: ["env:dev", "service:orders-api"]) do |s|
      s.gauge("relcheck.log.errors", 4)
      s.event("déploy", "line1\nline2")
    end
    expect(agent.recvfrom(512).first).to eq("relcheck.log.errors:4|g|#env:dev,service:orders-api")
    expect(agent.recvfrom(512).first.force_encoding("UTF-8")).to eq("_e{7,12}:déploy|line1\\nline2|#env:dev,service:orders-api")
  ensure
    agent.close
  end
end

RSpec.describe Relcheck::CLI do
  def relcheck(*args, input: "")
    out = StringIO.new
    err = StringIO.new
    [described_class.new(out: out, err: err, input: StringIO.new(input)).run(args), out.string, err.string]
  end

  it "exits 1 on errors and 0 on a clean log" do
    expect(relcheck("logs", "#{FIXTURES}/orders-api.log").first).to eq(1)
    expect(relcheck("logs", "-", input: "t INFO svc fine\n").first).to eq(0)
  end

  it "lists drifted attributes but never their values" do
    code, out, = relcheck("drift", "#{FIXTURES}/drift.json")
    expect(code).to eq(1)
    expect(out).to include("aws_security_group.service: ingress", "aws_s3_bucket.artifacts: deleted")
    expect(out).not_to include("from_port")
  end

  it "exits 0 when nothing drifted" do
    expect(relcheck("drift", "-", input: '{"format_version":"1.2"}').first(2)).to eq([0, "no drift\n"])
  end

  it "exits 2 with a plain message when it cannot run" do
    [%w[logs /no/such/file], %w[nope], %w[health], %w[health ftp://x], %w[logs - --top x]].each do |args|
      code, _, err = relcheck(*args)
      expect(code).to eq(2)
      expect(err).to start_with("relcheck: ")
    end
    expect(relcheck("drift", "-", input: "{}").last).to include("terraform show -json")
  end

  it "marks the deploy only when the new version answers" do
    agent = UDPSocket.new.tap { |s| s.bind("127.0.0.1", 0) }
    healthy = instance_double(Relcheck::Health, check_all: [Relcheck::Health::Result.new("http://x", true, 1, "HTTP 200")])
    allow(Relcheck::Health).to receive(:new).and_return(healthy)
    relcheck("health", "http://x", "--version-is", "1.4.2", "--statsd", "127.0.0.1:#{agent.addr[1]}", "--tag", "env:dev")
    expect(agent.recvfrom(512).first).to start_with("relcheck.health.failed:0|g")
    expect(agent.recvfrom(512).first).to eq("_e{14,8}:Deployed 1.4.2|http://x|#env:dev,version:1.4.2,event_type:deploy")
  ensure
    agent.close
  end

  it "prints JSON other tools can read" do
    _, out, = relcheck("logs", "#{FIXTURES}/orders-api.log", "--json", "--top", "1")
    expect(JSON.parse(out)["groups"].size).to eq(1)
  end
end
