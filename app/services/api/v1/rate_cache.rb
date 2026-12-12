module Api::V1
  class RateCache
    Key = Data.define(:period, :hotel, :room)
    TTL_SECONDS = 300

    def initialize(clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @clock = clock
      @snapshot = {}.freeze
      @fetched_at = nil
      @swap_lock = Mutex.new
      @refresh_lock = Mutex.new
    end

    def read(key)
      return nil unless fresh?

      @snapshot[key]
    end

    def fresh?
      !@fetched_at.nil? && (@clock.call - @fetched_at) < TTL_SECONDS
    end

    def refresh_if_stale
      @refresh_lock.synchronize do
        return false if fresh?

        rates = yield
        @swap_lock.synchronize do
          @snapshot = rates.freeze
          @fetched_at = @clock.call
        end
        true
      end
    end

    def reset
      @swap_lock.synchronize do
        @snapshot = {}.freeze
        @fetched_at = nil
      end
    end
  end
end
