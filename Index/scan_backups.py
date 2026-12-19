"""Incremental reconciliation of per-folder backups after catalog discovery."""

from collections import defaultdict
from contextlib import closing
import hashlib
import os
from pathlib import Path
import stat

import action_catalog
import embedding_search
import library_marks
import manual_marks
import portable_index
import visual_catalog


SETUP = """
CREATE TABLE IF NOT EXISTS backup_file_revisions (
    asset_id INTEGER PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE, revision INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS backup_root_revisions (
    source_id INTEGER PRIMARY KEY REFERENCES sources(id) ON DELETE CASCADE, revision INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS backup_scan_checkpoints (
    source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
    relative_dir TEXT NOT NULL, file_stamp TEXT NOT NULL, catalog_stamp TEXT NOT NULL,
    PRIMARY KEY(source_id,relative_dir));
"""


def install(db):
    if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='backup_scan_checkpoints'").fetchone():
        return
    triggers = []
    for table in ('library_marks', 'library_tags', 'library_renames', 'visual_assets', 'embedding_assets', 'action_assets'):
        for event, ref in (('INSERT', 'new'), ('UPDATE', 'new'), ('DELETE', 'old')):
            statements = []
            if table not in ('library_tags', 'library_renames'):
                statements.append(f'''INSERT INTO backup_file_revisions SELECT {ref}.asset_id,1
                    WHERE EXISTS (SELECT 1 FROM assets WHERE id={ref}.asset_id)
                    ON CONFLICT(asset_id) DO UPDATE SET revision=revision+1;''')
            if table.startswith('library_'):
                statements.append(f'''INSERT INTO backup_root_revisions SELECT {ref}.source_id,1
                    WHERE EXISTS (SELECT 1 FROM sources WHERE id={ref}.source_id)
                    ON CONFLICT(source_id) DO UPDATE SET revision=revision+1;''')
            triggers.append(f"CREATE TRIGGER IF NOT EXISTS backup_{table}_{event.lower()} AFTER {event} ON {table}"
                            + " BEGIN " + ''.join(statements) + " END;")
    catalog_tables = manual_marks.SCHEMA + library_marks.SCHEMA + visual_catalog.SCHEMA + embedding_search.SCHEMA + action_catalog.SCHEMA
    db.executescript('BEGIN IMMEDIATE;' + catalog_tables + SETUP + ''.join(triggers) + 'COMMIT;')


def backup_stamp(directory):
    path = directory / portable_index.FILENAME
    try:
        info = path.lstat()
    except FileNotFoundError:
        return ''
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        return None
    if any(os.path.lexists(path.with_name(path.name + suffix)) for suffix in ('-wal', '-journal')):
        return None
    return ':'.join(str(value) for value in (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns))


def root_catalog_stamp(db, source):
    entry = db.execute('SELECT revision FROM backup_root_revisions WHERE source_id=?', (source,)).fetchone()
    revision = entry[0] if entry else 0
    membership = hashlib.blake2b(digest_size=16)
    # Root marks can refer to a video whose bytes are rediscovered in a different folder.
    for (asset,) in db.execute('SELECT DISTINCT asset_id FROM locations WHERE source_id=? ORDER BY asset_id', (source,)):
        membership.update(f'{asset}\n'.encode())
    return f'{revision}:{membership.hexdigest()}'


def member_stamp(revisions):
    digest = hashlib.blake2b(digest_size=16)
    for asset, revision in sorted(revisions.items()):
        digest.update(f'{asset}:{revision}\n'.encode())
    return digest.hexdigest()


def asset_revisions(db, assets):
    ids = tuple({row['asset_id'] for row in assets})
    values = dict.fromkeys(ids, 0)
    slots = ','.join('?' for _ in ids)
    values.update(db.execute(f'SELECT asset_id,revision FROM backup_file_revisions WHERE asset_id IN ({slots})', ids))
    return values


def folder_sync(db, directory, assets, source, identity, stamp, writer, check_pause):
    chunks = [assets[index:index + 64] for index in range(0, len(assets), 64)]
    if stamp == '':
        # A plain file record is already in the main catalog. A sidecar is needed
        # when there are captions/marks or analysis to recover, or one already exists.
        with writer():
            stamp = backup_stamp(directory)
            if stamp == '' and not any(portable_index.payload_keys(
                db, 'asset_id', {row['asset_id'] for row in group},
                ('visual_assets', 'embedding_assets', 'action_assets', 'library_marks')
            ) for group in chunks):
                revisions = {}
                for group in chunks:
                    revisions.update(asset_revisions(db, group))
                return ('', member_stamp(revisions))
    with writer():
        side = portable_index.open_portable(directory)
        stamp = backup_stamp(directory)
    versions = {}
    stable = stamp is not None
    with closing(side):
        for group in chunks:
            if check_pause: check_pause()
            with writer():
                if stable and backup_stamp(directory) != stamp:
                    stable = False
                with db, side:
                    portable_index.sync_assets(db, side, directory, group, {source: identity})
                    versions.update(asset_revisions(db, group))
                stamp = backup_stamp(directory)
    return (stamp, member_stamp(versions)) if stable and stamp is not None else None


def sync(db, source, root, *, skipped_directories=(), writer, check_pause):
    with writer():
        install(db)
        checkpoints = {row[0]: (row[1], row[2]) for row in db.execute(
            'SELECT relative_dir,file_stamp,catalog_stamp FROM backup_scan_checkpoints WHERE source_id=?', (source,))}
        root_state = (backup_stamp(root), root_catalog_stamp(db, source))
        needs_final_sync = root_state[0] is None or root_state != checkpoints.get('')
        if needs_final_sync:
            with db:
                identity = library_marks.ensure(db, source)
            root_state = (backup_stamp(root), root_catalog_stamp(db, source))
        else:
            identity = db.execute('SELECT library_id FROM library_sources WHERE source_id=?', (source,)).fetchone()[0]

    folders = defaultdict(list)
    for row in db.execute('''SELECT l.source_id,l.asset_id,l.relative_path,a.sha256,a.size_bytes,
                             COALESCE(r.revision,0) AS revision
                             FROM locations l JOIN assets a ON a.id=l.asset_id
                             LEFT JOIN backup_file_revisions r ON r.asset_id=a.id
                             WHERE l.source_id=? AND l.last_state='present' ''', (source,)):
        folders[(root / row['relative_path']).parent].append(row)
    updates = []
    for directory, assets in folders.items():
        if check_pause: check_pause()
        if any(directory.is_relative_to(item) for item in skipped_directories):
            continue
        relative = directory.relative_to(root).as_posix()
        current_stamp = root_state[0] if directory == root else backup_stamp(directory)
        members = member_stamp({row['asset_id']: row['revision'] for row in assets})
        if current_stamp is not None and checkpoints.get(relative) == (current_stamp, members):
            continue
        if directory.is_symlink() or not directory.resolve().is_relative_to(root):
            raise ValueError('素材目录已变更，请重新扫描')
        checkpoint = folder_sync(db, directory, assets, source, identity, current_stamp, writer, check_pause)
        needs_final_sync = True
        if checkpoint and checkpoints.get(relative) != checkpoint:
            updates.append((source, relative, *checkpoint))
    if not needs_final_sync:
        return
    with writer(), db:
        if (backup_stamp(root), root_catalog_stamp(db, source)) != root_state:
            library_marks.ensure(db, source)
            root_state = (backup_stamp(root), root_catalog_stamp(db, source))
        if root_state[0] and checkpoints.get('') != root_state:
            updates.append((source, '', *root_state))
        if updates:
            db.executemany('INSERT OR REPLACE INTO backup_scan_checkpoints VALUES (?,?,?,?)', updates)
