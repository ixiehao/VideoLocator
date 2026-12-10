"""Library-scoped user tags and timestamp marks."""

from contextlib import closing
from pathlib import Path
import json
import math
import os
import stat
import time
import uuid
import manual_marks

FAVORITE_LABEL = '\x1fvideolocator.favorite'


def favorite_filter(enabled):
    if not enabled:
        return '', ()
    return (''' AND EXISTS (SELECT 1 FROM library_marks f WHERE f.source_id=locations.source_id
                 AND f.asset_id=locations.asset_id AND f.deleted=0 AND f.label=?)''', (FAVORITE_LABEL,))


SCHEMA = """
CREATE TABLE IF NOT EXISTS library_sources (source_id INTEGER PRIMARY KEY REFERENCES sources(id) ON DELETE CASCADE, library_id TEXT NOT NULL, migrated INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS library_marks (source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE, id TEXT NOT NULL, asset_id INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE, time REAL NOT NULL, label TEXT NOT NULL, updated_ns INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(source_id,id));
CREATE INDEX IF NOT EXISTS library_marks_asset ON library_marks(source_id,asset_id,deleted,time);
CREATE INDEX IF NOT EXISTS library_marks_by_asset ON library_marks(asset_id);
CREATE TABLE IF NOT EXISTS library_tags (source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE, name TEXT NOT NULL, updated_ns INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(source_id,name));
CREATE TABLE IF NOT EXISTS library_renames (source_id INTEGER NOT NULL REFERENCES sources(id) ON DELETE CASCADE, old_name TEXT NOT NULL, new_name TEXT NOT NULL, updated_ns INTEGER NOT NULL, PRIMARY KEY(source_id,old_name));
CREATE TABLE IF NOT EXISTS library_legacy_sources (source_id INTEGER PRIMARY KEY REFERENCES sources(id) ON DELETE CASCADE);
CREATE TABLE IF NOT EXISTS library_migration (id INTEGER PRIMARY KEY CHECK(id=1));
"""


def ensure(db, source):
    import portable_index
    row=db.execute('SELECT root FROM sources WHERE id=?',(source,)).fetchone()
    if not row: raise ValueError('素材库不存在，请重新选择')
    root=Path(row['root'])
    if not root.is_dir() or root.resolve()!=root: raise ValueError('素材库不可用，请连接磁盘后重试')
    with closing(portable_index.open_portable(root)) as side, side:
        identity=side.execute('SELECT library_id FROM library_identity LIMIT 1').fetchone()
        current=db.execute('SELECT library_id,migrated FROM library_sources WHERE source_id=?',(source,)).fetchone()
        if current and identity and current['library_id']!=identity[0]:
            raise ValueError('素材库索引与当前记录不一致，请重新添加素材库')
        lib=current['library_id'] if current else (identity[0] if identity else str(uuid.uuid4()))
        if not identity: side.execute('INSERT INTO library_identity VALUES (?)',(lib,))
        if not current:
            db.execute('INSERT INTO library_sources VALUES (?,?,0)',(source,lib))
            migrated=False
        else: migrated=bool(current['migrated'])
        for name,updated,deleted in side.execute('SELECT name,updated_ns,deleted FROM library_tags WHERE library_id=?',(lib,)).fetchall():
            db.execute('''INSERT INTO library_tags VALUES (?,?,?,?) ON CONFLICT(source_id,name) DO UPDATE SET
                updated_ns=excluded.updated_ns,deleted=excluded.deleted WHERE excluded.updated_ns>library_tags.updated_ns''',(source,name,updated,deleted))
        for old,new,updated in side.execute('SELECT old_name,new_name,updated_ns FROM library_renames WHERE library_id=?',(lib,)).fetchall():
            db.execute('''INSERT INTO library_renames VALUES (?,?,?,?) ON CONFLICT(source_id,old_name) DO UPDATE SET
                new_name=excluded.new_name,updated_ns=excluded.updated_ns WHERE excluded.updated_ns>library_renames.updated_ns''',(source,old,new,updated))
        if not migrated:
            legacy=db.execute('SELECT 1 FROM library_legacy_sources WHERE source_id=?',(source,)).fetchone()
            rows=db.execute('''SELECT DISTINCT m.id,m.asset_id,m.time,m.label,m.updated_ns,m.deleted FROM manual_marks m
                JOIN locations l ON l.asset_id=m.asset_id WHERE l.source_id=?''',(source,)).fetchall()
            for mark in rows if legacy else []:
                ident=str(uuid.uuid5(uuid.UUID(lib),mark['id']))
                db.execute('INSERT OR IGNORE INTO library_marks VALUES (?,?,?,?,?,?,?)',
                           (source,ident,mark['asset_id'],mark['time'],mark['label'],mark['updated_ns'],mark['deleted']))
                if not mark['deleted']:
                    db.execute('INSERT OR IGNORE INTO library_tags VALUES (?,?,?,0)',(source,mark['label'],mark['updated_ns']))
            db.execute('UPDATE library_sources SET migrated=1 WHERE source_id=?',(source,))
        sync_root_marks(db, side, source, lib)
        # A restored mark may exist without a matching entry in the tag list.
        # Live marks keep their labels valid, just as they do in sync_marks.
        db.execute('''INSERT INTO library_tags (source_id,name,updated_ns,deleted)
            SELECT m.source_id,m.label,max(m.updated_ns),0 FROM library_marks m
            WHERE m.source_id=? AND m.deleted=0 AND m.label!=? AND NOT EXISTS (
                SELECT 1 FROM library_tags t WHERE t.source_id=m.source_id AND t.name=m.label AND t.deleted=0
            ) GROUP BY m.source_id,m.label
            ON CONFLICT(source_id,name) DO UPDATE SET
                updated_ns=max(library_tags.updated_ns+1,excluded.updated_ns),deleted=0''', (source,FAVORITE_LABEL))
        for name,updated,deleted in db.execute('SELECT name,updated_ns,deleted FROM library_tags WHERE source_id=?',(source,)).fetchall():
            side.execute('''INSERT INTO library_tags VALUES (?,?,?,?) ON CONFLICT(library_id,name) DO UPDATE SET
                updated_ns=excluded.updated_ns,deleted=excluded.deleted WHERE excluded.updated_ns>library_tags.updated_ns''',(lib,name,updated,deleted))
        for old,new,updated in db.execute('SELECT old_name,new_name,updated_ns FROM library_renames WHERE source_id=?',(source,)).fetchall():
            side.execute('''INSERT INTO library_renames VALUES (?,?,?,?) ON CONFLICT(library_id,old_name) DO UPDATE SET
                new_name=excluded.new_name,updated_ns=excluded.updated_ns WHERE excluded.updated_ns>library_renames.updated_ns''',(lib,old,new,updated))
    return lib


def sync_root_marks(db, side, source, library):
    """Merge newer copies in batches without a lookup for each unchanged mark."""
    local = {row[0]: tuple(row)[1:] for row in db.execute('''SELECT m.id,a.sha256,m.time,m.label,m.updated_ns,m.deleted
        FROM library_marks m JOIN assets a ON a.id=m.asset_id WHERE m.source_id=?''', (source,))}
    remote = {row[0]: tuple(row)[1:] for row in side.execute(
        'SELECT id,sha256,time,label,updated_ns,deleted FROM library_marks WHERE library_id=?', (library,))}
    incoming, outgoing = [], []
    for ident, from_disk in remote.items():
        current = local.get(ident)
        if current and current[0] != from_disk[0]:
            raise ValueError('素材库标记与视频指纹不一致')
        if current is None or from_disk[3] > current[3]:
            incoming.append((ident, *from_disk))
    for ident, current in local.items():
        from_disk = remote.get(ident)
        if from_disk is None or current[3] > from_disk[3]:
            outgoing.append((library, ident, *current))
    if incoming:
        assets = dict(db.execute('''SELECT a.sha256,a.id FROM assets a JOIN locations l ON l.asset_id=a.id
                                    WHERE l.source_id=?''', (source,)))
        # Marks for a video that has not been rediscovered remain in its backup.
        db.executemany('''INSERT INTO library_marks VALUES (?,?,?,?,?,?,?) ON CONFLICT(source_id,id) DO UPDATE SET
            time=excluded.time,label=excluded.label,updated_ns=excluded.updated_ns,deleted=excluded.deleted
            WHERE excluded.updated_ns>library_marks.updated_ns''',
            ((source, ident, assets[digest], at, label, updated, deleted)
             for ident, digest, at, label, updated, deleted in incoming if digest in assets))
    if outgoing:
        side.executemany('''INSERT INTO library_marks VALUES (?,?,?,?,?,?,?) ON CONFLICT(library_id,id) DO UPDATE SET
            time=excluded.time,label=excluded.label,updated_ns=excluded.updated_ns,deleted=excluded.deleted
            WHERE excluded.updated_ns>library_marks.updated_ns''', outgoing)


def verify_backup(db, source):
    """Refuse removal unless the root sidecar contains every label and mark."""
    import portable_index
    row=db.execute('SELECT s.root,l.library_id FROM sources s JOIN library_sources l ON l.source_id=s.id WHERE s.id=?',(source,)).fetchone()
    if not row: raise ValueError('素材库尚未完成备份')
    with closing(portable_index.open_portable(Path(row['root']))) as side:
        identity=side.execute('SELECT library_id FROM library_identity').fetchone()
        if not identity or identity[0]!=row['library_id']: raise ValueError('素材库备份标识不一致')
        lib=row['library_id']
        for name,updated,deleted in db.execute('SELECT name,updated_ns,deleted FROM library_tags WHERE source_id=?',(source,)):
            saved=side.execute('SELECT updated_ns,deleted FROM library_tags WHERE library_id=? AND name=?',(lib,name)).fetchone()
            if saved is None or tuple(saved)!=(updated,deleted): raise ValueError('素材库标签尚未完整备份')
        for old,new,updated in db.execute('SELECT old_name,new_name,updated_ns FROM library_renames WHERE source_id=?',(source,)):
            saved=side.execute('SELECT new_name,updated_ns FROM library_renames WHERE library_id=? AND old_name=?',(lib,old)).fetchone()
            if saved is None or tuple(saved)!=(new,updated): raise ValueError('素材库标签修改记录尚未完整备份')
        for mid,digest,at,label,updated,deleted in db.execute('''SELECT m.id,a.sha256,m.time,m.label,m.updated_ns,m.deleted
                FROM library_marks m JOIN assets a ON a.id=m.asset_id WHERE m.source_id=?''',(source,)):
            saved=side.execute('SELECT sha256,time,label,updated_ns,deleted FROM library_marks WHERE library_id=? AND id=?',(lib,mid)).fetchone()
            if saved is None or tuple(saved)!=(digest,at,label,updated,deleted): raise ValueError('素材库标记尚未完整备份')


def sync_marks(db, side, source, asset, digest, lib):
    # Import pre-library sidecar marks using stable IDs; newer scoped tombstones win.
    legacy=db.execute('SELECT 1 FROM library_legacy_sources WHERE source_id=?',(source,)).fetchone()
    old=side.execute('SELECT id,time,label,updated_ns,deleted FROM manual_marks WHERE sha256=?',(digest,)).fetchall() if legacy else []
    for mid,at,label,updated,deleted in old:
        ident=str(uuid.uuid5(uuid.UUID(lib),mid))
        db.execute('INSERT OR IGNORE INTO library_marks VALUES (?,?,?,?,?,?,?)',(source,ident,asset,at,label,updated,deleted))
    for mid,at,label,updated,deleted in side.execute('SELECT id,time,label,updated_ns,deleted FROM library_marks WHERE library_id=? AND sha256=?',(lib,digest)).fetchall():
        db.execute('''INSERT INTO library_marks VALUES (?,?,?,?,?,?,?) ON CONFLICT(source_id,id) DO UPDATE SET
            time=excluded.time,label=excluded.label,updated_ns=excluded.updated_ns,deleted=excluded.deleted
            WHERE excluded.updated_ns>library_marks.updated_ns AND excluded.asset_id=library_marks.asset_id''',
            (source,mid,asset,at,label,updated,deleted))
    for mid,at,label,updated,deleted in db.execute('SELECT id,time,label,updated_ns,deleted FROM library_marks WHERE source_id=? AND asset_id=?',(source,asset)).fetchall():
        if not deleted and label != FAVORITE_LABEL:
            renamed=db.execute('SELECT new_name,updated_ns FROM library_renames WHERE source_id=? AND old_name=?',(source,label)).fetchone()
            if renamed and updated < renamed['updated_ns']:
                label,updated=renamed['new_name'],renamed['updated_ns']+1
                db.execute('UPDATE library_marks SET label=?,updated_ns=? WHERE source_id=? AND id=?',(label,updated,source,mid))
            existing=db.execute('SELECT deleted FROM library_tags WHERE source_id=? AND name=?',(source,label)).fetchone()
            if not existing:
                db.execute('INSERT INTO library_tags VALUES (?,?,?,0)',(source,label,updated))
            elif existing['deleted']:
                db.execute('UPDATE library_tags SET deleted=0,updated_ns=max(updated_ns+1,?) WHERE source_id=? AND name=?',(updated,source,label))
        side.execute('''INSERT INTO library_marks VALUES (?,?,?,?,?,?,?) ON CONFLICT(library_id,id) DO UPDATE SET
            time=excluded.time,label=excluded.label,updated_ns=excluded.updated_ns,deleted=excluded.deleted
            WHERE excluded.updated_ns>library_marks.updated_ns AND excluded.sha256=library_marks.sha256''',
            (lib,mid,digest,at,label,updated,deleted))


def tags(db, source):
    return [r[0] for r in db.execute('SELECT name FROM library_tags WHERE source_id=? AND deleted=0 AND name!=? ORDER BY name COLLATE NOCASE',
                                    (source,FAVORITE_LABEL))]


def tags_with_counts(db, source):
    names = tags(db, source)
    counts = dict(db.execute('''SELECT label,count(*) FROM library_marks
        WHERE source_id=? AND deleted=0 GROUP BY label''', (source,)))
    return {'tags': names, 'mark_counts': {name: counts.get(name, 0) for name in names}}


def read_tag_export(path):
    """Validate an entire user-selected export before changing any tags."""
    maximum=1024*1024
    flags=os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    try:
        with os.fdopen(os.open(path,flags),'rb') as file:
            info=os.fstat(file.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_size>maximum:
                raise ValueError('请选择不超过 1 MiB 的普通 JSON 标签文件')
            content=file.read(maximum+1)
        if len(content)>maximum: raise ValueError('标签文件超过 1 MiB')
        data=json.loads(content.decode('utf-8-sig'))
    except (UnicodeError,json.JSONDecodeError):
        raise ValueError('标签文件不是有效的 UTF-8 JSON') from None
    if (not isinstance(data,dict) or data.get('format')!='videolocator-tags'
            or type(data.get('version')) is not int or data['version']!=1
            or not isinstance(data.get('tags'),list)):
        raise ValueError('不支持的标签文件格式或版本')
    if len(data['tags'])>10000: raise ValueError('标签文件最多可包含 10000 个标签')
    names=[]; seen=set()
    for value in data['tags']:
        if not isinstance(value,str): raise ValueError('标签文件中包含非文字标签')
        name=manual_marks.label_value(value); key=name.casefold()
        if key not in seen: names.append(name); seen.add(key)
    return names


def add_tag(db, source, name):
    name=manual_marks.label_value(name)
    # Reuse the existing spelling throughout the library, including marks
    # entered by hand. Existing databases may already contain duplicates; do
    # not silently merge or delete them.
    match=next((tag for tag in tags(db,source) if tag.casefold()==name.casefold()),None)
    if match is not None: return {'saved':True,'name':match}
    write_new_tag(db, source, name)
    return {'saved':True,'name':name}


def add_missing_tags(db, source, names):
    existing = {name.casefold() for name in tags(db, source)}
    copied = 0
    for name in names:
        name = manual_marks.label_value(name)
        key = name.casefold()
        if key in existing:
            continue
        write_new_tag(db, source, name)
        existing.add(key)
        copied += 1
    return {'saved': True, 'copied': copied, 'skipped': len(names) - copied}


def write_new_tag(db, source, name):
    now=time.time_ns()
    db.execute('DELETE FROM library_renames WHERE source_id=? AND old_name=?',(source,name))
    db.execute('''INSERT INTO library_tags VALUES (?,?,?,0) ON CONFLICT(source_id,name) DO UPDATE SET
        updated_ns=max(library_tags.updated_ns+1,excluded.updated_ns),deleted=0''',(source,name,now))


def delete_tag(db, source, name):
    name=manual_marks.label_value(name)
    if db.execute('SELECT 1 FROM library_marks WHERE source_id=? AND label=? AND deleted=0 LIMIT 1',(source,name)).fetchone():
        raise ValueError('该标签仍被当前素材库中的标记使用，请先删除相关标记或修改标签名称。')
    if not db.execute('UPDATE library_tags SET deleted=1,updated_ns=max(updated_ns+1,?) WHERE source_id=? AND name=? AND deleted=0',(time.time_ns(),source,name)).rowcount:
        raise ValueError('标签已不存在，请刷新后重试。')
    return {'saved':True}


def rename(db, source, old, new):
    old,new=manual_marks.label_value(old),manual_marks.label_value(new)
    if old==new: return []
    if old not in tags(db,source): raise ValueError('标签已不存在，请刷新后重试')
    if any(tag != old and tag.casefold()==new.casefold() for tag in tags(db,source)):
        raise ValueError('新标签名称已存在')
    assets=[r[0] for r in db.execute('SELECT DISTINCT asset_id FROM library_marks WHERE source_id=? AND label=? AND deleted=0',(source,old))]
    now=time.time_ns()
    db.execute('DELETE FROM library_renames WHERE source_id=? AND old_name=?',(source,new))
    db.execute('UPDATE library_renames SET new_name=?,updated_ns=? WHERE source_id=? AND new_name=?',(new,now,source,old))
    db.execute('INSERT OR REPLACE INTO library_renames VALUES (?,?,?,?)',(source,old,new,now))
    db.execute('UPDATE library_tags SET deleted=1,updated_ns=max(updated_ns+1,?) WHERE source_id=? AND name=?',(now,source,old))
    db.execute('''INSERT INTO library_tags VALUES (?,?,?,0) ON CONFLICT(source_id,name) DO UPDATE SET
        updated_ns=max(library_tags.updated_ns+1,excluded.updated_ns),deleted=0''',(source,new,now))
    db.execute('UPDATE library_marks SET label=?,updated_ns=max(updated_ns+1,?) WHERE source_id=? AND label=? AND deleted=0',(new,now,source,old))
    return assets


def add_mark(db, source, asset, at, label):
    if not math.isfinite(at) or at<0: raise ValueError('标记时间无效')
    label=add_tag(db,source,manual_marks.label_value(label))['name']
    ident=str(uuid.uuid4()); db.execute('INSERT INTO library_marks VALUES (?,?,?,?,?,?,0)',(source,ident,asset,at,label,time.time_ns()))
    return {'id':ident}


def read_draft_batch(stream):
    data = stream.read(256 * 1024 + 1)
    if len(data) > 256 * 1024:
        raise ValueError('本批标记过大')
    try:
        items = json.loads(data)
    except (UnicodeError, json.JSONDecodeError):
        raise ValueError('标记草稿格式无效') from None
    if not isinstance(items, list) or not 1 <= len(items) <= 256:
        raise ValueError('每批应包含 1 至 256 条标记')
    drafts = {}
    for item in items:
        if not isinstance(item, dict) or not isinstance(item.get('id'), str):
            raise ValueError('缺少标记编号')
        ident = str(uuid.UUID(item['id']))
        at, label = item.get('time'), item.get('label')
        if type(at) not in (int, float) or not 0 <= at <= 10**12 or not isinstance(label, str):
            raise ValueError('标记时间或标签无效')
        if ident in drafts:
            raise ValueError('本批包含重复标记编号')
        drafts[ident] = (float(at), manual_marks.label_value(label))
    return drafts


def commit_drafts(db, source, asset, drafts):
    """Persist one video's batch atomically and allow the same batch to be retried."""
    db.execute('BEGIN IMMEDIATE')
    canonical_labels = {}
    for ident, (at, label) in drafts.items():
        existing = db.execute('SELECT asset_id,time FROM library_marks WHERE source_id=? AND id=?',
                              (source, ident)).fetchone()
        if existing:
            if existing['asset_id'] != asset or existing['time'] != at:
                raise ValueError('标记编号与已有记录不一致')
            continue
        if label not in canonical_labels:
            canonical_labels[label] = add_tag(db, source, label)['name']
        db.execute('INSERT INTO library_marks VALUES (?,?,?,?,?,?,0)',
                   (source, ident, asset, at, canonical_labels[label], time.time_ns()))
    db.commit()
    slots = ','.join('?' for _ in drafts)
    return db.execute(f'''SELECT id,time,label,updated_ns,deleted FROM library_marks
        WHERE source_id=? AND asset_id=? AND id IN ({slots}) ORDER BY time,id''',
        (source, asset, *drafts)).fetchall()


def delete_mark(db, source, asset, ident):
    row=db.execute('SELECT updated_ns FROM library_marks WHERE source_id=? AND asset_id=? AND id=? AND deleted=0',(source,asset,ident)).fetchone()
    if not row: raise ValueError('标记已不存在，请刷新后重试')
    db.execute("UPDATE library_marks SET deleted=1,label='',updated_ns=? WHERE source_id=? AND id=?",(max(time.time_ns(),row[0]+1),source,ident))
    return {'deleted':True}


def list_marks(db, source, asset):
    return [dict(r) for r in db.execute('SELECT id,time,label FROM library_marks WHERE source_id=? AND asset_id=? AND deleted=0 AND label!=? ORDER BY time,id',
                                       (source,asset,FAVORITE_LABEL))]


def search(db, query, source, page, exact=False):
    needle=manual_marks.unicodedata.normalize('NFC',query).strip().casefold()
    rows=db.execute('''SELECT l.asset_id,l.source_id,s.root AS folder,l.relative_path,a.size_bytes,l.modified_ns,
        l.changed_ns,l.device,l.inode,m.time,m.label FROM locations l JOIN sources s ON s.id=l.source_id
        JOIN assets a ON a.id=l.asset_id JOIN library_marks m ON m.asset_id=l.asset_id AND m.source_id=l.source_id
        WHERE l.last_state='present' AND m.deleted=0 AND m.label!=? AND (? IS NULL OR l.source_id=?)
        ORDER BY l.modified_ns DESC,l.source_id,l.relative_path,m.time,m.id''',(FAVORITE_LABEL,source,source)).fetchall()
    groups={}
    for row in rows:
        label=manual_marks.unicodedata.normalize('NFC',row['label']).casefold()
        if needle and (label != needle if exact else needle not in label): continue
        key=(row['source_id'],row['relative_path'])
        groups.setdefault(key,dict(row) | {'hit_times':[]})['hit_times'].append(row['time'])
    videos=list(groups.values()); count=sum(len(v['hit_times']) for v in videos)
    for video in videos:
        video['hit_times']=sorted(set(video['hit_times'])); video.update(frame_id=None,hit_time=video['hit_times'][0],duration=None,is_indexed=False)
    page=max(0,min(page,(len(videos)-1)//100))
    return {'videos':videos[page*100:(page+1)*100], 'total':len(videos),'page':page,'page_size':100,'matched_frames':count}
