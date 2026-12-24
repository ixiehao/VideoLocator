"""Per-library catalog routing.

Only a location registry lives in the control directory. Every query and
mutation operates directly on a library's own SQLite catalog.
"""
from contextlib import closing, nullcontext
from copy import copy
import json
import os
from pathlib import Path
import sqlite3
import stat
import sys
import time

from index_storage import check_private, check_catalog_file, connect_catalog, create_private_file
import library_catalog_store as store
from library_catalog_migration import CATALOG_FILENAME
from library_catalog_migration import stage_library
from library_registry import LibraryRegistry
import library_marks
import portable_index
import video_index


class LibraryCatalogRouter:
    def __init__(self, control, components=None):
        self.registry = LibraryRegistry(control)
        self.components = components

    @staticmethod
    def _needs_scan(root):
        return Path(root) / '.VideoLocator.needs-scan'

    @staticmethod
    def _paused_scan(root):
        return Path(root) / '.VideoLocator.scan-paused'

    def _scan_intent(self, source):
        return self.registry.control / f'scan-{source}.pending'

    @staticmethod
    def _check_scan_marker(path):
        if path.name in {'.VideoLocator.needs-scan', '.VideoLocator.scan-paused'}:
            info = path.lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_size != 0:
                raise ValueError('扫描状态标记必须是空的普通文件')
        else:
            check_catalog_file(path)

    @staticmethod
    def _set_scan_marker(marker):
        try:
            fd = os.open(marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
            os.close(fd)
        except FileExistsError:
            LibraryCatalogRouter._check_scan_marker(marker)

    @staticmethod
    def _clear_scan_marker(marker):
        if os.path.lexists(marker):
            try:
                LibraryCatalogRouter._check_scan_marker(marker)
                marker.unlink(missing_ok=True)
            except FileNotFoundError:
                pass

    @classmethod
    def _request_scan(cls, root):
        cls._set_scan_marker(cls._needs_scan(root))

    def pause_scan(self, folder):
        root = Path(folder).expanduser().resolve(strict=True)
        source = next((item['id'] for item in self.registry.read() if item['root'] == str(root)), None)
        if source is None:
            raise ValueError('素材库还未完成登记')
        marker = self._needs_scan(root)
        if not os.path.lexists(marker) and not os.path.lexists(self._scan_intent(source)):
            return {'paused': False}
        self._request_scan(root)
        self._set_scan_marker(self._paused_scan(root))
        return {'paused': True}

    def initialize(self, legacy_path):
        """Switch to per-library storage. Caller holds the exclusive app lock."""
        legacy_path = Path(legacy_path)
        if not os.path.lexists(self.registry.path):
            items = []
            if os.path.lexists(legacy_path):
                with closing(connect_catalog(legacy_path, 'ro')) as legacy:
                    rows = legacy.execute('''SELECT s.id,s.root,ls.library_id FROM sources s
                        LEFT JOIN library_sources ls ON ls.source_id=s.id ORDER BY s.id''').fetchall()
                for row in rows:
                    root = Path(row['root'])
                    identity = row['library_id']
                    if not root.is_dir():
                        if identity:
                            items.append({'id':row['id'], 'root':str(root), 'library_id':identity})
                        continue
                    target = root / CATALOG_FILENAME
                    if not os.path.lexists(target):
                        try:
                            stage_library(legacy_path, row['id'])
                        except (OSError, sqlite3.Error, ValueError):
                            # A fresh per-folder index can be rebuilt from the videos.
                            self._request_scan(root)
                            store.create_library(root)
                    identity = video_index.portable_identity(root)
                    if not identity:
                        raise ValueError('素材库身份缺失，请重新添加文件夹')
                    store.open_library(root, identity)
                    items.append({'id':row['id'], 'root':str(root), 'library_id':identity})
            self.registry.write(items)
        if os.path.lexists(legacy_path):
            # Only remove the explicitly selected old total index after the
            # per-folder registry has been durably committed.
            with closing(connect_catalog(legacy_path, 'rw')) as legacy:
                legacy.execute('PRAGMA wal_checkpoint(TRUNCATE)')
            for suffix in ('-wal', '-shm', '-journal', ''):
                path = legacy_path.with_name(legacy_path.name + suffix)
                if os.path.lexists(path):
                    from index_storage import check_private
                    check_private(path)
                    path.unlink()
        return {'database':'各素材库文件夹 / VideoLocator.catalog.sqlite3', 'schemaVersion':1}

    def _available(self, *, only=None, excluding=None):
        available = []
        for item in self.registry.read():
            if item['root'] == excluding or (only is not None and item['id'] != only):
                continue
            try:
                root = Path(item['root'])
                if root.is_dir() and not os.path.lexists(root / CATALOG_FILENAME):
                    if video_index.portable_identity(root) != item['library_id']:
                        continue
                    self._request_scan(root)
                    try:
                        store.create_library(root)
                    except FileExistsError:
                        pass
                path, local_id = store.open_library(item['root'], item['library_id'])
            except (OSError, ValueError):
                continue
            available.append((item, path, local_id))
        return available

    def _library(self, source, available=None):
        if available is None:
            available = self._available()
        if source is None and available:
            return available[0]
        for item, path, local_id in available:
            if item['id'] == source:
                return item, path, local_id
        raise ValueError('素材库不可用，请连接原磁盘并重试')

    def _sources(self, available=None, *, current=None):
        entries = []
        engine = None
        if self.components and self.components.visual_enabled():
            engine = self.components.engine(self.components.selected())
        for item, path, source in self._available() if available is None else available:
            if current is not None and item['id'] == current[0]:
                local = current[1]
            else:
                with closing(connect_catalog(path, 'ro', private=False)) as db:
                    video_index.restrict_to_available_sources(db)
                    local = next((entry for entry in video_index.source_counts(db, engine) if entry['id'] == source), None)
            if local:
                entries.append({'id':item['id'], 'root':item['root'], 'count':local['count'],
                                'indexed_count':local['indexed_count'],
                                'picture_upgrade_count':local.get('picture_upgrade_count', 0)})
        return sorted(entries, key=lambda entry: entry['root'])

    def clean_sidecar_rows(self):
        removed, skipped = 0, 0
        for item in self.registry.read():
            root = Path(item['root'])
            library_removed = 0
            try:
                path, source = store.open_library(root, item['library_id'])
                with closing(connect_catalog(path, 'rw', private=False)) as db, db:
                    for table in ('locations', 'pending_locations'):
                        if not db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone():
                            continue
                        rows = db.execute(f'''SELECT relative_path FROM {table} WHERE source_id=?
                            AND (relative_path GLOB '._*' OR relative_path GLOB '*/._*')''', (source,)).fetchall()
                        for row in rows:
                            relative = row[0]
                            original = root / relative
                            if (not original.name.startswith('._') or not original.is_relative_to(root)
                                    or original.parent.resolve() != original.parent):
                                continue
                            try:
                                cleanup = video_index.is_appledouble(original)
                            except FileNotFoundError:
                                cleanup = root.is_dir()
                            except OSError:
                                continue
                            if cleanup:
                                library_removed += db.execute(
                                    f'DELETE FROM {table} WHERE source_id=? AND relative_path=?', (source, relative)).rowcount
            except (OSError, ValueError, sqlite3.Error):
                skipped += 1
            else:
                removed += library_removed
        return {'removedRows': removed, 'skippedLibraries': skipped}

    def scan(self, args, *, writer=nullcontext):
        root = Path(args.folder).expanduser().resolve(strict=True)
        if not root.is_dir() or root == Path(root.anchor):
            raise ValueError('请选择具体的素材文件夹')
        path = root / CATALOG_FILENAME
        owner = getattr(args, 'owner', None)
        progress = video_index.report_progress if getattr(args, 'progress', False) else None
        preflight = None

        def check_owner():
            if owner is not None and owner != os.getppid():
                raise SystemExit(130)

        if not os.path.lexists(path):
            discovery = video_index.VideoDiscovery(root)
            entries = discovery.preflight(progress, check_owner)
            preflight = (discovery, entries)
            try:
                path, source, identity = store.create_library(root, entries, check_root=discovery.check_root)
            except FileExistsError:
                with writer():
                    path, source, identity = store.relocate_library(root)
        else:
            with writer():
                path, source, identity = store.relocate_library(root)
        with writer():
            registered = self.registry.register(root, identity, verified_catalog=True)
            intent = self._scan_intent(registered['id'])
            self._set_scan_marker(intent)
            if preflight is not None:
                self._request_scan(root)
            self._clear_scan_marker(self._paused_scan(root))
        if progress and preflight is not None:
            progress('扫描登记 ' + json.dumps({'root': str(root), 'source_id': registered['id']}, ensure_ascii=False))
        paused = self._paused_scan(root)
        last_check = 0.0
        requested = preflight is not None

        def mark_dirty():
            nonlocal requested
            if not requested:
                self._request_scan(root)
                requested = True

        def check_pause():
            nonlocal last_check
            now = time.monotonic()
            if now - last_check < 0.15:
                return
            last_check = now
            check_owner()
            if os.path.lexists(paused):
                check_catalog_file(paused)
                raise video_index.ScanPaused()

        try:
            result = video_index.run_catalog(path, args, components=self.components, private=False,
                                             writer=writer, check_pause=check_pause,
                                             managed_source=source, preflight=preflight, before_write=mark_dirty)
            from video_moves import reconcile_finder_moves
            device = root.stat().st_dev
            others = []
            for item, candidate, other_source in self._available(excluding=str(root)):
                other_root = Path(item['root'])
                try:
                    if other_root.stat().st_dev == device:
                        others.append((other_root, candidate, other_source))
                except OSError:
                    continue
            if others:
                with closing(connect_catalog(path, 'rw', private=False)) as db:
                    result['relinked'] = reconcile_finder_moves(db, source, others, writer, check_pause)
        except video_index.ScanPaused:
            return {'paused': True, 'indexed': 0, 'reused': 0, 'unreadable': 0, 'missing': 0, 'source_id': registered['id']}
        with writer():
            self._clear_scan_marker(self._needs_scan(root))
            self._clear_scan_marker(self._paused_scan(root))
            self._clear_scan_marker(intent)
        return result | {'source_id': registered['id']}

    def route(self, args, *, writer=nullcontext):
        if args.command == 'scan':
            return self.scan(args)
        if args.command == 'auto-tag-suggest':
            from auto_tags import FEATURE_CACHE_LIMIT, suggest
            from component_manager import MODEL_ID
            item, path, source = self._library(args.source, self._available(only=args.source))
            if self.components is None:
                raise ValueError("一键加标签需要 SigLIP 2 和推理库。")
            cached = volume = None
            if args.session_features or args.session_context:
                # The context envelope adds one layer of escaping to the
                # feature cache JSON, along with the native volume identity.
                limit = FEATURE_CACHE_LIMIT + 16 * 1024 if args.session_context else FEATURE_CACHE_LIMIT
                data = sys.stdin.buffer.read(limit + 1)
                if args.session_context:
                    request = json.loads(data) if data and len(data) <= limit else {}
                    cached = request.get("features", "") if isinstance(request, dict) else ""
                    volume = request.get("volume") if isinstance(request, dict) else None
                else:
                    cached = data if len(data) <= limit else b""
            with closing(connect_catalog(path, 'ro', private=False)) as db:
                return suggest(
                    db, source, item, self.components.require_model(MODEL_ID), args.worker,
                    video_index.checked_video_location, video_index.report_progress if args.progress else None, cached,
                    volume=volume, dense=args.dense, full_calibrated=args.full_calibrated,
                )
        if args.command == 'move-video':
            if args.source == args.target:
                raise ValueError('请选择另一个素材库')
            from video_moves import move
            available = self._available()
            _, original, old_source = self._library(args.source, available)
            destination, catalog, new_source = self._library(args.target, available)
            with closing(connect_catalog(original, 'rw', private=False)) as origin, \
                 closing(connect_catalog(catalog, 'rw', private=False)) as target:
                return move(origin, old_source, args.relative, args.asset, target, new_source,
                            Path(destination['root']), writer, video_index.report_progress if args.progress else None)
        if args.command == 'pending-scans':
            folders, paused = [], []
            for item, _, _ in self._available():
                root = item['root']
                if not os.path.lexists(self._needs_scan(root)) and not os.path.lexists(self._scan_intent(item['id'])):
                    continue
                (paused if os.path.lexists(self._paused_scan(root)) else folders).append(root)
            return {'folders': folders, 'pausedFolders': paused}
        if args.command == 'remove-source':
            item, path, local_id = self._library(args.source)
            if item['root'] != args.root:
                raise ValueError('该素材文件夹的记录已变更，请刷新后重试')
            with closing(connect_catalog(path, 'ro', private=False)) as db:
                count = db.execute('SELECT count(*) FROM locations WHERE source_id=?', (local_id,)).fetchone()[0]
            self.registry.remove(item['id'])
            self._clear_scan_marker(self._scan_intent(item['id']))
            return {'removedLocations':count}
        if args.command == 'tag-legacy-list':
            return {'tags':[]}
        if args.command == 'tag-legacy-copy':
            return {'saved': True, 'copied': 0}
        if args.command == 'clear-index':
            count = sum(entry['count'] for entry in self._sources())
            for entry in self.registry.read():
                self._clear_scan_marker(self._scan_intent(entry['id']))
            self.registry.write([])
            return {'clearedAssets': count}
        if args.command == 'clear-action-index':
            total = 0
            for _, path, _ in self._available():
                with closing(connect_catalog(path, 'rw', private=False)) as db, db:
                    total += portable_index.clear_actions(db)['clearedAssets']
            return {'clearedAssets': total}
        if args.command == 'tag-copy':
            if args.source == args.target:
                raise ValueError('请选择不同的目标素材库')
            _, source_path, source_id = self._library(args.source)
            _, target_path, target_id = self._library(args.target)
            with closing(connect_catalog(source_path, 'ro', private=False)) as source_db:
                names = library_marks.tags(source_db, source_id)
            if args.labels:
                if not set(args.labels).issubset(names):
                    raise ValueError('部分标签已变化，请刷新后重试')
                names = [name for name in names if name in args.labels]
            with closing(connect_catalog(target_path, 'rw', private=False)) as target_db, target_db:
                target_db.execute('BEGIN IMMEDIATE')
                library_marks.ensure(target_db, target_id)
                result = library_marks.add_missing_tags(target_db, target_id, names)
            if not result['copied']:
                return result
            try:
                with closing(connect_catalog(target_path, 'rw', private=False)) as target_db, target_db:
                    library_marks.ensure(target_db, target_id)
            except (OSError, sqlite3.Error, ValueError):
                result['warning'] = '标签已保存在目标素材库，但未能更新附加备份。'
            return result
        if args.command == 'export':
            raise ValueError('该操作尚未接入独立素材库')
        available = self._available(only=args.source) if args.command in {'mark-commit', 'record-video-trash'} else self._available()
        if not available and args.command in {'browse', 'mark-search', 'visual-search', 'action-search'}:
            return {'total':0, 'page':0, 'page_size':100, 'indexed_assets':0, 'videos':[], 'sources':[], 'matched_frames':0}
        if not available and args.command == 'tag-search-list':
            return {'tags': []}
        source = getattr(args, 'source', None)
        if args.command == 'tag-import':
            source = args.target
        item, path, local_id = self._library(source, available)
        local_args = copy(args)
        if hasattr(local_args, 'source'):
            local_args.source = local_id
        if args.command == 'tag-import':
            local_args.target = local_id
        result = video_index.run_catalog(path, local_args, components=self.components, private=False, writer=writer)
        if isinstance(result, dict):
            for video in result.get('videos', []):
                video['source_id'] = item['id']
            if 'sources' in result:
                local = next((s for s in result['sources'] if s['id'] == local_id), None)
                result['sources'] = self._sources(available, current=(item['id'], local))
        return result
