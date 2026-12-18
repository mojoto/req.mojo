"""Persistent synchronous HTTP clients and request policy."""

from std.iter import StopIteration
from std.memory import Pointer
from std.origin import Origin
from ._models import Request, Response, Headers, ResponseHistory
from std.time import perf_counter_ns
from ._urls import URL, QueryParams
from ._types import Bytes
from ._json import JSONValue
from ._auth import Auth
from ._cookies import CookieJar
from ._download import _Download
from ._control import _Control, ProgressHook, CancelToken
from ._retry import Retry
from ._transports.default import CurlStream
from ._config import Timeout, Limits
from ._body import RequestBody
from ._multipart import UploadFile, encode_multipart, multipart_boundary
from ._content import encode_body
from ._exceptions import HTTPError, ErrorKind
from ._hooks import EventHooks, RequestHook
from ._transports.base import Transport
from ._transports.http import HTTPTransport


struct BatchResult(Movable):
    var response: Optional[Response]
    var error: Optional[HTTPError]

    def __init__(out self):
        self.response = None
        self.error = None

    def unwrap(mut self) raises HTTPError -> Response:
        if self.error:
            raise self.error.value()
        if not self.response:
            raise HTTPError(
                ErrorKind.StreamConsumed, "Batch response already taken"
            )
        return self.response.take()


@fieldwise_init
struct BatchResults(Movable, Sized):
    """An ordered collection with borrowed access to each response."""

    var _items: List[BatchResult]

    def __len__(self) -> Int:
        return len(self._items)

    def __getitem__(
        ref self, index: Int
    ) raises HTTPError -> ref[
        origin_of(self._items.unsafe_ptr()[])
    ] BatchResult:
        var offset = index if index >= 0 else len(self) + index
        if offset < 0 or offset >= len(self):
            raise HTTPError(
                ErrorKind.InvalidRequest, "Batch index out of range"
            )
        return self._items.unsafe_ptr()[unsafe_offset=offset]

    def __iter__(self) -> _BatchIterator[origin_of(self._items.unsafe_ptr()[])]:
        return _BatchIterator[origin_of(self._items.unsafe_ptr()[])](
            self._items.unsafe_ptr(), len(self), 0
        )


@fieldwise_init
struct _BatchIterator[o: Origin[mut=False]](Movable):
    var _items: Pointer[BatchResult, Self.o]
    var _length: Int
    var _index: Int

    def __iter__(var self) -> Self:
        return self^

    def __has_next__(self) -> Bool:
        return self._index < self._length

    def __next__(mut self) raises StopIteration -> ref[Self.o] BatchResult:
        if not self.__has_next__():
            raise StopIteration()
        self._index += 1
        return self._items[unsafe_offset=self._index - 1]


@fieldwise_init
struct _Pending(Movable):
    var index: Int
    var request: Request
    var headers: Headers
    var stream: Optional[CurlStream]
    var started: Int


struct Client(Movable):
    var cookies: CookieJar
    var event_hooks: EventHooks
    var _base_url: Optional[URL]
    var _headers: Headers
    var _params: QueryParams
    var _auth: Auth
    var _timeout: Timeout
    var _follow_redirects: Bool
    var _max_redirects: Int
    var _transport: Transport
    var _http: Optional[HTTPTransport]
    var _retry: Optional[Retry]
    var _max_response_bytes: Optional[Int]
    var _cancel: Optional[CancelToken]
    var _progress: Optional[ProgressHook]
    var _closed: Bool

    def __init__(
        out self,
        *,
        base_url: String = "",
        headers: Headers = Headers(),
        params: QueryParams = QueryParams(),
        cookies: CookieJar = CookieJar(),
        auth: Auth = Auth.none(),
        timeout: Timeout = Timeout(),
        follow_redirects: Bool = False,
        max_redirects: Int = 20,
        verify: Bool = True,
        ca_file: Optional[String] = None,
        cert: String = "",
        key: String = "",
        unix_socket: String = "",
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        proxy: Optional[String] = None,
        trust_env: Bool = False,
        limits: Limits = Limits(),
        http1: Bool = True,
        http2: Bool = False,
        transport: Transport = Transport(),
        event_hooks: EventHooks = EventHooks(),
    ) raises HTTPError:
        self.cookies = cookies
        self.event_hooks = event_hooks
        self._base_url = URL(base_url) if base_url else None
        self._headers = headers
        self._params = params
        self._auth = auth
        self._timeout = timeout
        self._follow_redirects = follow_redirects
        self._max_redirects = max_redirects
        timeout.validate()
        if max_redirects < 0 or (not verify and ca_file):
            raise HTTPError(
                ErrorKind.InvalidRequest,
                "Invalid redirect limit or TLS configuration",
            )
        if retry:
            retry.value().validate()
        if max_response_bytes and max_response_bytes.value() < 0:
            raise HTTPError(ErrorKind.InvalidRequest, "Invalid response limit")
        self._retry = retry
        self._max_response_bytes = max_response_bytes
        self._cancel = cancel
        self._progress = progress
        self._transport = transport
        self._http = None
        if not transport._state:
            self._http = HTTPTransport(
                verify=verify,
                ca_file=ca_file,
                cert=cert,
                key=key,
                unix_socket=unix_socket,
                proxy=proxy,
                trust_env=trust_env,
                limits=limits,
                http1=http1,
                http2=http2,
            )
        self._closed = False

    def close(mut self):
        if not self._closed:
            self._closed = True
            if self._http:
                self._http.value().close()
            else:
                self._transport.close()

    def is_closed(self) -> Bool:
        return self._closed or (not self._http and self._transport.is_closed())

    def _ensure_open(self) raises HTTPError:
        if self.is_closed():
            raise HTTPError(ErrorKind.ClientClosed, "HTTP client is closed")

    def build_request(
        self,
        method: String,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
    ) raises HTTPError -> Request:
        self._ensure_open()
        var target = self._base_url.value().resolve(
            url
        ) if self._base_url else URL(url)
        if len(self._params) or len(params):
            var merged = target.query_params()
            merged.merge(self._params)
            merged.merge(params)
            target = target.with_query(merged)
        var merged_headers = self._headers
        merged_headers.merge(headers)
        var raw_body: Optional[Bytes] = None
        var upload = body
        if files:
            if content or json or body:
                raise HTTPError(
                    ErrorKind.InvalidRequest,
                    "files cannot be combined with content, json or body",
                )
            var encoded = encode_multipart(
                data.value() if data else QueryParams(),
                files,
                multipart_boundary(merged_headers.get("Content-Type")),
            )
            upload = encoded[0]
            if "Content-Type" not in merged_headers:
                merged_headers.set(
                    "Content-Type",
                    "multipart/form-data; boundary=" + encoded[1],
                )
        elif body:
            if content or data or json:
                raise HTTPError(
                    ErrorKind.InvalidRequest,
                    "body cannot be combined with content, data or json",
                )
        else:
            raw_body = encode_body(
                merged_headers, content=content, data=data, json=json
            )
        var cookie_from_jar: Optional[String] = None
        if auth:
            auth.value().apply(merged_headers)
        elif (
            not self._base_url
            or target.origin() == self._base_url.value().origin()
        ):
            self._auth.apply(merged_headers)
        if "Cookie" not in merged_headers:
            var cookie = self.cookies.header(target)
            if cookie:
                merged_headers.set("Cookie", cookie.value())
                cookie_from_jar = cookie
        var request = Request(
            method,
            _url=target^,
            _headers=merged_headers^,
            _content=raw_body^,
            _body=upload,
        )
        request._cookie_from_jar = cookie_from_jar
        if auth:
            auth.value()._bind(request)
        elif (
            not self._base_url
            or request.url.origin() == self._base_url.value().origin()
        ):
            self._auth._bind(request)
        return request^

    def send(
        mut self,
        request: Request,
        *,
        stream: Bool = False,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self._send_owned(
            request,
            stream=stream,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def download(
        mut self,
        url: String,
        path: String,
        *,
        resume: Bool = False,
        headers: Headers = Headers(),
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
    ) raises HTTPError -> Int:
        var request = self.build_request("GET", url, headers=headers)
        var output = _Download(path, request, resume)
        var response = self._send_owned(
            request^,
            stream=True,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
        )
        try:
            return output.save(response)
        except error:
            response.close()
            raise error

    def get_many(
        mut self, urls: List[String], *, concurrency: Int = 8
    ) raises HTTPError -> BatchResults:
        return self._batch(urls, List[Request](), concurrency)

    def send_many(
        mut self, requests: List[Request], *, concurrency: Int = 8
    ) raises HTTPError -> BatchResults:
        return self._batch(List[String](), requests, concurrency)

    def _batch(
        mut self, urls: List[String], requests: List[Request], concurrency: Int
    ) raises HTTPError -> BatchResults:
        self._ensure_open()
        if concurrency < 1:
            raise HTTPError(
                ErrorKind.InvalidRequest, "Concurrency must be positive"
            )
        var count = len(urls) + len(requests)
        var results = List[BatchResult](capacity=count)
        var pending = List[_Pending]()
        var index = 0
        while index < count or pending:
            while index < count and len(pending) < concurrency:
                var slot = index
                index += 1
                results.append(BatchResult())
                try:
                    var request = self.build_request(
                        "GET", urls[slot]
                    ) if urls else requests[slot]
                    if not self._http:
                        # Custom transports only promise synchronous dispatch.
                        results[slot].response = self.send(request)
                        continue
                    var started = perf_counter_ns()
                    var timeout = self._timeout
                    if self._cancel:
                        timeout.cancel = self._cancel
                    if self._progress:
                        timeout.progress = self._progress
                    var control = _Control(timeout.total, timeout.cancel)
                    control.check()
                    var headers = request.headers
                    self._prepare_attempt(request)
                    timeout.total = control.remaining()
                    var source = self._http.value()._start(
                        request,
                        timeout,
                        wait=False,
                        prefetch=not self.event_hooks.response,
                    )
                    pending.append(
                        _Pending(slot, request^, headers^, source^, started)
                    )
                except error:
                    results[slot].error = error
            if not pending:
                break
            # Drive all easy handles together. Drain a ready response before
            # waiting for another, including when the pool is smaller than the batch.
            var pool = self._http.value()._pool.value()
            var ready = -1
            while ready < 0:
                pool[].step(pool[].handle)
                for i in range(len(pending)):
                    if pool[].ready(pending[i].stream.value().handle):
                        ready = i
                        break
            var operation = pending.pop(ready)
            var slot = operation.index
            try:
                results[slot].response = self._send_owned(
                    operation.request.copy(),
                    pending_headers=operation.headers,
                    initial_start=operation.started,
                    pending=operation.stream.take(),
                )
            except error:
                results[slot].error = error
        return BatchResults(results^)

    def _prepare_attempt(self, mut current: Request) raises HTTPError:
        if current._sign:
            var sign = current._sign.value()[].pointer[RequestHook]()[]
            sign[](current)
        for hook in self.event_hooks.request:
            hook[](current)
        current.validate()

    def _send_owned(
        mut self,
        var current: Request,
        *,
        var pending: Optional[CurlStream] = None,
        pending_headers: Optional[Headers] = None,
        initial_start: Optional[Int] = None,
        stream: Bool = False,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        self._ensure_open()
        var effective_timeout = timeout.value() if timeout else self._timeout
        effective_timeout.validate()
        var follow = (
            follow_redirects.value() if follow_redirects else self._follow_redirects
        )
        var policy = retry if retry else self._retry
        if policy:
            policy.value().validate()
        var remaining = (
            max_response_bytes if max_response_bytes else self._max_response_bytes
        )
        if remaining and remaining.value() < 0:
            raise HTTPError(ErrorKind.InvalidRequest, "Invalid response limit")
        if cancel or self._cancel:
            effective_timeout.cancel = cancel if cancel else self._cancel
        if progress or self._progress:
            effective_timeout.progress = (
                progress if progress else self._progress
            )
        var control = _Control(
            effective_timeout.total,
            effective_timeout.cancel,
            effective_timeout.progress,
        )
        if initial_start and effective_timeout.total:
            control.deadline = (
                Float64(initial_start.value()) / 1e9
                + effective_timeout.total.value()
            )
        var history = ResponseHistory()
        var retries = 0
        var refreshed = False
        while True:
            var started_at = perf_counter_ns()
            var response: Response
            var original_headers = (
                current.headers if policy or current._sign else Headers()
            )
            if pending and pending_headers:
                original_headers = pending_headers.value()
            try:
                control.check()
                if pending:
                    started_at = initial_start.value()
                else:
                    self._prepare_attempt(current)
                effective_timeout.total = control.remaining()
            except error:
                error.method = current.method
                error.url = String(current.url)
                raise error
            var can_retry = (
                Bool(policy)
                and retries < policy.value().max_retries
                and (
                    current.method
                    in ["GET", "HEAD", "OPTIONS", "PUT", "DELETE"]
                )
                and (not current.body or current.body.value().is_replayable())
            )
            try:
                if pending:
                    var source = pending.take()
                    source.wait_headers(current.method, String(current.url))
                    response = Response.from_stream(source^, current)
                elif self._http:
                    var source = self._http.value()._start(
                        current,
                        effective_timeout,
                        prefetch=not stream and not self.event_hooks.response,
                    )
                    response = Response.from_stream(source^, current)
                else:
                    response = self._transport.handle_request(
                        current, effective_timeout
                    )
            except error:
                if can_retry and error.kind in [
                    ErrorKind.ConnectTimeout,
                    ErrorKind.ConnectError,
                    ErrorKind.ReadTimeout,
                    ErrorKind.ReadError,
                ]:
                    var delay = policy.value()._delay(retries, None)
                    policy.value()._wait(delay, control)
                    retries += 1
                    current.headers = original_headers
                    continue
                error.method = current.method
                error.url = String(current.url)
                raise error
            response._control = control
            response._remaining = remaining
            # Hooks and redirects need an independent snapshot; ordinary
            # responses can take the prepared request after all raising work.
            if self.event_hooks.response or response.is_redirect():
                response.request = current
            response.url = current.url
            response.history = history
            response.next_request = None
            response._start_timing(started_at)
            response.cookies = CookieJar()
            if "Set-Cookie" in response.headers:
                response.cookies.extract(response.headers, current.url)
                self.cookies.extract(response.headers, current.url)
            try:
                response._account(len(response._content))
                for hook in self.event_hooks.response:
                    hook[](response)
                control.check()
                if (
                    response.status_code == 401
                    and current._refresh
                    and not refreshed
                    and (
                        not current.body or current.body.value().is_replayable()
                    )
                ):
                    response.close()
                    refreshed = True
                    current.headers = original_headers
                    var refresh = current._refresh.value()[].pointer[
                        RequestHook
                    ]()[]
                    refresh[](current)
                    continue
                if (
                    can_retry
                    and response.status_code in policy.value().status_codes
                ):
                    var delay = policy.value()._delay(
                        retries, response.headers.get("Retry-After")
                    )
                    if delay >= 0:
                        response.close()
                        policy.value()._wait(delay, control)
                        retries += 1
                        current.headers = original_headers
                        continue
                if response.is_redirect():
                    if current._sign:
                        current.headers = original_headers
                    var next_request = self._redirect_request(current, response)
                    if follow:
                        if len(history) >= self._max_redirects:
                            raise HTTPError(
                                ErrorKind.TooManyRedirects,
                                "Redirect limit exceeded",
                                method=current.method,
                                url=String(current.url),
                            )
                        if (
                            current.url.scheme() == "https"
                            and next_request.url.scheme() == "http"
                        ):
                            raise HTTPError(
                                ErrorKind.UnsafeRedirect,
                                "HTTPS redirect would downgrade to HTTP",
                                method=current.method,
                                url=String(current.url),
                            )
                        response._read_content()
                        remaining = response._remaining
                        history._append(response^)
                        current = next_request
                        continue
                    response.next_request = next_request
                if not stream:
                    try:
                        response._read_content()
                    except failure:
                        if can_retry and failure.kind in [
                            ErrorKind.ReadTimeout,
                            ErrorKind.ReadError,
                        ]:
                            response.close()
                            var delay = policy.value()._delay(retries, None)
                            policy.value()._wait(delay, control)
                            retries += 1
                            current.headers = original_headers
                            continue
                        raise failure
                if not self.event_hooks.response:
                    response.request = current^
                return response^
            except error:
                response.close()
                error.method = current.method
                error.url = String(current.url)
                raise error

    def _redirect_request(
        self, current: Request, response: Response
    ) raises HTTPError -> Request:
        var target = current.url.resolve(response.headers["Location"])
        var method = current.method
        var redirected_headers = current.headers
        var body: Optional[Bytes] = None
        var upload = current.body
        if current.content:
            body = current.content.value().copy()
        if (response.status_code == 303 and method != "HEAD") or (
            response.status_code in [301, 302] and method == "POST"
        ):
            method = "GET"
            body = None
            upload = None
            for name in [
                "Content-Length",
                "Content-Type",
                "Content-Encoding",
            ]:
                redirected_headers.remove(name)
        if target.origin() != current.url.origin():
            for name in [
                "Authorization",
                "Proxy-Authorization",
                "Cookie",
                "Host",
            ]:
                redirected_headers.remove(name)
        # Select session cookies for the new URL; explicit same-origin Cookie wins.
        var cookie_from_jar: Optional[String] = None
        if (
            (
                current._cookie_from_jar
                and current.headers.get("Cookie") == current._cookie_from_jar
            )
            or "Cookie" not in current.headers
            or target.origin() != current.url.origin()
        ):
            redirected_headers.remove("Cookie")
            var cookie = self.cookies.header(target)
            if cookie:
                redirected_headers.set("Cookie", cookie.value())
                cookie_from_jar = cookie
        var next_request = Request(
            method,
            _url=target^,
            _headers=redirected_headers^,
            _content=body^,
            _body=upload,
        )
        next_request._cookie_from_jar = cookie_from_jar
        if next_request.url.origin() == current.url.origin():
            next_request._sign = current._sign
            next_request._refresh = current._refresh
        return next_request^

    def request(
        mut self,
        method: String,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        var request = self.build_request(
            method,
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
        )
        return self._send_owned(
            request^,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def stream(
        mut self,
        method: String,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        var request = self.build_request(
            method,
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
        )
        return self._send_owned(
            request^,
            stream=True,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def get(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self.request(
            "GET",
            url,
            params=params,
            headers=headers,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def head(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self.request(
            "HEAD",
            url,
            params=params,
            headers=headers,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def post(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self.request(
            "POST",
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def put(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self.request(
            "PUT",
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def patch(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self.request(
            "PATCH",
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def delete(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self.request(
            "DELETE",
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def options(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self.request(
            "OPTIONS",
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def __enter__(mut self) raises HTTPError -> ClientContext[origin_of(self)]:
        self._ensure_open()
        return ClientContext[origin_of(self)](Pointer(to=self))

    def context(mut self) raises HTTPError -> ClientContext[origin_of(self)]:
        return self.__enter__()

    def __exit__(mut self):
        self.close()


@fieldwise_init
struct ClientContext[origin: Origin[mut=True]](ImplicitlyCopyable):
    """A borrowed context view preserving the client's ownership and state."""

    var _client: Pointer[Client, Self.origin]

    def __enter__(self) raises HTTPError -> Self:
        self._client[]._ensure_open()
        return self

    def __exit__(mut self):
        self.close()

    def close(mut self):
        self._client[].close()

    def is_closed(self) -> Bool:
        return self._client[].is_closed()

    def get_many(
        mut self, urls: List[String], *, concurrency: Int = 8
    ) raises HTTPError -> BatchResults:
        return self._client[].get_many(urls, concurrency=concurrency)

    def send_many(
        mut self, requests: List[Request], *, concurrency: Int = 8
    ) raises HTTPError -> BatchResults:
        return self._client[].send_many(requests, concurrency=concurrency)

    def download(
        mut self,
        url: String,
        path: String,
        *,
        resume: Bool = False,
        headers: Headers = Headers(),
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
    ) raises HTTPError -> Int:
        return self._client[].download(
            url,
            path,
            resume=resume,
            headers=headers,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
        )

    def cookies(mut self) -> ref[origin_of(self._client[].cookies)] CookieJar:
        return self._client[].cookies

    def request(
        mut self,
        method: String,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self._client[].request(
            method,
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def stream(
        mut self,
        method: String,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self._client[].stream(
            method,
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def get(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self._client[].get(
            url,
            params=params,
            headers=headers,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def head(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self._client[].head(
            url,
            params=params,
            headers=headers,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def post(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self._client[].post(
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def put(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self._client[].put(
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def patch(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self._client[].patch(
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def delete(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self._client[].delete(
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def options(
        mut self,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self._client[].options(
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )

    def build_request(
        self,
        method: String,
        url: String,
        *,
        params: QueryParams = QueryParams(),
        headers: Headers = Headers(),
        content: Optional[Bytes] = None,
        body: Optional[RequestBody] = None,
        files: List[UploadFile] = List[UploadFile](),
        data: Optional[QueryParams] = None,
        json: Optional[JSONValue] = None,
        auth: Optional[Auth] = None,
    ) raises HTTPError -> Request:
        return self._client[].build_request(
            method,
            url,
            params=params,
            headers=headers,
            content=content,
            body=body,
            files=files,
            data=data,
            json=json,
            auth=auth,
        )

    def send(
        mut self,
        request: Request,
        *,
        stream: Bool = False,
        timeout: Optional[Timeout] = None,
        retry: Optional[Retry] = None,
        max_response_bytes: Optional[Int] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
        follow_redirects: Optional[Bool] = None,
    ) raises HTTPError -> Response:
        return self._client[].send(
            request,
            stream=stream,
            timeout=timeout,
            retry=retry,
            max_response_bytes=max_response_bytes,
            cancel=cancel,
            progress=progress,
            follow_redirects=follow_redirects,
        )
