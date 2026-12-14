module Api::V1
  class PricingService < BaseService
    CACHE = RateCache.new
    ATTRIBUTES = PricingController::VALID_PERIODS.product(
      PricingController::VALID_HOTELS,
      PricingController::VALID_ROOMS
    ).map { |period, hotel, room| { period:, hotel:, room: } }.freeze

    def initialize(period:, hotel:, room:, cache: CACHE, client: RateApiClient)
      @period = period
      @hotel = hotel
      @room = room
      @cache = cache
      @client = client
      @status = :ok
      @cache_outcome = "hit"
      @upstream = "not_called"
      @failure = nil
    end

    def run
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      key = RateCache::Key.new(period: @period, hotel: @hotel, room: @room)
      rate = @cache.read(key)

      if rate.nil?
        @cache_outcome = "refresh"
        rate = refresh_and_read(key)
      end

      @result = rate if rate
    ensure
      duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round(1)
      Rails.logger.info({
        event: "pricing", period: @period, hotel: @hotel, room: @room,
        cache: @cache_outcome, upstream: @upstream, status: @status,
        failure: @failure, duration_ms: duration_ms
      }.to_json)
    end

    def error_status
      @status
    end

    private

    def refresh_and_read(key)
      @cache.refresh_if_stale { fetch_all_rates }
      @cache.read(key)
    rescue RateApiClient::TimeoutError => e
      @upstream = "timeout"
      @failure = e.message
      fail_with(:gateway_timeout, "The rate service timed out. Please try again.")
      nil
    rescue RateApiClient::Error, JSON::ParserError => e
      @upstream = "error"
      @failure = e.message
      fail_with(:bad_gateway, "The rate service is unavailable. Please try again later.")
      nil
    end

    def fetch_all_rates
      response = @client.get_rates(attributes: ATTRIBUTES)
      raise RateApiClient::Error, "The rate service rejected the request." unless response.success?

      @upstream = "ok"
      rates = parse_rates(response.body)
      expected = ATTRIBUTES.map { |attributes| RateCache::Key.new(**attributes) }
      raise RateApiClient::Error, "The rate service returned an incomplete response." if (expected - rates.keys).any?

      rates
    end

    def parse_rates(body)
      data = body.is_a?(String) ? JSON.parse(body) : body
      rates = data.is_a?(Hash) ? data["rates"] : nil
      raise RateApiClient::Error, "The rate service returned an unexpected payload." unless rates.is_a?(Array)

      rates.each_with_object({}) do |entry, acc|
        next unless entry.is_a?(Hash)

        period, hotel, room, rate = entry.values_at("period", "hotel", "room", "rate")
        next if [period, hotel, room, rate].any?(&:nil?)

        acc[RateCache::Key.new(period:, hotel:, room:)] = rate
      end
    end

    def fail_with(status, message)
      @status = status
      errors << message
    end
  end
end
