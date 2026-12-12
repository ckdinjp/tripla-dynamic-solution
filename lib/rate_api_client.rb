class RateApiClient
  include HTTParty
  base_uri ENV.fetch('RATE_API_URL', 'http://localhost:8080')
  headers "Content-Type" => "application/json"
  headers 'token' => ENV.fetch('RATE_API_TOKEN', '04aa6f42aa03f220c2ae9a276cd68c62')
  default_options.update(open_timeout: 2, read_timeout: 5)

  class Error < StandardError; end
  class TimeoutError < Error; end

  def self.get_rate(period:, hotel:, room:)
    get_rates(attributes: [{ period:, hotel:, room: }])
  end

  def self.get_rates(attributes:)
    post('/pricing', body: { attributes: attributes }.to_json)
  rescue Net::OpenTimeout, Net::ReadTimeout, Timeout::Error
    raise TimeoutError, 'The pricing model did not respond in time.'
  rescue SocketError, Errno::ECONNREFUSED, Errno::EHOSTUNREACH
    raise Error, 'The pricing model could not be reached.'
  end
end
