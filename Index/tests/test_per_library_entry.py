"""End-to-end CLI tests using synthetic files and an isolated control folder."""
import json
import os
from pathlib import Path
import subprocess
import sys
import sqlite3
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'video_index.py'


class PerLibraryEntryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='vl-entry-', dir='/private/tmp')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        os.chmod(self.root, 0o700)
        self.control = self.root / 'Local Video Search'
        self.control.mkdir(mode=0o700)
        self.old = self.control / '视频索引.sqlite3'

    def run_cli(self, *args, old=False):
        prefix = ['--db', str(self.old)] if old else ['--test-control', str(self.control)]
        result = subprocess.run([sys.executable, '-B', str(SCRIPT), *prefix, *map(str,args)],
                                capture_output=True, text=True, check=True)
        return json.loads(result.stdout)

    def test_empty_first_start_and_new_library(self):
        self.run_cli('init')
        self.assertFalse(self.old.exists())
        self.assertEqual(self.run_cli('browse')['sources'], [])
        root = self.root / 'synthetic'
        root.mkdir()
        (root / 'clip.mp4').write_bytes(b'synthetic-video')
        self.run_cli('scan',root)
        page = self.run_cli('browse')
        self.assertEqual(page['total'], 1)
        source = page['sources'][0]['id']
        self.run_cli('mark-add','--',source,'clip.mp4', '1.5', '标签')
        self.assertEqual(self.run_cli('tag-list',source)['tags'], ['标签'])
        self.run_cli('tag-rename','--',source,'标签','新标签')
        self.assertEqual(self.run_cli('tag-list',source)['tags'], ['新标签'])
        self.assertEqual(self.run_cli('browse')['videos'][0]['manual_marks'][0]['label'], '新标签')
        self.run_cli('init')
        self.assertEqual(self.run_cli('tag-list',source)['tags'], ['新标签'])
        self.assertFalse(self.old.exists())
        self.assertTrue((root / 'VideoLocator.catalog.sqlite3').is_file())

    def test_tag_library_recovers_names_from_existing_marks(self):
        root = self.root / 'synthetic'
        root.mkdir()
        (root / 'clip.mp4').write_bytes(b'synthetic-video')
        self.run_cli('init')
        self.run_cli('scan', root)
        source = self.run_cli('browse')['sources'][0]['id']
        self.run_cli('mark-add', '--', source, 'clip.mp4', '1.5', '保留标记')
        self.run_cli('tag-add', '--', source, '独立标签')
        self.run_cli('tag-add', '--', source, '已删除标签')
        self.run_cli('tag-delete', '--', source, '已删除标签')

        # Reproduce a catalog and backup with marks but missing tag entries.
        for filename in ('VideoLocator.catalog.sqlite3', 'VideoLocator.sqlite3'):
            with sqlite3.connect(root / filename) as db:
                db.execute('DELETE FROM library_tags WHERE name=?', ('保留标记',))
        before = self.run_cli('browse')['videos'][0]['manual_marks']
        self.assertEqual([(mark['label'], mark['time']) for mark in before], [('保留标记', 1.5)])
        self.assertEqual(set(self.run_cli('tag-list', source)['tags']), {'保留标记', '独立标签'})
        self.assertEqual(self.run_cli('browse')['videos'][0]['manual_marks'], before)
        self.run_cli('tag-rename', '--', source, '保留标记', '修改后')
        marks = self.run_cli('browse')['videos'][0]['manual_marks']
        self.assertEqual([(mark['label'], mark['time']) for mark in marks], [('修改后', 1.5)])

    def test_trashed_location_is_hidden_and_put_back_reuses_marks(self):
        root = self.root / 'synthetic'
        root.mkdir()
        clip = root / '甲 影片.mp4'
        clip.write_bytes(b'one video with two indexed locations')
        (root / 'duplicate.mp4').write_bytes(clip.read_bytes())
        self.run_cli('init')
        self.run_cli('scan', root)
        page = self.run_cli('browse')
        video = next(row for row in page['videos'] if row['relative_path'] == clip.name)
        source, asset = video['source_id'], video['asset_id']
        self.run_cli('mark-add', '--', source, clip.name, 1.5, '保留标记')
        second_mark = self.run_cli('mark-add', '--', source, clip.name, 3.5, '保留标记')
        self.run_cli('tag-add', '--', source, '未使用')
        self.assertEqual(self.run_cli('tag-list', source)['mark_counts'], {'保留标记': 2, '未使用': 0})
        self.run_cli('mark-delete', '--asset', asset, '--', source, clip.name, second_mark['id'])
        self.assertEqual(self.run_cli('tag-list', source)['mark_counts'], {'保留标记': 1, '未使用': 0})
        revision = ':'.join(str(video[key]) for key in ('device', 'inode', 'size_bytes', 'modified_ns', 'changed_ns'))
        command = ('record-video-trash', source, '--asset', asset, '--revision', revision, '--', clip.name)

        with self.assertRaises(subprocess.CalledProcessError) as existing:
            self.run_cli(*command)
        self.assertIn('原位置已有文件', existing.exception.stderr)
        self.assertEqual(self.run_cli('browse')['total'], 2)

        recycled = self.root / 'isolated-recycle.mp4'
        clip.rename(recycled)
        clip.write_bytes(b'a replacement appeared at the original path')
        with self.assertRaises(subprocess.CalledProcessError) as replaced:
            self.run_cli(*command)
        self.assertIn('原位置已有文件', replaced.exception.stderr)
        clip.rename(self.root / 'isolated-replacement.mp4')
        self.assertEqual(self.run_cli(*command), {'recorded': True})
        self.assertEqual(self.run_cli(*command), {'recorded': True})
        self.assertEqual(self.run_cli('browse')['sources'][0]['count'], 1)
        matches = self.run_cli('mark-search', '保留标记')['videos']
        self.assertEqual([row['relative_path'] for row in matches], ['duplicate.mp4'])

        recycled.rename(clip)
        self.run_cli('scan', root)
        restored = next(row for row in self.run_cli('browse')['videos'] if row['relative_path'] == clip.name)
        self.assertEqual(restored['asset_id'], asset)
        self.assertEqual(restored['manual_marks'][0]['label'], '保留标记')
        self.assertEqual(self.run_cli('tag-list', source)['mark_counts'], {'保留标记': 1, '未使用': 0})

    def test_existing_total_index_switches_and_is_removed(self):
        root = self.root / 'legacy'
        root.mkdir()
        (root / 'clip.mp4').write_bytes(b'synthetic-legacy-video')
        self.run_cli('init',old=True)
        self.run_cli('scan',root,old=True)
        source = self.run_cli('browse',old=True)['sources'][0]['id']
        self.run_cli('mark-add','--',source,'clip.mp4','2.5','保留',old=True)
        self.run_cli('init')
        self.assertFalse(self.old.exists())
        page = self.run_cli('browse')
        self.assertEqual(page['total'], 1)
        source = page['sources'][0]['id']
        self.assertEqual(self.run_cli('tag-list',source)['tags'], ['保留'])
        self.assertEqual(page['videos'][0]['manual_marks'][0]['label'], '保留')
        self.run_cli('init')
        self.assertFalse(self.old.exists())

    def test_offline_legacy_library_reconnects_and_rebuilds(self):
        root = self.root / 'external'
        root.mkdir()
        (root / 'clip.mp4').write_bytes(b'synthetic-external-video')
        self.run_cli('init',old=True)
        self.run_cli('scan',root,old=True)
        source = self.run_cli('browse',old=True)['sources'][0]['id']
        self.run_cli('mark-add','--',source,'clip.mp4','2.5','随盘',old=True)
        disconnected = self.root / 'unmounted'
        root.rename(disconnected)
        self.run_cli('init')
        self.assertFalse(self.old.exists())
        self.assertEqual(self.run_cli('browse')['sources'], [])
        disconnected.rename(root)
        self.assertEqual(self.run_cli('pending-scans')['folders'], [str(root)])
        self.run_cli('scan',root)
        self.assertEqual(self.run_cli('pending-scans')['folders'], [])
        page = self.run_cli('browse')
        self.assertEqual(page['total'], 1)
        self.assertEqual(page['videos'][0]['manual_marks'][0]['label'], '随盘')

    def test_unsupported_legacy_tag_requests_background_rebuild(self):
        root = self.root / 'rebuild'
        root.mkdir()
        (root / 'clip.mp4').write_bytes(b'synthetic-rebuild-video')
        self.run_cli('init',old=True)
        self.run_cli('scan',root,old=True)
        with sqlite3.connect(self.old) as db:
            db.execute('INSERT INTO manual_tags VALUES (?)', ('old-unassigned',))
        self.run_cli('init')
        self.assertFalse(self.old.exists())
        self.assertEqual(self.run_cli('pending-scans')['folders'], [str(root)])
        self.run_cli('scan',root)
        self.assertEqual(self.run_cli('browse')['total'], 1)


if __name__ == '__main__':
    unittest.main()
