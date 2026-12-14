require "test_helper"

class Api::V1::RateCacheTest < ActiveSupport::TestCase
  Key = Api::V1::RateCache::Key
  KEY = Key.new(period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom")
  OTHER_KEY = Key.new(period: "Winter", hotel: "GitawayHotel", room: "RestfulKing")

  def build_cache
    @time = 1_000.0
    Api::V1::RateCache.new(clock: -> { @time })
  end

  test "a fresh entry is returned" do
    cache = build_cache
    cache.refresh_if_stale { { KEY => "15000" } }

    assert_equal "15000", cache.read(KEY)
  end

  test "an entry older than the TTL is not returned" do
    cache = build_cache
    cache.refresh_if_stale { { KEY => "15000" } }
    @time += Api::V1::RateCache::TTL_SECONDS + 1

    assert_nil cache.read(KEY)
  end

  test "a rate at exactly the TTL age is not fresh" do
    cache = build_cache
    cache.refresh_if_stale { { KEY => "15000" } }
    @time += Api::V1::RateCache::TTL_SECONDS

    assert_nil cache.read(KEY)
  end

  test "a refresh inside the TTL does not call the block again" do
    cache = build_cache
    calls = 0

    first = cache.refresh_if_stale { calls += 1; { KEY => "15000" } }
    second = cache.refresh_if_stale { calls += 1; { KEY => "20000" } }

    assert_equal true, first
    assert_equal false, second
    assert_equal 1, calls
    assert_equal "15000", cache.read(KEY)
  end

  test "a failed refresh leaves nothing readable, so no stale rate is served" do
    cache = build_cache
    cache.refresh_if_stale { { KEY => "15000" } }
    @time += Api::V1::RateCache::TTL_SECONDS + 1

    assert_raises(RuntimeError) { cache.refresh_if_stale { raise "rate service down" } }
    assert_nil cache.read(KEY)
  end

  test "one refresh serves every key it stored" do
    cache = build_cache
    cache.refresh_if_stale { { KEY => "15000", OTHER_KEY => "46000" } }

    assert_equal "15000", cache.read(KEY)
    assert_equal "46000", cache.read(OTHER_KEY)
  end

  test "concurrent stale reads trigger exactly one refresh" do
    cache = build_cache
    refreshes = 0
    counter_lock = Mutex.new

    threads = 8.times.map do
      Thread.new do
        cache.refresh_if_stale do
          counter_lock.synchronize { refreshes += 1 }
          sleep 0.05
          { KEY => "15000" }
        end
      end
    end
    threads.each(&:join)

    assert_equal 1, refreshes
    assert_equal "15000", cache.read(KEY)
  end

  test "reset empties the cache" do
    cache = build_cache
    cache.refresh_if_stale { { KEY => "15000" } }
    cache.reset

    assert_nil cache.read(KEY)
  end
end
