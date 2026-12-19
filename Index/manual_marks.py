"""User-authored timestamp labels, independent of visual recognition."""

import math
import time
import unicodedata
import uuid

SCHEMA = """
CREATE TABLE IF NOT EXISTS manual_marks (
 id TEXT PRIMARY KEY, asset_id INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
 time REAL NOT NULL, label TEXT NOT NULL, updated_ns INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS manual_marks_asset ON manual_marks(asset_id,deleted,time);
CREATE TABLE IF NOT EXISTS manual_tags (name TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS manual_tag_renames (old_name TEXT PRIMARY KEY, new_name TEXT NOT NULL, updated_ns INTEGER NOT NULL);
"""


def exists(db):
    return bool(db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='manual_marks'").fetchone())


def label_value(label):
    value = unicodedata.normalize('NFC', label).strip()
    if not value or len(value) > 80 or any(ord(c) < 32 for c in value):
        raise ValueError('请输入 1 至 80 个字符的标签，不能包含换行')
    return value


def list_marks(db, asset):
    if not exists(db): return []
    return [dict(row) for row in db.execute(
        'SELECT id,time,label FROM manual_marks WHERE asset_id=? AND deleted=0 ORDER BY time,id', (asset,))]


def add(db, asset, at, label):
    if not math.isfinite(at) or at < 0: raise ValueError('标记时间无效')
    if not db.execute('SELECT 1 FROM assets WHERE id=?', (asset,)).fetchone():
        raise ValueError('视频记录已失效，请重新扫描')
    label=label_value(label)
    db.execute('DELETE FROM manual_tag_renames WHERE old_name=?',(label,))
    db.execute('INSERT OR IGNORE INTO manual_tags VALUES (?)',(label,))
    ident = str(uuid.uuid4())
    db.execute('INSERT INTO manual_marks VALUES (?,?,?,?,?,0)', (ident, asset, at, label, time.time_ns()))
    return {'id':ident}


def delete(db, asset, ident):
    row = db.execute('SELECT updated_ns FROM manual_marks WHERE id=? AND asset_id=? AND deleted=0', (ident,asset)).fetchone()
    if not row: raise ValueError('标记已不存在，请刷新后重试')
    db.execute("UPDATE manual_marks SET deleted=1,label='',updated_ns=? WHERE id=?", (max(time.time_ns(),row[0]+1),ident))
    return {'deleted':True}


def tags(db):
    if not db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='manual_tags'").fetchone(): return []
    return [r[0] for r in db.execute('SELECT name FROM manual_tags ORDER BY name COLLATE NOCASE')]


def add_tag(db, name):
    name=label_value(name)
    db.execute('DELETE FROM manual_tag_renames WHERE old_name=?',(name,))
    db.execute('INSERT OR IGNORE INTO manual_tags VALUES (?)',(name,))
    return {'saved':True}


def delete_tag(db, name):
    name=label_value(name)
    if db.execute('SELECT 1 FROM manual_marks WHERE label=? AND deleted=0 LIMIT 1',(name,)).fetchone():
        raise ValueError('该标签仍被标记使用，请先删除相关标记或修改标签名称。')
    if not db.execute('DELETE FROM manual_tags WHERE name=?',(name,)).rowcount:
        raise ValueError('标签已不存在，请刷新后重试。')
    return {'saved':True}


def rename_tag(db, old, new):
    old,new=label_value(old),label_value(new)
    if not db.execute('SELECT 1 FROM manual_tags WHERE name=?',(old,)).fetchone():
        raise ValueError('标签已不存在，请刷新后重试')
    if old==new: return []
    assets=[r[0] for r in db.execute('SELECT DISTINCT asset_id FROM manual_marks WHERE label=? AND deleted=0',(old,))]
    now=time.time_ns()
    db.execute('DELETE FROM manual_tag_renames WHERE old_name=?',(new,))
    db.execute('UPDATE manual_tag_renames SET new_name=?,updated_ns=? WHERE new_name=?',(new,now,old))
    db.execute('INSERT OR REPLACE INTO manual_tag_renames VALUES (?,?,?)',(old,new,now))
    db.execute('INSERT OR IGNORE INTO manual_tags VALUES (?)',(new,))
    db.execute('UPDATE manual_marks SET label=?,updated_ns=max(updated_ns+1,?) WHERE label=? AND deleted=0',(new,now,old))
    db.execute('DELETE FROM manual_tags WHERE name=?',(old,))
    return assets


def search(db, query, source, page):
    empty={'videos':[], 'total':0, 'page':0, 'page_size':100, 'matched_frames':0}
    if not exists(db): return empty
    needle=unicodedata.normalize('NFC',query).strip().casefold()
    rows=db.execute('''SELECT l.asset_id,l.source_id,s.root AS folder,l.relative_path,a.size_bytes,
       l.modified_ns,l.changed_ns,l.device,l.inode,m.time,m.label
       FROM locations l JOIN sources s ON s.id=l.source_id JOIN assets a ON a.id=l.asset_id
       JOIN manual_marks m ON m.asset_id=l.asset_id AND m.deleted=0
       WHERE l.last_state='present' AND (? IS NULL OR l.source_id=?)
       ORDER BY l.modified_ns DESC,l.source_id,l.relative_path,m.time,m.id''',(source,source)).fetchall()
    groups={}
    for row in rows:
        if needle and needle not in unicodedata.normalize('NFC',row['label']).casefold(): continue
        key=(row['source_id'],row['relative_path'])
        video=groups.setdefault(key,dict(row) | {'hit_times':[]})
        video['hit_times'].append(row['time'])
    videos=[]
    count=sum(len(video['hit_times']) for video in groups.values())
    for video in groups.values():
        video['hit_times']=sorted(set(video['hit_times']))
        video.update(frame_id=None,hit_time=video['hit_times'][0],duration=None,is_indexed=False)
        videos.append(video)
    page=max(0,min(page,(len(videos)-1)//100))
    return {'videos':videos[page*100:(page+1)*100], 'total':len(videos),'page':page,'page_size':100,
            'matched_frames':count}
