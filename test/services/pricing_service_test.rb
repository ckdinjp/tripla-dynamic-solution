require "test_helper"

class Api::V1::PricingServiceTest < ActiveSupport::TestCase
  class FakeClient
    attr_reader :calls, :last_attributes

    def initialize(response = nil, &block)
      @response = response
      @block = block
      @calls = 0
      @lock = Mutex.new
    end

    def get_rates(attributes:)
      @lock.synchronize do
        @calls += 1
        @last_attributes = attributes
      end
      @block ? @block.call(attributes) : @response
    end
  end

  ATTRIBUTES = { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  RATES_BODY = {
    "rates" => [
      ATTRIBUTES.transform_keys(&:to_s).merge("rate" => "15000"),
      { "period" => "Winter", "hotel" => "GitawayHotel", "room" => "RestfulKing", "rate" => "46000" }
    ]
  }.to_json.freeze
  FULL_RATES_BODY = {
    "rates" => Api::V1::PricingService::ATTRIBUTES.map { |attributes| attributes.transform_keys(&:to_s).merge("rate" => "15000") }
  }.to_json.freeze

  def build_service(client, cache: Api::V1::RateCache.new)
    Api::V1::PricingService.new(**ATTRIBUTES, cache: cache, client: client)
  end

  test "a successful run returns the rate for the requested triple" do
    service = build_service(FakeClient.new(OpenStruct.new(success?: true, body: FULL_RATES_BODY)))
    service.run

    assert service.valid?
    assert_equal "15000", service.result
    assert_equal :ok, service.error_status
  end

  test "a numeric rate is passed through unchanged" do
    body = { "rates" => Api::V1::PricingService::ATTRIBUTES.map { |attributes| attributes.transform_keys(&:to_s).merge("rate" => 78000) } }.to_json
    service = build_service(FakeClient.new(OpenStruct.new(success?: true, body: body)))
    service.run

    assert service.valid?
    assert_equal 78000, service.result
    assert_instance_of Integer, service.result
  end

  test "a second read is served from the cache without another upstream call" do
    client = FakeClient.new(OpenStruct.new(success?: true, body: FULL_RATES_BODY))
    cache = Api::V1::RateCache.new

    build_service(client, cache: cache).run
    build_service(client, cache: cache).run

    assert_equal 1, client.calls
  end

  test "concurrent runs trigger one upstream call and every caller gets a rate" do
    client = FakeClient.new(OpenStruct.new(success?: true, body: FULL_RATES_BODY))
    cache = Api::V1::RateCache.new

    threads = 8.times.map do
      Thread.new do
        service = build_service(client, cache: cache)
        service.run
        service.result
      end
    end
    threads.each(&:join)
    rates = threads.map(&:value)

    assert_equal 1, client.calls
    assert_equal ["15000"] * 8, rates
  end

  test "one batched refresh asks for every supported combination" do
    client = FakeClient.new(OpenStruct.new(success?: true, body: FULL_RATES_BODY))
    service = build_service(client)
    service.run

    assert_equal 1, client.calls
    assert_equal 36, client.last_attributes.length
  end

  test "an upstream failure returns 502 with a descriptive message and caches nothing" do
    cache = Api::V1::RateCache.new
    service = build_service(FakeClient.new(OpenStruct.new(success?: false, body: "boom")), cache: cache)
    service.run

    refute service.valid?
    assert_equal :bad_gateway, service.error_status
    assert_includes service.errors.join, "unavailable"
    assert_nil cache.read(Api::V1::RateCache::Key.new(**ATTRIBUTES))
  end

  test "a timeout returns 504" do
    client = FakeClient.new { raise RateApiClient::TimeoutError, "timed out" }
    service = build_service(client)
    service.run

    assert_equal :gateway_timeout, service.error_status
    assert_includes service.errors.join, "timed out"
  end

  test "an incomplete response is an error and caches nothing" do
    cache = Api::V1::RateCache.new
    service = build_service(FakeClient.new(OpenStruct.new(success?: true, body: RATES_BODY)), cache: cache)
    service.run

    refute service.valid?
    assert_nil service.result
    assert_equal :bad_gateway, service.error_status
    assert_includes service.errors.join, "unavailable"
    assert_nil cache.read(Api::V1::RateCache::Key.new(**ATTRIBUTES))
  end

  test "an incomplete response is not cached, so the next request retries upstream" do
    cache = Api::V1::RateCache.new
    client = FakeClient.new(OpenStruct.new(success?: true, body: RATES_BODY))

    build_service(client, cache: cache).run
    build_service(client, cache: cache).run

    assert_equal 2, client.calls
  end

  test "malformed JSON is an error rather than an exception" do
    service = build_service(FakeClient.new(OpenStruct.new(success?: true, body: "not json")))
    service.run

    refute service.valid?
    assert_equal :bad_gateway, service.error_status
  end

  test "a JSON body that is not an object is an error" do
    service = build_service(FakeClient.new(OpenStruct.new(success?: true, body: "[1, 2]")))
    service.run

    refute service.valid?
    assert_equal :bad_gateway, service.error_status
    assert_includes service.errors.join, "unavailable"
  end

  test "a response with null rates is an error and caches nothing" do
    body = { "rates" => Api::V1::PricingService::ATTRIBUTES.map { |attributes| attributes.transform_keys(&:to_s).merge("rate" => nil) } }.to_json
    cache = Api::V1::RateCache.new
    service = build_service(FakeClient.new(OpenStruct.new(success?: true, body: body)), cache: cache)
    service.run

    refute service.valid?
    assert_equal :bad_gateway, service.error_status
    assert_includes service.errors.join, "unavailable"
    assert_nil cache.read(Api::V1::RateCache::Key.new(**ATTRIBUTES))
  end

  test "an already-parsed Hash body is accepted" do
    service = build_service(FakeClient.new(OpenStruct.new(success?: true, body: JSON.parse(FULL_RATES_BODY))))
    service.run

    assert_equal "15000", service.result
  end

  test "each request logs the cache result and upstream outcome" do
    cache = Api::V1::RateCache.new
    client = FakeClient.new(OpenStruct.new(success?: true, body: FULL_RATES_BODY))
    failing_client = FakeClient.new(OpenStruct.new(success?: true, body: "[1, 2]"))
    logged = []

    Rails.logger.stub(:info, ->(line) { logged << line }) do
      build_service(client, cache: cache).run
      build_service(client, cache: cache).run
      build_service(failing_client, cache: Api::V1::RateCache.new).run
    end

    lines = logged.map { |line| JSON.parse(line) }
    assert_equal 3, lines.length
    assert_equal "refresh", lines[0]["cache"]
    assert_equal "ok", lines[0]["upstream"]
    assert_equal "ok", lines[0]["status"]
    assert_nil lines[0]["failure"]
    assert_equal "hit", lines[1]["cache"]
    assert_equal "not_called", lines[1]["upstream"]
    assert_equal "ok", lines[1]["status"]
    assert_nil lines[1]["failure"]
    assert_equal "refresh", lines[2]["cache"]
    assert_equal "error", lines[2]["upstream"]
    assert_equal "bad_gateway", lines[2]["status"]
    assert_equal "The rate service returned an unexpected payload.", lines[2]["failure"]
  end
end
