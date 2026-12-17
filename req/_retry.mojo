"""Opt-in application retries. A single budget spans every redirect."""

from std.ffi import c_char, external_call, c_int
from std.math import isfinite
from std.memory import Pointer
from std.time import sleep
from ._control import _Control, _now
from ._exceptions import HTTPError, ErrorKind
from ._transports._library import _load_library, _symbol


struct Retry(ImplicitlyCopyable):
    var max_retries: Int
    var backoff_factor: Float64
    var max_backoff: Float64
    var jitter: Float64
    var status_codes: List[Int]
    var respect_retry_after: Bool

    def __init__(
        out self,
        *,
        max_retries: Int = 2,
        backoff_factor: Float64 = 0.25,
        max_backoff: Float64 = 30.0,
        jitter: Float64 = 0.1,
        status_codes: List[Int] = [429, 502, 503, 504],
        respect_retry_after: Bool = True,
    ) raises HTTPError:
        self.max_retries = max_retries
        self.backoff_factor = backoff_factor
        self.max_backoff = max_backoff
        self.jitter = jitter
        self.status_codes = status_codes.copy()
        self.respect_retry_after = respect_retry_after
        self.validate()

    def __init__(out self, *, copy: Self):
        self.max_retries = copy.max_retries
        self.backoff_factor = copy.backoff_factor
        self.max_backoff = copy.max_backoff
        self.jitter = copy.jitter
        self.status_codes = copy.status_codes.copy()
        self.respect_retry_after = copy.respect_retry_after

    def validate(self) raises HTTPError:
        if self.max_retries < 0:
            raise HTTPError(ErrorKind.InvalidRequest, "Negative retry limit")
        for value in [self.backoff_factor, self.max_backoff, self.jitter]:
            if not isfinite(value) or value < 0:
                raise HTTPError(ErrorKind.InvalidRequest, "Invalid retry delay")
        for code in self.status_codes:
            if not 400 <= code <= 599:
                raise HTTPError(
                    ErrorKind.InvalidRequest, "Invalid retry status"
                )

    def _delay(
        self, attempt: Int, after: Optional[String]
    ) raises HTTPError -> Float64:
        var delay = self.backoff_factor
        for _ in range(attempt):
            if delay >= self.max_backoff:
                break
            delay *= 2
        if self.jitter:
            delay += (
                self.jitter
                * Float64(external_call["rand", c_int]())
                / 2147483647.0
            )
        delay = min(delay, self.max_backoff)
        if self.respect_retry_after and after:
            var value = String(after.value().strip())
            var digits = Bool(value)
            var seconds = Float64(0)
            for byte in value.as_bytes():
                if byte < 48 or byte > 57:
                    digits = False
                    break
                seconds = seconds * 10 + Float64(Int(byte) - 48)
            if not digits:
                var library = _load_library()
                var parse = _symbol[
                    def(
                        Pointer[c_char, ImmutAnyOrigin]
                    ) thin abi("C") -> Float64
                ](library, "req_retry_after")
                seconds = parse(
                    value.as_c_string_span()
                    .ptr()
                    .unsafe_origin_cast[ImmutAnyOrigin]()
                )
            if seconds > self.max_backoff:
                # Never retry earlier than the server requested.
                return -1
            delay = max(delay, seconds)
        return delay

    def _wait(self, delay: Float64, control: _Control) raises HTTPError:
        var until = _now() + delay
        while True:
            var budget = control.remaining()
            var left = until - _now()
            if left <= 0:
                return
            if budget:
                left = min(left, budget.value())
            sleep(min(left, 0.025) if control.cancel else left)
