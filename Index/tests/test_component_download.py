import hashlib
import io
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch
from urllib.error import URLError

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import component_download as downloader


class Response(io.BytesIO):
    status = 206

    def __init__(self, data, start, end, size):
        super().__init__(data)
        self.headers = {"Content-Range": f"bytes {start}-{end}/{size}"}


class CurlProcess:
    def __init__(self, raw, exit_code=0):
        self.stdout = io.BytesIO(raw)
        self.exit_code = exit_code

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.stdout.close()

    def wait(self):
        return self.exit_code

    def poll(self):
        return self.exit_code


class ComponentDownloadTests(unittest.TestCase):
    data = b"abcdefghij"

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.cache = Path(scratch.name)
        self.output = self.cache / "verified"
        self.entry = {"file": "weights.onnx", "url": "https://huggingface.co/pinned",
                      "bytes": len(self.data), "sha256": hashlib.sha256(self.data).hexdigest()}
        self.calls = []
        self.messages = []

    def response(self, url, start, end, attempt):
        self.calls.append((start, end, attempt))
        return Response(self.data[start:end + 1], start, end, len(self.data))

    def download(self, open_range):
        with patch.object(downloader, "private_directory", self.make_directory), \
                patch.object(downloader, "PART_SIZE", 4), patch.object(downloader, "WORKERS", 1), \
                patch.object(downloader, "ATTEMPTS", 2), patch.object(downloader, "open_range", open_range):
            downloader.download_verified(self.entry, self.cache, self.output, "下载", self.messages.append)

    @staticmethod
    def make_directory(path):
        path.mkdir(exist_ok=True)
        return path

    def test_timeout_retries_only_failed_range(self):
        def timeout_once(url, start, end, attempt):
            if start == 4 and attempt == 0:
                self.calls.append((start, end, attempt))
                raise URLError(TimeoutError())
            return self.response(url, start, end, attempt)

        self.download(timeout_once)
        self.assertEqual(self.output.read_bytes(), self.data)
        self.assertEqual(self.calls, [(0, 3, 0), (4, 7, 0), (4, 7, 1), (8, 9, 0)])

    def test_failed_install_preserves_good_ranges_for_next_invocation(self):
        def wrong_range(url, start, end, attempt):
            if start == 4:
                return Response(b"1234", 0, 3, len(self.data))
            return self.response(url, start, end, attempt)

        with self.assertRaisesRegex(downloader.DownloadError, "字节范围"):
            self.download(wrong_range)
        self.assertFalse(self.output.exists())
        self.calls.clear()
        self.download(self.response)
        self.assertNotIn((0, 3, 0), self.calls)
        self.assertTrue(any("续传" in progress for progress in self.messages))
        self.assertEqual(self.output.read_bytes(), self.data)

    def test_corrupt_bytes_never_pass_final_hash(self):
        def wrong_bytes(url, start, end, attempt):
            return Response(b"x" * (end - start + 1), start, end, len(self.data))

        with self.assertRaisesRegex(downloader.DownloadError, "SHA-256"):
            self.download(wrong_bytes)
        self.assertFalse((self.cache / self.entry["sha256"]).exists())

    def test_truncated_response_does_not_commit_a_range(self):
        def short_response(url, start, end, attempt):
            if start == 0 and attempt == 0:
                self.calls.append((start, end, attempt))
                return Response(self.data[:1], start, end, len(self.data))
            return self.response(url, start, end, attempt)

        self.download(short_response)
        self.assertEqual(self.output.read_bytes(), self.data)
        self.assertEqual(self.calls[:2], [(0, 3, 0), (0, 3, 1)])

    def test_redirect_rejects_non_component_origins(self):
        self.assertTrue(downloader.allowed_url("https://us.aws.cdn.hf.co/path"))
        self.assertFalse(downloader.allowed_url("https://hf.co.example.invalid/path"))
        self.assertFalse(downloader.allowed_url("http://huggingface.co/path"))

    def test_system_curl_follows_only_approved_redirects(self):
        url = "https://huggingface.co/pinned"
        cdn = "https://us.aws.cdn.hf.co/weights"
        redirect = CurlProcess(f"HTTP/1.1 302 Found\r\nLocation: {cdn}\r\n\r\n".encode())
        response = CurlProcess(b"HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-3/10\r\n\r\nabcd")
        with patch.object(downloader.subprocess, "Popen", side_effect=[redirect, response]) as launch:
            with downloader.open_system_range(url, {"Range": "bytes=0-3"}, 4) as result:
                self.assertEqual(result.status, 206)
                self.assertEqual(result.headers["Content-Range"], "bytes 0-3/10")
                self.assertEqual(result.read(4), b"abcd")
            commands = [call.args[0] for call in launch.call_args_list]
            self.assertEqual([command[-1] for command in commands], [url, cdn])
            self.assertEqual(commands[0][:2], ["/usr/bin/curl", "--disable"])

        redirect = CurlProcess(b"HTTP/1.1 302 Found\r\nLocation: https://example.invalid/\r\n\r\n")
        with patch.object(downloader.subprocess, "Popen", return_value=redirect) as launch:
            with self.assertRaisesRegex(downloader.DownloadError, "来源范围"):
                with downloader.open_system_range(url, {}, 4):
                    self.fail("A rejected redirect must not expose a response")
            launch.assert_called_once()

    def test_system_curl_failure_does_not_publish_range(self):
        response = CurlProcess(b"HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-3/10\r\n\r\nabcd",
                               exit_code=18)
        chunk = self.cache / "test.chunk"
        with patch.object(downloader.sys, "platform", "darwin"), \
                patch.object(downloader.subprocess, "Popen", return_value=response), \
                patch.object(downloader, "ATTEMPTS", 1):
            with self.assertRaisesRegex(downloader.DownloadError, "下载未完成"):
                downloader.receive_piece(self.entry, chunk, 0, 3, threading.Event())
        self.assertFalse(chunk.exists())
        self.assertFalse(chunk.with_suffix(".part").exists())

    def test_cancellation_unwinds_system_curl_before_waiting(self):
        stop = threading.Event()
        response = CurlProcess(b"HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-3/10\r\n\r\nabcd")

        def cancel_after_launch(*_, **__):
            stop.set()
            return response

        chunk = self.cache / "test.chunk"
        with patch.object(downloader.sys, "platform", "darwin"), \
                patch.object(downloader.subprocess, "Popen", side_effect=cancel_after_launch), \
                patch.object(response, "poll", return_value=None), \
                patch.object(response, "kill", create=True) as kill, \
                patch.object(response, "wait") as wait:
            downloader.receive_piece(self.entry, chunk, 0, 3, stop)
        wait.assert_not_called()
        kill.assert_called_once()
        self.assertFalse(chunk.exists())
        self.assertFalse(chunk.with_suffix(".part").exists())


if __name__ == "__main__":
    unittest.main()
