"""Isolated, non-destructive tests for staging per-library catalogs."""
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import library_catalog_migration as migration
import library_catalog_store as store

SCRIPT = Path(__file__).resolve().parents[1] / 'video_index.py'


class CatalogMigrationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='vl-migration-', dir='/private/tmp')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        os.chmod(self.root, 0o700)
        self.db = self.root / 'legacy.sqlite3'
        self.cli('init')

    def cli(self, *args, db=None):
        result = subprocess.run([sys.executable, '-B', str(SCRIPT), '--db', str(db or self.db),
                                 *map(str,args)], check=True, capture_output=True, text=True)
        return json.loads(result.stdout)

    def library(self, name, label):
        root = self.root / name
        root.mkdir()
        (root / 'clip.mp4').write_bytes(('isolated-' + name).encode() * 10)
        self.cli('scan',root)
        source = next(s['id'] for s in self.cli('browse')['sources'] if s['root'] == str(root))
        self.cli('mark-add','--',source,'clip.mp4','2.5',label)
        self.cli('tag-add','--',source,'unused-' + label)
        return root, source

    def test_stages_scoped_data_and_leaves_original_untouched(self):
        first, a = self.library('first', 'alpha')
        second, b = self.library('second', 'bravo')
        self.assertNotEqual(a,b)
        with sqlite3.connect(self.db) as db:
            asset_a=db.execute('SELECT asset_id FROM locations WHERE source_id=?',(a,)).fetchone()[0]
            asset_b=db.execute('SELECT asset_id FROM locations WHERE source_id=?',(b,)).fetchone()[0]
            db.executemany('INSERT INTO visual_assets VALUES (?,?,?)',[(asset_a,'test-vision',8),(asset_b,'test-vision',9)])
            db.executemany('INSERT INTO visual_frames VALUES (?,?,?)',[(101,asset_a,2),(102,asset_b,3)])
            db.executemany('INSERT INTO visual_labels VALUES (?,?,?)',[(101,'alpha-scene',0.9),(102,'bravo-scene',0.8)])
            db.executemany('INSERT INTO embedding_assets VALUES (?,?,?)',[('test',asset_a,8),('test',asset_b,9)])
            db.executemany('INSERT INTO embedding_frames VALUES (?,?,?,?)',[('test',asset_a,2,b'alpha-vector'),('test',asset_b,3,b'bravo-vector')])
            db.execute('INSERT INTO action_assets VALUES (?,?,?,?)',('test','key',asset_a,8))
            db.execute('INSERT INTO action_windows VALUES (?,?,?,?,?)',('test','key',asset_a,2,'uncertain'))
        before=hashlib.sha256(self.db.read_bytes()).digest()
        result=migration.stage_library(self.db,a)
        catalog=Path(result['catalog'])
        self.assertEqual(catalog,first/migration.CATALOG_FILENAME)
        self.assertEqual(hashlib.sha256(self.db.read_bytes()).digest(),before)
        with sqlite3.connect(catalog) as db:
            self.assertEqual(db.execute('PRAGMA integrity_check').fetchone()[0], 'ok')
            self.assertEqual(db.execute('SELECT root FROM sources').fetchall(), [(str(first),)])
            self.assertEqual({r[0] for r in db.execute('SELECT name FROM library_tags WHERE deleted=0')},
                             {'alpha','unused-alpha'})
            self.assertEqual(db.execute('SELECT label,time FROM library_marks WHERE deleted=0').fetchall(), [('alpha',2.5)])
            self.assertEqual(db.execute('SELECT label FROM visual_labels').fetchall(), [('alpha-scene',)])
            self.assertEqual(db.execute('SELECT embedding FROM embedding_frames').fetchall(), [(b'alpha-vector',)])
            self.assertEqual(db.execute('SELECT status FROM action_windows').fetchall(), [('uncertain',)])
        self.assertEqual(self.cli('browse',db=catalog)['total'],1)
        self.assertFalse((second/migration.CATALOG_FILENAME).exists())

    def test_unavailable_source_does_not_create_catalog(self):
        root, source=self.library('offline','keep')
        moved=self.root/'unmounted'; root.rename(moved)
        before=hashlib.sha256(self.db.read_bytes()).digest()
        with self.assertRaisesRegex(ValueError,'不可用'):
            migration.stage_library(self.db,source)
        self.assertEqual(hashlib.sha256(self.db.read_bytes()).digest(),before)
        self.assertFalse((moved/migration.CATALOG_FILENAME).exists())

    def test_detects_value_changes_even_when_row_counts_match(self):
        root, source = self.library('mismatch', 'keep')
        catalog = Path(migration.stage_library(self.db, source)['catalog'])
        with sqlite3.connect(self.db) as original, sqlite3.connect(catalog) as copy:
            identity = original.execute('SELECT library_id FROM library_sources WHERE source_id=?', (source,)).fetchone()[0]
            migration._verify_copy(original, copy, source, identity)
            copy.execute("UPDATE library_marks SET label='wrong' WHERE source_id=?", (source,))
            copy.commit()
            with self.assertRaisesRegex(ValueError, '内容不一致'):
                migration._verify_copy(original, copy, source, identity)

    def test_detects_tampered_embedding_bytes(self):
        root, source = self.library('embedding', 'keep')
        with sqlite3.connect(self.db) as original:
            asset = original.execute('SELECT asset_id FROM locations WHERE source_id=?', (source,)).fetchone()[0]
            original.execute('INSERT INTO embedding_assets VALUES (?,?,?)', ('test',asset,1))
            original.execute('INSERT INTO embedding_frames VALUES (?,?,?,?)', ('test',asset,1,b'original'))
        catalog = Path(migration.stage_library(self.db, source)['catalog'])
        with sqlite3.connect(self.db) as original, sqlite3.connect(catalog) as copy:
            identity = original.execute('SELECT library_id FROM library_sources WHERE source_id=?', (source,)).fetchone()[0]
            copy.execute('UPDATE embedding_frames SET embedding=?', (b'modified',))
            copy.commit()
            with self.assertRaisesRegex(ValueError, 'embedding_frames'):
                migration._verify_copy(original, copy, source, identity)

    def test_interrupted_batch_can_resume_without_overwriting(self):
        first, a = self.library('batch-first', 'alpha')
        second, b = self.library('batch-second', 'bravo')
        offline = self.root / 'offline-second'
        second.rename(offline)
        before = hashlib.sha256(self.db.read_bytes()).digest()
        with self.assertRaisesRegex(ValueError, '不可用'):
            migration.stage_all(self.db)
        staged = first / migration.CATALOG_FILENAME
        saved = hashlib.sha256(staged.read_bytes()).digest()
        self.assertEqual(hashlib.sha256(self.db.read_bytes()).digest(), before)
        offline.rename(second)
        result = migration.stage_all(self.db)
        self.assertEqual({item['source_id'] for item in result}, {a,b})
        self.assertEqual(hashlib.sha256(staged.read_bytes()).digest(), saved)
        self.assertEqual(hashlib.sha256(self.db.read_bytes()).digest(), before)

    def test_batch_refuses_stale_copy(self):
        root, source = self.library('batch-stale', 'keep')
        catalog = Path(migration.stage_library(self.db, source)['catalog'])
        with sqlite3.connect(catalog) as copy:
            copy.execute("UPDATE library_marks SET label='different'")
        before = hashlib.sha256(self.db.read_bytes()).digest()
        with self.assertRaisesRegex(ValueError, '内容不一致'):
            migration.stage_all(self.db)
        self.assertEqual(hashlib.sha256(self.db.read_bytes()).digest(), before)

    def test_orphaned_data_blocks_batch_before_creating_copies(self):
        root, source = self.library('orphan', 'keep')
        with sqlite3.connect(self.db) as original:
            original.execute('INSERT INTO assets(sha256,size_bytes) VALUES (?,?)', ('f' * 64, 1))
        with self.assertRaisesRegex(ValueError, '无法关联'):
            migration.stage_all(self.db)
        self.assertFalse((root / migration.CATALOG_FILENAME).exists())

    def test_moved_library_opens_after_identity_checked_relocation(self):
        root, source = self.library('move-original', 'keep')
        result = migration.stage_library(self.db, source)
        self.assertEqual(store.open_library(root, result['library_id'])[1], source)
        moved = self.root / 'move-destination'
        root.rename(moved)
        with self.assertRaisesRegex(ValueError, '位置已变化'):
            store.open_library(moved, result['library_id'])
        self.assertEqual(store.relocate_library(moved, result['library_id'])[1], source)
        self.assertEqual(store.open_library(moved, result['library_id'])[1], source)
        page = self.cli('browse', db=moved / migration.CATALOG_FILENAME)
        self.assertEqual(page['total'], 1)
        self.assertEqual(page['sources'][0]['root'], str(moved))

    def test_new_library_catalog_stays_with_video_and_accepts_marks(self):
        root = self.root / 'new-library'
        root.mkdir()
        (root / 'clip.mp4').write_bytes(b'synthetic-new-library')
        catalog, source, identity = store.create_library(root)
        self.assertEqual(catalog.parent, root)
        self.assertEqual(catalog.stat().st_mode & 0o777, 0o600)
        self.assertEqual(store.open_library(root, identity)[1], source)
        self.cli('scan', root, db=catalog)
        self.cli('mark-add', '--', source, 'clip.mp4', '2.5', '示例', db=catalog)
        self.assertEqual(self.cli('tag-list', source, db=catalog)['tags'], ['示例'])
        before = catalog.read_bytes()
        with self.assertRaisesRegex(ValueError, '不能覆盖'):
            store.create_library(root)
        self.assertEqual(catalog.read_bytes(), before)

    def test_relocation_does_not_guess_if_old_folder_exists(self):
        root, source = self.library('copy-original', 'keep')
        result = migration.stage_library(self.db, source)
        import shutil
        copied = self.root / 'copy-destination'
        shutil.copytree(root, copied)
        with self.assertRaisesRegex(ValueError, '无法区分移动和复制'):
            store.relocate_library(copied, result['library_id'])
        self.assertEqual(store.open_library(root, result['library_id'])[1], source)

    def test_existing_catalog_is_never_overwritten(self):
        root, source=self.library('existing','keep')
        target=root/migration.CATALOG_FILENAME; target.write_bytes(b'keep original')
        with self.assertRaisesRegex(ValueError,'已有目标索引'):
            migration.stage_library(self.db,source)
        self.assertEqual(target.read_bytes(),b'keep original')

    def test_unassigned_legacy_tag_blocks_migration(self):
        root, source=self.library('legacy','keep')
        with sqlite3.connect(self.db) as db:
            db.execute('INSERT INTO manual_tags VALUES (?)',('unassigned',))
        with self.assertRaisesRegex(ValueError,'未关联素材库'):
            migration.stage_library(self.db,source)
        self.assertFalse((root/migration.CATALOG_FILENAME).exists())


if __name__ == '__main__':
    unittest.main()
