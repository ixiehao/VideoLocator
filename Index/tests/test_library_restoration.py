"""Regression coverage for removal and recovery using disposable local fixtures."""

import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
import uuid


SCRIPT = Path(__file__).resolve().parents[1] / 'video_index.py'


class LibraryRestorationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='vl-restore-', dir='/private/tmp')
        self.root = Path(self.temp.name)
        os.chmod(self.root, 0o700)
        self.db = self.root / 'catalog.sqlite3'
        self.run_cli('init')

    def tearDown(self):
        self.temp.cleanup()

    def run_cli(self, *args, success=True):
        process = subprocess.run([sys.executable, '-B', str(SCRIPT), '--db', str(self.db),
                                  *map(str,args)], capture_output=True, text=True)
        if success:
            self.assertEqual(process.returncode, 0, process.stderr)
            return json.loads(process.stdout)
        self.assertNotEqual(process.returncode, 0)
        return process.stderr

    def folder(self, name, with_video=True):
        folder = self.root / name
        folder.mkdir()
        if with_video:
            (folder / 'nested').mkdir()
            (folder / 'nested' / 'clip.mp4').write_bytes(b'isolated video fixture ' + bytes(range(256)))
        self.run_cli('scan', folder)
        return folder

    def source(self, folder):
        page = self.run_cli('browse')
        return next(source['id'] for source in page['sources'] if source['root'] == str(folder))

    def asset(self, folder):
        page = self.run_cli('browse', '--source', self.source(folder))
        return page['videos'][0]['asset_id']

    def remove(self, folder):
        self.run_cli('remove-source', self.source(folder), '--', folder)

    def test_remove_readd_preserves_used_unused_tags_and_frame(self):
        folder = self.folder('first')
        video = folder / 'nested' / 'clip.mp4'
        before = hashlib.sha256(video.read_bytes()).digest()
        source = self.source(folder)
        self.run_cli('tag-add', '--', source, 'unused')
        self.run_cli('mark-add', '--', source, 'nested/clip.mp4', '12.345', 'sunrise')
        self.remove(folder)
        self.assertEqual(self.run_cli('browse')['sources'], [])
        self.run_cli('scan', folder)
        source, asset = self.source(folder), self.asset(folder)
        self.assertEqual(set(self.run_cli('tag-list', source)['tags']), {'unused', 'sunrise'})
        marks = self.run_cli('mark-list', source, asset)['marks']
        self.assertEqual([(m['label'],m['time']) for m in marks], [('sunrise',12.345)])
        self.assertEqual(hashlib.sha256(video.read_bytes()).digest(), before)

    def test_plain_scan_avoids_empty_subfolder_backups_and_restores_root_marks_later(self):
        folder = self.folder('late-restore')
        video = folder / 'nested' / 'clip.mp4'
        side = video.parent / 'VideoLocator.sqlite3'
        self.assertFalse(side.exists())
        source = self.source(folder)
        self.run_cli('mark-add', '--', source, 'nested/clip.mp4', 7, '海岸')
        self.assertTrue(side.is_file())

        # Only the root copy travels with this library; the video arrives later.
        incoming = self.root / 'incoming'
        incoming.mkdir()
        (folder / 'VideoLocator.sqlite3').rename(incoming / 'VideoLocator.sqlite3')
        self.db = self.root / 'restored.sqlite3'
        self.run_cli('init')
        self.run_cli('scan', incoming)
        self.run_cli('scan', incoming)
        renamed = incoming / 'new place' / 'renamed.mp4'
        renamed.parent.mkdir()
        video.rename(renamed)
        result = self.run_cli('scan', incoming)
        self.assertEqual(result['indexed'], 1)
        self.assertEqual(self.run_cli('scan', incoming)['reused'], 1)
        marks = self.run_cli('mark-list', self.source(incoming), self.asset(incoming))['marks']
        self.assertEqual([(mark['label'], mark['time']) for mark in marks], [('海岸', 7)])
        self.assertTrue((renamed.parent / 'VideoLocator.sqlite3').is_file())

    def test_renamed_and_deleted_marks_do_not_reappear(self):
        folder = self.folder('rename')
        source, asset = self.source(folder), self.asset(folder)
        self.run_cli('mark-add', '--', source, 'nested/clip.mp4', 10, 'old')
        self.run_cli('mark-add', '--', source, 'nested/clip.mp4', 20, 'remove me')
        self.run_cli('tag-rename', '--', source, 'old', 'new')
        removed = next(m['id'] for m in self.run_cli('mark-list', source, asset)['marks'] if m['label']=='remove me')
        self.run_cli('mark-delete', '--', source, 'nested/clip.mp4', removed)
        self.run_cli('tag-delete', '--', source, 'remove me')
        self.remove(folder); self.run_cli('scan', folder)
        source, asset = self.source(folder), self.asset(folder)
        self.assertEqual(self.run_cli('tag-list', source)['tags'], ['new'])
        self.assertEqual([(m['label'],m['time']) for m in self.run_cli('mark-list',source,asset)['marks']], [('new',10)])

    def test_identical_video_in_separate_libraries_stays_isolated(self):
        first = self.folder('first'); second = self.folder('second')
        a, b = self.source(first), self.source(second)
        self.run_cli('mark-add', '--', a, 'nested/clip.mp4', 5, 'only first')
        self.assertEqual(self.run_cli('tag-list',b)['tags'], [])
        self.assertEqual(self.run_cli('mark-list',b,self.asset(second))['marks'], [])
        self.run_cli('tag-copy',a,b,'--','only first')
        self.assertEqual(self.run_cli('tag-list',b)['tags'], ['only first'])
        self.assertEqual(self.run_cli('mark-list',b,self.asset(second))['marks'], [])
        self.remove(first); self.run_cli('scan',first)
        self.assertEqual(len(self.run_cli('mark-list',self.source(first),self.asset(first))['marks']),1)
        self.assertEqual(self.run_cli('mark-list',b,self.asset(second))['marks'], [])

    def test_result_marks_are_scoped_and_reflect_edits(self):
        first = self.folder('first'); second = self.folder('second')
        a, b = self.source(first), self.source(second)
        self.run_cli('mark-add', '--', a, 'nested/clip.mp4', 5, '海边')
        self.run_cli('mark-add', '--', a, 'nested/clip.mp4', 12, '海边')
        self.run_cli('mark-add', '--', b, 'nested/clip.mp4', 8, '森林')
        rows = {row['source_id']: row for row in self.run_cli('browse')['videos']}
        self.assertEqual([(m['label'], m['time']) for m in rows[a]['manual_marks']], [('海边', 5), ('海边', 12)])
        self.assertEqual([(m['label'], m['time']) for m in rows[b]['manual_marks']], [('森林', 8)])
        hit = self.run_cli('mark-search', '--source', a, '--', '海边')['videos'][0]
        self.assertEqual(len(hit['manual_marks']), 2)
        self.run_cli('tag-rename', '--', a, '海边', '海岸')
        self.assertEqual([m['label'] for m in self.run_cli('browse', '--source', a)['videos'][0]['manual_marks']], ['海岸', '海岸'])

    def test_case_insensitive_tags_reuse_existing_spelling_and_survive_restore(self):
        first=self.folder('case-first'); second=self.folder('case-second')
        a,b=self.source(first),self.source(second)
        self.run_cli('tag-add','--',a,'Car')
        self.run_cli('mark-add','--',a,'nested/clip.mp4',3,'car')
        self.assertEqual(self.run_cli('tag-list',a)['tags'],['Car'])
        self.assertEqual(self.run_cli('mark-list',a,self.asset(first))['marks'][0]['label'],'Car')
        self.run_cli('tag-add','--',b,'CAR')
        result=self.run_cli('tag-copy',a,b)
        self.assertEqual(result['copied'],0)
        self.assertEqual(self.run_cli('tag-list',b)['tags'],['CAR'])
        self.run_cli('tag-rename','--',a,'Car','CAR')
        self.assertEqual(self.run_cli('tag-list',a)['tags'],['CAR'])
        self.remove(first); self.run_cli('scan',first)
        a=self.source(first)
        self.assertEqual(self.run_cli('tag-list',a)['tags'],['CAR'])
        self.assertEqual(self.run_cli('mark-list',a,self.asset(first))['marks'][0]['label'],'CAR')

    def test_missing_disk_blocks_removal_and_keeps_records(self):
        folder = self.folder('offline'); source = self.source(folder)
        self.run_cli('mark-add', '--', source, 'nested/clip.mp4', 5, 'keep')
        offline = self.root / 'unmounted'; folder.rename(offline)
        error = self.run_cli('remove-source',source,'--',folder,success=False)
        self.assertIn('无法备份',error)
        self.assertEqual(self.run_cli('browse')['sources'], [])
        with sqlite3.connect(self.db) as db:
            self.assertEqual(db.execute('SELECT id FROM sources WHERE root=?',(str(folder),)).fetchone()[0],source)
        offline.rename(folder); self.remove(folder); self.run_cli('scan',folder)
        self.assertEqual(self.run_cli('tag-list',self.source(folder))['tags'], ['keep'])

    def test_empty_library_retains_standalone_tags(self):
        folder=self.folder('empty',with_video=False); source=self.source(folder)
        self.run_cli('tag-add','--',source,'standalone')
        self.remove(folder); self.run_cli('scan',folder)
        self.assertEqual(self.run_cli('tag-list',self.source(folder))['tags'], ['standalone'])

    def test_root_backup_restores_marks_if_video_sidecar_is_missing(self):
        folder=self.folder('backup'); source=self.source(folder)
        self.run_cli('mark-add','--',source,'nested/clip.mp4',4.25,'root backup')
        self.remove(folder)
        (folder/'nested'/'VideoLocator.sqlite3').unlink()
        self.run_cli('scan',folder)
        marks=self.run_cli('mark-list',self.source(folder),self.asset(folder))['marks']
        self.assertEqual([(m['label'],m['time']) for m in marks],[('root backup',4.25)])

    def test_moved_library_reuses_root_identity(self):
        folder=self.folder('before-move'); source=self.source(folder)
        self.run_cli('tag-add','--',source,'standalone')
        self.run_cli('mark-add','--',source,'nested/clip.mp4',8,'moving')
        self.remove(folder)
        moved=self.root/'after-move'; folder.rename(moved)
        self.run_cli('scan',moved); source=self.source(moved)
        self.assertEqual(set(self.run_cli('tag-list',source)['tags']),{'standalone','moving'})
        marks=self.run_cli('mark-list',source,self.asset(moved))['marks']
        self.assertEqual([(m['label'],m['time']) for m in marks],[('moving',8)])

    def test_missing_video_directory_blocks_removal_until_available(self):
        folder=self.folder('missing-directory'); source=self.source(folder)
        self.run_cli('mark-add','--',source,'nested/clip.mp4',5,'keep')
        hidden=self.root/'offline-nested'; (folder/'nested').rename(hidden)
        error=self.run_cli('remove-source',source,'--',folder,success=False)
        self.assertIn('无法备份',error)
        self.assertEqual(self.source(folder),source)
        hidden.rename(folder/'nested'); self.remove(folder); self.run_cli('scan',folder)
        self.assertEqual(self.run_cli('tag-list',self.source(folder))['tags'],['keep'])

    def test_moved_library_relinks_without_duplicate_and_retains_marks(self):
        folder = self.folder('moving-live'); source = self.source(folder)
        self.run_cli('mark-add','--',source,'nested/clip.mp4',5,'keep')
        target = self.root/'moved-live'; folder.rename(target)
        self.assertEqual(self.run_cli('browse')['sources'], [])
        self.assertEqual(self.run_cli('mark-search','--','keep')['total'], 0)
        self.run_cli('scan',target)
        page=self.run_cli('browse')
        self.assertEqual([(s['id'],s['root']) for s in page['sources']],[(source,str(target))])
        self.assertEqual(self.run_cli('mark-search','--','keep')['total'],1)

    def test_replaced_mount_does_not_overwrite_original_library(self):
        folder = self.folder('disk'); source = self.source(folder)
        self.run_cli('mark-add','--',source,'nested/clip.mp4',5,'keep')
        original = self.root/'disconnected'; folder.rename(original)
        folder.mkdir(); (folder/'other.mp4').write_bytes(b'different disk')
        self.assertEqual(self.run_cli('browse')['sources'], [])
        error=self.run_cli('scan',folder,success=False)
        self.assertIn('原有记录未更改',error)
        (folder/'other.mp4').unlink(); folder.rmdir(); original.rename(folder)
        self.assertEqual(self.run_cli('mark-search','--','keep')['total'],1)
        self.assertEqual(self.source(folder),source)

    def test_conflicting_backup_blocks_removal(self):
        folder=self.folder('conflict'); source=self.source(folder)
        self.run_cli('mark-add','--',source,'nested/clip.mp4',5,'keep')
        sidecar=folder/'VideoLocator.sqlite3'
        with sqlite3.connect(sidecar) as db:
            db.execute("UPDATE library_marks SET sha256=?",('0'*64,))
        error=self.run_cli('remove-source',source,'--',folder,success=False)
        self.assertIn('无法备份',error)
        self.assertEqual(self.source(folder),source)

    def test_legacy_marks_migrate_before_removal_and_restore(self):
        folder=self.folder('legacy'); source,asset=self.source(folder),self.asset(folder)
        with sqlite3.connect(self.db) as db:
            db.execute('DELETE FROM library_sources WHERE source_id=?',(source,))
            db.execute('DELETE FROM library_legacy_sources')
            db.execute('DELETE FROM library_migration')
            db.execute('INSERT INTO manual_tags VALUES (?)',('legacy label',))
            db.execute('INSERT INTO manual_marks VALUES (?,?,?,?,?,0)',(str(uuid.uuid4()),asset,7.5,'legacy label',time.time_ns()))
        self.run_cli('init')
        self.assertEqual(self.run_cli('tag-list',source)['tags'],['legacy label'])
        self.remove(folder); self.run_cli('scan',folder)
        source,asset=self.source(folder),self.asset(folder)
        self.assertEqual([(m['label'],m['time']) for m in self.run_cli('mark-list',source,asset)['marks']], [('legacy label',7.5)])


if __name__ == '__main__':
    unittest.main()
