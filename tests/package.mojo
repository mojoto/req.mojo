"""Exercise installed modules and native loading from outside the checkout."""

import req
from std.os import getenv
from std.testing import assert_equal, assert_true


def surviving_response(url: String) raises -> req.Response:
    var client = req.Client()
    return client.stream("GET", url)


def mock_response(request: req.Request) raises req.HTTPError -> req.Response:
    return req.Response(
        200, request=request, content=req.encode_utf8("offline")
    )


def before_request(mut request: req.Request) raises req.HTTPError:
    request.headers.set("X-Package-Hook", "yes")


def after_response(mut response: req.Response) raises req.HTTPError:
    response.headers.set("X-Package-Hook", "yes")


def main() raises:
    var offline = req.Client(transport=req.MockTransport(mock_response))
    assert_equal(offline.get("http://offline.test").text(), "offline")
    offline.close()
    var hooked = req.Client(
        transport=req.MockTransport(mock_response),
        event_hooks=req.EventHooks(
            request=[req.RequestHook(before_request)],
            response=[req.ResponseHook(after_response)],
        ),
    )
    var hooked_response = hooked.get("http://offline.test")
    assert_equal(hooked_response.request.headers["X-Package-Hook"], "yes")
    assert_equal(hooked_response.headers["X-Package-Hook"], "yes")
    assert_equal(len(hooked_response.history), 0)
    assert_true(not hooked_response.next_request)
    assert_true(hooked_response.elapsed() >= 0.0)
    var chunks = String()
    for chunk in hooked_response.iter_text(2):
        chunks += chunk
    assert_equal(chunks, "offline")
    hooked.close()
    if getenv("REQ_EXPECT_HTTP2_UNAVAILABLE"):
        try:
            _ = req.Client(http2=True)
        except error:
            assert_equal(error.kind, req.ErrorKind.InvalidRequest)
            assert_true("HTTP/2 support" in error.message)
            return
        raise Error("Expected an unavailable HTTP/2 backend error")
    if getenv("REQ_EXPECT_LOAD_ERROR"):
        try:
            var client = req.Client()
        except error:
            assert_equal(error.kind, req.ErrorKind.ConnectError)
            assert_true(
                "Req" in error.message or "REQ_NATIVE_LIB" in error.message
            )
            return
        raise Error("Expected a native library loading error")

    var url = getenv("REQ_TEST_URL")
    var batch_client = req.Client(
        base_url=url,
        timeout=req.Timeout(total=5.0),
        retry=req.Retry(max_retries=1),
        max_response_bytes=100000,
    )
    var batch = batch_client.get_many(["/empty", "/sse"])
    assert_equal(batch[0].unwrap().status_code, 204)
    var events = batch[1].unwrap()
    var first = events.iter_sse()
    assert_equal(first.next_chunk().value().event, "update")
    assert_equal(
        batch_client.download("/range", getenv("REQ_TEST_DOWNLOAD")), 20000
    )
    assert_true(batch_client.get("/empty").timings().total >= 0.0)
    for path in ["/lf-headers", "/mixed-newlines"]:
        assert_equal(
            req.get(url + path, timeout=req.Timeout(0.2)).text(), "hello"
        )
    var redirected = req.get(
        url + "/redirect-chain?count=2", follow_redirects=True
    )
    assert_equal(len(redirected.history), 2)
    assert_equal(redirected.history[0].status_code, 302)
    assert_true(redirected.history[0].elapsed() >= 0.0)
    var pending = req.get(url + "/redirect-cookie")
    assert_true(pending.next_request)
    assert_equal(
        pending.cookies.get("session", domain="127.0.0.1").value(), "active"
    )
    var response = req.get(url + "/echo")
    assert_equal(response.status_code, 200)
    assert_equal(response.json()["method"].string_value(), "GET")

    var client = req.Client()
    var payload = req.JSONValue.object()
    payload.set("name", req.JSONValue("Mojo"))
    var posted = client.post(url + "/echo", json=payload)
    assert_equal(posted.json()["body"].string_value(), '{"name":"Mojo"}')
    var uploaded = client.post(
        url + "/upload-digest",
        body=req.RequestBody.from_file(getenv("REQ_TEST_UPLOAD_FILE")),
    )
    assert_equal(uploaded.json()["size"].int_value(), 65537)
    var files = List[req.UploadFile]()
    files.append(req.UploadFile.from_bytes("file", req.encode_utf8("packaged")))
    assert_equal(
        client.post(url + "/multipart", files=files)
        .json()["parts"][0]["text"]
        .string_value(),
        "packaged",
    )
    client.close()
    var configured = req.Client(
        proxy=getenv("REQ_TEST_PROXY"),
        limits=req.Limits(max_connections=1),
        timeout=req.Timeout(pool=1.0),
    )
    assert_equal(
        configured.get(url + "/echo")
        .json()["headers"]["X-Test-Proxy"]
        .string_value(),
        "forwarded",
    )
    configured.close()

    var http2 = req.Client(http2=True, ca_file=getenv("REQ_TEST_CA_FILE"))
    var negotiated = http2.get(getenv("REQ_TEST_HTTP2_URL") + "/echo")
    assert_equal(negotiated.http_version, "HTTP/2")
    assert_equal(negotiated.status_code, 200)
    http2.close()

    # The response retains its pool even after the local Client is destroyed.
    var streamed = surviving_response(url + "/chunked")
    _ = streamed.read()
    assert_equal(streamed.text(), "hello world")
    var raw_response = req.stream("GET", url + "/encoded?kind=gzip")
    var raw = req.Bytes()
    for chunk in raw_response.iter_raw(7):
        raw.extend(Span(chunk))
    assert_equal(Int(raw[0]), 31)
    assert_equal(Int(raw[1]), 139)
    print("Req package HTTP/2, JSON, upload, proxy, and streaming tests passed")
