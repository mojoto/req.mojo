"""Per-operation deadline, progress, and cooperative cancellation."""

from std.atomic import Atomic
from std.ffi import c_int
from std.memory import ArcPointer, Pointer
from std.time import perf_counter_ns
from ._exceptions import HTTPError, ErrorKind
from ._owned import _OwnedObject


struct CancelToken(ImplicitlyCopyable):
    var _flag: ArcPointer[Atomic[Int64]]

    def __init__(out self):
        self._flag = ArcPointer(Atomic[Int64](0))

    def cancel(self):
        self._flag[].store(1)

    def is_cancelled(self) -> Bool:
        return self._flag[].load() != 0


@fieldwise_init
struct Progress(ImplicitlyCopyable):
    var downloaded: Int
    var download_total: Optional[Int]
    var uploaded: Int
    var upload_total: Optional[Int]


def _progress[
    T: Movable & Deinitable
](mut owner: _OwnedObject, value: Progress):
    comptime assert conforms_to(T, def(Progress) -> None)
    owner.pointer[T]()[](value)


struct _ProgressState(Movable):
    var handler: _OwnedObject
    var invoke: def(mut _OwnedObject, Progress) thin -> None

    def __init__[T: def(Progress) -> None](out self, var handler: T):
        self.handler = _OwnedObject(handler^)
        self.invoke = _progress[T]


struct ProgressHook(ImplicitlyCopyable):
    var _state: ArcPointer[_ProgressState]

    @implicit
    def __init__[T: def(Progress) -> None](out self, var handler: T):
        self._state = ArcPointer(_ProgressState(handler^))

    def __call__(self, value: Progress):
        self._state[].invoke(self._state[].handler, value)


@fieldwise_init
struct Timings(ImplicitlyCopyable):
    var dns: Float64
    var connect: Float64
    var tls: Float64
    var first_byte: Float64
    var download: Float64
    var total: Float64


def _now() -> Float64:
    return Float64(perf_counter_ns()) / 1_000_000_000.0


struct _Control(ImplicitlyCopyable):
    var deadline: Optional[Float64]
    var cancel: Optional[CancelToken]
    var progress: Optional[ProgressHook]

    def __init__(
        out self,
        total: Optional[Float64] = None,
        cancel: Optional[CancelToken] = None,
        progress: Optional[ProgressHook] = None,
    ):
        self.deadline = _now() + total.value() if total else None
        self.cancel = cancel
        self.progress = progress

    def check(self) raises HTTPError:
        if self.cancel and self.cancel.value().is_cancelled():
            raise HTTPError(ErrorKind.Cancelled, "Request cancelled")
        if self.deadline and _now() >= self.deadline.value():
            raise HTTPError(ErrorKind.TotalTimeout, "Request deadline exceeded")

    def remaining(self) raises HTTPError -> Optional[Float64]:
        self.check()
        if self.deadline:
            return max(0.000000001, self.deadline.value() - _now())
        return None


# CurlStream pins this value in an ArcPointer until the transfer is freed.
def _report(address: Int, dn: Int, dt: Int, un: Int, ut: Int) abi("C") -> c_int:
    var control = Pointer[_Control, MutUntrackedOrigin](
        unsafe_from_address=address
    )
    if dn >= 0 and control[].progress:
        control[].progress.value()[](
            Progress(
                dn,
                Optional[Int](dt) if dt > 0 else None,
                un,
                Optional[Int](ut) if ut > 0 else None,
            )
        )
    return c_int(
        Bool(control[].cancel) and control[].cancel.value().is_cancelled()
    )
