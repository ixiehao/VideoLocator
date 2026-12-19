"""Stage a single library's legacy catalog beside its videos.

This module only creates a verified per-library copy.  It deliberately does
not remove the legacy catalog or switch the application to the new format.
"""

from contextlib import closing
import os
from pathlib import Path
import sqlite3
import tempfile
from itertools import zip_longest

import action_catalog
import embedding_search
from index_storage import check_private, check_catalog_file, connect_catalog, rename_exclusive, verify_catalog
import library_marks
import manual_marks
import video_index
import visual_catalog

CATALOG_FILENAME = 'VideoLocator.catalog.sqlite3'
ASSET_FILTER = 'asset_id IN (SELECT asset_id FROM locations WHERE source_id=?)'
SCOPED_TABLES = (
    ('sources', 'id=?'),
    ('assets', 'id IN (SELECT asset_id FROM locations WHERE source_id=?)'),
    ('locations', 'source_id=?'),
    ('library_sources', 'source_id=?'),
    ('library_marks', 'source_id=?'),
    ('library_tags', 'source_id=?'),
    ('library_renames', 'source_id=?'),
    ('library_legacy_sources', 'source_id=?'),
    ('visual_assets', ASSET_FILTER),
    ('visual_frames', ASSET_FILTER),
    ('visual_labels', 'frame_id IN (SELECT id FROM visual_frames WHERE ' + ASSET_FILTER + ')'),
    ('embedding_assets', ASSET_FILTER),
    ('embedding_frames', ASSET_FILTER),
    ('action_assets', ASSET_FILTER),
    ('action_windows', ASSET_FILTER),
    ('manual_marks', ASSET_FILTER),
    ('manual_tags', 'name IN (SELECT label FROM manual_marks WHERE ' + ASSET_FILTER + ')'),
)


def _exists(db, table):
    return bool(db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone())


def _verify_copy(old, new, source_id, identity):
    """Compare every copied value, including embeddings and tombstones."""
    verify_catalog(new)
    if new.execute('PRAGMA integrity_check').fetchone()[0] != 'ok':
        raise ValueError('迁移索引的完整性校验失败')
    if new.execute('PRAGMA foreign_key_check').fetchone():
        raise ValueError('迁移索引的关联校验失败')
    values = [row[0] for row in new.execute('SELECT library_id FROM catalog_identity')] if _exists(new, 'catalog_identity') else []
    if values != [identity]:
        raise ValueError('素材库身份校验失败')
    for table, predicate in SCOPED_TABLES:
        if not _exists(old, table):
            continue
        if not _exists(new, table):
            raise ValueError(f'迁移索引缺少数据表：{table}')
        columns = [row[1] for row in old.execute(f'PRAGMA table_info({table})')]
        target_columns = [row[1] for row in new.execute(f'PRAGMA table_info({table})')]
        if columns != target_columns:
            raise ValueError(f'迁移索引的数据结构不一致：{table}')
        order = ','.join(str(index + 1) for index in range(len(columns)))
        source_rows = old.execute(f'SELECT * FROM {table} WHERE {predicate} ORDER BY {order}', (source_id,))
        target_rows = new.execute(f'SELECT * FROM {table} ORDER BY {order}')
        for left, right in zip_longest(source_rows, target_rows):
            if left is None or right is None or tuple(left) != tuple(right):
                raise ValueError(f'迁移索引内容不一致：{table}')


def stage_library(legacy_path, source_id):
    """Copy and verify one library; leave the original untouched.

    Existing destination files are never replaced.  The caller must not
    delete the old index until every library is available and a separate,
    fully verified application migration has completed.
    """
    legacy_path = Path(legacy_path).resolve(strict=True)
    check_private(legacy_path)
    with closing(connect_catalog(legacy_path, 'ro')) as old:
        verify_catalog(old)
        old.execute('BEGIN')
        source = old.execute('SELECT id,root FROM sources WHERE id=?', (source_id,)).fetchone()
        if not source:
            raise ValueError('素材库不存在')
        if _exists(old, 'pending_locations') and old.execute(
                'SELECT 1 FROM pending_locations WHERE source_id=? LIMIT 1', (source_id,)).fetchone():
            raise ValueError('素材库仍有未完成的索引，请先完成扫描')
        root = Path(source['root'])
        if not root.is_dir() or root.resolve() != root:
            raise ValueError('素材库不可用，请连接磁盘后重试')
        identity = old.execute('SELECT library_id FROM library_sources WHERE source_id=?', (source_id,)).fetchone()
        if not identity or video_index.portable_identity(root) != identity[0]:
            raise ValueError('素材库身份无法核对，旧索引已保留')
        destination = root / CATALOG_FILENAME
        if os.path.lexists(destination):
            raise ValueError('素材库目录已有目标索引，旧索引已保留')

        # Legacy, globally scoped labels cannot be assigned to a library
        # without an explicit migration decision. Never silently drop them.
        if _exists(old, 'manual_tags') and old.execute('''SELECT 1 FROM manual_tags t
            WHERE NOT EXISTS (SELECT 1 FROM manual_marks m WHERE m.label=t.name AND m.deleted=0) LIMIT 1''').fetchone():
            raise ValueError('存在未关联素材库的旧标签，不能自动丢弃')
        if _exists(old, 'manual_tag_renames') and old.execute('SELECT 1 FROM manual_tag_renames LIMIT 1').fetchone():
            raise ValueError('存在旧版全局标签变更记录，不能自动丢弃')

        fd, name = tempfile.mkstemp(prefix='.videolocator-migration-', suffix='.sqlite3', dir=root)
        os.close(fd)
        temporary = Path(name)
        try:
            check_catalog_file(temporary)
            with closing(connect_catalog(temporary, 'rw', private=False)) as new:
                video_index.init(new)
                new.executescript(visual_catalog.SCHEMA + embedding_search.SCHEMA + action_catalog.SCHEMA)
                new.execute('CREATE TABLE catalog_identity (library_id TEXT PRIMARY KEY)')
                new.execute('INSERT INTO catalog_identity VALUES (?)', (identity[0],))
                counts = {}
                for table, predicate in SCOPED_TABLES:
                    if not _exists(old, table):
                        continue
                    cursor = old.execute(f'SELECT * FROM {table} WHERE {predicate}', (source_id,))
                    columns = len(cursor.description)
                    placeholders = ','.join('?' for _ in range(columns))
                    count = 0
                    while batch := cursor.fetchmany(512):
                        new.executemany(f'INSERT INTO {table} VALUES ({placeholders})', [tuple(row) for row in batch])
                        count += len(batch)
                    counts[table] = count
                    if new.execute(f'SELECT count(*) FROM {table}').fetchone()[0] != count:
                        raise ValueError(f'迁移索引校验失败：{table}')
                new.commit()
                _verify_copy(old, new, source_id, identity[0])
            with temporary.open('rb') as handle:
                os.fsync(handle.fileno())
            rename_exclusive(temporary, destination)
            directory_fd = os.open(root, os.O_RDONLY)
            try:
                os.fsync(directory_fd)
            finally:
                os.close(directory_fd)
            return {'catalog': str(destination), 'library_id': identity[0], 'counts': counts}
        finally:
            temporary.unlink(missing_ok=True)


def verify_staged(legacy_path, source_id):
    """Verify a previously staged copy, without changing either database.

    The caller must hold the legacy catalog's exclusive application lock for
    the entire staging, verification and eventual switch operation.
    """
    legacy_path = Path(legacy_path).resolve(strict=True)
    with closing(connect_catalog(legacy_path, 'ro')) as old:
        verify_catalog(old)
        old.execute('BEGIN')
        source = old.execute('''SELECT s.root,ls.library_id FROM sources s
            JOIN library_sources ls ON ls.source_id=s.id WHERE s.id=?''', (source_id,)).fetchone()
        if not source:
            raise ValueError('素材库身份无法核对，旧索引已保留')
        root = Path(source['root'])
        if not root.is_dir() or root.resolve() != root or video_index.portable_identity(root) != source['library_id']:
            raise ValueError('素材库不可用或身份不一致，旧索引已保留')
        if _exists(old, 'pending_locations') and old.execute(
                'SELECT 1 FROM pending_locations WHERE source_id=? LIMIT 1', (source_id,)).fetchone():
            raise ValueError('素材库仍有未完成的索引，请先完成扫描')
        destination = root / CATALOG_FILENAME
        with closing(connect_catalog(destination, 'ro', private=False)) as new:
            new.execute('BEGIN')
            _verify_copy(old, new, source_id, source['library_id'])
        return {'catalog': str(destination), 'library_id': source['library_id']}


def stage_all(legacy_path):
    """Stage and verify all libraries, preserving the legacy catalog.

    Existing staged files are reusable only if their entire contents match.
    The caller must hold the application's exclusive legacy catalog lock.
    No registry switch or removal of the legacy database is performed here.
    """
    legacy_path = Path(legacy_path).resolve(strict=True)
    with closing(connect_catalog(legacy_path, 'ro')) as old:
        verify_catalog(old)
        sources = [(row['id'], Path(row['root'])) for row in old.execute('SELECT id,root FROM sources ORDER BY id')]
        supported = {table for table, _ in SCOPED_TABLES} | {
            'pending_locations', 'library_migration', 'manual_tag_renames', 'sqlite_sequence',
            # Scan hints are recalculated in each destination catalog.
            'backup_file_revisions', 'backup_root_revisions', 'backup_scan_checkpoints',
        }
        unexpected = {row[0] for row in old.execute("SELECT name FROM sqlite_master WHERE type='table'")} - supported
        if unexpected:
            raise ValueError('旧索引包含未知数据表，不能自动迁移')
        if old.execute('''SELECT 1 FROM assets a WHERE NOT EXISTS
                (SELECT 1 FROM locations l WHERE l.asset_id=a.id) LIMIT 1''').fetchone():
            raise ValueError('旧索引包含无法关联到素材库的视频记录，不能自动丢弃')
        if _exists(old, 'manual_tags') and old.execute('''SELECT 1 FROM manual_tags t
            WHERE NOT EXISTS (SELECT 1 FROM manual_marks m WHERE m.label=t.name AND m.deleted=0) LIMIT 1''').fetchone():
            raise ValueError('存在未关联素材库的旧标签，不能自动丢弃')
        if _exists(old, 'manual_tag_renames') and old.execute('SELECT 1 FROM manual_tag_renames LIMIT 1').fetchone():
            raise ValueError('存在旧版全局标签变更记录，不能自动丢弃')
    for source_id, root in sources:
        if os.path.lexists(root / CATALOG_FILENAME):
            verify_staged(legacy_path, source_id)
        else:
            stage_library(legacy_path, source_id)
    # Verify everything again before reporting that staging is complete.
    return [verify_staged(legacy_path, source_id) | {'source_id': source_id} for source_id, _ in sources]
