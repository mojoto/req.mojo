"""Exercise the expanded synchronous API with real and controlled peers."""

import req
from std.os import getenv
from std.memory import ArcPointer
from std.testing import assert_equal, assert_raises, assert_true
from tests.transports._custom_helpers import Chunks, State


@fieldwise_init
struct _Record(Defaultable, Movable):
    var number: Int
    var text: String

    def __init__(out self):
        self.number = 0
        self.text = String()


def test_json_collections_and_structs() raises:
    var obj = req.JSONValue.parse('{"numbers":[1,2],"none":null}')
    assert_true(obj.is_object() and obj["numbers"].is_array())
    assert_true(obj.get("none").value().is_null())
    assert_true(not obj.get("missing"))
    assert_equal(obj.get("missing", req.JSONValue(3)).int_value(), 3)
    assert_equal(len(obj), 2)
    assert_equal(obj.keys(), ["numbers", "none"])
    assert_equal(len(obj.items()), 2)
    assert_true(obj.values()[1].is_null())
    var total = 0
    for number in obj["numbers"]:
        total += number.int_value()
    assert_equal(total, 3)
    var value = req.JSONValue.from_struct(_Record(12, "hello"))
    assert_true("\n" in value.to_string(indent="  "))
    var back = value.to_struct[_Record]()
    assert_equal(back.number, 12)
    assert_equal(back.text, "hello")


def test_retry_replay_and_budgets() raises:
    var calls = ArcPointer(0)

    def handler(
        request: req.Request,
    ) raises req.HTTPError {var calls} -> req.Response:
        calls[] += 1
        if calls[] == 1:
            raise req.HTTPError(req.ErrorKind.ConnectError, "offline")
        if calls[] == 2:
            return req.Response(
                503, request=request, headers=req.Headers({"Retry-After": "0"})
            )
        return req.Response(200, request=request)

    var client = req.Client(
        transport=req.MockTransport(handler^),
        retry=req.Retry(max_retries=2, backoff_factor=0, jitter=0),
    )
    var url = "http://example.test"
    assert_equal(client.get(url).status_code, 200)
    assert_equal(calls[], 3)
    calls[] = 1
    assert_equal(client.post(url).status_code, 503)
    calls[] = 1
    assert_equal(
        client.put(
            url, body=req.RequestBody.from_chunks([req.encode_utf8("1")])
        ).status_code,
        503,
    )
    calls[] = 1
    with assert_raises():
        _ = client.get(
            url,
            retry=req.Retry(backoff_factor=1),
            timeout=req.Timeout(total=0.05),
        )
    assert_equal(calls[], 2)


def test_reused_transport_clears_request_state() raises:
    var client = req.Client(base_url=getenv("REQ_TEST_URL"))
    var calls = ArcPointer(0)

    def report(p: req.Progress) {var calls}:
        calls[] += 1

    var first = client.post(
        "/echo",
        headers=req.Headers({"Authorization": "Bearer test", "X-Once": "1"}),
        content=req.encode_utf8("first request"),
        progress=req.ProgressHook(report^),
    ).json()
    assert_equal(first["body"].string_value(), "first request")
    assert_equal(
        first["headers"]["Authorization"].string_value(), "Bearer test"
    )
    var reports = calls[]
    assert_true(reports > 0)
    assert_equal(len(client.head("/echo").content()), 0)
    var next = client.get("/echo").json()
    assert_equal(
        first["connection"].int_value(), next["connection"].int_value()
    )
    assert_equal(next["method"].string_value(), "GET")
    assert_equal(next["body"].string_value(), "")
    assert_true("Authorization" not in next["headers"])
    assert_true("X-Once" not in next["headers"])
    assert_equal(calls[], reports)


def test_buffered_response_boundaries_and_recovery() raises:
    var client = req.Client(base_url=getenv("REQ_TEST_URL"))
    for size in [0, 1, 16383, 16384, 16385, 65537]:
        var body = req.Bytes(length=size, fill=97)
        if size:
            body[size - 1] = 98
        var response = client.post(
            "/echo-bytes", content=body.copy(), max_response_bytes=size
        )
        assert_equal(response.content(), body)
    var failed = False
    try:
        _ = client.get("/truncated")
    except error:
        failed = error.kind == req.ErrorKind.ReadError
    assert_true(failed)
    assert_equal(client.get("/range").text(), "0123456789" * 2000)


def test_deadline_and_decoded_limit() raises:
    var client = req.Client(
        base_url=getenv("REQ_TEST_URL"), limits=req.Limits(max_connections=1)
    )
    var failed = False
    try:
        _ = client.get("/drip", timeout=req.Timeout(total=0.1, read=0.4))
    except error:
        failed = error.kind == req.ErrorKind.TotalTimeout
    assert_true(failed)
    for path in ["/gzip", "/deflate", "/br", "/zstd"]:
        failed = False
        try:
            _ = client.get(path, max_response_bytes=500)
        except error:
            failed = error.kind == req.ErrorKind.ResponseTooLarge
        assert_true(failed)
    var stream = client.stream("GET", "/gzip", max_response_bytes=3)
    assert_equal(len(stream.read_chunk(3).value()), 3)
    with assert_raises():
        _ = stream.read_chunk()
    assert_true(stream.is_closed())
    assert_equal(client.get("/empty", max_response_bytes=0).status_code, 204)


def test_extended_codecs_and_timing() raises:
    var client = req.Client(base_url=getenv("REQ_TEST_URL"))
    for path in ["/br", "/zstd"]:
        var response = client.stream("GET", path)
        var data = req.Bytes()
        for chunk in response.iter_bytes(17):
            data.extend(Span(chunk))
        assert_equal(data, req.encode_utf8("streamed data " * 3000))
        var timing = response.timings()
        assert_true(timing.total >= timing.first_byte and timing.first_byte > 0)
        with assert_raises():
            _ = client.get(path + "?cut=1")
        var raw = client.stream("GET", path)
        var size = 0
        for block in raw.iter_raw():
            size += len(block)
        assert_equal(size, Int(raw.headers["Content-Length"]))


def test_stream_protocols() raises:
    var first: req.SSEEvent
    var second: req.SSEEvent
    var done: Bool
    with req.stream("GET", getenv("REQ_TEST_URL") + "/sse") as response:
        var events = response.iter_sse()
        first = events.next_chunk().value()
        second = events.next_chunk().value()
        done = not events.next_chunk()
    assert_equal(first.event, "update")
    assert_equal(first.id, "7")
    assert_equal(first.retry.value(), 100)
    assert_equal(first.data, "first\nsecond")
    assert_equal(second.id, "7")
    assert_true(second.json().is_object())
    assert_true(done)
    var request = req.Request("GET", "http://example.test")
    var response = req.Response(
        200,
        request=request,
        content=req.encode_utf8('{"a":"x\u2028y"}\r\n\n42\n'),
    )
    var docs = response.iter_json_lines()
    assert_equal(docs.next_chunk().value()["a"].string_value(), "x\u2028y")
    assert_equal(docs.next_chunk().value().int_value(), 42)
    assert_true(not docs.next_chunk())


def test_live_upload_progress_and_cancel() raises:
    var state = ArcPointer(State())
    var bytes = ArcPointer(0)

    def report(p: req.Progress) {var bytes}:
        bytes[] = max(bytes[], p.uploaded)

    var client = req.Client(base_url=getenv("REQ_TEST_URL"))
    var body = req.RequestBody.from_stream(
        Chunks(state, [req.encode_utf8("ab"), req.encode_utf8("cd")])
    )
    assert_equal(state[].stream_closes, 0)
    var response = client.post(
        "/echo-bytes", body=body, progress=req.ProgressHook(report^)
    )
    assert_equal(response.text(), "abcd")
    assert_true(bytes[] >= 4)
    assert_equal(state[].stream_closes, 1)
    with assert_raises():
        _ = client.post("/echo-bytes", body=body)
    var token = req.CancelToken()

    def stop(p: req.Progress) {var token}:
        if p.downloaded > 0:
            token.cancel()

    var failed = False
    try:
        _ = client.get("/drip", progress=req.ProgressHook(stop^), cancel=token)
    except error:
        failed = error.kind == req.ErrorKind.Cancelled
    assert_true(failed and token.is_cancelled())
    assert_equal(client.get("/empty").status_code, 204)


def test_batch_parallel_order_and_independent_errors() raises:
    var client = req.Client(base_url=getenv("REQ_TEST_URL"))
    var results = client.get_many(
        ["/barrier?id=1", "http://", "/barrier?id=2", "/empty"], concurrency=2
    )
    assert_equal(results[0].unwrap().text(), "1")
    assert_true(Bool(results[1].error))
    assert_equal(results[2].unwrap().text(), "2")
    assert_equal(results[3].unwrap().status_code, 204)
    var requests: List[req.Request] = [
        client.build_request(
            "POST", "/echo-bytes", content=req.encode_utf8("post")
        )
    ]
    var sent = client.send_many(requests)
    assert_equal(sent[0].unwrap().text(), "post")
    with assert_raises():
        _ = client.get_many([], concurrency=0)


def test_network_routes_and_client_certificate() raises:
    var cert = getenv("REQ_TEST_CA_FILE")
    var mtls = getenv("REQ_TEST_MTLS") + "/empty"
    with assert_raises():
        _ = req.get(mtls, ca_file=cert)
    assert_equal(
        req.get(
            mtls, ca_file=cert, cert=cert, key=getenv("REQ_TEST_KEY")
        ).status_code,
        204,
    )
    assert_equal(
        req.get(
            "http://localhost/empty", unix_socket=getenv("REQ_TEST_UNIX")
        ).status_code,
        204,
    )
    var url = getenv("REQ_TEST_URL")
    assert_equal(
        req.get(url, proxy="socks5://" + getenv("REQ_TEST_SOCKS")).text(),
        "socks",
    )
    assert_equal(
        req.get(
            url.replace("127.0.0.1", "socks.test"),
            proxy="socks5h://" + getenv("REQ_TEST_SOCKS"),
        ).text(),
        "socks",
    )


def test_custom_auth_refresh_once() raises:
    var counter = ArcPointer(0)

    def sign(mut request: req.Request) raises req.HTTPError {var counter}:
        request.headers.set("Authorization", "Bearer " + String(counter[]))

    def refresh(mut request: req.Request) raises req.HTTPError {var counter}:
        counter[] += 1

    def handle(request: req.Request) raises req.HTTPError -> req.Response:
        return req.Response(
            200 if request.headers["Authorization"] == "Bearer 1" else 401,
            request=request,
        )

    var client = req.Client(
        transport=req.MockTransport(handle),
        auth=req.Auth.custom(
            req.RequestHook(sign^), refresh=req.RequestHook(refresh^)
        ),
    )
    assert_equal(client.get("http://example.test").status_code, 200)
    assert_equal(counter[], 1)


def test_download_resume_and_atomic_publish() raises:
    var target = getenv("REQ_TEST_DOWNLOAD")
    var url = getenv("REQ_TEST_URL") + "/range?partial=1"
    var client = req.Client(base_url=getenv("REQ_TEST_URL"))
    _ = req.download(getenv("REQ_TEST_URL") + "/range", target)
    with assert_raises():
        _ = client.download(url, target, resume=True)
    assert_equal(open(target, "r").read(), "0123456789" * 2000)
    assert_equal(open(target + ".part", "r").read(), "0123456789" * 550)
    assert_equal(client.download(url, target, resume=True), 20000)
    assert_equal(open(target, "r").read(), "0123456789" * 2000)
    with assert_raises():
        _ = open(target + ".part", "r").read()
    with assert_raises():
        _ = client.download("/redirect", target)
    assert_equal(open(target, "r").read(), "0123456789" * 2000)


def test_forward_independent_response_stream_and_multipart_producer() raises:
    var src = req.stream("GET", getenv("REQ_TEST_URL") + "/range")
    var client = req.Client(base_url=getenv("REQ_TEST_URL"))
    var same_pool = client.stream("GET", "/range")
    var unsafe_body = req.RequestBody.from_stream(same_pool^)
    with assert_raises():
        _ = client.post("/echo-bytes", body=unsafe_body)
    unsafe_body.close()
    var body = req.RequestBody.from_stream(src^)
    assert_true(not body.is_replayable())
    assert_equal(
        client.post("/echo-bytes", body=body).text(), "0123456789" * 2000
    )
    var state = ArcPointer(State())
    var upload = req.RequestBody.from_stream(
        Chunks(state, [req.encode_utf8("part")])
    )
    var files: List[req.UploadFile] = [req.UploadFile("data", upload)]
    var data = client.post("/multipart", files=files).json()
    assert_equal(data["parts"][0]["text"].string_value(), "part")
    assert_equal(state[].stream_closes, 1)


def test_limits_count_redirects_and_prevent_cancelled_dispatch() raises:
    var state = ArcPointer(0)

    def handle(
        request: req.Request,
    ) raises req.HTTPError {var state} -> req.Response:
        state[] += 1
        if request.url.path() == "/start":
            return req.Response(
                302,
                request=request,
                content=req.encode_utf8("abc"),
                headers=req.Headers({"Location": "/end"}),
            )
        return req.Response(
            200, request=request, content=req.encode_utf8("end")
        )

    var client = req.Client(
        base_url="https://example.test",
        follow_redirects=True,
        transport=req.MockTransport(handle^),
    )
    var token = req.CancelToken()
    token.cancel()
    with assert_raises():
        _ = client.get("/start", cancel=token)
    assert_equal(state[], 0)
    with assert_raises():
        _ = client.get("/start", max_response_bytes=5)
    assert_equal(client.get("/start", max_response_bytes=6).text(), "end")
    with assert_raises():
        _ = req.Timeout(total=0.0)
    with assert_raises():
        _ = req.Retry(max_retries=-1)
    with assert_raises():
        _ = client.get("/start", max_response_bytes=-1)


def test_retry_after_and_error_isolation() raises:
    var calls = ArcPointer(0)

    def respond(
        request: req.Request,
    ) raises req.HTTPError {var calls} -> req.Response:
        calls[] += 1
        return req.Response(
            429, request=request, headers=req.Headers({"Retry-After": "90"})
        )

    var client = req.Client(
        transport=req.MockTransport(respond^), retry=req.Retry(max_backoff=1)
    )
    assert_equal(client.get("https://example.test").status_code, 429)
    assert_equal(calls[], 1)
    var native = req.Client(
        base_url=getenv("REQ_TEST_URL"), limits=req.Limits(max_connections=1)
    )
    var results = native.get_many(
        ["/bad-gzip", "/empty", "/range"], concurrency=3
    )
    assert_true(results[0].error.value().kind == req.ErrorKind.DecodeError)
    assert_equal(results[1].unwrap().status_code, 204)
    assert_equal(len(results[2].unwrap().content()), 20000)


def test_fragmented_events_and_invalid_json_lines() raises:
    var state = ArcPointer(State())
    var request = req.Request("GET", "https://example.test")
    var source = Chunks(
        state,
        [
            req.encode_utf8("da"),
            req.encode_utf8("ta: 你好\r"),
            req.encode_utf8("\n\r\nid: 2\ndata:\n\n"),
        ],
    )
    var response = req.Response.from_byte_stream(
        req.ByteStream(source^), request=request
    )
    var data = List[String]()
    for event in response.iter_sse():
        data.append(event.data)
    assert_equal(data, ["你好", ""])
    var bad = req.Response(
        200, request=request, content=req.encode_utf8("1\ninvalid\n")
    )
    var count = 0
    var failed = False
    try:
        for row in bad.iter_json_lines():
            count += row.int_value()
        bad.raise_for_stream_error()
    except error:
        failed = (
            error.kind == req.ErrorKind.JSONDecodeError
            and "line 2" in error.message
        )
    assert_equal(count, 1)
    assert_true(failed)


def test_context_propagates_late_json_line_error() raises:
    var response = req.Response(
        200,
        request=req.Request("GET", "https://example.test"),
        content=req.encode_utf8("1\ninvalid\n"),
    )
    var count = 0
    with assert_raises(contains="line 2"):
        with response^ as context:
            for row in context.iter_json_lines():
                count += row.int_value()
    assert_equal(count, 1)


def test_wrong_download_range_preserves_original_and_partial() raises:
    var target = getenv("REQ_TEST_DOWNLOAD") + ".bad-range"
    var client = req.Client(base_url=getenv("REQ_TEST_URL"))
    _ = client.download("/range", target)
    for _ in range(2):
        with assert_raises():
            _ = client.download("/range?partial=1&wrong=1", target, resume=True)
        assert_equal(open(target, "r").read(), "0123456789" * 2000)
        assert_equal(open(target + ".part", "r").read(), "0123456789" * 550)


def test_cancel_active_stream_and_reuse_pool() raises:
    var token = req.CancelToken()
    var client = req.Client(
        base_url=getenv("REQ_TEST_URL"), limits=req.Limits(max_connections=1)
    )
    var stream = client.stream("GET", "/drip", cancel=token)
    assert_equal(len(stream.read_chunk(1).value()), 1)
    token.cancel()
    var failed = False
    try:
        _ = stream.read_chunk()
    except error:
        failed = error.kind == req.ErrorKind.Cancelled
    assert_true(failed and stream.is_closed())
    assert_equal(client.get("/empty").status_code, 204)


def test_custom_auth_stays_on_its_origin() raises:
    def sign(mut request: req.Request) raises req.HTTPError:
        request.headers.set("X-Signature", "scoped")

    def redirect(request: req.Request) raises req.HTTPError -> req.Response:
        if request.url.path() == "/first":
            if "X-Signature" not in request.headers:
                raise req.HTTPError(
                    req.ErrorKind.InvalidRequest, "Missing signature"
                )
            return req.Response(
                302,
                request=request,
                headers=req.Headers({"Location": "https://other.test/end"}),
            )
        return req.Response(
            403 if "X-Signature" in request.headers else 200, request=request
        )

    var client = req.Client(
        auth=req.Auth.custom(req.RequestHook(sign)),
        follow_redirects=True,
        transport=req.MockTransport(redirect),
    )
    assert_equal(client.get("https://example.test/first").status_code, 200)


def test_batch_http2_and_iterable_results() raises:
    var client = req.Client(
        http2=True,
        ca_file=getenv("REQ_TEST_CA_FILE"),
        limits=req.Limits(max_connections=1),
        base_url=getenv("REQ_TEST_HTTP2_URL"),
    )
    var batch = client.get_many(["/echo", "/gzip", "/bytes"], concurrency=3)
    var count = 0
    for item in batch:
        assert_true(not item.error)
        assert_equal(item.response.value().http_version, "HTTP/2")
        count += 1
    assert_equal(count, 3)
    assert_equal(len(batch[-1].unwrap().content()), 200000)
    with assert_raises():
        _ = batch[-1].unwrap()
