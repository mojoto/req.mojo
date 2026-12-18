"""Stream a representation to a sibling temporary file before publishing it."""

from std.ffi import c_char, OwnedDLHandle, c_int
from std.memory import Pointer
from ._models import Request, Response
from ._types import Bytes
from ._exceptions import HTTPError, ErrorKind
from ._transports._library import _CReadOrigin, _load_library, _symbol


def _failed(message: String) -> HTTPError:
    return HTTPError(ErrorKind.DownloadError, message)


struct _Download(Movable):
    var _library: OwnedDLHandle
    var _handle: Int
    var _close: def(Int) thin abi("C") -> NoneType
    var _offset: Int
    var _validator: String

    def __init__(
        out self, var path: String, mut request: Request, resume: Bool
    ) raises HTTPError:
        if (
            not path
            or "\x00" in path
            or "Range" in request.headers
            or "If-Range" in request.headers
        ):
            raise HTTPError(
                ErrorKind.InvalidRequest,
                "Invalid download path or conflicting Range header",
            )
        self._library = _load_library()
        self._close = _symbol[type_of(self._close)](
            self._library, "req_download_close"
        )
        var start = _symbol[
            def(
                Pointer[c_char, _CReadOrigin],
                Pointer[c_char, _CReadOrigin],
                c_int,
                Pointer[Int, MutAnyOrigin],
                Pointer[UInt8, MutAnyOrigin],
                Int,
            ) thin abi("C") -> Int
        ](self._library, "req_download_open")
        var url = String(request.url)
        var validator = Bytes(length=4096, fill=0)
        self._offset = 0
        self._validator = String()
        self._handle = start(
            path.as_c_string_span().ptr().unsafe_origin_cast[_CReadOrigin](),
            url.as_c_string_span().ptr().unsafe_origin_cast[_CReadOrigin](),
            c_int(resume),
            Pointer(to=self._offset).unsafe_origin_cast[MutAnyOrigin](),
            validator.unsafe_ptr().unsafe_origin_cast[MutAnyOrigin](),
            len(validator),
        )
        if not self._handle:
            raise _failed("Cannot open temporary download file")
        request.headers.set("Accept-Encoding", "identity")
        if self._offset:
            var end = 0
            while end < len(validator) and validator[end]:
                end += 1
            try:
                self._validator = String(from_utf8=Span(validator)[:end])
            except:
                raise _failed("Invalid saved ETag")
            request.headers.set("Range", "bytes=" + String(self._offset) + "-")
            request.headers.set("If-Range", self._validator)

    def __deinit__(deinit self):
        self._close(self._handle)

    def _begin(mut self, response: Response) raises HTTPError -> Optional[Int]:
        response.raise_for_status()
        if (
            "Content-Encoding" in response.headers
            and response.headers["Content-Encoding"].lower() != "identity"
        ):
            raise _failed("Download requires an identity representation")
        var tag = (
            response.headers["ETag"] if "ETag" in response.headers else String()
        )
        if response.status_code == 206:
            if (
                not self._offset
                or tag != self._validator
                or "Content-Range" not in response.headers
            ):
                raise _failed("Unexpected partial response or changed ETag")
            var parts = response.headers["Content-Range"].split("/")
            if len(parts) != 2:
                raise _failed("Invalid download range")
            var total: Int
            try:
                total = Int(parts[1])
            except:
                raise _failed("Invalid download size")
            if total <= self._offset or String(parts[0]) != "bytes " + String(
                self._offset
            ) + "-" + String(total - 1):
                raise _failed("Server returned a different byte range")
            return total
        if response.status_code != 200:
            raise _failed("Download requires HTTP 200 or a matching HTTP 206")
        self._offset = 0
        if (
            not tag.startswith('"')
            or not tag.endswith('"')
            or tag.byte_length() >= 4096
        ):
            tag = String()
        var reset = _symbol[
            def(Int, Pointer[c_char, _CReadOrigin]) thin abi("C") -> c_int
        ](self._library, "req_download_reset")
        if not reset(
            self._handle,
            tag.as_c_string_span().ptr().unsafe_origin_cast[_CReadOrigin](),
        ):
            raise _failed("Cannot prepare temporary download file")
        if "Content-Length" in response.headers:
            var length = response.headers["Content-Length"]
            try:
                return Int(length)
            except:
                raise _failed("Invalid Content-Length")
        return None

    def save(mut self, mut response: Response) raises HTTPError -> Int:
        var expected = self._begin(response)
        var write_chunk = _symbol[
            def(Int, Pointer[UInt8, MutAnyOrigin], Int) thin abi("C") -> c_int
        ](self._library, "req_download_write")
        var commit = _symbol[def(Int) thin abi("C") -> c_int](
            self._library, "req_download_commit"
        )
        var size = self._offset
        while True:
            var chunk = response.read_chunk()
            if not chunk:
                break
            var count = len(chunk.value())
            if expected and count > expected.value() - size:
                raise _failed("Download exceeds expected length")
            if not write_chunk(
                self._handle,
                chunk.value().unsafe_ptr().unsafe_origin_cast[MutAnyOrigin](),
                count,
            ):
                raise _failed("Download write failed")
            size += count
        if expected and size != expected.value():
            raise _failed("Incomplete download")
        if not commit(self._handle):
            raise _failed("Cannot publish download")
        return size
