---
title: Retries, batches and transfers
---

# Retries, batches and transfers

## Bound the work

```mojo
import req


def main() raises:
    var owner = req.Client(
        base_url="https://example.com/",
        timeout=req.Timeout(connect=3.0, read=10.0, total=30.0),
        retry=req.Retry(max_retries=2, backoff_factor=0.25, jitter=0.1),
        max_response_bytes=8 * 1024 * 1024,
    )
    with owner.context() as client:
        var results = client.get_many(["users", "orders"], concurrency=2)
        for result in results:
            if result.error:
                print(result.error.value())
            else:
                print(result.response.value().status_code)
```

`Timeout.total` is an optional deadline in seconds shared across pool waits,
connections, retries, backoff, redirects and body reads. A stream checks the
deadline on the next read even after time spent in application code. The
client checks cancellation and deadlines around synchronous hooks and custom
transports. A blocking callback needs to return before the client can stop.

`max_response_bytes` limits decoded bytes across the final response and
retained redirects. Raw reads count encoded bytes. A value of zero permits
empty bodies only. Leave it unset for unbounded streaming.

Retries are off by default. `Retry()` allows two extra attempts in total for
GET, HEAD, OPTIONS, PUT and DELETE with replayable bodies. It handles connection
and read errors/timeouts before a response is handed to the caller and
`status_codes=[429, 502, 503, 504]`. A stream already returned to the caller
is never restarted. Each retry waits `backoff_factor * 2**n` seconds starting
at n=0, plus up to `jitter` seconds, capped at `max_backoff=30.0`.
`respect_retry_after=True` honors HTTP dates and delay seconds. A server delay
above the cap returns the response immediately without retrying it. Set
`retry=Retry(max_retries=0)` to override a client policy.

## Batch results

`Client.get_many(urls, concurrency=8)` builds GETs with the client's defaults.
`Client.send_many(requests, concurrency=8)` accepts prepared requests.
Both return a `BatchResults` in input order. Each result holds a
`response` or an `error`. Call `unwrap()` once to take ownership or raise
the stored error. HTTP 4xx/5xx remain responses.

The built-in transport starts multiple transfers on one thread. Connection
limits still apply. It drains ready responses synchronously and buffers the
results. A custom transport injected with `transport=` runs sequentially.
The client remains single-threaded.

## File downloads and progress

```mojo
import req


def main() raises:
    var token = req.CancelToken()

    def report(p: req.Progress) {var token}:
        print(p.downloaded, p.uploaded)
        if p.downloaded > 100_000_000:
            token.cancel()

    var size = req.download(
        "https://example.com/archive", "archive.bin",
        resume=True, progress=req.ProgressHook(report^), cancel=token,
    )
    print(size)
```

`req.download` and `client.download` return the final file size. The destination
is replaced atomically only after a complete identity-encoded response.
Resume keeps sibling `.part` and `.part.etag` files for the same URL. With a
strong ETag the next call sends Range and If-Range and checks the 206 range,
ETag and final length. HTTP 200 restarts the download. Without a strong ETag
the next attempt starts over. Reserve both sibling names for Req.

Pass `progress` and `cancel` to a client or an individual request.
A progress callback observes wire byte counts per transfer. Unknown
`download_total` and `upload_total` are None. Callbacks run synchronously,
so keep them short and avoid calling the same client inside them. Copies of
a token share cancellation. Create a fresh token for a new operation.

## Event streams and JSON lines

```mojo
import req


def main() raises:
    with req.stream("GET", "https://example.com/events") as response:
        response.raise_for_status()
        for event in response.iter_sse():
            print(event.event, event.id, event.data)

    with req.stream("GET", "https://example.com/export") as response:
        response.raise_for_status()
        for record in response.iter_json_lines():
            print(record.to_string())
```

SSE joins multiline data, ignores comments and retains the last event ID and
retry interval (milliseconds). Use `event.json()` for JSON data. Reconnection
is left to the caller. NDJSON skips empty lines by default. Pass
`skip_empty=False` to reject them. Malformed records raise `JSONDecodeError`
with the line number. Both iterators decode UTF-8 incrementally.

## Upload a live source

```mojo
import req


def main() raises:
    var source = req.stream("GET", "https://example.com/export")
    source.raise_for_status()
    var body = req.RequestBody.from_stream(source^)
    var response = req.put("https://example.org/import", body=body)
    response.raise_for_status()
    print(response.timings().first_byte)
```

`RequestBody.from_stream(source^)` takes a `SyncByteStream`. Return a nonempty
chunk no larger than the requested size, or None at EOF. The body has unknown
length and is single-use, including as a multipart part. Use an independent
client for a forwarded response. Avoid reentering the uploading client.

After reading or closing, `response.timings()` returns seconds for DNS, TCP
connect, TLS, time to first byte from transfer start, download and total for
the last transfer. Fields are `dns`, `connect`, `tls`, `first_byte`,
`download` and `total`. Reused connections can report zero for setup. Custom
responses use elapsed time for total and report zero for unavailable phases.

## Authentication and local services

```mojo
import req
from std.os import getenv


def sign(mut request: req.Request) raises req.HTTPError:
    request.headers.set("Authorization", "Bearer " + getenv("API_TOKEN"))


def main() raises:
    var client = req.Client(
        base_url="https://example.com/",
        auth=req.Auth.custom(req.RequestHook(sign)),
        cert="client.pem", key="client-key.pem", ca_file="ca.pem",
    )
    print(client.get("private").status_code)
```

A custom signer receives a prepared request on each attempt. When supplied,
`refresh=req.RequestHook(handler)` runs once after a 401 before signing again
for replayable bodies. Explicit Authorization takes precedence. Cross-origin
redirects drop the custom signer. Use a dedicated client for a client
certificate and restrict it to trusted destinations. `cert` and `key` accept
PEM paths. A combined PEM may omit `key` where supported by libcurl.

Use `proxy="socks5://localhost:1080"` for local DNS or `socks5h://` for proxy
DNS. An absolute `unix_socket="/run/service.sock"` connects directly to a
local socket while the HTTP URL supplies the Host header. Leave `proxy`
unset and `trust_env=False` for sockets.

The native bridge discovers Brotli and Zstandard libraries in the active
Pixi environment or system library path and advertises available codecs.
For an existing environment run `pixi add libbrotlidec zstd`. Raw reads
remain available even when the corresponding decoder is missing.
