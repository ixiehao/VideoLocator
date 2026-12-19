"""Move indexed videos without overwriting files or recomputing reusable data."""

import errno
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import closing, nullcontext
from collections import defaultdict

from index_storage import connect_catalog, rename_exclusive

import action_catalog
import embedding_search
import library_marks
import portable_index
import video_index
import visual_catalog


def copy_verified(source, staged, digest):
    if sys.platform == 'darwin':
        subprocess.run(['/usr/bin/ditto', str(source), str(staged)], check=True)
    else:
        shutil.copy2(source, staged, follow_symlinks=False)
    info = video_index.file_info(staged)
    if video_index.fingerprint(staged, video_index.signature(info)) != digest:
        raise ValueError('目标副本未通过指纹校验，原文件已保留。')
    with staged.open('rb') as handle:
        os.fsync(handle.fileno())


def current_asset(db, source, relative, expected_asset):
    url = Path(video_index.resolve_video(db, source, relative)['path'])
    row = db.execute('''SELECT a.id,a.sha256,a.size_bytes FROM locations l JOIN assets a ON a.id=l.asset_id
                     WHERE l.source_id=? AND l.relative_path=?''', (source, relative)).fetchone()
    if row is None or row['id'] != expected_asset:
        raise ValueError('视频记录已变更，请重新选择后再移动。')
    return url, row


def ensure_vision_tables(db):
    db.executescript(visual_catalog.SCHEMA + embedding_search.SCHEMA + action_catalog.SCHEMA)


def copy_asset_data(origin, old_source, old_asset, target, new_source, new_asset):
    """Keep the target library's existing analysis and merge only this video's marks."""
    if not target.execute('SELECT 1 FROM visual_assets WHERE asset_id=?', (new_asset,)).fetchone():
        scene = origin.execute('SELECT engine,duration FROM visual_assets WHERE asset_id=?', (old_asset,)).fetchone()
        if scene:
            target.execute('INSERT INTO visual_assets VALUES (?,?,?)', (new_asset, *scene))
            for frame, at in origin.execute('SELECT id,time FROM visual_frames WHERE asset_id=?', (old_asset,)):
                fresh = target.execute('INSERT INTO visual_frames(asset_id,time) VALUES (?,?)',
                                       (new_asset, at)).lastrowid
                target.executemany('INSERT INTO visual_labels VALUES (?,?,?)',
                                   ((fresh, *row) for row in origin.execute(
                                       'SELECT label,score FROM visual_labels WHERE frame_id=?', (frame,))))

    for engine, duration in origin.execute('SELECT engine,duration FROM embedding_assets WHERE asset_id=?', (old_asset,)):
        if target.execute('INSERT OR IGNORE INTO embedding_assets VALUES (?,?,?)', (engine, new_asset, duration)).rowcount:
            target.executemany('INSERT INTO embedding_frames VALUES (?,?,?,?)',
                               ((engine, new_asset, *row) for row in origin.execute(
                                   'SELECT time,embedding FROM embedding_frames WHERE engine=? AND asset_id=?',
                                   (engine, old_asset))))

    for engine, key, duration in origin.execute('SELECT engine,action_key,duration FROM action_assets WHERE asset_id=?',
                                                 (old_asset,)):
        if target.execute('INSERT OR IGNORE INTO action_assets VALUES (?,?,?,?)',
                          (engine, key, new_asset, duration)).rowcount:
            target.executemany('INSERT INTO action_windows VALUES (?,?,?,?,?)',
                               ((engine, key, new_asset, *row) for row in origin.execute(
                                   'SELECT time,status FROM action_windows WHERE engine=? AND action_key=? AND asset_id=?',
                                   (engine, key, old_asset))))

    canonical = {}
    for ident, at, label, updated, deleted in origin.execute('''SELECT id,time,label,updated_ns,deleted FROM library_marks
               WHERE source_id=? AND asset_id=?''', (old_source, old_asset)):
        existing = target.execute('SELECT asset_id,updated_ns FROM library_marks WHERE source_id=? AND id=?',
                                  (new_source, ident)).fetchone()
        if existing:
            if existing['asset_id'] != new_asset:
                raise ValueError('目标素材库存在相同标记编号，请修复后重试。')
            if existing['updated_ns'] >= updated:
                continue
        if not deleted and label != library_marks.FAVORITE_LABEL:
            if label not in canonical:
                canonical[label] = library_marks.add_tag(target, new_source, label)['name']
            label = canonical[label]
        target.execute('''INSERT INTO library_marks VALUES (?,?,?,?,?,?,?) ON CONFLICT(source_id,id) DO UPDATE SET
            time=excluded.time,label=excluded.label,updated_ns=excluded.updated_ns,deleted=excluded.deleted''',
            (new_source, ident, new_asset, at, label, updated, deleted))


def index_destination(origin, old_source, asset, target, new_source, destination):
    info = video_index.file_info(destination)
    if info.st_size != asset['size_bytes']:
        raise ValueError('目标文件大小与原索引不一致')
    with target:
        target.execute('INSERT OR IGNORE INTO assets(sha256,size_bytes) VALUES (?,?)',
                       (asset['sha256'], info.st_size))
        ident = target.execute('SELECT id FROM assets WHERE sha256=?', (asset['sha256'],)).fetchone()[0]
        target.execute('''INSERT INTO locations VALUES (?,?,?,?,?,?,?,?,'present')
            ON CONFLICT(source_id,relative_path) DO UPDATE SET search_path=excluded.search_path,asset_id=excluded.asset_id,
            device=excluded.device,inode=excluded.inode,modified_ns=excluded.modified_ns,
            changed_ns=excluded.changed_ns,last_state='present' ''',
            (new_source, destination.name, video_index.normalized(destination.name), ident,
             *video_index.signature(info)[:4]))
        if target.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='pending_locations'").fetchone():
            target.execute('DELETE FROM pending_locations WHERE source_id=? AND relative_path=?',
                           (new_source, destination.name))
        copy_asset_data(origin, old_source, asset['id'], target, new_source, ident)
    return ident


def mark_missing(db, source, relative, asset):
    with db:
        db.execute("UPDATE locations SET last_state='missing' WHERE source_id=? AND relative_path=? AND asset_id=?",
                   (source, relative, asset))


def same_file(path, expected, digest):
    device, inode, modified, _, size = video_index.signature(video_index.file_info(path))
    if (device, modified, size) != (expected[0], expected[2], expected[4]):
        return False
    if inode == expected[1]:
        return True
    # Some removable file systems assign a new file number when the path moves.
    return video_index.fingerprint(path, video_index.signature(video_index.file_info(path))) == digest


def remove_original(source, expected, digest):
    """Park the source briefly so an externally replaced file is never unlinked."""
    parking = Path(tempfile.mkdtemp(prefix='.VideoLocator.move-', dir=source.parent))
    parked = parking / source.name
    try:
        rename_exclusive(source, parked)
        try:
            if not same_file(parked, expected, digest):
                raise ValueError('源视频发生变化')
            parked.unlink()
        except (OSError, ValueError):
            try:
                rename_exclusive(parked, source)
            except OSError:
                return f'目标已保存，源文件保留在 {parked}。'
            raise
    finally:
        try:
            parking.rmdir()
        except OSError:
            pass
    return None


def move(origin, old_source, relative, expected, target, new_source, root, writer, progress=None):
    source, asset = current_asset(origin, old_source, relative, expected)
    destination = root / source.name
    if os.path.lexists(destination):
        raise ValueError(f'目标素材库已有同名文件：{destination.name}')
    original = video_index.signature(video_index.file_info(source))
    root_info = root.stat()
    same_volume = original[0] == root_info.st_dev
    staging = nullcontext() if same_volume else tempfile.TemporaryDirectory(prefix='.VideoLocator.move-', dir=root)
    with staging as stage:
        staged = Path(stage) / 'image' if stage else None
        if staged:
            if progress: progress(f'正在复制并校验 {source.name}…')
            copy_verified(source, staged, asset['sha256'])
        with writer():
            current_asset(origin, old_source, relative, expected)
            if video_index.signature(video_index.file_info(source)) != original:
                raise ValueError('复制期间源视频发生变化，原文件已保留。')
            current_root = root.lstat()
            identity = target.execute('SELECT library_id FROM library_sources WHERE source_id=?', (new_source,)).fetchone()
            if (current_root.st_dev, current_root.st_ino) != (root_info.st_dev, root_info.st_ino) or (
                not identity or video_index.portable_identity(root) != identity[0]
            ):
                raise ValueError('目标素材库已变更，源视频已保留。')
            ensure_vision_tables(origin)
            ensure_vision_tables(target)
            transferred = staged if staged else source
            expected_destination = video_index.signature(video_index.file_info(transferred))
            side = transferred.with_name('._' + transferred.name)
            target_side = destination.with_name('._' + destination.name)
            has_side = os.path.lexists(side) and video_index.is_appledouble(side)
            if os.path.lexists(target_side):
                raise ValueError(f'目标已有同名伴随元数据：{destination.name}')
            try:
                rename_exclusive(transferred, destination)
            except OSError as error:
                if error.errno == errno.EEXIST:
                    raise ValueError(f'目标素材库已有同名文件：{destination.name}') from None
                raise
            side_moved = False
            try:
                if not same_file(destination, expected_destination, asset['sha256']):
                    raise ValueError('移动时文件发生变化')
                if has_side:
                    # Some macOS file systems rename a companion themselves.
                    if not os.path.lexists(target_side):
                        rename_exclusive(side, target_side)
                        side_moved = True
                indexed = index_destination(origin, old_source, asset, target, new_source, destination)
            except (OSError, ValueError, sqlite3.Error):
                try:
                    if not same_file(destination, expected_destination, asset['sha256']):
                        raise ValueError('目标文件已被替换')
                    rename_exclusive(destination, transferred)
                    if side_moved:
                        rename_exclusive(target_side, side)
                except (OSError, ValueError):
                    raise ValueError(f'目标索引未完成，文件已保留在 {destination}，请快速重新扫描。') from None
                raise
            warning = None
            if staged:
                try:
                    current_asset(origin, old_source, relative, expected)
                    warning = remove_original(source, original, asset['sha256'])
                except (OSError, ValueError):
                    warning = '目标副本及索引已保存，原文件未能移除。'
            if warning is None:
                try:
                    mark_missing(origin, old_source, relative, expected)
                except sqlite3.Error:
                    warning = '文件已移动，源素材库列表未能更新，请快速重新扫描。'
    try:
        portable_index.sync(target, new_source, asset=indexed, writer=writer)
    except (OSError, ValueError, sqlite3.Error):
        warning = warning or '文件和索引已保存，目录备份待重新扫描。'
    return {'relativePath': destination.name, 'warning': warning}


def missing_file(root, relative):
    path = root / relative
    try:
        path.lstat()
    except FileNotFoundError:
        return root.is_dir() and root.resolve() == root and path.parent.resolve().is_relative_to(root)
    return False


def reconcile_finder_moves(target, new_source, roots, writer, check_pause):
    """Recognize an externally moved file only when disk, inode and full SHA-256 agree."""
    candidates = defaultdict(list)
    for root, path, old_source in roots:
        check_pause()
        try:
            target.execute('ATTACH DATABASE ? AS original', (path.as_uri() + '?mode=ro',))
            try:
                rows = target.execute('''SELECT dst.relative_path AS destination,dst.asset_id AS new_asset,
                    src.relative_path AS original,src.asset_id AS old_asset,src.last_state AS old_state
                    FROM locations dst JOIN assets a ON a.id=dst.asset_id
                    JOIN original.locations src ON src.device=dst.device AND src.inode=dst.inode
                    JOIN original.assets old ON old.id=src.asset_id AND old.sha256=a.sha256 AND old.size_bytes=a.size_bytes
                    WHERE dst.source_id=? AND dst.last_state='present' AND src.source_id=?''', (new_source, old_source)).fetchall()
            finally:
                target.execute('DETACH DATABASE original')
        except (OSError, sqlite3.Error):
            continue
        for row in rows:
            candidates[row['destination']].append((root, path, old_source, row))
    relinked = 0
    for relative, matches in candidates.items():
        check_pause()
        if len(matches) != 1:
            continue
        root, path, old_source, row = matches[0]
        try:
            if not missing_file(root, row['original']):
                continue
            with closing(connect_catalog(path, 'rw', private=False)) as origin:
                with writer():
                    if not missing_file(root, row['original']):
                        continue
                    current_asset(target, new_source, relative, row['new_asset'])
                    ensure_vision_tables(origin)
                    ensure_vision_tables(target)
                    previous = target.total_changes
                    with target:
                        copy_asset_data(origin, old_source, row['old_asset'], target, new_source, row['new_asset'])
                    changed = target.total_changes != previous
                    if row['old_state'] != 'missing':
                        mark_missing(origin, old_source, row['original'], row['old_asset'])
                    if changed or row['old_state'] != 'missing':
                        relinked += 1
                if changed:
                    portable_index.sync(target, new_source, asset=row['new_asset'], writer=writer)
        except (OSError, ValueError, sqlite3.Error):
            # Both catalogs retain their data if a registered disk goes offline.
            continue
    return relinked
