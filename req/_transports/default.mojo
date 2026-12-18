"""Ownership-safe handles for the native pull-based transport."""

from std.ffi import c_char, c_int, c_size_t
from std.memory import Pointer, ArcPointer
from .._exceptions import HTTPError, ErrorKind
from .._types import Bytes
from .._control import _Control, _report, Timings
from .._config import Timeout, Limits
from .._body import RequestBody
from ._library import NativePool, Pool, _CReadOrigin
from .._streams import SyncByteStream


def new_pool(
    limits: Limits = Limits(), *, http1: Bool = True, http2: Bool = False
) raises HTTPError -> Pool:
    return ArcPointer(NativePool(limits, http1=http1, http2=http2))


def close_pool(handle: Pool):
    if handle:
        handle.value()[].close(handle.value()[].handle)


def release_pool(mut handle: Pool):
    handle = None


def _seconds(value: Optional[Float64]) -> Float64:
    return value.value() if value else -1.0


def _c_string(
    mut value: String,
) -> Pointer[c_char, ImmOrigin(origin_of(value))]:
    # Empty literals can point into unrelated static data on Linux. Give C
    # a real NUL terminator even when there are no bytes to copy.
    if not value:
        value = String()
    return (
        value.as_c_string_span()
        .ptr()
        .unsafe_origin_cast[ImmOrigin(origin_of(value))]()
    )


struct CurlStream(SyncByteStream):
    var handle: Int
    var owns_pool: Pool
    var _pool: Pool
    var _control: Optional[ArcPointer[_Control]]
    var times: Timings
    var _upload_body: Optional[RequestBody]

    def __init__(
        out self,
        pool: Pool,
        var method: String,
        var url: String,
        var headers: String,
        content: Optional[Bytes],
        timeout: Timeout,
        verify: Bool,
        ca_file: Optional[String],
        *,
        body: Optional[RequestBody] = None,
        var proxy: String = String(),
        var no_proxy: String = String(),
        var ca_path: String = String(),
        var cert: String = String(),
        var key: String = String(),
        var unix_socket: String = String(),
        wait: Bool = True,
        prefetch: Bool = False,
    ) raises HTTPError:
        self.owns_pool = None
        self._control = None
        self.times = Timings(0, 0, 0, 0, 0, 0)
        self._pool = pool
        self._upload_body = body
        # The native constructor copies the upload before returning.
        var empty = Bytes()
        var raw_pointer = (
            content.value().unsafe_ptr() if content else empty.unsafe_ptr()
        )
        var ca = ca_file.value() if ca_file else String()
        # Keep pointer origins through the FFI call so temporary strings remain
        # alive until libcurl has copied their contents.
        var upload_handle = body.value()._handle() if body else 0
        var transfer_new = pool.value()[].transfer_new
        self.handle = transfer_new(
            pool.value()[].handle,
            method.as_c_string_span().ptr().unsafe_origin_cast[_CReadOrigin](),
            url.as_c_string_span().ptr().unsafe_origin_cast[_CReadOrigin](),
            _c_string(headers).unsafe_origin_cast[_CReadOrigin](),
            raw_pointer.unsafe_origin_cast[_CReadOrigin](),
            c_size_t(len(content.value()) if content else 0),
            c_int(Bool(content)),
            _seconds(timeout.connect),
            _seconds(timeout.read),
            _seconds(timeout.write),
            c_int(verify),
            _c_string(ca).unsafe_origin_cast[_CReadOrigin](),
            upload_handle,
            _seconds(timeout.pool),
            _c_string(proxy).unsafe_origin_cast[_CReadOrigin](),
            _c_string(no_proxy).unsafe_origin_cast[_CReadOrigin](),
            _c_string(ca_path).unsafe_origin_cast[_CReadOrigin](),
        )
        if not self.handle:
            raise HTTPError(
                ErrorKind.ConnectError, "Cannot initialize HTTP request"
            )
        var control = 0
        if timeout.cancel or timeout.progress:
            self._control = ArcPointer(
                _Control(None, timeout.cancel, timeout.progress)
            )
            control = Int(Pointer(to=self._control.value()[]))
        pool.value()[].configure(
            self.handle,
            _seconds(timeout.total),
            control,
            _report,
            _c_string(cert).unsafe_origin_cast[_CReadOrigin](),
            _c_string(key).unsafe_origin_cast[_CReadOrigin](),
            _c_string(unix_socket).unsafe_origin_cast[_CReadOrigin](),
            c_int(prefetch),
        )
        if wait:
            self.wait_headers(method, url)

    def wait_headers(mut self, method: String, url: String) raises HTTPError:
        var error = Int(self._pool.value()[].transfer_headers(self.handle))
        if error >= 0:
            self.close()
            raise HTTPError(
                ErrorKind(error),
                "HTTP transport failed",
                method=method,
                url=url,
            )

    def __deinit__(deinit self):
        if self.handle:
            self._pool.value()[].free(self.handle)
        if self.owns_pool:
            close_pool(self.owns_pool)
            release_pool(self.owns_pool)

    def headers(self) raises HTTPError -> String:
        var address = self._pool.value()[].header_data(self.handle)
        var size = self._pool.value()[].header_size(self.handle)
        var pointer = Pointer[UInt8, _CReadOrigin](unsafe_from_address=address)
        try:
            return String(from_utf8=Span(unsafe_ptr=pointer, length=size))
        except:
            raise HTTPError(ErrorKind.DecodeError, "Invalid UTF-8 bytes")

    def read_chunk(
        mut self, max_bytes: Int
    ) raises HTTPError -> Optional[Bytes]:
        if not self.handle:
            raise HTTPError(ErrorKind.StreamClosed, "Response stream is closed")
        var size = min(max_bytes, 16384)
        var buffer = Bytes(length=size, fill=0)
        var count = self._read_into(buffer)
        if count == 0:
            return None
        buffer.resize(count, 0)
        return buffer^

    def read_raw_chunk(
        mut self, max_bytes: Int
    ) raises HTTPError -> Optional[Bytes]:
        var buffer = Bytes(length=min(max_bytes, 16384), fill=0)
        var count = self._read_into(buffer, raw=True)
        if count == 0:
            return None
        buffer.resize(count, 0)
        return buffer^

    def _read_into(
        mut self, mut buffer: Bytes, *, raw: Bool = False
    ) raises HTTPError -> Int:
        if not self.handle:
            raise HTTPError(ErrorKind.StreamClosed, "Response stream is closed")
        if not buffer:
            raise HTTPError(
                ErrorKind.InvalidRequest, "Read buffer must not be empty"
            )
        var count = (
            self._pool.value()[]
            .read_raw(
                self.handle, Int(buffer.unsafe_ptr()), len(buffer)
            ) if raw else self._pool.value()[]
            .read(self.handle, Int(buffer.unsafe_ptr()), len(buffer))
        )
        if count < 0:
            self.close()
            raise HTTPError(ErrorKind(-count - 1), "HTTP response read failed")
        if count == 0:
            self.close()
        return count

    def _append_block(
        mut self, mut content: Bytes, remaining: Optional[Int]
    ) raises HTTPError -> Int:
        var address = 0
        var count = self._pool.value()[].read_block(
            self.handle, Pointer(to=address).unsafe_origin_cast[MutAnyOrigin]()
        )
        if count < 0:
            raise HTTPError(ErrorKind(-count - 1), "HTTP response read failed")
        if count:
            if remaining and count > remaining.value():
                raise HTTPError(
                    ErrorKind.ResponseTooLarge, "Response byte limit exceeded"
                )
            # Copy the borrowed block before another call can drive the pool.
            var pointer = Pointer[UInt8, _CReadOrigin](
                unsafe_from_address=address
            )
            content.extend(Span(unsafe_ptr=pointer, length=count))
        return count

    def close(mut self):
        if self.handle:
            var times = Array[Float64, 5](fill=0)
            self._pool.value()[].timings(
                self.handle,
                Pointer(to=times[0]).unsafe_origin_cast[MutAnyOrigin](),
            )
            self.times = Timings(
                times[0],
                max(0.0, times[1] - times[0]),
                max(0.0, times[2] - times[1]),
                times[3],
                max(0.0, times[4] - times[3]),
                times[4],
            )
            self._pool.value()[].free(self.handle)
        self.handle = 0
        if self.owns_pool:
            close_pool(self.owns_pool)
            release_pool(self.owns_pool)
        self._pool = None
        self._upload_body = None
