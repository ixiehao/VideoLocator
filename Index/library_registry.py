"""Minimal private registry of library locations, never video index data.

The application must hold its exclusive registry lock for modifications.
An offline entry is retained so it can reappear when its volume is mounted.
"""

import json
import os
from pathlib import Path
import secrets
import tempfile
import uuid

from index_storage import check_private, exists
from library_catalog_store import catalog_files_are_absent


class LibraryRegistry:
    def __init__(self, control):
        self.control = Path(control)
        check_private(self.control, directory=True)
        self.path = self.control / 'libraries.json'

    def read(self):
        if not exists(self.path):
            return []
        check_private(self.path)
        data = json.loads(self.path.read_text(encoding='utf-8'))
        if not isinstance(data, dict) or data.get('version') != 1 or not isinstance(data.get('libraries'), list):
            raise ValueError('素材库登记文件已损坏')
        seen_ids, seen_roots = set(), set()
        for item in data['libraries']:
            if not isinstance(item, dict) or set(item) != {'id', 'root', 'library_id'}:
                raise ValueError('素材库登记文件已损坏')
            ident, root, library_id = item['id'], item['root'], item['library_id']
            if type(ident) is not int or ident <= 0 or not isinstance(root, str) or not Path(root).is_absolute():
                raise ValueError('素材库登记文件已损坏')
            try:
                if not isinstance(library_id, str) or str(uuid.UUID(library_id)) != library_id:
                    raise ValueError()
            except ValueError:
                raise ValueError('素材库身份无效') from None
            if ident in seen_ids or root in seen_roots:
                raise ValueError('素材库登记包含重复记录')
            seen_ids.add(ident)
            seen_roots.add(root)
        return data['libraries']

    def write(self, items):
        fd, name = tempfile.mkstemp(prefix='.libraries-', dir=self.control)
        temporary = Path(name)
        try:
            with os.fdopen(fd, 'w', encoding='utf-8') as handle:
                json.dump({'version': 1, 'libraries': items}, handle, ensure_ascii=False)
                handle.flush()
                os.fsync(handle.fileno())
            check_private(temporary)
            os.replace(temporary, self.path)
            directory_fd = os.open(self.control, os.O_RDONLY)
            try:
                os.fsync(directory_fd)
            finally:
                os.close(directory_fd)
        finally:
            temporary.unlink(missing_ok=True)

    def register(self, root, library_id, *, verified_catalog=False):
        root = Path(root).resolve(strict=True)
        if not root.is_dir():
            raise ValueError('素材库目录不可用')
        library_id = str(uuid.UUID(library_id))
        items = self.read()
        for item in items:
            if item['root'] == str(root):
                if item['library_id'] != library_id:
                    raise ValueError('此位置的素材库身份已变化，原记录未更改')
                return item
        same = [item for item in items if item['library_id'] == library_id]
        offline = [item for item in same if (
            catalog_files_are_absent(item['root']) if verified_catalog else not Path(item['root']).exists()
        )]
        if len(same) == 1 and len(offline) == 1:
            offline[0]['root'] = str(root)
            self.write(items)
            return offline[0]
        if same:
            raise ValueError('发现身份相同的多个素材库，无法安全判断是否为移动或复制')
        existing_ids = {item['id'] for item in items}
        ident = 0
        while not ident or ident in existing_ids:
            ident = secrets.randbits(62)
        item = {'id': ident, 'root': str(root), 'library_id': library_id}
        self.write(items + [item])
        return item

    def remove(self, source_id):
        items = self.read()
        remaining = [item for item in items if item['id'] != source_id]
        if len(remaining) == len(items):
            raise ValueError('素材库登记已变化，请刷新后重试')
        self.write(remaining)
