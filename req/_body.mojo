"""Replay-aware request bodies with bounded native file reads."""

from std.ffi import OwnedDLHandle, c_int
from std.memory import ArcPointer, Pointer
from ._streams import SyncByteStream, ByteStream
from ._types import Bytes
from ._exceptions import HTTPError, ErrorKind
from ._transports._library import _load_library, _symbol


# The native part only borrows the address. _NativeBody retains each stream,
# including when the part is copied into a multipart upload.
def _pull_upload(address: Int, target: Int, capacity: Int) abi("C") -> Int:
    var source = Pointer[ByteStream, MutUntrackedOrigin](
        unsafe_from_address=address
    )
    try:
        var chunk = source[].read_chunk(capacity)
        if not chunk:
            return 0
        var size = len(chunk.value())
        if not size:
            source[].close()
            return -5
        var dest = Pointer[UInt8, MutUntrackedOrigin](
            unsafe_from_address=target
        )
        for i in range(size):
            dest[unsafe_offset=i] = chunk.value()[i]
        return size
    except error:
        return -(error.kind._code + 1)


struct _NativeBody(Movable):
    var streams: List[ArcPointer[ByteStream]]
    var library: OwnedDLHandle
    var handle: Int
    var free: def(Int) thin abi("C") -> NoneType
    var add_bytes: def(Int, Int, Int) thin abi("C") -> c_int
    var append: def(Int, Int) thin abi("C") -> c_int
    var length: def(Int) thin abi("C") -> Int

    def __init__(
        out self, known_length: Bool, replayable: Bool
    ) raises HTTPError:
        self.streams = List[ArcPointer[ByteStream]]()
        self.library = _load_library()
        self.free = _symbol[type_of(self.free)](self.library, "req_body_free")
        self.add_bytes = _symbol[type_of(self.add_bytes)](
            self.library, "req_body_bytes"
        )
        self.append = _symbol[type_of(self.append)](
            self.library, "req_body_append"
        )
        self.length = _symbol[type_of(self.length)](
            self.library, "req_body_length"
        )
        var create = _symbol[def(c_int, c_int) thin abi("C") -> Int](
            self.library, "req_body_new"
        )
        self.handle = create(c_int(known_length), c_int(replayable))
        if not self.handle:
            raise HTTPError(
                ErrorKind.WriteError, "Cannot initialize request body"
            )

    def __deinit__(deinit self):
        self.free(self.handle)


def _check_body(error: c_int) raises HTTPError:
    if error >= 0:
        raise HTTPError(ErrorKind(Int(error)), "Cannot prepare request body")


struct RequestBody(ImplicitlyCopyable):
    var _source: Optional[ArcPointer[_NativeBody]]

    def __init__(
        out self, *, known_length: Bool = True, replayable: Bool = True
    ) raises HTTPError:
        self._source = ArcPointer(_NativeBody(known_length, replayable))

    @staticmethod
    def from_file(var path: String) raises HTTPError -> Self:
        if "\x00" in path:
            raise HTTPError(ErrorKind.InvalidRequest, "Invalid upload path")
        var body = Self()
        var result: c_int
        try:
            var add_file = body._source.value()[].library.get_function[c_int](
                "req_body_file"
            )
            result = add_file(body._handle(), path.as_c_string_span().ptr())
        except:
            raise HTTPError(
                ErrorKind.WriteError, "Cannot initialize file upload"
            )
        _check_body(result)
        return body

    @staticmethod
    def from_bytes(content: Bytes) raises HTTPError -> Self:
        var body = Self()
        body._add(content)
        return body

    @staticmethod
    def from_stream[T: SyncByteStream](var source: T) raises HTTPError -> Self:
        return Self.from_stream(ByteStream(source^))

    @staticmethod
    def from_stream(var source: ByteStream) raises HTTPError -> Self:
        var body = Self(known_length=False, replayable=False)
        var stream = ArcPointer(source^)
        var attach = _symbol[
            def(
                Int, Int, def(Int, Int, Int) thin abi("C") -> Int
            ) thin abi("C") -> c_int
        ](body._source.value()[].library, "req_body_stream")
        _check_body(
            attach(body._handle(), Int(Pointer(to=stream[])), _pull_upload)
        )
        body._source.value()[].streams.append(stream^)
        return body

    def _check_source_pool(self, pool: Int) raises HTTPError:
        _ = self._handle()
        for stream in self._source.value()[].streams:
            if stream[]._pool_handle == pool:
                raise HTTPError(
                    ErrorKind.InvalidRequest,
                    "Forwarded response requires an independent client",
                )

    def is_replayable(self) raises HTTPError -> Bool:
        var handle = self._handle()
        var check = _symbol[def(Int) thin abi("C") -> c_int](
            self._source.value()[].library, "req_body_replayable"
        )
        return Bool(check(handle))

    @staticmethod
    def from_chunks(
        chunks: List[Bytes],
        *,
        known_length: Bool = False,
        replayable: Bool = False,
    ) raises HTTPError -> Self:
        var body = Self(known_length=known_length, replayable=replayable)
        for chunk in chunks:
            body._add(chunk)
        return body

    def content_length(self) raises HTTPError -> Optional[Int]:
        var handle = self._handle()
        var size = self._source.value()[].length(handle)
        return size if size >= 0 else None

    def is_closed(self) -> Bool:
        return not Bool(self._source)

    def close(mut self):
        self._source = None

    def _handle(self) raises HTTPError -> Int:
        if not self._source:
            raise HTTPError(ErrorKind.StreamClosed, "Request body is closed")
        return self._source.value()[].handle

    def _add(self, content: Bytes) raises HTTPError:
        var handle = self._handle()
        _check_body(
            self._source.value()[].add_bytes(
                handle, Int(content.unsafe_ptr()), len(content)
            )
        )

    def _append(self, other: Self) raises HTTPError:
        var handle = self._handle()
        _check_body(self._source.value()[].append(handle, other._handle()))
        for stream in other._source.value()[].streams:
            self._source.value()[].streams.append(stream.copy())
