# mezzio-async-benchmark

A Mezzio application served by [webware/webware-async](https://github.com/webinertia/webware-async),
measured with the load generator and the scenario from
[Laravel's 2026 framework benchmark](https://github.com/laravel/laravel-framework-benchmarking-2026).

The point is comparison. The scenario is Laravel's, not one chosen here, so the numbers sit beside
its Rust, Go and PHP rows. Results are in [RESULTS.md](RESULTS.md).

## The scenario

| | |
| --- | --- |
| Endpoints | `GET /api/v1/chirps` and `GET /api/v1/chirps/{id}` |
| Feed shape | 50 rows per page, newest first, each row `{id, text, author_id, author: {id, username}}` |
| Envelope | `{data, current_page, per_page, total, last_page, next_page_url, prev_page_url}` |
| Data | 10 authors, 200 chirps, seeded by `seed.sql` |
| Database | MySQL 8.4 |
| App instance | 1 vCPU, 4 GiB, no edge cache |
| Load generator | `grafana/k6`, separate container, 5 s timeout |
| Traffic mix | feed first page 50%, next page 20%, previous page 10%, detail 20% |
| Ramp | `ramping-arrival-rate`, 1 to 2000 RPS over 20 minutes, 200 preallocated VUs, 1500 max |
| Steady | 50 RPS for 5 minutes |
| Reported window | the best 10 second window of `phase=load` with no failed request and every payload check passing |
| Metrics | requests/s, median, p95, p99, app container RSS |

`k6/benchmark.js` is Laravel's generator, unchanged in profile and checks, so a run here is the
same load as a run there. It is MIT licensed, theirs; the header in the file says so.

## Deviations from Laravel's run

Each of these makes the comparison approximate. They are not corrected for.

1. **One physical host.** Laravel ran the app on one cloud instance and the generator on another.
   Here both run on the same workstation; the app is pinned with `--cpus=1 --memory=4g` and the
   generator takes the rest. There is no network between them, so latency excludes an internet
   round trip.
2. **Container, not a cloud VM.** 1 vCPU is a cgroup quota on a fast host, not a dedicated vCPU.
3. **PHP 8.6.1-dev**, the version the TrueAsync image ships, against Laravel's 8.5.
4. **No Cloudflare.** The generator's gzip and `Vary` checks ran behind Cloudflare with caching
   bypassed in the original; here the server has to satisfy them itself.
5. **Workers.** 4, matching Laravel's Octane configuration, plus 1 and 16 for contrast.
6. **No tuning beyond `opcache` and `xdebug.mode=off`.** `app/php-prod.ini` is the only change from
   the image defaults. Xdebug is compiled into the runtime image and has to be switched off
   explicitly, or the measurement includes a debugger.
7. **The detail response is not compressed.** It is about 85 bytes, and the server declines to
   compress a body that would come out larger. The generator requires gzip on every response, so
   its `gzip response encoding` check fails on the 20% of requests that are detail reads. Every one
   of those requests is still a 200 with a valid payload. Percentiles are computed over
   `phase=load` with zero HTTP failures and every payload check passing; the gzip check is reported
   separately and never gates the window.

## Running

Prerequisites: `wslc` on the host, `node` for the analysis, and the images
`trueasync/php-true-async:1.1.3-php8.6`, `mysql:8.4` and `grafana/k6` pulled locally.

```powershell
# 1. database, seeded once
./run.ps1 seed

# 2. the application under test, pinned to 1 vCPU and 4 GiB
./run.ps1 up -Workers 4

# 3. smoke first: 50 RPS for 5 minutes, so a broken payload is not discovered 19 minutes into a ramp
./run.ps1 steady

# 4. the measured runs
./run.ps1 ramp
./run.ps1 steady
```

`run.ps1` writes `results/<stamp>-<profile>-w<workers>.json.gz` and prints the window it selected.
`./run.ps1 analyse` recomputes every run in `results/`.

## The application

`app/` is a Mezzio application with two handlers and one repository, served by
`webware/webware-async`. Laravel's paginator envelope, `Vary: Accept-Encoding`, nothing else. It
has no templates, no sessions, and no middleware beyond the router, which is what the applications
in Laravel's benchmark have too.

`app/composer.json` requires the package from Packagist. To measure an unreleased branch, add a
`path` or `vcs` repository entry for `webinertia/webware-async` before `composer update`.

## Where this came from

The harness was written inside `webinertia/webware-async` as task T038 of its spec and moved here
so the package does not carry an application. The files keep their original headers, which name
that package as where they began.