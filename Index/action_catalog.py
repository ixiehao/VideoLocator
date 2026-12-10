"""Opt-in local action search. Results are suggestions, including abstentions."""

import base64
import atexit
import hashlib
import io
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
from contextlib import nullcontext

import visual_catalog
from library_marks import favorite_filter

ENGINE = 'qwen3vl2b-action-binary-v1'
PAGE_SIZE = 100
SCHEMA = """
CREATE TABLE IF NOT EXISTS action_assets (
 engine TEXT NOT NULL, action_key TEXT NOT NULL, asset_id INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
 duration REAL NOT NULL, PRIMARY KEY(engine, action_key, asset_id)
);
CREATE INDEX IF NOT EXISTS action_assets_by_asset ON action_assets(asset_id);
CREATE TABLE IF NOT EXISTS action_windows (
 engine TEXT NOT NULL, action_key TEXT NOT NULL, asset_id INTEGER NOT NULL, time REAL NOT NULL,
 status TEXT NOT NULL CHECK(status IN ('match','uncertain')),
 PRIMARY KEY(engine, action_key, asset_id, time),
 FOREIGN KEY(engine, action_key, asset_id) REFERENCES action_assets(engine, action_key, asset_id) ON DELETE CASCADE
) WITHOUT ROWID;
"""

# The first two prompts were assessed on a small sample; the others are unvalidated.
ACTIONS = {
    'oral': 'a person visibly performing oral sex on another person',
    'touch': "a hand visibly touching a person's breast",
    'kiss': 'two people visibly kissing each other',
    'caress': "a person visibly caressing another person's body",
    'manual': "a person visibly stimulating another person's genitals with a hand",
    'fingering': 'a person visibly stimulating another person with fingers',
    'breast_sex': "a person visibly stimulating a penis between another person's breasts",
    'cunnilingus': 'a person visibly performing oral stimulation of a vulva',
    'deep_oral': 'a person visibly performing deep oral stimulation of a penis',
    'rear_entry': 'two people visibly having sex in a rear-entry position',
    'anal': 'two people visibly engaging in anal sex',
    'missionary': 'two people visibly having sex in the missionary position',
    'cowgirl': 'two people visibly having sex with one partner on top',
    'sixty_nine': 'two people visibly performing oral sex on each other simultaneously',
    'ejaculation': 'visible ejaculation during sexual activity',
}


def key_for(action):
    if action not in ACTIONS:
        raise ValueError('不支持的动作类别')
    return hashlib.sha256((ENGINE + '\0' + action).encode()).hexdigest()


def parse_choice(value):
    match = re.fullmatch(r"\s*[\(\[\"']?([ABC])[\)\]\"'.!]?\s*", value.upper())
    return {'A':'match', 'B':'none', 'C':'uncertain'}.get(match.group(1), 'uncertain') if match else 'uncertain'


def classifier(runtime, model_path, action):
    cache = tempfile.TemporaryDirectory(prefix='VideoLocatorAction-')
    atexit.register(cache.cleanup)
    os.environ['HF_HOME'] = cache.name
    os.environ['XDG_CACHE_HOME'] = cache.name
    os.environ['HF_HUB_OFFLINE'] = '1'
    os.environ['TRANSFORMERS_OFFLINE'] = '1'
    os.environ['DO_NOT_TRACK'] = '1'
    sys.path.insert(0, str(runtime))
    try:
        from PIL import Image
        from mlx_vlm import load, generate
        from mlx_vlm.prompt_utils import apply_chat_template
        model, processor = load(str(model_path))
    except Exception:
        raise ValueError('动作模型无法载入，请检查组件、Apple GPU 和可用内存') from None
    question = ('These three images are sampled frames from one adult video segment. '
                f'Is {ACTIONS[action]} in any frame? '
                'A = yes, clearly visible; B = no, not visible; C = uncertain or obscured. '
                'Return exactly one letter A, B, or C. Do not guess.')
    prompt = apply_chat_template(processor, model.config, question, num_images=3)

    def classify(frames):
        _ = cache  # Keep the temporary cache alive until inference finishes.
        if len(frames) != 3:
            return 'uncertain'
        images = []
        for frame in frames:
            data = base64.b64decode(frame['jpeg'], validate=True)
            with Image.open(io.BytesIO(data)) as original:
                image = original.convert('RGB')
                image.thumbnail((320, 320))
                canvas = Image.new('RGB', (320, 320), (0, 0, 0))
                canvas.paste(image, ((320-image.width)//2, (320-image.height)//2))
                images.append(canvas)
        try:
            result = generate(model, processor, prompt, image=images, max_tokens=12, verbose=False)
        except Exception:
            raise ValueError('动作模型推理失败，请检查组件和可用内存') from None
        return parse_choice(str(result.text or '').strip())

    return classify


def build(db, worker, resolve, runtime, model, action, source=None, progress=None, *, writer=nullcontext):
    action_key = key_for(action)
    with writer():
        db.executescript(SCHEMA)
    rows = db.execute('''SELECT l.asset_id,l.source_id,l.relative_path FROM locations l
       LEFT JOIN action_assets v ON v.asset_id=l.asset_id AND v.engine=? AND v.action_key=?
       WHERE l.last_state='present' AND v.asset_id IS NULL AND (? IS NULL OR l.source_id=?)
       ORDER BY l.asset_id,l.source_id,l.relative_path''', (ENGINE,action_key,source,source)).fetchall()
    total = len({row['asset_id'] for row in rows})
    if not total:
        return {'analyzed':0,'failed':0,'frames':0,'missed':0}
    if progress: progress('正在加载动作模型…')
    done, failures, windows = set(), set(), 0
    old_handler = signal.getsignal(signal.SIGTERM)
    active_worker = None
    def cancel(_signum, _frame):
        if active_worker is not None and active_worker.poll() is None:
            try: active_worker.terminate()
            except ProcessLookupError: pass
        raise SystemExit(130)
    signal.signal(signal.SIGTERM, cancel)
    try:
        classify = classifier(runtime, model, action)
        for row in rows:
            asset = row['asset_id']
            if asset in done or asset in failures: continue
            try:
                location=(row['source_id'],row['relative_path'])
                path=resolve(db,*location)['path']
                with subprocess.Popen([str(worker),'--action-frames','--stream-frames'],
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding='utf-8') as native:
                    active_worker = native
                    try:
                        native.stdin.write(json.dumps(path)+'\n'); native.stdin.close()
                        captured=[]; grouped=[]; previous=None; duration=None
                        while True:
                            line=native.stdout.readline()
                            if not line: raise ValueError('本机取帧进程意外退出')
                            message=json.loads(line)
                            if 'window' not in message or message['window'] is None:
                                if message.get('error') or message.get('missed'):
                                    raise ValueError('部分画面无法读取，请重试')
                                duration=message.get('duration')
                                if grouped: captured.append((grouped[1],classify(grouped[0])))
                                break
                            number=message['window']
                            if previous is not None and number != previous:
                                captured.append((grouped[1],classify(grouped[0])))
                                if progress: progress(f'动作检索 · 视频 {len(done)+len(failures)+1}/{total} · 已分析 {len(captured)} 段')
                                grouped=[]
                            if not grouped: grouped=[[],float(message['time'])]
                            grouped[0].append(message)
                            if len(grouped[0]) == 2: grouped[1]=float(message['time'])
                            previous=number
                    except BaseException:
                        if native.poll() is None:
                            try: native.terminate()
                            except ProcessLookupError: pass
                        raise
                    finally:
                        active_worker = None
                if not duration or not captured: raise ValueError('没有可分析的画面')
                resolve(db,*location)
                with writer(), db:
                    db.execute('INSERT INTO action_assets VALUES (?,?,?,?)',(ENGINE,action_key,asset,duration))
                    db.executemany('INSERT INTO action_windows VALUES (?,?,?,?,?)',
                        [(ENGINE,action_key,asset,at,status) for at,status in captured if status!='none'])
                done.add(asset)
                windows += len(captured)
            except (OSError, ValueError, KeyError, TypeError, json.JSONDecodeError) as error:
                db.rollback(); failures.add(asset)
                print('动作分析失败：'+str(error)[:200],file=sys.stderr)
    finally:
        signal.signal(signal.SIGTERM,old_handler)
    return {'analyzed':len(done),'failed':len(failures),'frames':windows,'missed':0}


def find(db, action, source, page, include_uncertain=False, *, favorites_only=False):
    action_key=key_for(action)
    empty={'videos':[],'total':0,'page':0,'page_size':PAGE_SIZE,'matched_frames':0}
    if not db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='action_assets'").fetchone():
        return empty
    favorite_sql, favorite_args = favorite_filter(favorites_only)
    rows=db.execute(f'''WITH paths AS (
      SELECT *,row_number() OVER (PARTITION BY asset_id ORDER BY modified_ns DESC,source_id,relative_path) AS position
      FROM locations WHERE last_state='present' AND (? IS NULL OR source_id=?) {favorite_sql})
      SELECT l.asset_id,l.source_id,s.root AS folder,l.relative_path,a.size_bytes,l.modified_ns,
       l.changed_ns,l.device,l.inode,w.time AS hit_time,v.duration,w.status
      FROM action_windows w JOIN action_assets v ON v.engine=w.engine AND v.action_key=w.action_key AND v.asset_id=w.asset_id
      JOIN paths l ON l.asset_id=w.asset_id AND l.position=1 JOIN assets a ON a.id=l.asset_id
      JOIN sources s ON s.id=l.source_id
      WHERE w.engine=? AND w.action_key=? AND (w.status='match' OR ?)
      ORDER BY w.asset_id,w.time''',(source,source,*favorite_args,ENGINE,action_key,include_uncertain)).fetchall()
    groups={}
    for row in rows:
        asset=row['asset_id']; video=groups.setdefault(asset,dict(row) | {'hit_times':[],'review_times':[]})
        target=video['review_times'] if row['status']=='uncertain' else video['hit_times']
        if not target or row['hit_time']-target[-1]>=10: target.append(row['hit_time'])
    videos=[]
    for video in groups.values():
        times=video['hit_times'] or video['review_times']
        video.update(frame_id=None,hit_time=times[0],hit_times=sorted(set(video['hit_times']+video['review_times'])),
                     action_uncertain=not bool(video['hit_times']),is_indexed=True)
        videos.append(video)
    videos.sort(key=lambda x:(x['action_uncertain'],-x['modified_ns'],x['asset_id']))
    page=max(0,min(page,(len(videos)-1)//PAGE_SIZE))
    return {'videos':videos[page*PAGE_SIZE:(page+1)*PAGE_SIZE], 'total':len(videos),
            'page':page,'page_size':PAGE_SIZE,'matched_frames':sum(len(v['hit_times']) for v in videos)}
