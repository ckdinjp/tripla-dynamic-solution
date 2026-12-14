# Dynamic Pricing Proxy

This service returns hotel room rates from the Tripla rate service. It stores
rates for five minutes and refreshes all rates in one upstream call. This keeps
the rate service inside its daily limit.

The service uses Ruby 3.2.6 and Rails 7.1 in API-only mode. Docker supplies Ruby
and Rails. You do not need Ruby on your machine.

## Run the service

1. Go to the repository root and run `docker compose up -d --build`.
2. Request a rate:

   ```bash
   curl 'http://localhost:3000/api/v1/pricing?period=Summer&hotel=FloatingPointResort&room=SingletonRoom'
   # => {"rate":78000}
   ```

The Compose file starts this application on port 3000 and the rate service
(`tripladev/rate-api`) on port 8080. The application calls the rate service at
`http://rate-api:8080`. The token defaults to the public token from the rate
service documentation. Set `RATE_API_TOKEN` to use a different token.

## Run the tests

Start the containers first if they are not running.

```bash
# the whole suite
docker compose exec interview-dev ./bin/rails test

# one file
docker compose exec interview-dev ./bin/rails test test/services/rate_cache_test.rb

# one test by name
docker compose exec interview-dev ./bin/rails test test/controllers/pricing_controller_test.rb -n test_should_get_pricing_with_all_parameters
```

The tests replace `RateApiClient` with stubs. They do not call the rate service
and do not need the network. After you change `Gemfile` or `Gemfile.lock`, run
`docker compose build interview-dev`. The application code is mounted, so code
changes do not need a rebuild.

## API

`GET /api/v1/pricing?period=&hotel=&room=`

- `period`: `Summer`, `Autumn`, `Winter`, `Spring`
- `hotel`: `FloatingPointResort`, `GitawayHotel`, `RecursionRetreat`
- `room`: `SingletonRoom`, `BooleanTwin`, `RestfulKing`

| Case | Status | Body |
| --- | --- | --- |
| Rate available | 200 | `{"rate":78000}` |
| Missing or invalid parameter | 400 | `{"error":"..."}` |
| Rate service error, unreachable rate service, or an incomplete response | 502 | `{"error":"..."}` |
| Rate service timeout | 504 | `{"error":"..."}` |

## Observed behavior of the rate service

I ran the `tripladev/rate-api` container on 2026-12-13 and sent requests to it.

- A valid request returns 200. Rates are JSON numbers, for example
  `"rate": 78000`.
- 3 of 30 requests failed immediately with 500 and the body
  `{"error": "An unexpected internal error occurred"}`.
- 3 of the same 30 requests did not answer within 90 seconds.
- In later batch probes, some 200 responses returned all rates as strings, some
  returned null for every rate, and some had no `rates` array.
- A bad token returns 401 with `{"error": "Unauthorized"}`. An invalid
  attribute returns 400 with a message naming the attribute.
- Responses carry no quota headers.
- The documentation does not state whether failed requests count toward the
  1,000 per day limit. After 1,000 requests with a bad token, a valid request
  returned 200.
- The documentation states that restarting the container resets the quota.

## End-to-end verification

I ran the application against a running `tripladev/rate-api` container on a
private Docker network. Neither container exposed a host port.

- With the rate service stopped, the first request returned 502 and cached
  nothing.
- After I started the rate service, the next request made one batched upstream
  call and returned 200.
- Two later requests for different rooms returned 200 from the cache, with no
  upstream call.
- A request with an invalid parameter returned 400. A request with a missing
  parameter returned 400.
- The log line for each request recorded the cache result and whether the
  upstream was called.
- During a two-minute watch with a 30-second TTL, a refresh hit a rate service
  hang and returned 504. The next request retried immediately and returned 200.

The retry-after-500 path is covered by unit tests.

## Why the design looks like this

The rate service allows 1,000 requests per day. This service must answer at least
10,000 requests per day. A rate stays valid for five minutes.

These numbers decide the design:

- 4 periods x 3 hotels x 3 rooms give 36 combinations.
- 24 hours divided by 5 minutes gives 288 refresh windows per day.
- A separate refresh for each combination costs 36 x 288 = 10,368 calls per day.
  That is over the limit.
- One batched call per window costs 288 calls per day. That is inside the limit.

The cache is therefore refreshed as a whole, not one key at a time.

```mermaid
flowchart TD
    A["GET /api/v1/pricing"] --> B{"Cache fresh?<br/>age under 5 min"}
    B -->|yes| C["Return cached rate"]
    B -->|no| D{"Refresh lock"}
    D -->|another request is refreshing| E["Wait, then read refreshed cache"]
    D -->|acquired| F["One batched POST /pricing<br/>all 36 combinations"]
    F --> G{"Upstream result"}
    G -->|timeout| H["504, nothing cached"]
    G -->|error or malformed| I["502, nothing cached"]
    G -->|ok| J["Replace cache with a new frozen snapshot"]
    J --> K{"Requested room present?"}
    K -->|no| L["502, not a null rate"]
    K -->|yes| M["200 with rate"]
    E --> M
    C --> M
```

## Parts of the implementation

- `lib/rate_api_client.rb` sends the batched request. The connect timeout is 2
  seconds and the read timeout is 5 seconds. Transport failures raise typed
  errors. The client never retries.
- `app/services/api/v1/rate_cache.rb` stores rates in a frozen `Hash` snapshot.
  Keys are `Data.define(:period, :hotel, :room)` values, so two keys with the same
  values are equal. A refresh builds a new snapshot and swaps one reference under
  a mutex. Readers never see a partial update. The expiry check uses a monotonic
  clock, which is a clock that only moves forward. Tests inject a fake clock.
- `refresh_if_stale` uses a second mutex for the refresh. One thread refreshes.
  The other threads wait and then read the new snapshot. The freshness check runs
  again after the lock is acquired, so only one upstream call happens per window.
  The upstream timeouts bound the wait.
- `app/services/api/v1/pricing_service.rb` validates the response before caching,
  rejects responses that do not cover all 36 combinations, extracts the requested
  room, and maps failures to statuses.
- Each request writes one JSON log line with the room, the cache result, the
  upstream outcome, the status, the duration, and the specific failure reason
  when a refresh fails. Logs never contain the token or the upstream body.

The failure rules are:

- This service never returns a rate older than five minutes.
- This service never caches a failure.
- A response that does not cover all 36 combinations is a failure. Nothing is
  cached, and the next request retries the rate service.

## Alternatives I considered

- Per-key caching. The arithmetic above rejects it. A refresh for each key on
  demand costs more than the daily limit.
- A background scheduler. This adds a worker to run and monitor. A lazy refresh
  means that zero traffic costs zero upstream calls, so the worker adds nothing
  here.
- A single writer with Redis. This is my choice for a real production system. One
  background writer refreshes Redis behind a distributed lock, and the web
  processes only read. That gives one upstream caller across many instances and
  keeps upstream calls independent of the instance count. It also adds a Redis
  service and a worker, and the web tier still needs a freshness check for the
  case where the writer stops. With one process and about 7 requests per minute,
  that infrastructure is not justified. The refresh lock in the process gives the
  same single-caller property.

## Assumptions

- This service runs in one Puma process, because `WEB_CONCURRENCY` defaults to 1.
  With more processes, each process refreshes its own cache and multiplies
  upstream calls. That is the point where the Redis design takes over.
- Rates are passed through unchanged. The documentation shows strings, but the
  running container returns numbers, so no type conversion is done.
- The key space has 36 combinations, so no eviction policy is needed.
- This service never returns stale rates, even when the rate service is down.
  That is the cost of the rule: while the rate service is failing, a request gets
  502 or 504 instead of an old rate, and the next request retries.
- An upstream failure now returns 502 or 504 instead of the 400 in the scaffold. A
  rate service outage is not a client error. I updated the scaffold test that
  expected 400.

## AI usage

I developed parts of this solution with AI assistance from OpenCode.

- I decided the scope, the design, and the alternatives before implementation.
- The assistant drafted the batched client, the cache, the service, the tests, and
  this document. It also ran the test suite in Docker.
- I reviewed the code and the test output. I can explain the implementation and
  the reasons behind it.
