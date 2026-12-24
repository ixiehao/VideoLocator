#!/usr/bin/env python3
"""Create and query a local file catalog for explicitly selected folders."""

import argparse
import hashlib
import json
import os
import sqlite3
import stat
import subprocess
import sys
import time
import unicodedata
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing, nullcontext
from datetime import datetime, timezone
from pathlib import Path

from index_storage import (
    LEGACY_DATABASE, Storage, connect_catalog, copy_catalog, create_private_file, exists,
    local_directory, migration_result, verify_catalog,
)
import visual_catalog
import embedding_search
import component_manager
import portable_index
import action_catalog
import manual_marks
import library_marks

VIDEO_EXTENSIONS = {".mp4", ".mov", ".m4v", ".mkv", ".avi", ".webm", ".mpg", ".mpeg"}
SCAN_WRITE_BATCH = 64
SCAN_PUBLISH_INTERVAL = 0.35
EXTERNAL_WRITE_BATCH = 256
EXTERNAL_PUBLISH_INTERVAL = 3.0
LARGE_VIDEO_BYTES = 64 * 1024 * 1024
PENDING_UPSERT = '''INSERT INTO pending_locations(source_id,relative_path,search_path,size_bytes,device,inode,modified_ns,changed_ns)
    VALUES (?,?,?,?,?,?,?,?) ON CONFLICT(source_id,relative_path) DO UPDATE SET
    search_path=excluded.search_path,size_bytes=excluded.size_bytes,device=excluded.device,
    inode=excluded.inode,modified_ns=excluded.modified_ns,changed_ns=excluded.changed_ns'''


class ScanPaused(Exception):
    """A registered library will continue from its committed index batches."""


SCHEMA = """
CREATE TABLE sources (
    id INTEGER PRIMARY KEY,
    root TEXT NOT NULL UNIQUE
);
CREATE TABLE assets (
    id INTEGER PRIMARY KEY,
    sha256 TEXT NOT NULL UNIQUE CHECK (length(sha256) = 64),
    size_bytes INTEGER NOT NULL CHECK (size_bytes > 0)
);
CREATE TABLE locations (
    source_id INTEGER NOT NULL REFERENCES sources(id),
    relative_path TEXT NOT NULL,
    search_path TEXT NOT NULL,
    asset_id INTEGER NOT NULL REFERENCES assets(id),
    device INTEGER NOT NULL,
    inode INTEGER NOT NULL,
    modified_ns INTEGER NOT NULL,
    changed_ns INTEGER NOT NULL,
    last_state TEXT NOT NULL CHECK (last_state IN ('present', 'missing', 'unreadable')),
    PRIMARY KEY (source_id, relative_path)
);
CREATE INDEX locations_by_asset ON locations(asset_id);
"""


def normalized(text):
    return unicodedata.normalize("NFC", text).casefold()


def pending_row(source, relative, stamp):
    return (source, relative, normalized(relative), stamp[-1], *stamp[:4])


def signature(info):
    return (info.st_dev, info.st_ino, info.st_mtime_ns, info.st_ctime_ns, info.st_size)


def file_info(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_size <= 0:
        raise ValueError("需要非空普通文件")
    return info


def is_appledouble(path):
    """Avoid treating resource-fork companion files with video extensions as media."""
    if not path.name.startswith('._'):
        return False
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(path, flags), 'rb') as file:
        if not stat.S_ISREG(os.fstat(file.fileno()).st_mode):
            return False
        header = file.read(8)
    return header[:4] == b'\x00\x05\x16\x07' and header[4:] in (
        b'\x00\x01\x00\x00', b'\x00\x02\x00\x00')


def fingerprint(path, expected, progress=None):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(path, flags), "rb") as video:
        if signature(os.fstat(video.fileno())) != expected:
            raise ValueError("文件在读取前发生变化")
        digest = hashlib.sha256()
        total = 0
        last_report = time.monotonic()
        buffer = memoryview(bytearray(min(expected[-1], 4 * 1024 * 1024)))
        while size := video.readinto(buffer):
            digest.update(buffer[:size])
            total += size
            if progress and time.monotonic() - last_report >= 1:
                progress(f"正在读取 {path.name} · {total * 100 // expected[-1]}%")
                last_report = time.monotonic()
        if signature(os.fstat(video.fileno())) != expected:
            raise ValueError("文件在读取期间发生变化")
    if signature(file_info(path)) != expected:
        raise ValueError("文件位置在读取期间发生变化")
    return digest.hexdigest()


def init(db):
    db.execute("BEGIN IMMEDIATE")
    version = db.execute("PRAGMA user_version").fetchone()[0]
    if version == 0:
        for statement in SCHEMA.strip().rstrip(";").split(";"):
            db.execute(statement)
        db.execute("PRAGMA user_version = 1")
    elif version != 1:
        raise ValueError(f"不支持的索引版本：{version}")
    for statement in (manual_marks.SCHEMA + library_marks.SCHEMA).strip().rstrip(';').split(';'):
        db.execute(statement)
    db.execute('CREATE INDEX IF NOT EXISTS locations_by_file ON locations(device,inode)')
    db.execute('''CREATE TABLE IF NOT EXISTS pending_locations (
        id INTEGER PRIMARY KEY, source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
        relative_path TEXT NOT NULL, search_path TEXT NOT NULL, size_bytes INTEGER NOT NULL,
        device INTEGER NOT NULL, inode INTEGER NOT NULL, modified_ns INTEGER NOT NULL, changed_ns INTEGER NOT NULL,
        UNIQUE(source_id,relative_path))''')
    if not db.execute('SELECT 1 FROM library_migration WHERE id=1').fetchone():
        db.execute('INSERT OR IGNORE INTO library_legacy_sources SELECT id FROM sources')
        db.execute('INSERT INTO library_migration VALUES (1)')


def portable_identity(root):
    """Read a portable library identity without creating or modifying a file."""
    index = root / portable_index.FILENAME
    if not os.path.lexists(index):
        return None
    from index_storage import check_catalog_file
    check_catalog_file(index)
    with closing(sqlite3.connect(f"{index.as_uri()}?mode=ro", uri=True)) as side:
        if side.execute("PRAGMA application_id").fetchone()[0] != portable_index.APPLICATION_ID:
            raise ValueError("素材库中的同名文件不是 Video Locator 索引")
        if side.execute("PRAGMA user_version").fetchone()[0] != 1:
            raise ValueError("不支持的素材库索引版本")
        if not side.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='library_identity'").fetchone():
            return None
        row = side.execute("SELECT library_id FROM library_identity LIMIT 1").fetchone()
    return row[0] if row else None


def moved_source(db, root):
    """Find an unavailable source by its existing, private portable identity."""
    identity = portable_identity(root)
    if not identity:
        return None
    candidates = db.execute('''SELECT s.id,s.root FROM sources s JOIN library_sources ls ON ls.source_id=s.id
        WHERE ls.library_id=? AND s.root<>?''', (identity, str(root))).fetchall()
    missing = [item for item in candidates if not Path(item['root']).exists()]
    # A copied library can have the same identity. Never guess if any copy is
    # still available or more than one unavailable location could match.
    if len(candidates) != 1 or len(missing) != 1:
        return None
    return missing[0]['id']


def restrict_to_available_sources(db):
    """Hide unavailable or substituted libraries from read-side results."""
    rows = db.execute('''SELECT s.id,s.root,ls.library_id FROM main.sources s
        LEFT JOIN main.library_sources ls ON ls.source_id=s.id''').fetchall()
    visible = []
    for row in rows:
        try:
            root = Path(row['root'])
            if not root.is_dir() or root.resolve() != root:
                continue
            # Old catalogs may not yet have a library identity. Leave them
            # accessible for the existing migration path.
            if row['library_id']:
                if portable_identity(root) != row['library_id']:
                    continue
            visible.append((row['id'],))
        except (OSError, sqlite3.Error, ValueError, subprocess.SubprocessError):
            continue
    db.execute('CREATE TEMP TABLE available_source_ids (id INTEGER PRIMARY KEY)')
    db.executemany('INSERT INTO available_source_ids VALUES (?)', visible)
    db.execute('CREATE TEMP VIEW sources AS SELECT * FROM main.sources WHERE id IN (SELECT id FROM available_source_ids)')
    has_pending = db.execute("SELECT 1 FROM main.sqlite_master WHERE type='table' AND name='pending_locations'").fetchone()
    if has_pending and db.execute('SELECT 1 FROM main.pending_locations LIMIT 1').fetchone():
        db.execute('''CREATE TEMP VIEW assets AS SELECT * FROM main.assets UNION ALL
            SELECT -id,printf('%064x',id),size_bytes FROM main.pending_locations''')
        db.execute('''CREATE TEMP VIEW locations AS
            SELECT l.* FROM main.locations l WHERE l.source_id IN (SELECT id FROM available_source_ids)
                AND NOT EXISTS (SELECT 1 FROM main.pending_locations p WHERE p.source_id=l.source_id AND p.relative_path=l.relative_path)
            UNION ALL SELECT source_id,relative_path,search_path,-id,device,inode,modified_ns,changed_ns,'present'
                FROM main.pending_locations WHERE source_id IN (SELECT id FROM available_source_ids)''')
    else:
        db.execute('CREATE TEMP VIEW locations AS SELECT * FROM main.locations WHERE source_id IN (SELECT id FROM available_source_ids)')
    db.commit()


def prepare_scan(db, root):
    db.execute("BEGIN IMMEDIATE")
    existing = db.execute('''SELECT s.id,ls.library_id,ls.migrated FROM sources s LEFT JOIN library_sources ls
        ON ls.source_id=s.id WHERE s.root=?''', (str(root),)).fetchone()
    if existing and existing['library_id'] and portable_identity(root) != existing['library_id']:
        raise ValueError('素材库索引与原记录不一致，请确认连接了正确的磁盘；原有记录未更改。')
    if not existing:
        moved = moved_source(db, root)
        if moved is not None:
            db.execute("UPDATE sources SET root=? WHERE id=?", (str(root), moved))
        db.execute("INSERT INTO sources(root) VALUES (?) ON CONFLICT(root) DO NOTHING", (str(root),))
    source_id = db.execute("SELECT id FROM sources WHERE root = ?", (str(root),)).fetchone()[0]
    if not existing or not existing['migrated']:
        library_marks.ensure(db, source_id)
    return source_id


class VideoDiscovery:
    def __init__(self, root):
        self.root = root
        info = root.stat()
        self.identity = (info.st_dev, info.st_ino)
        self.skipped = set()

    def check_root(self):
        info = self.root.stat()
        if self.identity != (info.st_dev, info.st_ino):
            raise ValueError('扫描期间素材源发生变化，请重试')

    def _directory_error(self, error):
        path = Path(error.filename) if error.filename is not None else self.root
        if path == self.root or not path.is_relative_to(self.root):
            raise error
        self.skipped.add(path)
        print(f'{path.relative_to(self.root)}: {error.strerror}', file=sys.stderr)

    def files(self, check_pause=None):
        for directory, children, filenames in os.walk(self.root, onerror=self._directory_error, followlinks=False):
            if check_pause:
                check_pause()
            children.sort()
            parent = Path(directory)
            for name in sorted(filenames):
                if os.path.splitext(name)[1].lower() not in VIDEO_EXTENSIONS:
                    continue
                if check_pause:
                    check_pause()
                path = parent / name
                relative = path.relative_to(self.root).as_posix()
                try:
                    info = path.lstat()
                    if stat.S_ISLNK(info.st_mode):
                        continue
                    if not stat.S_ISREG(info.st_mode) or info.st_size <= 0:
                        raise ValueError('需要非空普通文件')
                    if name.startswith('._') and is_appledouble(path):
                        continue
                except (OSError, ValueError) as error:
                    print(f'{relative}: {error}', file=sys.stderr)
                    yield relative, None
                else:
                    yield relative, signature(info)
        self.check_root()

    def preflight(self, progress, check_owner=None):
        """Keep discovery rows in memory until they can be published with the new catalog."""
        preview = []

        def send():
            progress('扫描预览 ' + json.dumps({'root': str(self.root), 'videos': preview}, ensure_ascii=False))

        if progress:
            send()
        files = []
        published = 0
        for relative, stamp in self.files(check_owner):
            files.append((relative, stamp))
            if progress and stamp is not None and len(preview) < 32:
                device, inode, modified, changed, size = stamp
                preview.append({'asset_id': -1, 'source_id': -1, 'folder': str(self.root), 'relative_path': relative,
                                'device': device, 'inode': inode, 'modified_ns': modified, 'changed_ns': changed,
                                'size_bytes': size, 'is_indexed': False})
                if len(preview) in (1, 8, 16, 32):
                    send()
                    published = len(preview)
        if progress and len(preview) != published:
            send()
        return files


def scan(db, folder, progress=None, *, writer=nullcontext, check_pause=None, managed_source=None, preflight=None,
         before_write=None):
    root = Path(folder).expanduser().resolve(strict=True)
    if not root.is_dir() or root == Path(root.anchor):
        raise ValueError("请选择具体的素材文件夹")
    discovery, entries = preflight if preflight is not None else (VideoDiscovery(root), None)
    local = is_system_data_volume(discovery.identity[0])
    if managed_source is None:
        with writer(), db:
            source_id = prepare_scan(db, root)
    else:
        source_id = managed_source
    if progress: progress('已发现素材库，正在读取文件列表…')
    previous = {
        row["relative_path"]: row
        for row in db.execute(
            "SELECT locations.*, assets.size_bytes FROM locations JOIN assets ON assets.id = asset_id "
            "WHERE source_id = ?", (source_id,)
        )
    }
    previous_pending = {row[0]: tuple(row)[1:] for row in db.execute('''SELECT relative_path,device,inode,modified_ns,
        changed_ns,size_bytes FROM pending_locations WHERE source_id=?''', (source_id,))}
    counts = dict(indexed=0, reused=0, unreadable=0, missing=0)
    seen = set()
    pending = []
    last_discovery_publish = time.monotonic()
    published = 0
    discovered = []
    states = []
    cleared = []
    def publish_discovery():
        if not (discovered or states or cleared):
            return
        with writer(), db:
            if before_write:
                before_write()
            db.executemany(PENDING_UPSERT, discovered)
            db.executemany('UPDATE locations SET last_state=? WHERE source_id=? AND relative_path=?', states)
            db.executemany('DELETE FROM pending_locations WHERE source_id=? AND relative_path=?', cleared)
        discovered.clear()
        states.clear()
        cleared.clear()

    for relative, current in discovery.files(check_pause) if entries is None else entries:
        if entries is not None and check_pause: check_pause()
        seen.add(relative)
        old = previous.get(relative)
        saved = tuple(old[column] for column in ('device', 'inode', 'modified_ns', 'changed_ns', 'size_bytes')) if old else None
        if current is None:
            counts['unreadable'] += 1
            if old and old['last_state'] != 'unreadable':
                states.append(('unreadable', source_id, relative))
            if relative in previous_pending:
                cleared.append((source_id, relative))
        elif saved == current:
            counts['reused'] += 1
            if old['last_state'] != 'present':
                states.append(('present', source_id, relative))
            if relative in previous_pending:
                cleared.append((source_id, relative))
        else:
            pending.append((root / relative, relative, current))
            if previous_pending.get(relative) != current:
                discovered.append(pending_row(source_id, relative, current))
        if ((local and len(seen) - published >= (16 if not published else 256))
                or time.monotonic() - last_discovery_publish >= (SCAN_PUBLISH_INTERVAL if local else EXTERNAL_PUBLISH_INTERVAL)):
            if local:
                publish_discovery()
            published = len(seen)
            last_discovery_publish = time.monotonic()
            if progress: progress(f'已发现 {len(seen)} 个视频，正在读取文件列表…')
    discovery.check_root()
    skipped = discovery.skipped
    counts['unreadable'] += len(skipped)
    def is_missing(relative):
        return relative not in seen and not any((root / relative).is_relative_to(folder) for folder in skipped)

    # An unreadable subtree does not prove that its existing entries are gone.
    missing = [
        (source_id, path) for path, row in previous.items()
        if is_missing(path) and row["last_state"] != "missing"
    ]
    cleared.extend((source_id, relative) for relative in previous_pending if is_missing(relative))
    states.extend(('missing', *item) for item in missing)
    counts["missing"] = len(missing)
    publish_discovery()
    if pending and before_write:
        with writer():
            before_write()
    if progress: progress(f'已发现 {len(seen)} 个视频，正在后台创建索引…')
    index_pending(db, source_id, pending, counts, progress, local=local,
                  writer=writer, check_pause=check_pause)
    if progress and (pending or seen): progress('正在同步索引备份…')
    import scan_backups
    scan_backups.sync(db, source_id, root, skipped_directories=skipped, writer=writer, check_pause=check_pause)
    return counts


def is_system_data_volume(device):
    try:
        return Path('/System/Volumes/Data').stat().st_dev == device
    except OSError:
        return False


def index_pending(db, source_id, pending, counts, progress, *, local, writer, check_pause=None):
    """Read media outside SQLite write transactions, then publish small batches."""
    completed = []
    last_publish = time.monotonic()
    processed = 0
    interval = SCAN_PUBLISH_INTERVAL if local else EXTERNAL_PUBLISH_INTERVAL
    parallel = local and (os.cpu_count() or 1) >= 4
    compact = not local and len(pending) <= 64 and sum(item[2][-1] for item in pending) <= LARGE_VIDEO_BYTES // 2

    def publish():
        nonlocal last_publish, processed
        if not completed:
            return
        indexed = [(relative, current, digest) for relative, current, digest in completed if digest is not None]
        with writer(), db:
            db.executemany('INSERT INTO assets(sha256,size_bytes) VALUES (?,?) ON CONFLICT(sha256) DO NOTHING',
                           ((digest, current[-1]) for _, current, digest in indexed))
            db.executemany('''INSERT INTO locations
                SELECT ?,?,?,id,?,?,?,?,'present' FROM assets WHERE sha256=?
                ON CONFLICT(source_id,relative_path) DO UPDATE SET asset_id=excluded.asset_id,device=excluded.device,
                inode=excluded.inode,modified_ns=excluded.modified_ns,changed_ns=excluded.changed_ns,last_state='present' ''',
                ((source_id, relative, normalized(relative), *current[:4], digest) for relative, current, digest in indexed))
            db.executemany("UPDATE locations SET last_state='unreadable' WHERE source_id=? AND relative_path=?",
                           ((source_id, relative) for relative, _, digest in completed if digest is None))
            db.executemany('DELETE FROM pending_locations WHERE source_id=? AND relative_path=?',
                           ((source_id, relative) for relative, _, _ in completed))
        counts['indexed'] += len(indexed)
        processed += len(completed)
        completed.clear()
        last_publish = time.monotonic()
        if progress: progress(f'已索引 {counts["indexed"]} 个 · 已处理 {processed} / {len(pending)}')

    def read(item, report=None):
        path, _, expected = item
        try:
            if not check_pause:
                return fingerprint(path, expected, report), None

            def reading(message):
                check_pause()
                if report: report(message)

            return fingerprint(path, expected, reading), None
        except (OSError, ValueError) as error:
            return None, error

    with ExitStack() as resources:
        pool = None
        next_read = None
        for ordinal, item in enumerate(pending):
            if check_pause: check_pause()
            _, relative, current = item
            if next_read is not None:
                digest, error = next_read.result()
                next_read = None
            else:
                if current[-1] >= LARGE_VIDEO_BYTES:
                    if local or not processed:
                        publish()
                    if parallel and ordinal + 1 < len(pending) and pending[ordinal + 1][2][-1] >= LARGE_VIDEO_BYTES:
                        if pool is None:
                            pool = resources.enter_context(ThreadPoolExecutor(max_workers=1))
                        next_read = pool.submit(read, pending[ordinal + 1])
                digest, error = read(item, progress)
            if error is not None:
                counts['unreadable'] += 1
                print(f"{relative}: {error}", file=sys.stderr)
            if not local and not completed:
                last_publish = time.monotonic()
            completed.append((relative, current, digest))
            batch_size = SCAN_WRITE_BATCH if local else EXTERNAL_WRITE_BATCH
            if not compact and (len(completed) >= batch_size or time.monotonic() - last_publish >= interval):
                publish()
    publish()


def search(db, query, limit):
    return [dict(row) for row in db.execute(
        """
        SELECT asset_id, sources.root AS folder, relative_path, size_bytes, modified_ns, last_state
        FROM locations JOIN assets ON assets.id = asset_id JOIN sources ON sources.id = source_id
        WHERE last_state = 'present' AND instr(search_path, ?)
        ORDER BY modified_ns DESC, source_id, relative_path LIMIT ?
        """, (normalized(query), limit)
    )]


def visual_index_join(visual, embedding_engine):
    if not visual:
        return "", ()
    if embedding_engine:
        return embedding_search.index_join(embedding_engine)
    return "LEFT JOIN visual_assets v ON v.asset_id = l.asset_id AND v.engine = ?", (visual_catalog.ENGINE,)


def browse(db, query, source, page, days=0, indexed=False, model_dir=None, embedding_engine=None):
    """Return a bounded page and stable totals from a single SQLite snapshot."""
    if page < 0:
        raise ValueError("页码必须为非负整数")
    limit = 100
    if model_dir and embedding_engine is None:
        embedding_engine = embedding_search.profile(model_dir)["engine"]
    engine = embedding_engine or visual_catalog.ENGINE
    visual = embedding_search.has_embeddings(db) if embedding_engine else visual_catalog.is_ready(db)
    # Bind only the conditions in use so the planner can keep index ranges when
    # the query is empty or a source is selected.
    conditions = ["last_state = 'present'"]
    filters = []
    term = normalized(query)
    if term:
        conditions.append("instr(search_path, ?)")
        filters.append(term)
    if source is not None:
        conditions.append("source_id = ?")
        filters.append(source)
    cutoff = time.time_ns() - days * 86400 * 1_000_000_000 if days > 0 else 0
    conditions.append("modified_ns >= ?")
    filters.append(cutoff)
    match = " AND ".join(conditions)
    if indexed:
        match += " AND v.asset_id IS NOT NULL" if visual else " AND 0"
    filters = tuple(filters)
    table = "embedding_assets" if embedding_engine else "visual_assets"
    join, join_filters = visual_index_join(visual, embedding_engine)
    is_indexed = "v.asset_id IS NOT NULL" if visual else "0"
    db.execute("BEGIN")
    count = db.execute(f"SELECT count(*) FROM locations l {join} WHERE {match}", (*join_filters, *filters)).fetchone()[0]
    page = min(page, max(0, (count - 1) // limit))
    rows = db.execute(
        f"""
        SELECT l.asset_id, source_id, root AS folder, relative_path, size_bytes, modified_ns,
            device, inode, changed_ns, {"v.duration" if visual else "NULL"} AS duration,
            {is_indexed} AS is_indexed
        FROM locations l JOIN assets ON assets.id = l.asset_id JOIN sources ON sources.id = source_id {join}
        WHERE {match}
        ORDER BY modified_ns DESC, source_id, relative_path LIMIT ? OFFSET ?
        """, (*join_filters, *filters, limit, page * limit)
    )
    sources = source_counts(db, embedding_engine, visual=visual)
    indexed_assets = 0
    if visual:
        engines = (engine, engine + embedding_search.SHOT_ENGINE_SUFFIX) if embedding_engine else (engine,)
        placeholders = ",".join("?" for _ in engines)
        indexed_assets = db.execute(f"""
            SELECT count(DISTINCT v.asset_id) FROM {table} v WHERE v.engine IN ({placeholders}) AND
            EXISTS (SELECT 1 FROM locations l WHERE l.asset_id = v.asset_id AND l.last_state = 'present')
            """, engines).fetchone()[0]
    return {"total": count, "page": page, "page_size": limit, "indexed_assets": indexed_assets,
            "videos": [dict(row, is_indexed=bool(row["is_indexed"])) for row in rows],
            "sources": sources}


def source_counts(db, embedding_engine=None, *, visual=None):
    if visual is None:
        visual = embedding_search.has_embeddings(db) if embedding_engine else visual_catalog.is_ready(db)
    join, filters = visual_index_join(visual, embedding_engine)
    refresh = ""
    if visual and embedding_engine:
        refresh = ", count(CASE WHEN v.engine = ? AND v.duration > ? THEN 1 END) AS picture_upgrade_count"
        filters = (embedding_engine, embedding_search.LONG_VIDEO_SECONDS, *filters)
    rows = db.execute(
        f"""
        SELECT sources.id, root, count(relative_path) AS count,
            {"count(v.asset_id)" if visual else "0"} AS indexed_count {refresh}
        FROM sources LEFT JOIN locations l ON sources.id = l.source_id AND l.last_state = 'present'
        {join}
        GROUP BY sources.id ORDER BY root
        """, filters
    )
    return [dict(row) for row in rows]


def resolve_video(db, source, relative):
    row = db.execute(
        """
        SELECT root, device, inode, modified_ns, changed_ns, size_bytes
        FROM locations JOIN sources ON sources.id = source_id JOIN assets ON assets.id = asset_id
        WHERE source_id = ? AND relative_path = ? AND last_state = 'present'
        """, (source, relative)
    ).fetchone()
    if row is None:
        raise ValueError("素材记录已失效，请刷新索引")
    return {"path": checked_video_path(Path(row["root"]), relative, row)}


def checked_video_path(root, relative, stamp):
    return checked_video_location(root, relative, stamp)[0]


FILE_STAMP_FIELDS = ("device", "inode", "modified_ns", "changed_ns", "size_bytes")


def checked_video_location(root, relative, stamp, *, device=None, known_volume=False, observation=None):
    path = root / relative
    try:
        current = path.resolve(strict=True)
        if current != path or not current.is_relative_to(root):
            raise ValueError("文件已移动")
        observed = signature(file_info(current))
        observed = (observed[0], observed[1] & ((1 << 64) - 1), *observed[2:])
        expected = (stamp["device"], stamp["inode"] & ((1 << 64) - 1), *(stamp[key] for key in FILE_STAMP_FIELDS[2:]))
        if observed == expected:
            return str(current), dict(zip(FILE_STAMP_FIELDS, observed))
        if observed[0] == device:
            if known_volume and observed[1:] == expected[1:]:
                return str(current), dict(zip(FILE_STAMP_FIELDS, observed))
            if observation is not None:
                previous = (observation["inode"] & ((1 << 64) - 1), *(observation[key] for key in FILE_STAMP_FIELDS[2:]))
                if observed[1:] == previous:
                    return str(current), dict(zip(FILE_STAMP_FIELDS, observed))
        raise ValueError("文件已变更")
    except (OSError, ValueError, RuntimeError):
        raise ValueError("视频已移动、变更，或素材磁盘不可用。请重新扫描文件夹。") from None


def record_video_trash(db, source, relative, asset, revision):
    """Hide a recycled location while retaining its content index and marks for Put Back."""
    db.execute('BEGIN IMMEDIATE')
    if asset < 0:
        row = db.execute('''SELECT s.root,p.device,p.inode,p.size_bytes,p.modified_ns,p.changed_ns
            FROM pending_locations p JOIN sources s ON s.id=p.source_id
            WHERE p.source_id=? AND p.relative_path=? AND p.id=?''', (source, relative, -asset)).fetchone()
    else:
        row = db.execute('''SELECT s.root,l.device,l.inode,a.size_bytes,l.modified_ns,l.changed_ns
            FROM locations l JOIN sources s ON s.id=l.source_id JOIN assets a ON a.id=l.asset_id
            WHERE l.source_id=? AND l.relative_path=? AND l.asset_id=?''', (source, relative, asset)).fetchone()
    if not row or ':'.join(map(str, tuple(row)[1:])) != revision:
        raise ValueError('影片的索引记录已变化，请重新扫描素材库。')
    root = Path(row['root'])
    path = root / relative
    if not root.is_dir() or path.parent.resolve() != path.parent or not path.is_relative_to(root):
        raise ValueError('素材目录已变化，请重新扫描素材库。')
    try:
        path.lstat()
    except FileNotFoundError:
        pass
    else:
        raise ValueError('原位置已有文件，请重新扫描素材库。')
    db.execute("UPDATE locations SET last_state='missing' WHERE source_id=? AND relative_path=?", (source, relative))
    db.execute('DELETE FROM pending_locations WHERE source_id=? AND relative_path=?', (source, relative))
    return {'recorded': True}


def remove_source(db, source, root):
    db.execute("PRAGMA secure_delete = ON")
    db.execute("BEGIN IMMEDIATE")
    if not db.execute("SELECT 1 FROM sources WHERE id = ? AND root = ?", (source, root)).fetchone():
        raise ValueError("该素材文件夹的记录已变更，请刷新素材库后重试")
    assets = db.execute("SELECT DISTINCT asset_id FROM locations WHERE source_id = ?", (source,)).fetchall()
    removed = db.execute("DELETE FROM locations WHERE source_id = ?", (source,)).rowcount
    db.execute("DELETE FROM sources WHERE id = ?", (source,))
    db.executemany(
        "DELETE FROM assets WHERE id = ? AND NOT EXISTS (SELECT 1 FROM locations WHERE asset_id = assets.id)",
        assets,
    )
    return {"removedLocations": removed}


def report_progress(message):
    print("PROGRESS " + json.dumps(message, ensure_ascii=False), file=sys.stderr, flush=True)


def export(db):
    assets = {}
    for row in db.execute(
        """
        SELECT assets.id, sha256, size_bytes, source_id, relative_path, last_state
        FROM assets JOIN locations ON asset_id = assets.id
        ORDER BY assets.id, source_id, relative_path
        """
    ):
        asset = assets.setdefault(row["id"], {
            "assetId": row["id"], "fingerprint": {"algorithm": "SHA-256", "value": row["sha256"]},
            "sizeBytes": row["size_bytes"], "locations": [],
        })
        asset["locations"].append({
            "sourceId": row["source_id"], "relativePath": row["relative_path"],
            "lastScanState": row["last_state"],
        })
    return {
        "format": "local-video-file-catalog", "schemaVersion": 1,
        "createdAt": datetime.now(timezone.utc).isoformat(), "assets": list(assets.values()),
    }


def with_video_marks(db, result):
    """Attach active, library-scoped marks for videos on the current result page."""
    videos = result.get('videos', [])
    pairs = {(v['source_id'], v['asset_id']) for v in videos}
    marks = {pair: [] for pair in pairs}
    favorites = set()
    if pairs:
        placeholders = ','.join('(?,?)' for _ in pairs)
        params = [value for pair in pairs for value in pair]
        for row in db.execute(f'''SELECT source_id,asset_id,id,time,label,updated_ns FROM library_marks
            WHERE deleted=0 AND (source_id,asset_id) IN ({placeholders}) ORDER BY time,id''', params):
            pair = (row['source_id'], row['asset_id'])
            if row['label'] == library_marks.FAVORITE_LABEL:
                favorites.add(pair)
                continue
            marks[pair].append(
                {'id': row['id'], 'time': row['time'], 'label': row['label'], 'updated_ns': row['updated_ns']})
    for video in videos:
        pair = (video['source_id'], video['asset_id'])
        video['manual_marks'] = marks[pair]
        if pair in favorites:
            video['favorite'] = True
    return result


def run_catalog(path, args, legacy=None, components=None, *, private=True, writer=nullcontext, check_pause=None,
                managed_source=None, preflight=None, before_write=None):
    if args.command == "init":
        if not exists(path):
            if legacy and exists(legacy):
                copy_catalog(legacy, path)
                return migration_result(legacy, path) | {"schemaVersion": 1}
            create_private_file(path)
        with closing(connect_catalog(path, "rw", private=private)) as db, db:
            init(db)
            verify_catalog(db)
        return {"database": str(path), "schemaVersion": 1}

    mode = "rw" if args.command in {"scan", "remove-source", "clear-index", "visual-index", "action-index", 'clear-action-index', 'mark-add', 'mark-delete', 'mark-commit', 'mark-list', 'mark-search', 'tag-list', 'tag-search-list', 'tag-add', 'tag-rename', 'tag-delete', 'tag-copy', 'tag-legacy-copy', 'tag-import', 'record-video-trash'} else "ro"
    with closing(connect_catalog(path, mode, private=private)) as db, db:
        verify_catalog(db)
        if args.command in {'browse', 'search', 'visual-search', 'action-search', 'mark-search', 'tag-search-list'}:
            restrict_to_available_sources(db)
        model_dir = getattr(args, "model_dir", None)
        engine = None
        if components and model_dir is None and args.command in {"browse", "visual-search", "visual-index", 'action-search', 'mark-search'}:
            selected = components.selected()
            enabled = components.visual_enabled()
            if not enabled and args.command in ("visual-search", "visual-index"):
                raise ValueError("画面检索尚未启用，请在「模型与推理库」中开启。")
            engine = components.engine(selected) if enabled else None
            if engine and args.command not in ("browse", 'action-search', 'mark-search'):
                model_dir = components.require_model(selected)
        elif model_dir is None and (embedding_search.PROFILE / "profile.json").is_file():
            model_dir = embedding_search.PROFILE
        if args.command == "scan":
            return scan(db, args.folder, report_progress if getattr(args, 'progress', False) else None,
                        writer=writer, check_pause=check_pause, managed_source=managed_source, preflight=preflight,
                        before_write=before_write)
        if args.command == "search":
            if args.limit < 1:
                raise ValueError("结果数量必须大于 0")
            return search(db, args.query, args.limit)
        if args.command == "browse":
            return with_video_marks(db, browse(db, args.query, args.source, args.page, args.days, args.indexed, model_dir, engine))
        if args.command == "visual-search":
            favorites_only = getattr(args, 'favorites', False)
            result = (embedding_search.find(db, args.query, args.source, args.page, args.days, model_dir, args.group_by_video,
                                            favorites_only=favorites_only)
                      if model_dir else visual_catalog.find(db, args.query, args.source, args.page, args.days, args.group_by_video,
                                                            favorites_only=favorites_only))
            library = browse(db, "", None, 0, model_dir=model_dir, embedding_engine=engine)
            return with_video_marks(db, result | {"sources": library["sources"], "indexed_assets": library["indexed_assets"],
                             "videos": [dict(row, is_indexed=True) for row in result["videos"]]})
        if args.command == "visual-index":
            progress = report_progress if args.progress else None
            portable_index.sync(db, args.source, writer=writer)
            if model_dir:
                result = embedding_search.index(db, args.worker, resolve_video, model_dir, args.source, progress, writer=writer)
            else:
                result = visual_catalog.build_index(db, args.worker, resolve_video, args.source, progress, writer=writer)
            if result['analyzed']:
                if progress: progress('正在同步画面索引…')
                portable_index.sync(db, args.source, writer=writer)
            return result
        if args.command == 'action-index':
            if not components:
                raise ValueError('动作模型组件未配置')
            from action_components import ActionComponents
            runtime, model = ActionComponents(components).require()
            portable_index.sync(db, args.source, writer=writer)
            result = action_catalog.build(db, args.worker, resolve_video, runtime, model, args.action,
                                          args.source, report_progress if args.progress else None, writer=writer)
            if result['analyzed']:
                portable_index.sync(db, args.source, writer=writer)
            return result
        if args.command == 'action-search':
            result = action_catalog.find(db, args.action, args.source, args.page, args.include_uncertain,
                                         favorites_only=getattr(args, 'favorites', False))
            library = browse(db, '', None, 0, model_dir=model_dir, embedding_engine=engine)
            return with_video_marks(db, result | {'sources': library['sources'], 'indexed_assets': library['indexed_assets']})
        if args.command == 'mark-list':
            library_marks.ensure(db,args.source)
            return {'marks': library_marks.list_marks(db,args.source,args.asset)}
        if args.command == 'tag-list':
            library_marks.ensure(db,args.source)
            return library_marks.tags_with_counts(db, args.source)
        if args.command == 'tag-search-list':
            sources=db.execute('SELECT id FROM sources WHERE (? IS NULL OR id=?)',(args.source,args.source)).fetchall()
            for row in sources:
                try: library_marks.ensure(db,row[0])
                except (OSError,sqlite3.Error,ValueError): pass
            tags=db.execute('''SELECT DISTINCT name FROM library_tags WHERE deleted=0 AND name!=?
                AND (? IS NULL OR source_id=?) ORDER BY name COLLATE NOCASE''',
                            (library_marks.FAVORITE_LABEL,args.source,args.source)).fetchall()
            return {'tags':[row[0] for row in tags]}
        if args.command == 'tag-legacy-list':
            return {'tags':[r[0] for r in db.execute('''SELECT t.name FROM manual_tags t WHERE NOT EXISTS
                (SELECT 1 FROM manual_marks m WHERE m.label=t.name AND m.deleted=0) ORDER BY t.name''')]}
        if args.command in ('tag-add','tag-delete'):
            library_marks.ensure(db,args.source)
            result=(library_marks.add_tag(db,args.source,args.label) if args.command=='tag-add' else library_marks.delete_tag(db,args.source,args.label))
            db.commit()
            try: library_marks.ensure(db,args.source)
            except (OSError,sqlite3.Error,ValueError): result['warning']='标签已保存在本机，未能同步到素材库；请检查磁盘后重新打开标签库。'
            return result
        if args.command in ('tag-copy','tag-legacy-copy'):
            target=args.target
            library_marks.ensure(db,target)
            if args.command=='tag-copy':
                if args.source==target: raise ValueError('请选择不同的目标素材库')
                library_marks.ensure(db,args.source)
                names=library_marks.tags(db,args.source)
                if args.labels:
                    requested=set(args.labels)
                    if not requested.issubset(set(names)): raise ValueError('部分标签已变化，请刷新后重试')
                    names=[name for name in names if name in requested]
            else:
                names=[r[0] for r in db.execute('''SELECT t.name FROM manual_tags t WHERE NOT EXISTS
                    (SELECT 1 FROM manual_marks m WHERE m.label=t.name AND m.deleted=0)''')]
            result = library_marks.add_missing_tags(db, target, names)
            db.commit()
            try: library_marks.ensure(db,target)
            except (OSError,sqlite3.Error,ValueError): result['warning']='标签已复制到本机，未能同步到目标素材库；请检查磁盘后重新打开标签库。'
            return result
        if args.command == 'tag-import':
            names=library_marks.read_tag_export(args.file)
            library_marks.ensure(db,args.target)
            result = library_marks.add_missing_tags(db, args.target, names)
            db.commit()
            if not result['copied']:
                return result
            try: library_marks.ensure(db,args.target)
            except (OSError,sqlite3.Error,ValueError): result['warning']='标签已导入本机，未能同步到素材库；请检查磁盘后重新打开标签库。'
            return result
        if args.command == 'tag-rename':
            library_marks.ensure(db,args.source)
            assets=library_marks.rename(db,args.source,args.old,args.new)
            db.commit()
            warnings=0
            try: library_marks.ensure(db,args.source)
            except (OSError,sqlite3.Error,ValueError): warnings+=1
            for asset in assets:
                try: portable_index.sync(db,args.source,asset=asset,marks_only=True)
                except (OSError,sqlite3.Error,ValueError): warnings+=1
            result={'saved':True}
            if warnings: result['warning']='标签已在本机修改，部分视频目录未能同步；请检查磁盘后重新扫描。'
            return result
        if args.command == 'mark-search':
            for row in db.execute('SELECT id FROM sources WHERE (? IS NULL OR id=?)',(args.source,args.source)).fetchall():
                try: library_marks.ensure(db,row[0])
                except (OSError,sqlite3.Error,ValueError): pass
            db.commit()
            result=library_marks.search(db,args.query,args.source,args.page,args.exact)
            library=browse(db,'',None,0,model_dir=model_dir,embedding_engine=engine)
            return with_video_marks(db, result | {'sources':library['sources'],'indexed_assets':library['indexed_assets']})
        if args.command == 'mark-commit':
            with writer():
                resolve_video(db,args.source,args.relative)
                row=db.execute('SELECT asset_id FROM locations WHERE source_id=? AND relative_path=?', (args.source,args.relative)).fetchone()
                if args.asset is not None and row[0] != args.asset:
                    raise ValueError('视频已被替换，请重新打开视频后再标记。')
                marks = library_marks.commit_drafts(db, args.source, row[0], args.drafts)
                result = {'marks': [{key: mark[key] for key in ('id', 'time', 'label')}
                                    for mark in marks if not mark['deleted']]}
                try:
                    backed_up = portable_index.backup_draft_batch(db, args.source, row[0], marks)
                except (OSError, sqlite3.Error, ValueError):
                    backed_up = False
                if not backed_up:
                    result['warning'] = '标记已保存，但部分目录备份未能更新，请检查磁盘后重新扫描。'
                return result
        if args.command in ('mark-add','mark-delete'):
            resolve_video(db,args.source,args.relative)
            row=db.execute('SELECT asset_id FROM locations WHERE source_id=? AND relative_path=?', (args.source,args.relative)).fetchone()
            if args.asset is not None and row[0] != args.asset:
                raise ValueError('视频已被替换，请重新打开视频后再标记。')
            portable_index.sync(db,args.source,asset=row[0],marks_only=True)
            result=(library_marks.add_mark(db,args.source,row[0],args.time,args.label) if args.command=='mark-add'
                    else library_marks.delete_mark(db,args.source,row[0],args.id))
            db.commit()
            try:
                portable_index.sync(db,args.source,asset=row[0],marks_only=True)
            except (OSError, sqlite3.Error, ValueError):
                result['warning']='标记已保存在本机，但未能同步到视频目录；请检查磁盘后重新扫描。'
            return result
        if args.command == 'clear-action-index':
            return portable_index.clear_actions(db)
        if args.command == "remove-source":
            if not db.execute('SELECT 1 FROM sources WHERE id=? AND root=?',(args.source,args.root)).fetchone():
                raise ValueError('该素材文件夹的记录已变更，请刷新素材库后重试')
            try:
                portable_index.sync(db, args.source, include_missing=True)
                library_marks.verify_backup(db,args.source)
            except (OSError,sqlite3.Error,ValueError) as error:
                raise ValueError('无法备份素材库标签和标记，请连接磁盘并确保素材目录可写后重试。'+str(error)) from None
            return remove_source(db, args.source, args.root)
        if args.command == "resolve-video":
            return resolve_video(db, args.source, args.relative)
        if args.command == 'record-video-trash':
            return record_video_trash(db, args.source, args.relative, args.asset, args.revision)
        if args.command == "export":
            return export(db)
        if args.command == "clear-index":
            db.execute("PRAGMA secure_delete = ON")
            db.execute("BEGIN IMMEDIATE")
            count = db.execute("SELECT count(*) FROM assets").fetchone()[0]
            db.execute("DELETE FROM locations")
            db.execute("DELETE FROM assets")
            db.execute("DELETE FROM sources")
            return {"clearedAssets": count}
    raise ValueError("不支持的索引操作")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--db", type=Path, help="使用独立测试库，跳过应用的存储设置")
    parser.add_argument("--test-control", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--model-dir", type=Path, help="仅用于独立测试库的本机模型")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("init")
    commands.add_parser("pending-scans")
    commands.add_parser('clean-sidecar-rows', help='清理误收录的 AppleDouble 索引条目')
    commands.add_parser("pause-scan").add_argument("folder")
    scan_command = commands.add_parser("scan")
    scan_command.add_argument("folder")
    scan_command.add_argument("--owner", type=int, help=argparse.SUPPRESS)
    scan_command.add_argument("--progress", action="store_true")
    query = commands.add_parser("search")
    query.add_argument("query")
    query.add_argument("--limit", type=int, default=100)
    library = commands.add_parser("browse")
    library.add_argument("query", default="", nargs="?")
    library.add_argument("--source", type=int)
    library.add_argument("--page", type=int, default=0)
    library.add_argument("--days", type=int, default=0)
    library.add_argument("--indexed", action="store_true")
    visual = commands.add_parser("visual-search")
    visual.add_argument("query")
    visual.add_argument("--source", type=int)
    visual.add_argument("--page", type=int, default=0)
    visual.add_argument("--days", type=int, default=0)
    visual.add_argument("--group-by-video", action="store_true")
    visual.add_argument("--favorites", action="store_true")
    analyze = commands.add_parser("visual-index")
    analyze.add_argument("--worker", required=True)
    analyze.add_argument("--source", type=int)
    analyze.add_argument("--progress", action="store_true")
    suggest = commands.add_parser("auto-tag-suggest")
    suggest.add_argument("--worker", required=True)
    suggest.add_argument("--source", type=int, required=True)
    suggest.add_argument("--progress", action="store_true")
    suggest.add_argument("--dense", action="store_true")
    suggest.add_argument("--full-calibrated", action="store_true")
    session = suggest.add_mutually_exclusive_group()
    session.add_argument("--session-features", action="store_true", help=argparse.SUPPRESS)
    session.add_argument("--session-context", action="store_true", help=argparse.SUPPRESS)
    action_index = commands.add_parser('action-index')
    action_index.add_argument('--worker', required=True)
    action_index.add_argument('--action', required=True, choices=tuple(action_catalog.ACTIONS))
    action_index.add_argument('--source', type=int)
    action_index.add_argument('--progress', action='store_true')
    action_search = commands.add_parser('action-search')
    action_search.add_argument('--favorites', action='store_true')
    action_search.add_argument('--action', required=True, choices=tuple(action_catalog.ACTIONS))
    action_search.add_argument('--source', type=int)
    action_search.add_argument('--page', type=int, default=0)
    action_search.add_argument('--include-uncertain', action='store_true')
    commands.add_parser('clear-action-index')
    marklist=commands.add_parser('mark-list')
    marklist.add_argument('source',type=int)
    marklist.add_argument('asset',type=int)
    commands.add_parser('tag-list').add_argument('source',type=int)
    commands.add_parser('tag-search-list').add_argument('--source',type=int)
    commands.add_parser('tag-legacy-list')
    for name in ('tag-add','tag-delete'):
        tag=commands.add_parser(name)
        tag.add_argument('source',type=int)
        tag.add_argument('label')
    copy=commands.add_parser('tag-copy')
    copy.add_argument('source',type=int)
    copy.add_argument('target',type=int)
    copy.add_argument('labels',nargs='*')
    commands.add_parser('tag-legacy-copy').add_argument('target',type=int)
    imported=commands.add_parser('tag-import')
    imported.add_argument('target',type=int)
    imported.add_argument('file',type=Path)
    rename=commands.add_parser('tag-rename')
    rename.add_argument('source',type=int)
    rename.add_argument('old')
    rename.add_argument('new')
    marked=commands.add_parser('mark-search')
    marked.add_argument('query',nargs='?',default='')
    marked.add_argument('--source',type=int)
    marked.add_argument('--page',type=int,default=0)
    marked.add_argument('--exact',action='store_true')
    for name in ('mark-add','mark-delete'):
        mark=commands.add_parser(name)
        mark.add_argument('--asset', type=int, help=argparse.SUPPRESS)
        mark.add_argument('source',type=int)
        mark.add_argument('relative')
        if name=='mark-add':
            mark.add_argument('time',type=float)
            mark.add_argument('label')
        else:
            mark.add_argument('id')
    commit = commands.add_parser('mark-commit', help='从标准输入接收并提交一批视频标记')
    commit.add_argument('--asset', type=int, required=True)
    commit.add_argument('source', type=int)
    commit.add_argument('relative')
    removal = commands.add_parser("remove-source")
    removal.add_argument("source", type=int)
    removal.add_argument("root")
    video = commands.add_parser("resolve-video")
    video.add_argument("source", type=int)
    video.add_argument("relative")
    trash = commands.add_parser('record-video-trash')
    trash.add_argument('source', type=int)
    trash.add_argument('--asset', type=int, required=True)
    trash.add_argument('--revision', required=True)
    trash.add_argument('relative')
    move = commands.add_parser('move-video')
    move.add_argument('source', type=int)
    move.add_argument('asset', type=int)
    move.add_argument('target', type=int)
    move.add_argument('relative')
    move.add_argument('--progress', action='store_true')
    commands.add_parser("export")
    commands.add_parser("storage")
    location = commands.add_parser("set-storage")
    location.add_argument("folder", type=Path, nargs="?", help="留空恢复默认位置")
    commands.add_parser("clear-index")
    commands.add_parser("clear-previews")
    component_commands = {"components", "model-state", "set-visual-enabled", "install-runtime", "install-model", "import-model", "use-model",
                          'install-action-runtime', 'install-action-model'}
    commands.add_parser("components")
    commands.add_parser("model-state")
    commands.add_parser("set-visual-enabled").add_argument("enabled", choices=("on", "off"))
    for name in ("install-runtime", "install-model", "import-model", 'install-action-runtime', 'install-action-model'):
        action = commands.add_parser(name)
        if name == "import-model":
            action.add_argument("--folder", required=True, type=Path)
        else:
            action.add_argument("--location", type=Path)
        action.add_argument("--progress", action="store_true")
    commands.add_parser("use-model").add_argument("model")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        if args.command == 'mark-commit':
            args.drafts = library_marks.read_draft_batch(sys.stdin.buffer)
        if args.model_dir and not args.db:
            raise ValueError("自定义评测模型只能用于独立测试库")
        def manager(path):
            if component_manager.REGISTRY.is_file():
                return component_manager.Components(path / "Components")
            if args.command in component_commands:
                raise ValueError("组件目录仅在应用包内可用")
            return None

        def run_components(components):
            progress = report_progress if getattr(args, "progress", False) else lambda _: None
            return components.run(args, progress)

        if args.db:
            if args.command not in {
                "init", "scan", "remove-source", "search", "browse", "resolve-video", "record-video-trash", "export",
                "visual-index", "visual-search", 'action-index', 'action-search', 'clear-action-index',
                'mark-list', 'mark-search', 'mark-add', 'mark-delete', 'mark-commit', 'tag-list', 'tag-search-list', 'tag-add', 'tag-rename', 'tag-delete', 'tag-copy', 'tag-legacy-list', 'tag-legacy-copy', 'tag-import'
            } | component_commands:
                raise ValueError("存储设置和清除仅适用于应用管理的目录")
            path = args.db.expanduser()
            if path.suffix not in {".sqlite", ".sqlite3", ".db"}:
                raise ValueError("独立索引库需要 SQLite 文件扩展名")
            directory = local_directory(path.parent)
            components = manager(directory)
            result = (run_components(components) if args.command in component_commands
                      else run_catalog(directory / path.name, args, components=components))
        else:
            if args.test_control:
                test_control = args.test_control.expanduser().resolve()
                if not test_control.is_relative_to(Path('/private/tmp')):
                    raise ValueError('隔离测试目录必须位于 /private/tmp')
                storage = Storage(test_control)
            else:
                storage = Storage()
            components = manager(storage.control)
            if args.command in component_commands:
                result = run_components(components)
            elif args.command == 'auto-tag-suggest':
                # Read-only inference owns no catalog write or storage lock.
                from library_catalog_router import LibraryCatalogRouter
                result = LibraryCatalogRouter(storage.control, components).route(args)
            else:
                from library_catalog_router import LibraryCatalogRouter
                router = LibraryCatalogRouter(storage.control, components)
                catalog_edits = {
                    'mark-list', 'mark-add', 'mark-delete', 'mark-commit', 'mark-search', 'tag-list', 'tag-search-list',
                    'tag-add', 'tag-delete', 'tag-rename', 'tag-copy', 'tag-import', 'tag-legacy-list', 'tag-legacy-copy',
                    'record-video-trash',
                }
                indexing = {'scan', 'visual-index', 'action-index', 'move-video'}
                concurrent_reads = {'browse', 'search', 'resolve-video', 'visual-search', 'action-search'}
                shared = indexing | catalog_edits | concurrent_reads | {'pause-scan', 'pending-scans', 'storage'}
                with storage.locked(shared=args.command in shared):
                    if args.command == 'init':
                        result = router.initialize(storage.legacy_database())
                        router.clean_sidecar_rows()
                    elif args.command == 'clean-sidecar-rows':
                        result = router.clean_sidecar_rows()
                    elif args.command == "storage":
                        result = {
                            "database": "各素材库文件夹 / VideoLocator.catalog.sqlite3",
                            "previewCache": str(storage.preview_dir()),
                        }
                    elif args.command == "set-storage":
                        raise ValueError('索引固定保存在各素材库文件夹中')
                    elif args.command == "clear-previews":
                        result = {"clearedPreviews": storage.clear_previews()}
                    elif args.command in indexing:
                        with storage.scan_locked(), storage.catalog_writer() as writer:
                            result = (router.scan(args, writer=writer) if args.command == 'scan'
                                      else router.route(args, writer=writer))
                    elif args.command == 'pause-scan':
                        with storage.catalog_writer() as writer, writer():
                            result = router.pause_scan(args.folder)
                    elif args.command == 'mark-commit':
                        with storage.catalog_writer() as writer:
                            result = router.route(args, writer=writer)
                    elif args.command in catalog_edits:
                        with storage.catalog_writer() as writer, writer():
                            result = router.route(args)
                    else:
                        result = router.route(args)
        print(json.dumps(result, ensure_ascii=False, indent=2))
        if "cleanupError" in result:
            return 1
    except (OSError, sqlite3.Error, ValueError, subprocess.SubprocessError) as error:
        print(f"索引操作失败：{error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
