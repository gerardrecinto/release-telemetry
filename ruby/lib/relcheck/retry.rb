# frozen_string_literal: true

module Relcheck
  # Exponential backoff with full jitter: wait a random time up to 0.5s, 1s, 2s and so on, capped.
  # The random part stops many clients from retrying at the same moment.
  class Retry
    def initialize(attempts: 5, base: 0.5, cap: 8.0, on: [StandardError], sleeper: method(:sleep), random: Random.new)
      raise ArgumentError, "attempts must be 1 or more" unless attempts >= 1

      @attempts = attempts
      @base = base
      @cap = cap
      @on = on
      @sleeper = sleeper
      @random = random
    end

    def call
      attempt = 0
      begin
        attempt += 1
        yield
      rescue *@on
        raise if attempt >= @attempts

        @sleeper.call(@random.rand * [@cap, @base * (2**(attempt - 1))].min)
        retry
      end
    end
  end
end
