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
| Rate service error, unreachable rate service, or a response without the requested room | 502 | `{"error":"..."}` |
| Rate service timeout | 504 | `{"error":"..."}` |

## What the rate service actually does

I ran the `tripladev/rate-api` container and sent real requests to it. The
documentation does not mention most of this.

- Rates come back as JSON numbers, for example `"rate": 78000`. The examples in
  the documentation show strings. This service passes the value through unchanged.
- Some requests fail immediately with 500 and
  `{"error": "An unexpected internal error occurred"}`. In my sample of 30
  requests, 3 failed this way.
- Some requests hang. Three requests in that sample did not answer within 90
  seconds. The read timeout in the client is what turns these into a 504 for the
  caller.
- A bad token returns 401 with `{"error": "Unauthorized"}`. An invalid attribute
  returns 400 with a message naming the attribute.
- No quota headers are returned, so the remaining daily quota is not observable.
- The documentation does not say whether failed requests count toward the 1,000
  per day limit. After 1,000 requests with a bad token, a valid request still
  returned 200, so rejected requests did not consume the quota in that test.
- Restarting the container resets the quota, which is useful in development.

Two consequences for this service. A container that is stopped or unreachable
cannot count my attempts, because they never arrive. A container that answers
with 500s or hangs does receive attempts, so retries after failures are the normal
case, not an exceptional one. The cache and the single-flight refresh keep those
attempts bounded.

I also ran the whole application against a running container. I put both
containers on a private network and exposed no ports. With the rate service
stopped, the first request returned 502 and cached nothing. After I started the
rate service, the next request made one batched call, cached all 36 rates, and
returned 200. Later requests read from the cache and never reached the rate
service. Invalid and missing parameters returned 400. The log line for each
request showed the cache result and whether the upstream was called. The timeout
path and the retry-after-500 path are covered by unit tests, because they cannot
be triggered on demand.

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
  extracts the requested room, and maps failures to statuses.
- Each request writes one JSON log line with the room, the cache result, the
  upstream outcome, the status, the duration, and the specific failure reason
  when a refresh fails. Logs never contain the token or the upstream body.

The failure rules are:

- This service never returns a rate older than five minutes.
- This service never caches a failure.
- If the rate service omits the requested room, this service returns an error
  instead of `{"rate": null}`.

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
