"""Synthetic tests for portable library discovery and registry safety."""
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from library_registry import LibraryRegistry


class RegistryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='vl-registry-', dir='/private/tmp')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        os.chmod(self.root, 0o700)
        self.registry = LibraryRegistry(self.root)
        self.identity = str(uuid.uuid4())

    def folder(self, name):
        result = self.root / name
        result.mkdir()
        return result

    def test_private_registry_contains_only_locations_and_identity(self):
        source = self.folder('library')
        entry = self.registry.register(source, self.identity)
        self.assertEqual(self.registry.register(source, self.identity), entry)
        self.assertEqual(self.registry.read(), [entry])
        self.assertEqual(self.registry.path.stat().st_mode & 0o777, 0o600)
        data = json.loads(self.registry.path.read_text())
        self.assertEqual(set(data['libraries'][0]), {'id', 'root', 'library_id'})

    def test_renamed_library_reuses_id_and_offline_entry_is_preserved(self):
        source = self.folder('old')
        entry = self.registry.register(source, self.identity)
        moved = self.root / 'new'
        source.rename(moved)
        self.assertEqual(self.registry.read()[0]['root'], str(source))
        changed = self.registry.register(moved, self.identity)
        self.assertEqual(changed['id'], entry['id'])
        self.assertEqual(changed['root'], str(moved))

    def test_duplicate_or_substituted_identity_fails_closed(self):
        source = self.folder('original')
        other = self.folder('copy')
        entry = self.registry.register(source, self.identity)
        with self.assertRaisesRegex(ValueError, '无法安全判断'):
            self.registry.register(other, self.identity)
        with self.assertRaisesRegex(ValueError, '身份已变化'):
            self.registry.register(source, str(uuid.uuid4()))
        self.assertEqual(self.registry.read(), [entry])

    def test_removal_only_changes_registry(self):
        source = self.folder('original')
        original = source / 'video.mp4'
        original.write_bytes(b'synthetic')
        entry = self.registry.register(source, self.identity)
        self.registry.remove(entry['id'])
        self.assertEqual(self.registry.read(), [])
        self.assertEqual(original.read_bytes(), b'synthetic')


if __name__ == '__main__':
    unittest.main()
