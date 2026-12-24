"""Isolated proof of per-library command routing (not an app integration test)."""
from argparse import Namespace
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import embedding_search
from library_catalog_router import LibraryCatalogRouter


class RouterTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='vl-router-', dir='/private/tmp')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        os.chmod(self.root, 0o700)
        self.control = self.root / 'control'
        self.control.mkdir(mode=0o700)
        self.router = LibraryCatalogRouter(self.control)
        self.profile = embedding_search.PROFILE
        embedding_search.PROFILE = self.root / 'no-model'
        self.addCleanup(setattr, embedding_search, 'PROFILE', self.profile)

    def add_library(self, name):
        root = self.root / name
        root.mkdir()
        (root / 'clip.mp4').write_bytes(('synthetic-' + name).encode())
        self.router.route(Namespace(command='scan', folder=str(root), progress=False, model_dir=None))
        entry = next(item for item in self.router.registry.read() if item['root'] == str(root))
        return root, entry['id']

    def browse(self, source=None):
        return self.router.route(Namespace(command='browse', query='', source=source, page=0,
                                           days=0, indexed=False, model_dir=None))

    def test_libraries_are_separate_and_removal_preserves_catalog(self):
        first, a = self.add_library('first')
        second, b = self.add_library('second')
        self.assertNotEqual(a, b)
        page = self.browse(a)
        self.assertEqual(page['videos'][0]['source_id'], a)
        self.assertEqual({row['id'] for row in page['sources']}, {a, b})
        self.router.route(Namespace(command='tag-add', source=a, label='alpha', model_dir=None))
        self.assertEqual(self.router.route(Namespace(command='tag-list', source=a, model_dir=None))['tags'], ['alpha'])
        self.assertEqual(self.router.route(Namespace(command='tag-list', source=b, model_dir=None))['tags'], [])
        self.router.route(Namespace(command='remove-source', source=a, root=str(first)))
        self.assertTrue((first / 'VideoLocator.catalog.sqlite3').exists())
        self.assertTrue((first / 'clip.mp4').exists())
        self.assertEqual([row['id'] for row in self.browse(b)['sources']], [b])

    def test_offline_library_hidden_and_reappears_after_reconnect(self):
        first, a = self.add_library('first')
        second, b = self.add_library('second')
        offline = self.root / 'unmounted'
        first.rename(offline)
        self.assertEqual([row['id'] for row in self.browse(b)['sources']], [b])
        offline.rename(first)
        self.assertEqual({row['id'] for row in self.browse(a)['sources']}, {a,b})

    def test_windows_drive_path_rebinds_for_model_commands(self):
        root, source = self.add_library('随盘')
        catalog = root / 'VideoLocator.catalog.sqlite3'
        self.router.route(Namespace(command='tag-add', source=source, label='随盘标签', model_dir=None))
        with sqlite3.connect(catalog) as db:
            db.execute('UPDATE sources SET root=?', (r'E:\素材\随盘',))

        page = self.browse(source)
        self.assertEqual(page['total'], 1)
        self.assertEqual(page['videos'][0]['folder'], str(root))
        self.assertEqual(self.router.route(Namespace(command='tag-list', source=source, model_dir=None))['tags'], ['随盘标签'])
        with sqlite3.connect(catalog) as db:
            self.assertEqual(db.execute('SELECT root FROM sources').fetchone()[0], str(root))

    def test_resume_accepts_linked_empty_portable_scan_markers(self):
        root, source = self.add_library('usb')
        state = self.root / 'empty-state'
        state.touch()
        needs_scan = root / '.VideoLocator.needs-scan'
        paused = root / '.VideoLocator.scan-paused'
        os.link(state, needs_scan)
        os.link(state, paused)
        self.router.route(Namespace(command='scan', folder=str(root), progress=False, model_dir=None))
        self.assertEqual(self.browse(source)['total'], 1)
        self.assertTrue(state.is_file())
        self.assertFalse(needs_scan.exists())
        self.assertFalse(paused.exists())

    def test_moved_or_readded_library_keeps_its_tags(self):
        first, source = self.add_library('first')
        self.router.route(Namespace(command='tag-add', source=source, label='随盘标签', model_dir=None))
        moved = self.root / 'moved'
        first.rename(moved)
        first.mkdir()
        self.router.route(Namespace(command='scan', folder=str(moved), progress=False, model_dir=None))
        entry = self.router.registry.read()[0]
        self.assertEqual(entry['id'], source)
        self.assertEqual(self.router.route(Namespace(command='tag-list', source=source, model_dir=None))['tags'], ['随盘标签'])
        self.router.route(Namespace(command='remove-source', source=source, root=str(moved)))
        self.router.route(Namespace(command='scan', folder=str(moved), progress=False, model_dir=None))
        restored = self.router.registry.read()[0]['id']
        self.assertEqual(self.router.route(Namespace(command='tag-list', source=restored, model_dir=None))['tags'], ['随盘标签'])

    def test_copy_selected_tags_does_not_touch_source_library(self):
        _, a = self.add_library('first')
        _, b = self.add_library('second')
        for tag in ('one', 'two'):
            self.router.route(Namespace(command='tag-add', source=a, label=tag, model_dir=None))
        result = self.router.route(Namespace(command='tag-copy', source=a, target=b, labels=['two']))
        self.assertEqual((result['copied'], result['skipped']), (1, 0))
        self.assertEqual(self.router.route(Namespace(command='tag-list', source=b, model_dir=None))['tags'], ['two'])
        self.assertEqual(self.router.route(Namespace(command='tag-list', source=a, model_dir=None))['tags'], ['one', 'two'])
        with self.assertRaisesRegex(ValueError, '已变化'):
            self.router.route(Namespace(command='tag-copy', source=a, target=b, labels=['missing']))
        self.assertEqual(self.router.route(Namespace(command='tag-list', source=b, model_dir=None))['tags'], ['two'])

    def test_copy_skips_existing_names_and_preserves_target_marks(self):
        _, a = self.add_library('first')
        target_folder, b = self.add_library('second')
        for source, label, at in ((a, '海边', 1), (a, '海边', 2), (b, '海边', 3)):
            self.router.route(Namespace(command='mark-add', source=source, relative='clip.mp4', time=at,
                                       label=label, asset=None, model_dir=None))
        for tag in ('Straße', '日落'):
            self.router.route(Namespace(command='tag-add', source=a, label=tag, model_dir=None))
        self.router.route(Namespace(command='tag-add', source=b, label='STRASSE', model_dir=None))
        # Leave one destination label only in its portable backup.
        with sqlite3.connect(target_folder / 'VideoLocator.catalog.sqlite3') as db:
            db.execute('DELETE FROM library_tags WHERE name=?', ('STRASSE',))

        copy = Namespace(command='tag-copy', source=a, target=b, labels=[])
        self.assertEqual(self.router.route(copy), {'saved': True, 'copied': 1, 'skipped': 2})
        self.assertEqual(self.router.route(copy), {'saved': True, 'copied': 0, 'skipped': 3})
        self.assertEqual(self.router.route(Namespace(command='tag-list', source=b, model_dir=None))['mark_counts'],
                         {'海边': 1, 'STRASSE': 0, '日落': 0})
        self.assertEqual(self.router.route(Namespace(command='tag-list', source=a, model_dir=None))['mark_counts'],
                         {'海边': 2, 'Straße': 0, '日落': 0})


if __name__ == '__main__':
    unittest.main()
