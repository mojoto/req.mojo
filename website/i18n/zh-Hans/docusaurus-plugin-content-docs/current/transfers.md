---
title: 重试、批量请求与传输
---

# 重试、批量请求与传输

## 限制请求耗时和响应大小

```mojo
import req


def main() raises:
    var owner = req.Client(
        base_url="https://example.com/",
        timeout=req.Timeout(connect=3.0, read=10.0, total=30.0),
        retry=req.Retry(max_retries=2, backoff_factor=0.25, jitter=0.1),
        max_response_bytes=8 * 1024 * 1024,
    )
    with owner.context() as client:
        var results = client.get_many(["users", "orders"], concurrency=2)
        for result in results:
            if result.error:
                print(result.error.value())
            else:
                print(result.response.value().status_code)
```

`Timeout.total` 以秒为单位，覆盖连接池等待、建连、重试、退避、重定向和读取响应体。
流式响应在下一次读取时检查截止时间，应用处理数据的时间也计入总耗时。
同步钩子和自定义传输层需要先返回，客户端才能检查取消和超时。

`max_response_bytes` 限制最终响应和保留的重定向响应累计解压后的字节数。
原始流按编码后的字节数计算。设为零时只允许空响应体，默认不限制。

默认不重试。配置 `Retry()` 后，GET、HEAD、OPTIONS、PUT 和 DELETE 在请求体可重放时
最多额外尝试两次。触发条件包括交付响应前的连接或读取错误、连接或读取超时，以及
`status_codes=[429, 502, 503, 504]`。交给调用方的响应流不会自动重启。
第 n 次退避从 n=0 开始，等待 `backoff_factor * 2**n` 秒，另加最多 `jitter` 秒的随机延迟，
上限为 `max_backoff=30.0` 秒。`respect_retry_after=True` 同时识别 HTTP 日期和秒数。
服务端要求的等待时间超过上限时直接返回响应。单次请求可用 `retry=Retry(max_retries=0)` 关闭重试。

## 批量结果

`Client.get_many(urls, concurrency=8)` 使用客户端默认配置构造 GET 请求。
`Client.send_many(requests, concurrency=8)` 接受准备好的请求。
两者按输入顺序返回 `BatchResults`，每项包含 `response` 或 `error`。
调用一次 `unwrap()` 取走响应或抛出该项错误。HTTP 4xx/5xx 仍以响应返回。

内置传输层在同一线程启动多个传输，受连接池限制，依次读取已经就绪的响应并缓存结果。
通过 `transport=` 注入的自定义传输层按顺序执行。一个 Client 仍由单线程使用。

## 文件下载与进度

```mojo
import req


def main() raises:
    var token = req.CancelToken()

    def report(p: req.Progress) {var token}:
        print(p.downloaded, p.uploaded)
        if p.downloaded > 100_000_000:
            token.cancel()

    var size = req.download(
        "https://example.com/archive", "archive.bin",
        resume=True, progress=req.ProgressHook(report^), cancel=token,
    )
    print(size)
```

`req.download` 和 `client.download` 返回最终文件字节数。
下载要求服务端返回未压缩的完整表示，成功后才原子替换目标文件。
启用续传时，请预留同目录的 `.part` 和 `.part.etag` 文件。
同一 URL 有强 ETag 时，下次调用会发送 Range 和 If-Range，并校验 206 的起止位置、
ETag 和最终长度。服务端返回 200 或没有强 ETag 时从头下载。

客户端和单次请求均可传入 `progress` 和 `cancel`。
回调报告单次传输的网络字节数，总量未知时 `download_total` 或 `upload_total` 为 None。
回调同步执行，应快速返回，避免在回调内再次操作同一个客户端。
令牌副本共享取消状态，新任务请创建新令牌。

## 事件流与逐行 JSON

```mojo
import req


def main() raises:
    with req.stream("GET", "https://example.com/events") as response:
        response.raise_for_status()
        for event in response.iter_sse():
            print(event.event, event.id, event.data)

    with req.stream("GET", "https://example.com/export") as response:
        response.raise_for_status()
        for record in response.iter_json_lines():
            print(record.to_string())
```

SSE 合并多行数据、忽略注释，保留事件 ID 和以毫秒为单位的重试间隔。
数据为 JSON 时可调用 `event.json()`。调用方负责重连。
NDJSON 默认跳过空行，可用 `skip_empty=False` 拒绝空行。
记录解析失败时抛出带行号的 `JSONDecodeError`。两种迭代器都增量解码 UTF-8。

## 边生成边上传

```mojo
import req


def main() raises:
    var source = req.stream("GET", "https://example.com/export")
    source.raise_for_status()
    var body = req.RequestBody.from_stream(source^)
    var response = req.put("https://example.org/import", body=body)
    response.raise_for_status()
    print(response.timings().first_byte)
```

`RequestBody.from_stream(source^)` 接受实现 `SyncByteStream` 的数据源。
每次返回不超过指定大小的非空字节块，结束时返回 None。请求体长度未知，只能发送一次，
作为 multipart 的一部分时也遵循此规则。转发响应流时，源和目标应使用独立客户端。

读取完成或关闭后，`response.timings()` 返回最后一次传输的分阶段耗时，单位为秒。
`dns`、`connect`、`tls` 分别表示解析、建连和 TLS 握手耗时。
`first_byte` 从传输开始算到首字节，`download` 是后续下载耗时，`total` 是传输总耗时。
复用连接时部分建连阶段可能为零。自定义响应的总耗时取自 elapsed，未提供的阶段记为零。

## 认证和本地服务

```mojo
import req
from std.os import getenv


def sign(mut request: req.Request) raises req.HTTPError:
    request.headers.set("Authorization", "Bearer " + getenv("API_TOKEN"))


def main() raises:
    var client = req.Client(
        base_url="https://example.com/",
        auth=req.Auth.custom(req.RequestHook(sign)),
        cert="client.pem", key="client-key.pem", ca_file="ca.pem",
    )
    print(client.get("private").status_code)
```

自定义签名器在每次尝试时收到准备好的请求。可传入 `refresh=req.RequestHook(handler)`，
在收到 401 且请求体可重放时刷新一次，再重新签名。显式 Authorization 优先，跨源重定向不继承签名器。
客户端证书应使用专用客户端，并限制在可信目的地。`cert` 和 `key` 接受 PEM 路径。
底层 libcurl 支持合并 PEM 时可省略 `key`。

`proxy="socks5://localhost:1080"` 在本地解析域名，`socks5h://` 由代理解析。
`unix_socket="/run/service.sock"` 使用绝对路径直连本地套接字，HTTP URL 提供 Host。
这种模式需要省略 `proxy`，保持 `trust_env=False`。

原生传输层从当前 Pixi 环境或系统库路径加载 Brotli 和 Zstandard，按可用能力声明支持的编码。
已有环境可执行 `pixi add libbrotlidec zstd`。缺少对应解码器时仍能读取原始字节。
