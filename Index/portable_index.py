"""Store reusable visual indices beside the videos they describe."""

from collections import defaultdict
from contextlib import closing, nullcontext
import os
from pathlib import Path
import re
import sqlite3

from index_storage import check_catalog_file, publish_database

import embedding_search
import visual_catalog
import action_catalog
import manual_marks
import library_marks

FILENAME = "VideoLocator.sqlite3"
APPLICATION_ID = 0x564C4F43
SCHEMA = """
CREATE TABLE IF NOT EXISTS images (sha256 TEXT PRIMARY KEY, size INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS scene_assets (sha256 TEXT PRIMARY KEY, engine TEXT NOT NULL, duration REAL NOT NULL);
CREATE TABLE IF NOT EXISTS scene_frames (sha256 TEXT NOT NULL, time REAL NOT NULL, label TEXT NOT NULL, score REAL NOT NULL, PRIMARY KEY (sha256,time,label));
CREATE TABLE IF NOT EXISTS vectors (sha256 TEXT NOT NULL, engine TEXT NOT NULL, time REAL NOT NULL, duration REAL NOT NULL, embedding BLOB NOT NULL, PRIMARY KEY (sha256,engine,time));
CREATE TABLE IF NOT EXISTS action_assets (sha256 TEXT NOT NULL, engine TEXT NOT NULL, action_key TEXT NOT NULL, duration REAL NOT NULL, PRIMARY KEY (sha256,engine,action_key));
CREATE TABLE IF NOT EXISTS action_windows (sha256 TEXT NOT NULL, engine TEXT NOT NULL, action_key TEXT NOT NULL, time REAL NOT NULL, status TEXT NOT NULL, PRIMARY KEY (sha256,engine,action_key,time));
CREATE TABLE IF NOT EXISTS manual_marks (id TEXT PRIMARY KEY, sha256 TEXT NOT NULL, time REAL NOT NULL, label TEXT NOT NULL, updated_ns INTEGER NOT NULL, deleted INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS portable_manual_marks_by_hash ON manual_marks(sha256);
CREATE TABLE IF NOT EXISTS library_identity (library_id TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS library_marks (library_id TEXT NOT NULL, id TEXT NOT NULL, sha256 TEXT NOT NULL, time REAL NOT NULL, label TEXT NOT NULL, updated_ns INTEGER NOT NULL, deleted INTEGER NOT NULL, PRIMARY KEY(library_id,id));
CREATE INDEX IF NOT EXISTS portable_library_marks_by_hash ON library_marks(library_id,sha256);
CREATE INDEX IF NOT EXISTS portable_library_marks_by_sha ON library_marks(sha256);
CREATE TABLE IF NOT EXISTS library_tags (library_id TEXT NOT NULL, name TEXT NOT NULL, updated_ns INTEGER NOT NULL, deleted INTEGER NOT NULL, PRIMARY KEY(library_id,name));
CREATE TABLE IF NOT EXISTS library_renames (library_id TEXT NOT NULL, old_name TEXT NOT NULL, new_name TEXT NOT NULL, updated_ns INTEGER NOT NULL, PRIMARY KEY(library_id,old_name));
"""
SCHEMA_OBJECTS = frozenset(re.findall(r'CREATE (?:TABLE|INDEX) IF NOT EXISTS (\w+)', SCHEMA))


def create_root_backup(directory, identity):
    """Create a complete, identifiable root backup in one staged write."""
    path = directory / FILENAME
    if os.path.lexists(path):
        return False
    with closing(sqlite3.connect(':memory:')) as side:
        side.executescript(f'PRAGMA application_id={APPLICATION_ID}; PRAGMA user_version=1;' + SCHEMA)
        with side:
            side.execute('INSERT INTO library_identity VALUES (?)', (identity,))
        try:
            publish_database(side, path)
        except FileExistsError:
            return False
    return True


def open_portable(directory):
    path = directory / FILENAME
    created = False
    try:
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        os.close(fd)
        created = True
    except FileExistsError:
        pass  # The shared check below verifies both existing and new files.
    check_catalog_file(path)
    connection = sqlite3.connect(path, timeout=15)
    try:
        current = connection.execute("PRAGMA application_id").fetchone()[0]
        if current != APPLICATION_ID:
            empty = created and current == 0 and not connection.execute(
                "SELECT 1 FROM sqlite_master WHERE type='table' LIMIT 1").fetchone()
            if not empty:
                raise ValueError(f"同名文件不是 Video Locator 索引：{path}")
        if current != 0 and connection.execute("PRAGMA user_version").fetchone()[0] != 1:
            raise ValueError(f"不支持的索引版本：{path}")
        installed = {row[0] for row in connection.execute('SELECT name FROM sqlite_master')}
        if not SCHEMA_OBJECTS.issubset(installed) or current == 0:
            # A synchronous removable volume can incur a flush for every DDL statement.
            identification = f'PRAGMA application_id={APPLICATION_ID}; PRAGMA user_version=1;' if current == 0 else ''
            connection.executescript('BEGIN IMMEDIATE;' + identification + SCHEMA + 'COMMIT;')
        return connection
    except BaseException:
        connection.close()
        raise


def sync(db, source=None, asset=None, include_missing=False, *, skipped_directories=(), writer=nullcontext,
         check_pause=None, marks_only=False):
    """Merge matching visual data in both directions after content fingerprinting."""
    rows = db.execute("""SELECT l.source_id, l.asset_id, s.root, l.relative_path, a.sha256, a.size_bytes
        FROM locations l JOIN sources s ON s.id=l.source_id JOIN assets a ON a.id=l.asset_id
        WHERE (l.last_state='present' OR ?) AND (? IS NULL OR l.source_id=?) AND (? IS NULL OR l.asset_id=?)""",
        (include_missing, source, source, asset, asset)).fetchall()
    folders = defaultdict(list)
    checked = set()
    for row in rows:
        root = Path(row['root'])
        directory = (root / row['relative_path']).parent
        if any(directory.is_relative_to(skipped) for skipped in skipped_directories):
            continue
        pair = (root, directory)
        if pair not in checked:
            if check_pause: check_pause()
            if directory.is_symlink() or not directory.resolve().is_relative_to(root):
                raise ValueError("素材目录已变更，请重新扫描")
            checked.add(pair)
        folders[directory].append(row)
    source_ids={row['source_id'] for row in rows}
    if source is not None and asset is None: source_ids.add(source)
    schema = manual_marks.SCHEMA + library_marks.SCHEMA
    if not marks_only:
        schema += visual_catalog.SCHEMA + embedding_search.SCHEMA + action_catalog.SCHEMA
    with writer(), db:
        db.executescript(schema)
        identities = {sid: library_marks.ensure(db, sid) for sid in source_ids}
    for directory, assets in folders.items():
        with writer():
            portable = open_portable(directory)
        with closing(portable):
            for start in range(0, len(assets), 64):
                if check_pause: check_pause()
                with writer(), db, portable:
                    sync_assets(db, portable, directory, assets[start:start + 64], identities, marks_only)
    with writer(), db:
        for sid in identities:
            library_marks.ensure(db, sid)


def sync_assets(db, portable, directory, assets, identities, marks_only=False):
    sizes = {row['sha256']: row['size_bytes'] for row in assets}
    hashes = tuple(sizes)
    hash_slots = ','.join('?' for _ in hashes)
    portable.executemany("INSERT OR IGNORE INTO images VALUES (?,?)", sizes.items())
    if dict(portable.execute(f"SELECT sha256,size FROM images WHERE sha256 IN ({hash_slots})", hashes)) != sizes:
        raise ValueError(f"素材索引不一致：{directory / FILENAME}")
    if marks_only or len(assets) == 1:
        detailed = assets
    else:
        # Skip per-video merges when neither catalog contains analysis or marks.
        # Both sides are checked so restored sidecars still import old results.
        local = payload_keys(db, 'asset_id', {row['asset_id'] for row in assets},
                             ('visual_assets', 'embedding_assets', 'action_assets', 'library_marks'))
        remote = payload_keys(portable, 'sha256', hashes,
                              ('scene_assets', 'vectors', 'action_assets', 'library_marks', 'manual_marks'))
        detailed = [row for row in assets if row['asset_id'] in local or row['sha256'] in remote]
    for asset in detailed:
        ident, digest = asset['asset_id'], asset['sha256']
        library_marks.sync_marks(db,portable,asset['source_id'],ident,digest,identities[asset['source_id']])
        if marks_only:
            continue
        scene = db.execute("SELECT engine,duration FROM visual_assets WHERE asset_id=?", (ident,)).fetchone()
        old_scene = portable.execute("SELECT engine,duration FROM scene_assets WHERE sha256=?", (digest,)).fetchone()
        if scene is None and old_scene:
            db.execute("INSERT INTO visual_assets VALUES (?,?,?)", (ident, *old_scene))
            for at, label, score in portable.execute("SELECT time,label,score FROM scene_frames WHERE sha256=?", (digest,)):
                db.execute("INSERT OR IGNORE INTO visual_frames(asset_id,time) VALUES (?,?)", (ident, at))
                frame = db.execute("SELECT id FROM visual_frames WHERE asset_id=? AND time=?", (ident, at)).fetchone()[0]
                db.execute("INSERT OR IGNORE INTO visual_labels VALUES (?,?,?)", (frame, label, score))
        elif scene:
            portable.execute("""INSERT INTO scene_assets VALUES (?,?,?) ON CONFLICT(sha256) DO UPDATE SET
                engine=excluded.engine,duration=excluded.duration
                WHERE scene_assets.engine IS NOT excluded.engine OR scene_assets.duration IS NOT excluded.duration""", (digest, *scene))
            portable.executemany("""INSERT INTO scene_frames VALUES (?,?,?,?)
                ON CONFLICT(sha256,time,label) DO UPDATE SET score=excluded.score
                WHERE scene_frames.score IS NOT excluded.score""", ((digest, *row) for row in db.execute("SELECT f.time,l.label,l.score FROM visual_frames f JOIN visual_labels l ON l.frame_id=f.id WHERE f.asset_id=?", (ident,))))
        for engine, duration in db.execute("SELECT engine,duration FROM embedding_assets WHERE asset_id=?", (ident,)).fetchall():
            portable.executemany("""INSERT INTO vectors VALUES (?,?,?,?,?)
                ON CONFLICT(sha256,engine,time) DO UPDATE SET duration=excluded.duration,embedding=excluded.embedding
                WHERE vectors.duration IS NOT excluded.duration OR vectors.embedding IS NOT excluded.embedding""",
                ((digest, engine, row[0], duration, row[1]) for row in db.execute("SELECT time,embedding FROM embedding_frames WHERE asset_id=? AND engine=?", (ident, engine))))
        for engine, duration in portable.execute("SELECT DISTINCT engine,duration FROM vectors WHERE sha256=?", (digest,)).fetchall():
            if db.execute("SELECT 1 FROM embedding_assets WHERE asset_id=? AND engine=?", (ident, engine)).fetchone():
                continue
            db.execute("INSERT INTO embedding_assets VALUES (?,?,?)", (engine, ident, duration))
            db.executemany("INSERT INTO embedding_frames VALUES (?,?,?,?)", ((engine, ident, at, blob) for at, blob in portable.execute("SELECT time,embedding FROM vectors WHERE sha256=? AND engine=?", (digest, engine))))
        for engine, key, duration in db.execute('SELECT engine,action_key,duration FROM action_assets WHERE asset_id=?',(ident,)).fetchall():
            portable.execute('INSERT OR REPLACE INTO action_assets VALUES (?,?,?,?)',(digest,engine,key,duration))
            portable.execute('DELETE FROM action_windows WHERE sha256=? AND engine=? AND action_key=?',(digest,engine,key))
            portable.executemany('INSERT INTO action_windows VALUES (?,?,?,?,?)',
                ((digest,engine,key,*row) for row in db.execute('SELECT time,status FROM action_windows WHERE asset_id=? AND engine=? AND action_key=?',(ident,engine,key))))
        for engine, key, duration in portable.execute('SELECT engine,action_key,duration FROM action_assets WHERE sha256=?',(digest,)).fetchall():
            if db.execute('SELECT 1 FROM action_assets WHERE engine=? AND action_key=? AND asset_id=?',(engine,key,ident)).fetchone():
                continue
            db.execute('INSERT INTO action_assets VALUES (?,?,?,?)',(engine,key,ident,duration))
            db.executemany('INSERT INTO action_windows VALUES (?,?,?,?,?)',
                ((engine,key,ident,at,status) for at,status in portable.execute('SELECT time,status FROM action_windows WHERE sha256=? AND engine=? AND action_key=?',(digest,engine,key))))


def payload_keys(connection, key, values, tables):
    values = tuple(values)
    slots = ','.join('(?)' for _ in values)
    conditions = ' OR '.join(f"EXISTS (SELECT 1 FROM {table} WHERE {key}=wanted.key)" for table in tables)
    return {row[0] for row in connection.execute(
        f"WITH wanted(key) AS (VALUES {slots}) SELECT key FROM wanted WHERE {conditions}", values)}


def backup_draft_batch(db, source, asset, marks):
    """Copy only the submitted marks and their labels to the existing portable backups."""
    identity = db.execute('''SELECT sources.root,library_sources.library_id,assets.sha256,assets.size_bytes
        FROM sources JOIN library_sources ON library_sources.source_id=sources.id
        JOIN assets ON assets.id=? WHERE sources.id=?''', (asset, source)).fetchone()
    if not identity:
        raise ValueError('素材库索引尚未就绪')
    root, library, digest, size = identity
    root = Path(root)
    labels = {mark['label'] for mark in marks if not mark['deleted']}
    tags = [db.execute('SELECT name,updated_ns,deleted FROM library_tags WHERE source_id=? AND name=?',
                       (source, label)).fetchone() for label in labels]
    directories = {root}
    directories.update((root / row[0]).parent for row in db.execute('''SELECT relative_path FROM locations
        WHERE source_id=? AND asset_id=? AND last_state='present' ''', (source, asset)))
    failed = False
    for directory in sorted(directories):
        try:
            if directory.resolve(strict=True) != directory or not directory.is_relative_to(root):
                raise ValueError('素材目录已变更')
            with closing(open_portable(directory)) as side, side:
                if directory == root:
                    stored = side.execute('SELECT library_id FROM library_identity').fetchone()
                    if stored is None or stored[0] != library:
                        raise ValueError('素材库备份标识不一致')
                    side.executemany('''INSERT INTO library_tags VALUES (?,?,?,?)
                        ON CONFLICT(library_id,name) DO UPDATE SET updated_ns=excluded.updated_ns,deleted=excluded.deleted
                        WHERE excluded.updated_ns>library_tags.updated_ns''',
                        ((library, *tag) for tag in tags if tag is not None))
                side.execute('INSERT OR IGNORE INTO images VALUES (?,?)', (digest, size))
                if side.execute('SELECT size FROM images WHERE sha256=?', (digest,)).fetchone()[0] != size:
                    raise ValueError('素材索引中的视频大小不一致')
                slots = ','.join('?' for _ in marks)
                if side.execute(f'''SELECT 1 FROM library_marks WHERE library_id=? AND sha256!=?
                    AND id IN ({slots}) LIMIT 1''', (library, digest, *(mark['id'] for mark in marks))).fetchone():
                    raise ValueError('素材库标记与视频指纹不一致')
                side.executemany('''INSERT INTO library_marks VALUES (?,?,?,?,?,?,?)
                    ON CONFLICT(library_id,id) DO UPDATE SET time=excluded.time,label=excluded.label,
                        updated_ns=excluded.updated_ns,deleted=excluded.deleted
                    WHERE excluded.updated_ns>library_marks.updated_ns AND excluded.sha256=library_marks.sha256''',
                    ((library, mark['id'], digest, mark['time'], mark['label'], mark['updated_ns'], mark['deleted'])
                     for mark in marks))
        except (OSError, sqlite3.Error, ValueError):
            failed = True
    return not failed


def clear_actions(db):
    """Remove action results from the main index and currently registered folders."""
    rows = db.execute('''SELECT DISTINCT s.root,l.relative_path FROM locations l
        JOIN sources s ON s.id=l.source_id''').fetchall()
    folders = set()
    for row in rows:
        root = Path(row['root'])
        directory = (root / row['relative_path']).parent
        if (directory.is_symlink() or not directory.exists() or directory.resolve() != directory
                or not directory.resolve().is_relative_to(root)):
            raise ValueError('素材目录不可用，请连接磁盘后再清除动作索引')
        if os.path.lexists(directory / FILENAME):
            folders.add(directory)
    for folder in folders:
        with closing(open_portable(folder)) as portable, portable:
            portable.execute('PRAGMA secure_delete=ON')
            portable.execute('DELETE FROM action_windows')
            portable.execute('DELETE FROM action_assets')
    if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='action_assets'").fetchone():
        db.execute('PRAGMA secure_delete=ON')
        count = db.execute('DELETE FROM action_assets').rowcount
    else:
        count = 0
    return {'clearedAssets':count}
