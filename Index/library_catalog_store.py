"""Open and relocate an individual library catalog with identity checks."""

from contextlib import closing
import os
import sys
from pathlib import Path
import re
import sqlite3
import uuid

from index_storage import connect_catalog, publish_database, verify_catalog
from library_catalog_migration import CATALOG_FILENAME
import library_marks
import portable_index
import scan_backups
from video_index import init, portable_identity, pending_row, PENDING_UPSERT


def catalog_files_are_absent(root):
    root = Path(root)
    for name in (CATALOG_FILENAME, portable_index.FILENAME):
        try:
            (root / name).lstat()
        except FileNotFoundError:
            continue
        except OSError:
            return False
        return False
    return True


def create_library(root, discovered=(), *, check_root=None):
    """Create an empty catalog in an explicit library directory.

    An existing catalog is never replaced. Callers must serialize creation for
    the library and register it only after this function succeeds.
    """
    root = Path(root).resolve(strict=True)
    if not root.is_dir() or root == Path(root.anchor):
        raise ValueError('请选择具体的素材文件夹')
    catalog = root / CATALOG_FILENAME
    if os.path.lexists(catalog):
        raise ValueError('素材库已有索引，不能覆盖')
    with closing(sqlite3.connect(':memory:')) as db:
        db.row_factory = sqlite3.Row
        db.execute('PRAGMA foreign_keys=ON')
        with db:
            init(db)
            cursor = db.execute('INSERT INTO sources(root) VALUES (?)', (str(root),))
            source = cursor.lastrowid
            if check_root:
                check_root()
            identity = str(uuid.uuid4())
            if portable_index.create_root_backup(root, identity):
                db.execute('INSERT INTO library_sources VALUES (?,?,1)', (source, identity))
            else:
                identity = library_marks.ensure(db, source)
            db.execute('CREATE TABLE catalog_identity (library_id TEXT PRIMARY KEY)')
            db.execute('INSERT INTO catalog_identity VALUES (?)', (identity,))
            db.executemany(PENDING_UPSERT, (pending_row(source, relative, stamp)
                                          for relative, stamp in discovered if stamp is not None))
        scan_backups.install(db)
        if check_root:
            check_root()
        publish_database(db, catalog)
    return catalog, source, identity


def _checked_source(db, expected_identity):
    verify_catalog(db)
    rows = db.execute('SELECT id,root FROM sources').fetchall()
    identities = db.execute('SELECT library_id FROM catalog_identity').fetchall()
    if len(rows) != 1 or len(identities) != 1 or identities[0][0] != expected_identity:
        raise ValueError('素材库索引身份不一致，已保留原有记录')
    scoped = db.execute('SELECT library_id FROM library_sources WHERE source_id=?', (rows[0]['id'],)).fetchone()
    if not scoped or scoped[0] != expected_identity:
        raise ValueError('素材库索引身份不一致，已保留原有记录')
    return rows[0]


def open_library(root, expected_identity):
    """Validate and return the catalog path and its internal source id."""
    root = Path(root).resolve(strict=True)
    if not root.is_dir() or portable_identity(root) != expected_identity:
        raise ValueError('素材库不可用或身份不一致')
    catalog = root / CATALOG_FILENAME
    with closing(connect_catalog(catalog, 'ro', private=False)) as db:
        source = _checked_source(db, expected_identity)
        if source['root'] == str(root):
            return catalog, source['id']
        if not (_windows_root_on_posix(source['root']) or _same_path_under_macos_mount(source['root'], root)):
            raise ValueError('素材库位置已变化，请先重新关联')
    # Model commands resolve media from sources.root. Rebind a confirmed
    # Windows path or macOS mount alias after closing the read connection.
    try:
        catalog, source_id, _ = relocate_library(root, expected_identity, automatic=True)
    except sqlite3.Error as error:
        raise ValueError('无法更新素材库在本机的位置') from error
    return catalog, source_id


def _windows_root_on_posix(path):
    return os.name == 'posix' and re.match(r'^[A-Za-z]:[/\\]', path) is not None


def _same_path_under_macos_mount(old, current):
    previous, mounted = Path(old).parts, Path(current).parts
    return (sys.platform == 'darwin' and len(previous) >= 3 and len(mounted) >= 3
            and previous[:2] == mounted[:2] == ('/', 'Volumes') and previous[3:] == mounted[3:])


def relocate_library(root, expected_identity=None, *, automatic=False):
    """Update a moved library once its previous catalog files are absent."""
    root = Path(root).resolve(strict=True)
    identity = portable_identity(root) if root.is_dir() else None
    if not identity or (expected_identity is not None and identity != expected_identity):
        raise ValueError('素材库不可用或身份不一致')
    catalog = root / CATALOG_FILENAME
    with closing(connect_catalog(catalog, 'rw', private=False)) as db, db:
        source = _checked_source(db, identity)
        stored_root = source['root']
        if stored_root != str(root):
            windows_root = _windows_root_on_posix(stored_root)
            mount_alias = automatic and _same_path_under_macos_mount(stored_root, root)
            if automatic and not (windows_root or mount_alias):
                raise ValueError('素材库位置已变化，请先重新关联')
            if not (windows_root or mount_alias) and not catalog_files_are_absent(stored_root):
                raise ValueError('原位置仍存有索引，无法区分移动和复制')
            updated = db.execute('UPDATE sources SET root=? WHERE id=? AND root=?',
                                 (str(root), source['id'], stored_root))
            if updated.rowcount != 1:
                raise ValueError('素材库位置已变化，请重试')
    return catalog, source['id'], identity
