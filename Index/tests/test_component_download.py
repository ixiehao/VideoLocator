import hashlib
import io
from pathlib import Path
import sys
import tempfile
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


if __name__ == "__main__":
    unittest.main()
