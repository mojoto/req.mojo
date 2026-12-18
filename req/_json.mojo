"""Native JSON integration with a stable HTTP-facing value type."""

from json.reflection import serialize_value, deserialize_value
from json.value.value import ValueArrayIter
from std.iter import StopIteration
from std.origin import Origin
from json import loads, dumps, Value, Null, check_no_unpaired_surrogates
from std.math import isfinite
from ._exceptions import HTTPError, ErrorKind


struct JSONValue(ImplicitlyCopyable, SizedRaising):
    var _value: Value

    def __init__(out self, var value: Value):
        self._value = value^

    def __init__(out self, *, copy: Self):
        self._value = copy._value.copy()

    def __init__(out self, value: String):
        self._value = Value(value)

    def __init__(out self, value: Int):
        self._value = Value(value)

    def __init__(out self, value: Float64) raises HTTPError:
        if not isfinite(value):
            raise HTTPError(
                ErrorKind.InvalidRequest, "JSON numbers must be finite"
            )
        self._value = Value(value)

    def __init__(out self, value: Bool):
        self._value = Value(value)

    @staticmethod
    def null() -> Self:
        return Self(Value(Null()))

    @staticmethod
    def object() -> Self:
        return Self(Value.object())

    @staticmethod
    def array() -> Self:
        return Self(Value.array())

    @staticmethod
    def parse(text: String) raises HTTPError -> Self:
        try:
            check_no_unpaired_surrogates(text)
            return Self(loads(text))
        except:
            raise HTTPError(ErrorKind.JSONDecodeError, "Invalid JSON document")

    def to_string(self, *, indent: String = "") -> String:
        return dumps(self._value, indent)

    @staticmethod
    def from_struct[T: AnyType](value: T) raises HTTPError -> Self:
        try:
            return Self(serialize_value(value))
        except:
            raise HTTPError(
                ErrorKind.InvalidRequest, "Cannot serialize JSON object"
            )

    def to_struct[T: Movable & Deinitable](self) raises HTTPError -> T:
        try:
            return deserialize_value[T](self._value)
        except:
            raise HTTPError(
                ErrorKind.JSONDecodeError, "JSON does not match target type"
            )

    def __len__(self) raises -> Int:
        return len(self._value)

    def __contains__(self, key: String) -> Bool:
        return key in self._value

    def get(self, key: String) raises HTTPError -> Optional[Self]:
        if not self.is_object():
            raise HTTPError(ErrorKind.JSONDecodeError, "Expected a JSON object")
        if key in self:
            return self[key]
        return None

    def get(self, key: String, default: Self) raises HTTPError -> Self:
        var result = self.get(key)
        return result.take() if result else default

    def keys(self) raises HTTPError -> List[String]:
        var result = List[String]()
        try:
            for key in self._value.keys():
                result.append(key)
        except:
            raise HTTPError(ErrorKind.JSONDecodeError, "Expected a JSON object")
        return result^

    def values(self) raises HTTPError -> List[Self]:
        var result = List[Self]()
        try:
            for value in self._value.values():
                result.append(Self(value^))
        except:
            raise HTTPError(ErrorKind.JSONDecodeError, "Expected a JSON object")
        return result^

    def items(self) raises HTTPError -> List[Tuple[String, Self]]:
        var result = List[Tuple[String, Self]]()
        try:
            for item in self._value.items():
                result.append((item[0], Self(item[1].copy())))
        except:
            raise HTTPError(ErrorKind.JSONDecodeError, "Expected a JSON object")
        return result^

    def __iter__(
        self,
    ) raises HTTPError -> _JSONIterator[origin_of(self._value)]:
        try:
            return _JSONIterator[origin_of(self._value)](self._value.__iter__())
        except:
            raise HTTPError(ErrorKind.JSONDecodeError, "Expected a JSON array")

    def is_object(self) -> Bool:
        return self._value.is_object()

    def is_array(self) -> Bool:
        return self._value.is_array()

    def is_string(self) -> Bool:
        return self._value.is_string()

    def is_number(self) -> Bool:
        return self._value.is_number()

    def is_bool(self) -> Bool:
        return self._value.is_bool()

    def is_int(self) -> Bool:
        return self._value.is_int()

    def is_uint(self) -> Bool:
        return self._value.is_uint()

    def is_float(self) -> Bool:
        return self._value.is_float()

    def is_null(self) -> Bool:
        return self._value.is_null()

    def __getitem__(self, key: String) raises HTTPError -> Self:
        try:
            return Self(self._value[key])
        except:
            raise HTTPError(
                ErrorKind.JSONDecodeError, "JSON object key is missing"
            )

    def __getitem__(self, index: Int) raises HTTPError -> Self:
        try:
            return Self(self._value[index])
        except:
            raise HTTPError(
                ErrorKind.JSONDecodeError, "JSON array index is invalid"
            )

    def string_value(self) raises HTTPError -> String:
        if not self._value.is_string():
            raise HTTPError(
                ErrorKind.JSONDecodeError, "JSON value is not a string"
            )
        return self._value.string_value()

    def int_value(self) raises HTTPError -> Int:
        if not self._value.is_int():
            raise HTTPError(
                ErrorKind.JSONDecodeError, "JSON value is not an integer"
            )
        return Int(self._value.int_value())

    def float_value(self) raises HTTPError -> Float64:
        if not self._value.is_number():
            raise HTTPError(
                ErrorKind.JSONDecodeError, "JSON value is not a number"
            )
        if self._value.is_int():
            return Float64(self._value.int_value())
        if self._value.is_uint():
            return Float64(self._value.uint_value())
        return self._value.float_value()

    def bool_value(self) raises HTTPError -> Bool:
        if not self._value.is_bool():
            raise HTTPError(
                ErrorKind.JSONDecodeError, "JSON value is not a boolean"
            )
        return self._value.bool_value()

    def set(mut self, key: String, value: Self) raises HTTPError:
        try:
            self._value.set(key, value._value)
        except:
            raise HTTPError(
                ErrorKind.InvalidRequest, "Cannot set a JSON object member"
            )

    def append(mut self, value: Self) raises HTTPError:
        try:
            self._value.append(value._value)
        except:
            raise HTTPError(
                ErrorKind.InvalidRequest, "Cannot append a JSON array member"
            )


@fieldwise_init
struct _JSONIterator[o: Origin[mut=False]](Movable):
    var _items: ValueArrayIter[Self.o]

    def __iter__(var self) -> Self:
        return self^

    def __has_next__(self) -> Bool:
        return self._items.__has_next__()

    def __next__(mut self) raises StopIteration -> JSONValue:
        if not self.__has_next__():
            raise StopIteration()
        return JSONValue(self._items.__next__())
