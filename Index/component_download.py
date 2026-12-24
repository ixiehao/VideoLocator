"""Download pinned components in bounded, resumable HTTPS ranges."""

import concurrent.futures
import hashlib
import http.client
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import urllib.error
import urllib.parse
import urllib.request
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO

from index_storage import private_directory

PART_SIZE = 4 * 1024 * 1024
READ_SIZE = 256 * 1024
WORKERS = 6
ATTEMPTS = 4
TIMEOUT = 25
NETWORK_ERRORS = (urllib.error.URLError, http.client.HTTPException, TimeoutError, ConnectionError)


class DownloadError(ValueError):
    pass


class DownloadStopped(Exception):
    pass


def allowed_url(url):
    parts = urllib.parse.urlsplit(url)
    host = parts.hostname or ""
    return parts.scheme == "https" and not parts.username and not parts.password and (
        host in {"huggingface.co", "files.pythonhosted.org"} or host.endswith(".hf.co")
        or host.endswith(".huggingface.co")
    )


class Redirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if not allowed_url(newurl):
            raise DownloadError("下载重定向超出组件来源范围")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


@dataclass
class SystemResponse:
    status: int
    headers: http.client.HTTPMessage
    body: BinaryIO

    def read(self, size):
        return self.body.read(size)


@contextmanager
def open_system_range(url, headers, size):
    # Apple's curl uses system HTTPS trust even when Python has no CA bundle.
    for _ in range(6):
        if not allowed_url(url):
            raise DownloadError("下载重定向超出组件来源范围")
        with tempfile.TemporaryFile() as errors, subprocess.Popen([
            "/usr/bin/curl", "--disable", "--silent", "--show-error", "--include",
            "--http1.1", "--suppress-connect-headers", "--globoff", "--proto", "=https",
            "--connect-timeout", str(TIMEOUT), "--speed-limit", "1", "--speed-time", str(TIMEOUT),
            "--max-time", str(4 * TIMEOUT), "--max-filesize", str(size),
            *(part for key, value in headers.items() for part in ("--header", f"{key}: {value}")),
            "--url", url,
        ], stdout=subprocess.PIPE, stderr=errors) as process:
            try:
                line = process.stdout.readline()
                match = re.match(rb"HTTP/1\.[01] (\d{3})\b", line)
                if not match:
                    errors.seek(0)
                    detail = errors.read(320).decode("utf-8", "replace").strip()
                    raise http.client.HTTPException(detail or "下载源未返回 HTTP 响应")
                status = int(match[1])
                fields = http.client.parse_headers(process.stdout)
                location = fields.get("Location")
                if status in (301, 302, 303, 307, 308) and location:
                    url = urllib.parse.urljoin(url, location)
                    continue
                if status >= 400:
                    raise urllib.error.HTTPError(url, status, f"HTTP {status}", fields, None)
                yield SystemResponse(status, fields, process.stdout)
                if process.wait():
                    errors.seek(0)
                    detail = errors.read(320).decode("utf-8", "replace").strip()
                    raise http.client.HTTPException(detail or "下载未完成")
                return
            finally:
                if process.poll() is None:
                    process.kill()
    raise DownloadError("组件下载重定向次数过多")


def open_range(url, start, end, attempt):
    if not allowed_url(url):
        raise DownloadError("无效的组件下载地址")
    parts = urllib.parse.urlsplit(url)
    if parts.hostname == "huggingface.co":
        # Each range needs its own CDN redirect. A stale signed redirect can
        # produce an expired URL or a response for a different byte range.
        query = urllib.parse.parse_qsl(parts.query)
        query.extend((("download", "true"), ("vls_range", f"{start}-{end}-{attempt}")))
        url = urllib.parse.urlunsplit(parts._replace(query=urllib.parse.urlencode(query)))
    headers = {"User-Agent": "VideoLocator", "Accept-Encoding": "identity",
               "Range": f"bytes={start}-{end}"}
    if sys.platform == "darwin":
        return open_system_range(url, headers, end - start + 1)
    return urllib.request.build_opener(Redirect()).open(urllib.request.Request(url, headers=headers), timeout=TIMEOUT)


def complete_piece(path, length):
    return path.is_file() and path.stat().st_size == length


def receive_piece(entry, path, start, end, stop):
    temp = path.with_suffix(".part")
    size = entry["bytes"]
    expected = end - start + 1
    for attempt in range(ATTEMPTS):
        if stop.is_set():
            return
        try:
            with open_range(entry["url"], start, end, attempt) as response:
                if response.status == 206:
                    header = response.headers.get("Content-Range", "")
                    match = re.fullmatch(r"bytes (\d+)-(\d+)/(\d+)", header)
                    if not match or tuple(map(int, match.groups())) != (start, end, size):
                        raise http.client.HTTPException("响应的字节范围有误")
                elif response.status != 200 or (start, end) != (0, size - 1):
                    raise http.client.HTTPException("下载源未返回请求的文件分段")
                if response.headers.get("Content-Encoding", "identity").lower() != "identity":
                    raise http.client.HTTPException("下载源返回了意外的内容编码")
                remaining = expected
                with temp.open("wb") as dest:
                    while remaining:
                        if stop.is_set():
                            # Unwind the response before waiting for curl, which
                            # may be blocked writing its remaining body.
                            raise DownloadStopped
                        data = response.read(min(READ_SIZE, remaining))
                        if not data:
                            raise http.client.IncompleteRead(b"", remaining)
                        dest.write(data)
                        remaining -= len(data)
                    if response.read(1):
                        raise http.client.HTTPException("下载分段大于预期")
            temp.replace(path)
            return
        except DownloadStopped:
            return
        except NETWORK_ERRORS as error:
            if isinstance(error, urllib.error.HTTPError) and error.code in (401, 404, 410):
                raise DownloadError(f"{entry['file']} 的来源不可用（HTTP {error.code}）") from None
            if attempt == ATTEMPTS - 1:
                reason = error.reason if isinstance(error, urllib.error.URLError) else error
                detail = str(reason).splitlines()[0] if str(reason) else type(reason).__name__
                raise DownloadError(f"{entry['file']} 第 {start // PART_SIZE + 1} 段下载失败（{detail}）。可重试或离线导入。") from None
            stop.wait(min(6, 2 ** attempt))
        finally:
            temp.unlink(missing_ok=True)


def download_verified(entry, cache, dest, label, progress):
    root = private_directory(cache / entry["sha256"])
    size = entry["bytes"]
    pieces = [
        (root / f"v1-{PART_SIZE}-{offset}.chunk", offset, min(offset + PART_SIZE, size) - 1)
        for offset in range(0, size, PART_SIZE)
    ]
    pending = [(path, start, end) for path, start, end in pieces if not complete_piece(path, end - start + 1)]
    received = size - sum(end - start + 1 for _, start, end in pending)
    if received:
        progress(f"{label} · 续传 {received * 100 // size}%")
    if pending:
        stop = threading.Event()
        workers = min(WORKERS, len(pending))
        pool = concurrent.futures.ThreadPoolExecutor(max_workers=workers)
        try:
            tasks = {pool.submit(receive_piece, entry, path, start, end, stop): end - start + 1
                     for path, start, end in pending}
            for item in concurrent.futures.as_completed(tasks):
                item.result()
                received += tasks[item]
                progress(f"{label} · {received * 100 // size}%")
        finally:
            stop.set()
            pool.shutdown(wait=True, cancel_futures=True)

    digest = hashlib.sha256()
    progress(f"{label} · 校验文件…")
    with dest.open("xb") as output:
        for path, _, _ in pieces:
            with path.open("rb") as source:
                while data := source.read(READ_SIZE):
                    digest.update(data)
                    output.write(data)
    if dest.stat().st_size != size or digest.hexdigest() != entry["sha256"]:
        shutil.rmtree(root)
        raise DownloadError(f"{entry['file']} 未通过 SHA-256 校验。请重新下载。")


def clear_downloads(cache, entries):
    for item in entries:
        root = cache / item["sha256"]
        if root.is_dir() and not root.is_symlink():
            shutil.rmtree(root)
    if cache.is_dir() and not any(cache.iterdir()):
        cache.rmdir()
