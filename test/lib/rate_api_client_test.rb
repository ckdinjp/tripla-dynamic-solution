require "test_helper"

class RateApiClientTest < ActiveSupport::TestCase
  test "sends every supplied attribute in one batched request" do
    attributes = [
      { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" },
      { period: "Autumn", hotel: "GitawayHotel", room: "RestfulKing" }
    ]
    captured = nil

    RateApiClient.stub(:post, lambda { |path, body:|
      captured = { path: path, payload: JSON.parse(body) }
      OpenStruct.new(success?: true, body: "{}")
    }) do
      RateApiClient.get_rates(attributes: attributes)
    end

    assert_equal "/pricing", captured[:path]
    assert_equal 2, captured[:payload]["attributes"].length
    assert_equal "Autumn", captured[:payload]["attributes"].last["period"]
  end

  test "a read timeout raises TimeoutError" do
    RateApiClient.stub(:post, ->(*) { raise Net::ReadTimeout }) do
      assert_raises(RateApiClient::TimeoutError) do
        RateApiClient.get_rates(attributes: [])
      end
    end
  end

  test "a connect timeout raises TimeoutError" do
    RateApiClient.stub(:post, ->(*) { raise Net::OpenTimeout }) do
      assert_raises(RateApiClient::TimeoutError) do
        RateApiClient.get_rates(attributes: [])
      end
    end
  end

  test "an unreachable rate service raises Error instead of a raw socket exception" do
    RateApiClient.stub(:post, ->(*) { raise Errno::ECONNREFUSED }) do
      assert_raises(RateApiClient::Error) do
        RateApiClient.get_rates(attributes: [])
      end
    end
  end

  test "single-room calls still post one attribute" do
    captured = nil

    RateApiClient.stub(:post, lambda { |_path, body:|
      captured = JSON.parse(body)
      OpenStruct.new(success?: true, body: "{}")
    }) do
      RateApiClient.get_rate(period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom")
    end

    assert_equal 1, captured["attributes"].length
  end
end
