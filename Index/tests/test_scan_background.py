"""Verify that discovery is visible before content fingerprinting finishes."""
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from queue import Queue
from threading import Thread
import time
import unittest
import uuid

INDEX = Path(__file__).resolve().parents[1]
SCRIPT = INDEX / 'video_index.py'


class BackgroundScanTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='vl-early-list-', dir='/private/tmp')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        os.chmod(self.root, 0o700)
        self.folder = self.root / 'library'
        self.folder.mkdir()
        self.db = self.root / 'catalog.sqlite3'
        self.cli('init')
        for number in range(3):
            (self.folder / f'{number}.mp4').write_bytes(b'synthetic fixture ' + bytes([number]) * 32)

    def cli(self, *args):
        process = subprocess.run([sys.executable, '-B', str(SCRIPT), '--db', str(self.db),
                                  *map(str,args)], capture_output=True, text=True, check=True)
        return json.loads(process.stdout)

    def managed(self, control, *args):
        script = getattr(self, 'app_script', SCRIPT)
        result = subprocess.run([sys.executable, '-B', str(script), '--test-control', str(control),
                                 *map(str, args)], capture_output=True, text=True, check=True, timeout=8)
        return json.loads(result.stdout)

    def start_paused_scan(self, control=None, pause_at=''):
        ready, resume = self.root / 'ready', self.root / 'resume'
        code = '''import sys,time
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import video_index
original=video_index.fingerprint
ready,resume,target=sys.argv[5:8]
def pause(path,expected,progress=None):
    if not target or path.name == target:
        Path(ready).write_text('ready')
        while not Path(resume).exists():
            time.sleep(.02)
        if target:
            time.sleep(.2)
            if progress: progress('测试检查暂停点')
    return original(path,expected,progress)
video_index.fingerprint=pause
sys.argv=['video_index', *sys.argv[2:4], 'scan',sys.argv[4],'--progress']
raise SystemExit(video_index.main())
'''
        storage = ['--test-control', str(control)] if control else ['--db', str(self.db)]
        process = subprocess.Popen([sys.executable, '-B', '-c', code, str(INDEX), *storage,
                                    str(self.folder), str(ready), str(resume), pause_at],
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        def stop():
            if process.poll() is None:
                process.kill()
                process.communicate(timeout=5)
        self.addCleanup(stop)
        deadline = time.monotonic() + 15
        while not ready.exists() and process.poll() is None and time.monotonic() < deadline:
            time.sleep(.02)
        if not ready.exists():
            process.terminate()
            out, error = process.communicate(timeout=5)
            self.fail(f'扫描未进入指纹阶段: {out} {error}')
        return process, resume

    def test_files_appear_before_hash_and_finalize(self):
        process, resume = self.start_paused_scan()
        page = self.cli('browse')
        self.assertEqual(page['total'], 3)
        self.assertTrue(all(row['asset_id'] < 0 for row in page['videos']))
        resume.write_text('continue')
        out, error = process.communicate(timeout=20)
        self.assertEqual(process.returncode, 0, error)
        self.assertEqual(json.loads(out)['indexed'], 3)
        finished = self.cli('browse')
        self.assertEqual(finished['total'], 3)
        self.assertTrue(all(row['asset_id'] > 0 for row in finished['videos']))

    def test_fresh_managed_library_streams_preview_before_any_database_write(self):
        control = self.root / 'control'
        self.managed(control, 'init')
        gate = self.root / 'create-permitted'
        code = '''import sys,time
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import library_catalog_store,video_index
original=library_catalog_store.create_library
gate=Path(sys.argv.pop(2))
def delayed(*args,**kwargs):
    while not gate.exists(): time.sleep(.01)
    return original(*args,**kwargs)
library_catalog_store.create_library=delayed
sys.argv=['video_index',*sys.argv[2:]]
raise SystemExit(video_index.main())
'''
        process = subprocess.Popen([sys.executable, '-B', '-c', code, str(INDEX), str(gate),
                                    '--test-control', str(control), 'scan', str(self.folder), '--progress'],
                                   text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            previews = []
            messages = Queue()

            def read_preview():
                for line in process.stderr:
                    messages.put(line)
                    if 'relative_path' in line:
                        return

            reader = Thread(target=read_preview, daemon=True)
            reader.start()
            while True:
                line = messages.get(timeout=8)
                if not line.startswith('PROGRESS '):
                    self.fail(line)
                message = json.loads(line.removeprefix('PROGRESS '))
                preview = json.loads(message.removeprefix('扫描预览 '))
                self.assertEqual(preview['root'], str(self.folder))
                previews.append(preview['videos'])
                if previews[-1]:
                    break
            reader.join(timeout=1)
            self.assertEqual(previews[0], [])
            self.assertEqual(previews[-1][0]['relative_path'], '0.mp4')
            self.assertEqual(previews[-1][0]['asset_id'], -1)
            self.assertEqual(self.managed(control, 'browse')['sources'], [])
            self.assertEqual(list(self.folder.glob('*.sqlite3')), [])
            gate.touch()
            stdout, stderr = process.communicate(timeout=12)
            self.assertEqual(process.returncode, 0, stderr)
            payload = json.loads(stdout)
            page = self.managed(control, 'browse')
            self.assertEqual(page['sources'][0]['id'], payload['source_id'])
            self.assertEqual(payload['indexed'], 3)
            self.assertTrue(all(row['asset_id'] > 0 for row in page['videos']))
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate(timeout=5)

    def test_cancel_preserves_discovery_and_rescan_finishes(self):
        process, _ = self.start_paused_scan()
        process.terminate()
        process.communicate(timeout=5)
        self.assertEqual(self.cli('browse')['total'], 3)
        self.assertEqual(self.cli('scan',self.folder)['indexed'], 3)
        self.assertTrue(all(row['asset_id'] > 0 for row in self.cli('browse')['videos']))

    def test_nested_videos_remain_indexed_when_a_sibling_is_unreadable(self):
        locked = self.folder / 'locked'
        locked.mkdir()
        (locked / 'existing.mp4').write_bytes(b'existing in a nested folder')
        self.assertEqual(self.cli('scan', self.folder)['indexed'], 4)

        nested = self.folder / 'open' / 'deep'
        nested.mkdir(parents=True)
        (nested / 'added.MOV').write_bytes(b'new deep file')
        (nested / 'notes.txt').write_text('not a video')
        (self.folder / 'directory-link').symlink_to(nested, target_is_directory=True)
        locked.chmod(0)
        try:
            summary = self.cli('scan', self.folder)
        finally:
            locked.chmod(0o700)
        self.assertEqual((summary['indexed'], summary['unreadable'], summary['missing']), (1, 1, 0))
        paths = {entry['relative_path'] for entry in self.cli('browse')['videos']}
        self.assertEqual(paths, {'0.mp4', '1.mp4', '2.mp4', 'locked/existing.mp4', 'open/deep/added.MOV'})

    def test_incremental_scan_keeps_ids_and_only_indexes_changed_files(self):
        self.cli('scan', self.folder)
        rows = {row['relative_path']: row for row in self.cli('browse')['videos']}
        (self.folder / '0.mp4').write_bytes(b'new content replacing the old video')
        (self.folder / '2.mp4').unlink()
        (self.folder / 'new.mp4').write_bytes(b'new fourth video')

        summary = self.cli('scan', self.folder)
        self.assertEqual((summary['indexed'], summary['reused'], summary['missing']), (2, 1, 1))
        updated = {row['relative_path']: row for row in self.cli('browse')['videos']}
        self.assertNotEqual(updated['0.mp4']['asset_id'], rows['0.mp4']['asset_id'])
        self.assertEqual(updated['1.mp4']['asset_id'], rows['1.mp4']['asset_id'])
        self.assertEqual(set(updated), {'0.mp4', '1.mp4', 'new.mp4'})
        self.assertEqual(self.cli('scan', self.folder)['reused'], 3)

    def test_unchanged_managed_rescan_leaves_the_library_directory_untouched(self):
        control = self.root / 'control'
        nested = self.folder / 'nested'
        nested.mkdir()
        (nested / 'deep.mp4').write_bytes(b'synthetic nested video')
        self.managed(control, 'init')
        self.managed(control, 'scan', self.folder)
        paths = (self.folder, self.folder / 'VideoLocator.catalog.sqlite3', self.folder / 'VideoLocator.sqlite3', nested)
        before = [path.stat().st_mtime_ns for path in paths]
        summary = self.managed(control, 'scan', self.folder)
        self.assertEqual((summary['indexed'], summary['reused']), (0, 4))
        self.assertEqual([path.stat().st_mtime_ns for path in paths], before)
        self.assertEqual(self.managed(control, 'pending-scans')['folders'], [])

    def test_tags_and_marks_work_while_managed_scan_reads_another_video(self):
        control = self.root / 'control'

        def cli(*args):
            return self.managed(control, *args)

        cli('init')
        cli('scan', self.folder)
        page = cli('browse')
        source = page['sources'][0]['id']
        asset = next(row['asset_id'] for row in page['videos'] if row['relative_path'] == '0.mp4')
        cli('tag-add', source, '既有标签')
        (self.folder / 'new.mp4').write_bytes(b'new file waiting for a fingerprint')
        process, resume = self.start_paused_scan(control)
        try:
            self.assertEqual(cli('tag-list', source)['tags'], ['既有标签'])
            saved = cli('mark-add', source, '0.mp4', 2.5, '扫描时的标记')
            self.assertEqual(cli('mark-list', source, asset)['marks'][0]['id'], saved['id'])
            self.assertEqual(cli('mark-search', '--source', source, '扫描时的标记')['total'], 1)
            self.assertIsNone(process.poll())
        finally:
            resume.write_text('continue')
            out, error = process.communicate(timeout=15)
        self.assertEqual(process.returncode, 0, error)
        self.assertEqual(json.loads(out)['indexed'], 1)
        self.assertEqual(cli('mark-list', source, asset)['marks'][0]['id'], saved['id'])

    def test_paused_scan_survives_process_exit_and_reuses_committed_batches(self):
        control = self.root / 'control'
        self.managed(control, 'init')
        self.managed(control, 'scan', self.folder)
        for index in range(66):
            (self.folder / f'queued-{index:03d}.mp4').write_bytes(f'queued video {index}'.encode())
        process, resume = self.start_paused_scan(control, pause_at='queued-064.mp4')
        self.assertEqual(self.managed(control, 'pause-scan', self.folder), {'paused': True})
        resume.touch()
        out, error = process.communicate(timeout=15)
        self.assertEqual(process.returncode, 0, error)
        self.assertTrue(json.loads(out)['paused'])
        self.assertEqual(self.managed(control, 'pending-scans'),
                         {'folders': [], 'pausedFolders': [str(self.folder)]})
        rows = self.managed(control, 'browse')['videos']
        self.assertEqual(sum(row['asset_id'] > 0 for row in rows), 67)

        summary = self.managed(control, 'scan', self.folder)
        self.assertEqual((summary['indexed'], summary['reused']), (2, 67))
        self.assertEqual(self.managed(control, 'pending-scans'), {'folders': [], 'pausedFolders': []})
        (self.folder / 'queued-065.mp4').write_bytes(b'edited after resume')
        summary = self.managed(control, 'scan', self.folder)
        self.assertEqual((summary['indexed'], summary['reused']), (1, 68))

    def test_draft_batch_is_atomic_retryable_and_backed_up_while_scanning(self):
        control = self.root / 'control'
        nested = self.folder / 'nested'
        nested.mkdir()
        (nested / 'target.mp4').write_bytes(b'independent video for draft commit')
        self.managed(control, 'init')
        self.managed(control, 'scan', self.folder)
        page = self.managed(control, 'browse')
        source = page['sources'][0]['id']
        asset = next(row['asset_id'] for row in page['videos'] if row['relative_path'] == 'nested/target.mp4')
        commit = [sys.executable, '-B', str(SCRIPT), '--test-control', str(control),
                  'mark-commit', '--asset', str(asset), str(source), 'nested/target.mp4']
        drafts = [{'id': str(uuid.uuid4()), 'time': at, 'label': '缓存标签'} for at in (1.5, 8.25)]
        (self.folder / 'extra.mp4').write_bytes(b'pending while marks are committed')
        process, resume = self.start_paused_scan(control)
        try:
            for _ in range(2):
                run = subprocess.run(commit, input=json.dumps(drafts), text=True, capture_output=True, timeout=8)
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertEqual(json.loads(run.stdout), {'marks': drafts})
            self.assertIsNone(process.poll())
            conflicting = [dict(drafts[0], id=str(uuid.uuid4())), dict(drafts[0], time=3)]
            run = subprocess.run(commit, input=json.dumps(conflicting), text=True, capture_output=True, timeout=8)
            self.assertNotEqual(run.returncode, 0)
            self.assertIn('标记编号与已有记录不一致', run.stderr)
            self.assertEqual(self.managed(control, 'mark-list', source, asset)['marks'], drafts)
        finally:
            resume.touch()
            _, error = process.communicate(timeout=15)
        self.assertEqual(process.returncode, 0, error)
        for directory in (self.folder, nested):
            with sqlite3.connect(directory / 'VideoLocator.sqlite3') as db:
                self.assertEqual(db.execute('SELECT id,time,label FROM library_marks ORDER BY time').fetchall(),
                                 [(mark['id'], mark['time'], mark['label']) for mark in drafts])
        side = nested / 'VideoLocator.sqlite3'
        backup = side.rename(nested / 'fixture.sqlite3')
        side.symlink_to(backup)
        last = {'id': str(uuid.uuid4()), 'time': 9.0, 'label': '带备份提醒'}
        run = subprocess.run(commit, input=json.dumps([last]), text=True, capture_output=True, timeout=8)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertTrue(json.loads(run.stdout)['warning'])
        self.assertEqual(self.managed(control, 'mark-list', source, asset)['marks'], drafts + [last])

    def test_tag_operations_do_not_wait_for_visual_analysis(self):
        control = self.root / 'control'
        resources = self.root / 'resources'
        shutil.copytree(INDEX, resources, ignore=shutil.ignore_patterns('tests', '__pycache__'))
        shutil.copy2(INDEX.parent / 'Resources/SemanticModel/component-catalog.json', resources)
        self.app_script = resources / SCRIPT.name
        self.managed(control, 'init')
        self.managed(control, 'scan', self.folder)
        self.managed(control, 'set-visual-enabled', 'on')
        page = self.managed(control, 'browse')
        source = page['sources'][0]['id']
        worker = self.root / 'worker'
        ready, resume = self.root / 'worker-ready', self.root / 'worker-resume'
        worker.write_text(f'''#!{sys.executable}
import json, sys, time
from pathlib import Path
for line in sys.stdin:
    Path({str(ready)!r}).touch()
    while not Path({str(resume)!r}).exists():
        time.sleep(.02)
    print(json.dumps({{"duration": 8, "missed": 0, "frames": [{{"time": 1, "labels": []}}]}}), flush=True)
''')
        worker.chmod(0o700)
        process = subprocess.Popen([sys.executable, '-B', str(self.app_script), '--test-control', str(control),
                                    'visual-index', '--worker', str(worker), '--source', str(source)],
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 12
            while not ready.exists() and process.poll() is None and time.monotonic() < deadline:
                time.sleep(.02)
            self.assertTrue(ready.exists(), '画面索引未进入分析阶段')
            saved = self.managed(control, 'mark-add', source, '0.mp4', 2, '画面分析期间的标记')
            self.assertTrue(saved['id'])
            self.assertEqual(self.managed(control, 'tag-list', source)['tags'], ['画面分析期间的标记'])
            self.assertEqual(self.managed(control, 'mark-search', '画面分析期间的标记')['total'], 1)
            self.assertIsNone(process.poll())
        finally:
            resume.touch()
            out, error = process.communicate(timeout=15)
        self.assertEqual(process.returncode, 0, error)
        self.assertEqual(json.loads(out)['analyzed'], 3)
        self.assertEqual(self.managed(control, 'mark-search', '画面分析期间的标记')['total'], 1)


if __name__ == '__main__':
    unittest.main()
