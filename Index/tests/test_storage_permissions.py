"""Privacy failures must leave no partial library catalog behind."""
import errno
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import index_storage
import library_catalog_store


class StoragePermissionTests(unittest.TestCase):
    def test_mounted_driver_without_exclusive_rename_uses_safe_fallback(self):
        with tempfile.TemporaryDirectory(dir='/private/tmp') as folder:
            source = Path(folder) / 'staged.sqlite3'
            destination = Path(folder) / 'catalog.sqlite3'
            source.write_bytes(b'staged index')
            with patch.object(index_storage.sys, 'platform', 'darwin'), \
                 patch.object(index_storage.ctypes, 'CDLL') as library, \
                 patch.object(index_storage.ctypes, 'get_errno', return_value=errno.ENOSYS):
                library.return_value.renamex_np.return_value = -1
                destination.write_bytes(b'existing index')
                with self.assertRaises(FileExistsError):
                    index_storage.rename_exclusive(source, destination)
                self.assertEqual(destination.read_bytes(), b'existing index')
                self.assertEqual(source.read_bytes(), b'staged index')

                destination.unlink()
                index_storage.rename_exclusive(source, destination)
                self.assertEqual(destination.read_bytes(), b'staged index')
                self.assertFalse(source.exists())

    def test_library_catalog_accepts_shared_permissions_but_not_symlinks(self):
        with tempfile.TemporaryDirectory(dir='/private/tmp') as folder:
            path = Path(folder) / 'sample.sqlite3'
            path.touch(mode=0o600)
            os.chmod(path, 0o666)
            index_storage.check_catalog_file(path)
            with self.assertRaises(ValueError):
                index_storage.check_private(path)
            link = Path(folder) / "link.sqlite3"
            link.symlink_to(path)
            with self.assertRaises(ValueError):
                index_storage.check_catalog_file(link)

    def test_failed_create_removes_only_temporary_file(self):
        with tempfile.TemporaryDirectory(dir='/private/tmp') as folder:
            root = Path(folder)
            video = root / 'sample.mp4'
            video.write_bytes(b'synthetic')
            with patch.object(index_storage, 'check_catalog_file', side_effect=ValueError('权限不安全')):
                with self.assertRaisesRegex(ValueError, '权限不安全'):
                    library_catalog_store.create_library(root)
            self.assertEqual([p.name for p in root.iterdir()], ['sample.mp4'])
            self.assertEqual(video.read_bytes(), b'synthetic')


if __name__ == '__main__':
    unittest.main()
