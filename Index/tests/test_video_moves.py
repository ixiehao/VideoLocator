"""Verify physical moves and recovery of the same file moved outside the app."""

from contextlib import closing
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / 'video_index.py'
APPLEDOUBLE = bytes.fromhex('0005160700020000') + b'\0' * 32


class VideoMoveTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory(prefix='vl-move-', dir='/private/tmp')
        self.addCleanup(root.cleanup)
        self.path = Path(root.name)
        self.origin = self.path / '旧 素材库'
        self.target = self.path / '新 素材库'
        (self.origin / '子目录').mkdir(parents=True)
        self.target.mkdir()
        self.relative = '子目录/-海边.MOV'
        self.file = self.origin / self.relative
        self.file.write_bytes(b'synthetic video data')
        self.command = [sys.executable, '-B', str(SCRIPT), '--test-control', str(self.path / 'control')]
        self.cli('init')
        self.cli('scan', self.origin)
        self.cli('scan', self.target)
        roots = {folder['root']: folder['id'] for folder in self.cli('browse')['sources']}
        self.source, self.destination = roots[str(self.origin)], roots[str(self.target)]
        self.asset = self.cli('browse', '--source', self.source)['videos'][0]['asset_id']
        current = self.cli('mark-add', self.source, self.relative, 7.5, '海边')
        self.mark = self.cli('browse', '--source', self.source)['videos'][0]['manual_marks'][0]
        self.assertEqual({key: self.mark[key] for key in ('id', 'time', 'label')},
                         {'id': current['id'], 'time': 7.5, 'label': '海边'})
        self.cli('tag-add', self.source, '无关标签')

    def cli(self, *args, ok=True):
        result = subprocess.run([*self.command, *map(str, args)], capture_output=True, text=True, timeout=16)
        if ok:
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)
        self.assertNotEqual(result.returncode, 0)
        return result.stderr

    def move(self, *, ok=True):
        return self.cli('move-video', self.source, self.asset, self.destination, '--', self.relative, ok=ok)

    def assert_mark_migrated(self):
        self.assertEqual(self.cli('browse', '--source', self.source)['total'], 0)
        target = self.cli('browse', '--source', self.destination)
        self.assertEqual(target['total'], 1)
        self.assertEqual(target['videos'][0]['manual_marks'], [self.mark])
        self.assertEqual(self.cli('tag-list', self.destination)['tags'], ['海边'])
        self.assertEqual(self.cli('mark-search', '--source', self.destination, '海边')['total'], 1)

    def test_explicit_move_retains_index_and_marks_for_the_destination(self):
        with closing(sqlite3.connect(self.origin / 'VideoLocator.catalog.sqlite3')) as db, db:
            source, digest = db.execute('SELECT l.source_id,a.sha256 FROM locations l JOIN assets a ON a.id=l.asset_id').fetchone()
            favorite = '\x1fvideolocator.favorite'
            db.execute('INSERT INTO library_marks VALUES (?,?,?,0,?,?,0)',
                       (source, 'videolocator-favorite-' + digest, self.asset, favorite, self.mark['updated_ns'] + 1))
            db.execute('INSERT INTO visual_assets VALUES (?,?,?)', (self.asset, 'apple-vision-scenes-v2', 10))
            frame = db.execute('INSERT INTO visual_frames(asset_id,time) VALUES (?,?)', (self.asset, 7.5)).lastrowid
            db.execute('INSERT INTO visual_labels VALUES (?,?,?)', (frame, 'ocean', 0.95))
            db.execute('INSERT INTO embedding_assets VALUES (?,?,?)', ('test-model', self.asset, 10))
            db.execute('INSERT INTO embedding_frames VALUES (?,?,?,?)', ('test-model', self.asset, 7.5, b'vector'))
        old_inode = self.file.stat().st_ino
        metadata = self.file.with_name('._' + self.file.name)
        metadata.write_bytes(APPLEDOUBLE)
        result = self.move()
        self.assertEqual(result, {'relativePath': self.file.name, 'warning': None})
        self.assertFalse(self.file.exists())
        self.assertEqual((self.target / self.file.name).stat().st_ino, old_inode)
        self.assertFalse(metadata.exists())
        self.assertEqual((self.target / metadata.name).read_bytes(), APPLEDOUBLE)
        self.assert_mark_migrated()
        self.assertTrue(self.cli('browse', '--source', self.destination)['videos'][0]['favorite'])
        with closing(sqlite3.connect(self.target / 'VideoLocator.catalog.sqlite3')) as db:
            self.assertEqual(db.execute('SELECT label,score FROM visual_labels').fetchall(), [('ocean', 0.95)])
            self.assertEqual(db.execute('SELECT embedding FROM embedding_frames').fetchall(), [(b'vector',)])
        with closing(sqlite3.connect(self.target / 'VideoLocator.sqlite3')) as db:
            self.assertCountEqual(db.execute('SELECT label FROM library_marks WHERE deleted=0').fetchall(),
                                  [('海边',), (favorite,)])

    def test_existing_destination_is_untouched(self):
        destination = self.target / self.file.name
        destination.write_bytes(b'keep this file')
        self.assertIn('同名文件', self.move(ok=False))
        self.assertEqual(destination.read_bytes(), b'keep this file')
        self.assertEqual(self.file.read_bytes(), b'synthetic video data')
        self.assertEqual(self.cli('browse', '--source', self.source)['total'], 1)
        self.assertEqual(self.cli('tag-list', self.destination)['tags'], [])

    def test_failed_destination_index_puts_the_file_back(self):
        with closing(sqlite3.connect(self.target / 'VideoLocator.catalog.sqlite3')) as db, db:
            db.execute("""CREATE TRIGGER blocked_insert BEFORE INSERT ON locations
                BEGIN SELECT RAISE(ABORT, 'fixture refused the destination index'); END""")
        self.assertIn('fixture refused', self.move(ok=False))
        self.assertFalse((self.target / self.file.name).exists())
        self.assertEqual(self.file.read_bytes(), b'synthetic video data')
        self.assertEqual(self.cli('browse', '--source', self.source)['videos'][0]['manual_marks'], [self.mark])

    def test_finder_rescan_relinks_only_the_moved_file(self):
        renamed = self.target / '新的名称.mov'
        shutil.copy2(self.file, renamed)
        self.assertEqual(self.cli('scan', self.target)['relinked'], 0)
        self.assertEqual(self.cli('tag-list', self.destination)['tags'], [])
        self.assertEqual(self.cli('browse', '--source', self.source)['total'], 1)
        renamed.unlink()
        self.file.rename(renamed)
        self.assertEqual(self.cli('scan', self.target)['relinked'], 1)
        self.assert_mark_migrated()
        self.assertEqual(self.cli('scan', self.target)['relinked'], 0)

    def test_cleanup_only_removes_companion_index_rows(self):
        stale = self.file.with_name('._' + self.file.name)
        stale.write_bytes(APPLEDOUBLE)
        regular = self.file.with_name('._a real video.mov')
        regular.write_bytes(b'regular contents outside the AppleDouble signature')
        catalog = self.origin / 'VideoLocator.catalog.sqlite3'
        relative = stale.relative_to(self.origin).as_posix()
        with closing(sqlite3.connect(catalog)) as db, db:
            db.execute('''INSERT INTO locations SELECT source_id,?,?,asset_id,device,inode,modified_ns,changed_ns,last_state
                        FROM locations WHERE relative_path=?''', (relative, relative, self.relative))
        self.assertEqual(self.cli('clean-sidecar-rows'), {'removedRows': 1, 'skippedLibraries': 0})
        self.cli('scan', self.origin)
        rows = {video['relative_path'] for video in self.cli('browse', '--source', self.source)['videos']}
        self.assertEqual(rows, {self.relative, regular.relative_to(self.origin).as_posix()})
        self.assertEqual(stale.read_bytes(), APPLEDOUBLE)
        self.assertEqual(self.cli('clean-sidecar-rows')['removedRows'], 0)
