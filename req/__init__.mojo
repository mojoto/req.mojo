"""A native synchronous HTTP client for Mojo."""

from ._exceptions import HTTPError, ErrorKind
from ._types import Bytes
from ._utils import encode_utf8
from ._models import Headers, Request, Response, ResponseHistory, SSEEvent
from ._urls import QueryParams, URL
from ._json import JSONValue
from ._config import Timeout, Limits
from ._retry import Retry
from ._control import CancelToken, Progress, ProgressHook, Timings
from ._body import RequestBody
from ._multipart import UploadFile
from ._auth import Auth

from ._cookies import CookieJar
from ._client import Client, BatchResult, BatchResults
from ._api import (
    download,
    request,
    stream,
    get,
    head,
    post,
    put,
    patch,
    delete,
    options,
)

from ._streams import SyncByteStream, ByteStream
from ._transports.base import BaseTransport, Transport, MockTransport
from ._transports.http import HTTPTransport

from ._hooks import EventHooks, RequestHook, ResponseHook
