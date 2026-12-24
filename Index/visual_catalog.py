"""Local visual indexing and Chinese/English concept retrieval."""

import json
import re
import subprocess
import sys
import time
import unicodedata
from bisect import bisect_left
from contextlib import nullcontext
from pathlib import Path
from library_marks import favorite_filter

ENGINE = "apple-vision-scenes-v2"
PAGE_SIZE = 100
MAX_RESULTS = 1000
MIN_HIT_SPACING = 3
SIMILAR_HIT_WINDOW = 30
SIMILAR_HIT_COSINE = 0.98
VEHICLE_LABELS = {
    "car": "car sportscar formula_one_car",
    "motorcycle": "motorcycle scooter",
    "bicycle": "bicycle",
}
VEHICLE_TERMS = {
    "car": "汽车|汽車|轿车|轎車|小汽车|小汽車|跑车|跑車|car|cars|automobile|automobiles",
    "motorcycle": "摩托车|摩托車|摩托|机车|機車|motorcycle|motorcycles|motorbike|motorbikes",
    "bicycle": "自行车|自行車|脚踏车|腳踏車|单车|單車|bicycle|bicycles|bike",
}
SCHEMA = """
CREATE TABLE IF NOT EXISTS visual_assets (
    asset_id INTEGER PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
    engine TEXT NOT NULL, duration REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS visual_frames (
    id INTEGER PRIMARY KEY, asset_id INTEGER NOT NULL REFERENCES visual_assets(asset_id) ON DELETE CASCADE,
    time REAL NOT NULL, UNIQUE(asset_id, time)
);
CREATE TABLE IF NOT EXISTS visual_labels (
    frame_id INTEGER NOT NULL REFERENCES visual_frames(id) ON DELETE CASCADE, label TEXT NOT NULL,
    score REAL NOT NULL, PRIMARY KEY(frame_id, label)
);
CREATE INDEX IF NOT EXISTS visual_labels_by_label ON visual_labels(label, frame_id);
"""

# Original aliases for public Vision concepts. More specific phrases win over
# shorter substrings, e.g. 雪山 maps to both snow and mountain.
CONCEPTS = [
    ("雪山|snowy mountain", "snow", "mountain"),
    ("海边|海岸|海滨|沙滩|海滩|seaside|coast|beach", "beach ocean"),
    ("大海|海面|海洋|ocean|sea", "ocean"),
    ("日落|落日|夕阳|黄昏|晚霞|日出|sunset|sunrise", "sunset_sunrise"),
    ("荒漠|沙漠|沙丘|desert|dunes", "desert sand_dune sand"),
    ("雪景|雪地|下雪|白雪|雪|snow", "snow"),
    ("高山|山峰|山脉|山峦|山|mountain", "mountain"),
    ("草地|草原|草坪|lawn|grass", "grass"),
    ("树林|森林|林子|forest", "forest tree"),
    ("树木|大树|棕榈|树|tree", "tree palm_tree"),
    ("花朵|花丛|鲜花|花|flower", "flower flower_arrangement"),
    ("瀑布|waterfall", "waterfall"),
    ("溪流|河流|河边|河|river", "river waterways"),
    ("湖泊|湖边|湖|lake", "lake"),
    ("水下|海底|underwater", "underwater"),
    ("水面|water", "water water_body"),
    ("夜空|星空|night sky", "night_sky"),
    ("蓝天|晴空|blue sky", "blue_sky"),
    ("天空|sky", "sky blue_sky cloudy"),
    ("乌云|阴天|云层|cloud", "cloudy"),
    ("人脸特写|人像特写|脸部特写|close-up face", "local_face_close_up"),
    ("人脸|脸部|面部|脸|face|portrait", "local_face"),
    ("一群人|多人|人群|两个人|两人|group of people|crowd", "local_group"),
    ("男人|女人|人物|男子|女子|男孩|女孩|儿童|孩子|人|person|people|man|woman|child", "local_person local_face people"),
    ("城堡|古堡|castle", "castle"),
    ("塔楼|高塔|塔|tower", "tower belltower clock_tower"),
    ("城市|都市|天际线|city|skyline", "cityscape skyscraper"),
    ("废墟|遗迹|ruins", "ruins"),
    ("房屋|房子|楼房|建筑|building", "building"),
    ("桥梁|大桥|桥|bridge", "bridge"),
    ("公路|街道|马路|道路|street|road", "street road road_other dirt_road"),
    ("显示屏|显示器|监控屏|屏幕|monitor|screen", "computer_monitor"),
    ("电脑|计算机|computer", "computer computer_monitor"),
    ("键盘|keyboard", "computer_keyboard"),
    ("室内|房间|屋里|屋内|room|interior", "interior_room"),
    ("室外|户外|外景|outdoor", "outdoor"),
    ("厨房|kitchen", "kitchen_room"),
    ("卧室|bedroom", "bedroom"),
    ("客厅|living room", "living_room"),
    ("火焰|熊熊大火|火光|火堆|fire|flames", "fire fireplace"),
    ("烟花|焰火|fireworks", "fireworks"),
    ("剑|sword", "sword"),
    ("马匹|骑马|骏马|马|horse", "horse jockey_horse"),
    ("小鸟|飞鸟|鸟|bird", "bird"),
    ("小狗|狗狗|狗|dog", "dog"),
    ("小猫|猫咪|猫|cat", "cat adult_cat"),
    ("兔子|兔|rabbit", "rabbit bunny"),
    *((terms, VEHICLE_LABELS[kind]) for kind, terms in VEHICLE_TERMS.items()),
    ("飞机|客机|airplane|aircraft", "airplane aircraft"),
    ("帆船|sailboat", "sailboat"),
    ("小船|船|boat|ship", "boat watercraft rowboat sailboat cruise_ship"),
]


def concepts(query):
    remaining = unicodedata.normalize("NFKC", query).casefold()
    if any(text in remaining for text in ("没有", "不含", "不要", "除了", "无人", "without ", "no ")):
        return []
    aliases = sorted(((alias, groups) for words, *groups in CONCEPTS for alias in words.split("|")),
                     key=lambda item: -len(item[0]))
    matched = []
    for alias, groups in aliases:
        if alias.isascii():
            remaining, count = re.subn(r"\b" + re.escape(alias) + r"\b", " ", remaining)
        else:
            count = remaining.count(alias)
            remaining = remaining.replace(alias, " ")
        if count:
            for group in groups:
                if group not in [labels for _, labels in matched]:
                    matched.append((alias, group))
    return matched[:8]


def is_ready(db):
    return db.execute("SELECT 1 FROM sqlite_master WHERE name = 'visual_assets' AND type = 'table'").fetchone() is not None


def build_index(db, worker, resolve, source=None, progress=None, *, writer=nullcontext):
    worker = Path(worker)
    if not worker.is_file():
        raise ValueError("画面分析组件缺失，请重新打开完整应用包")
    with writer():
        db.executescript(SCHEMA)
    rows = db.execute(
        """
        SELECT l.asset_id, l.source_id, l.relative_path
        FROM locations l LEFT JOIN visual_assets v ON v.asset_id = l.asset_id AND v.engine = ?
        WHERE l.last_state = 'present' AND v.asset_id IS NULL AND (? IS NULL OR l.source_id = ?)
        ORDER BY l.asset_id, l.source_id, l.relative_path
        """, (ENGINE, source, source)
    ).fetchall()
    summary = {"analyzed": 0, "failed": 0, "frames": 0, "missed": 0, "video_seconds": 0.0}
    failures = set()
    indexed = set()
    order = {asset: position for position, asset in enumerate(dict.fromkeys(row["asset_id"] for row in rows), 1)}
    with subprocess.Popen([str(worker)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True, encoding="utf-8") as native:
        for row in rows:
            asset_id = row["asset_id"]
            if asset_id in indexed:
                continue
            location = row["source_id"], row["relative_path"]
            try:
                path = resolve(db, *location)["path"]
                if progress:
                    progress(f"画面索引 {order[asset_id]}/{len(order)} · {Path(path).name}")
                native.stdin.write(json.dumps(path) + "\n")
                native.stdin.flush()
                message = native.stdout.readline()
                if not message:
                    raise ValueError("本机画面分析进程意外退出")
                result = json.loads(message)
                if result.get("error") or not result.get("frames"):
                    failures.add(asset_id)
                    print(result.get("error", "无法分析画面"), file=sys.stderr)
                    continue
                resolve(db, *location)
                with writer():
                    write_result(db, asset_id, result)
                indexed.add(asset_id)
                summary["analyzed"] += 1
                summary["video_seconds"] += result["duration"]
                summary["frames"] += len(result["frames"])
                summary["missed"] += result["missed"]
            except (FileNotFoundError, ValueError) as error:
                if native.poll() is not None or str(error) == "本机画面分析进程意外退出":
                    raise
                failures.add(asset_id)
        native.stdin.close()
        if native.wait() != 0:
            raise ValueError("本机画面分析进程失败")
    summary["failed"] = len(failures - indexed)
    return summary


def write_result(db, asset_id, result):
    # Commit one asset at a time. Cancellation can requeue unfinished assets.
    with db:
        db.execute("BEGIN IMMEDIATE")
        store_frames(db, asset_id, result)


def store_frames(db, asset_id, result):
    db.execute("DELETE FROM visual_assets WHERE asset_id = ?", (asset_id,))
    db.execute("INSERT INTO visual_assets VALUES (?, ?, ?)", (asset_id, ENGINE, result["duration"]))
    for frame in result["frames"]:
        time_point = round(frame["time"], 6)
        cursor = db.execute(
            "INSERT OR IGNORE INTO visual_frames(asset_id, time) VALUES (?, ?)", (asset_id, time_point)
        )
        if cursor.rowcount:
            db.executemany(
                "INSERT INTO visual_labels VALUES (?, ?, ?)",
                [(cursor.lastrowid, label["label"], label["score"]) for label in frame["labels"]],
            )


def repeats_visual_hit(at, features, accepted, similarity):
    for other, other_features in accepted.items():
        gap = abs(at - other)
        if gap < 0.5:
            return True
        if gap <= SIMILAR_HIT_WINDOW:
            threshold = 0.94 if gap < MIN_HIT_SPACING else SIMILAR_HIT_COSINE
            if similarity(features, other_features) >= threshold:
                return True
    return False


class GroupedHits:
    def __init__(self, similarity=None):
        self.assets = {}
        self.similarity = similarity

    def add(self, row, score):
        asset_id = row["asset_id"]
        if asset_id not in self.assets:
            video = {key: row[key] for key in row.keys() if key not in {"embedding", "frame_id"}}
            self.assets[asset_id] = video, []
        self.assets[asset_id][1].append((score, row["hit_time"], row["embedding"] if self.similarity else None))

    def page(self, page):
        videos = []
        for video, points in self.assets.values():
            ranked = sorted(points, key=lambda point: (-point[0], point[1]))
            times = []
            features = {}
            for _, at, feature in ranked:
                position = bisect_left(times, at)
                if self.similarity:
                    if repeats_visual_hit(at, feature, features, self.similarity):
                        continue
                elif ((position > 0 and at - times[position - 1] < MIN_HIT_SPACING)
                      or (position < len(times) and times[position] - at < MIN_HIT_SPACING)):
                    continue
                times.insert(position, at)
                if self.similarity:
                    features[at] = feature
            score, hit_time, _ = ranked[0]
            videos.append(dict(video, score=score, hit_time=hit_time, hit_times=times))
        videos.sort(key=lambda video: (-video["score"], video["asset_id"]))
        page = max(0, min(page, (len(videos) - 1) // PAGE_SIZE))
        return dict(videos=videos[page * PAGE_SIZE:(page + 1) * PAGE_SIZE],
                    total=len(videos), page=page,
                    matched_frames=sum(len(video["hit_times"]) for video in videos))


def find(db, query, source, page, days, group_by_video=False, *, favorites_only=False):
    start = time.monotonic()
    matches = concepts(query)
    result = {"videos": [], "total": 0, "page": 0, "page_size": PAGE_SIZE,
              "concepts": list(dict.fromkeys(alias for alias, _ in matches)), "search_ms": 0}
    if group_by_video:
        result["matched_frames"] = 0
    if not matches or not is_ready(db):
        return result
    keywords = [(index, label) for index, (_, labels) in enumerate(matches) for label in labels.split()]
    values = ",".join("(?,?)" for _ in keywords)
    cutoff = time.time_ns() - days * 86400 * 1_000_000_000 if days > 0 else 0
    favorite_sql, favorite_args = favorite_filter(favorites_only)
    source_sql = "" if source is None else "AND source_id = ?"
    source_args = () if source is None else (source,)
    candidates = db.execute(
        f"""
        WITH keywords(group_id, label) AS (VALUES {values}),
        hits AS (
            SELECT a.frame_id, k.group_id, max(a.score) AS confidence
            FROM keywords k JOIN visual_labels a ON a.label = k.label
            GROUP BY a.frame_id, k.group_id
        ), ranked AS (
            SELECT frame_id, min(confidence) * 0.65 + avg(confidence) * 0.35 AS score
            FROM hits GROUP BY frame_id HAVING count(*) = ?
        ), matched AS (
            SELECT DISTINCT f.asset_id FROM ranked r JOIN visual_frames f ON f.id = r.frame_id
        ), paths AS (
            SELECT *, row_number() OVER (PARTITION BY asset_id ORDER BY modified_ns DESC, source_id, relative_path) AS position
            FROM locations WHERE last_state = 'present' AND asset_id IN (SELECT asset_id FROM matched)
                {source_sql} AND modified_ns >= ? {favorite_sql}
        )
        SELECT f.id AS frame_id, l.asset_id, l.source_id, s.root AS folder, l.relative_path,
            a.size_bytes, l.modified_ns, l.changed_ns, l.device, l.inode,
            f.time AS hit_time, v.duration, r.score
        FROM ranked r JOIN visual_frames f ON f.id = r.frame_id
        JOIN paths l ON l.asset_id = f.asset_id AND l.position = 1
        JOIN visual_assets v ON v.asset_id = l.asset_id AND v.engine = ?
        JOIN sources s ON s.id = l.source_id JOIN assets a ON a.id = l.asset_id
        ORDER BY r.score DESC, f.id LIMIT ?
        """, (*[param for pair in keywords for param in pair], len(matches), *source_args,
              cutoff, *favorite_args, ENGINE, -1 if group_by_video else MAX_RESULTS * 6)
    )
    if group_by_video:
        groups = GroupedHits()
        for row in candidates:
            groups.add(row, row["score"])
        result.update(groups.page(page), search_ms=round((time.monotonic() - start) * 1000, 2))
        return result
    accepted = []
    times = {}
    for row in candidates:
        at = row["hit_time"]
        taken = times.setdefault(row["asset_id"], [])
        if any(abs(at - other) < MIN_HIT_SPACING for other in taken):
            continue
        taken.append(at)
        accepted.append(dict(row))
        if len(accepted) == MAX_RESULTS:
            break
    page = max(0, min(page, (len(accepted) - 1) // PAGE_SIZE))
    result.update(videos=accepted[page * PAGE_SIZE:(page + 1) * PAGE_SIZE], page=page,
                  total=len(accepted), search_ms=round((time.monotonic() - start) * 1000, 2))
    return result
