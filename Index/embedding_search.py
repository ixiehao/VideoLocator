"""Open-model, on-device Chinese image/text retrieval."""

import base64
import functools
import heapq
import io
import json
import math
import re
import subprocess
import sys
import time
import unicodedata
from contextlib import nullcontext
from pathlib import Path

import visual_catalog
from library_marks import favorite_filter

PROFILE = Path(__file__).parent / "Model"
DIST_PACKAGES = Path(__file__).parent / "PythonRuntime"
PAGE_SIZE = 100
LIMIT = 1000
SCHEMA = """
CREATE TABLE IF NOT EXISTS embedding_assets (
    engine TEXT NOT NULL, asset_id INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    duration REAL NOT NULL, PRIMARY KEY (engine, asset_id)
);
CREATE INDEX IF NOT EXISTS embedding_assets_by_asset ON embedding_assets(asset_id);
CREATE TABLE IF NOT EXISTS embedding_frames (
    engine TEXT NOT NULL, asset_id INTEGER NOT NULL, time REAL NOT NULL, embedding BLOB NOT NULL,
    PRIMARY KEY (engine, asset_id, time),
    FOREIGN KEY (engine, asset_id) REFERENCES embedding_assets(engine, asset_id) ON DELETE CASCADE
) WITHOUT ROWID;
"""

# Concrete motion and scene phrases benefit from an additional prompt in the
# model's stronger language. A bounded rewrite keeps long descriptions intact.
PROMPTS = (
    (r"(?:人|人物|女孩|男孩|女人|男人).{0,5}(?:举|抬|扬)(?:起)?(?:了|着|一把|手中的)?(?:长|短|宝)?剑|举剑|举起.{0,5}剑",
     "a person raising a sword above their head", 0.072),
    (r"飞龙|龙.{0,5}(?:飞|展翅)|(?:飞翔|飞行|展翅).{0,4}龙",
     "a winged dragon in flight", 0.054),
    (r"雪.{0,5}(?:有|一|个|站着)?人|人.{0,5}(?:在|站|走).{0,5}雪",
     "a person in a snow-covered landscape", 0.078),
    (r"雪.{0,6}(?:山|峰)|(?:山|峰).{0,6}雪",
     "snow-covered mountain peaks", 0.074),
    (r"高塔|塔楼",
     "a tall tower", 0.079),
)
VEHICLE_PROMPTS = {
    "car": ("a car", "a four-wheeled passenger car"),
    "motorcycle": ("a motorcycle", "a motor scooter"),
    "bicycle": ("a bicycle",),
    "truck": ("a truck",),
    "bus": ("a passenger bus",),
}


class VehicleEvidence:
    def __init__(self, db, model, query):
        self.targets = set()
        self.bare_query = False
        self.labels = {}
        if not model.config.get("use_scene_evidence"):
            return
        concepts = visual_catalog.concepts(query)
        self.targets = {kind for kind, labels in visual_catalog.VEHICLE_LABELS.items()
                        if any(group == labels for _, group in concepts)}
        if not self.targets:
            return
        self.bare_query = len(self.targets) == 1 and query.casefold() == concepts[0][0]
        self.prompts = [model.np.stack([model.encode_text(f"this is a photo of {phrase}") for phrase in phrases], axis=1)
                        for phrases in VEHICLE_PROMPTS.values()]
        labels = {label: kind for kind, tags in visual_catalog.VEHICLE_LABELS.items() for label in tags.split()}
        if visual_catalog.is_ready(db):
            for row in db.execute(f"""
                SELECT f.asset_id, f.time, l.label, l.score
                FROM visual_labels l JOIN visual_frames f ON l.frame_id = f.id
                WHERE l.label IN ({','.join('?' for _ in labels)})
                """, tuple(labels)):
                frame = self.labels.setdefault((row["asset_id"], row["time"]), {})
                kind = labels[row["label"]]
                frame[kind] = max(frame.get(kind, 0), row["score"])

    def scores(self, matrix):
        return dict(zip(VEHICLE_PROMPTS, ((matrix @ prompts).max(axis=1) for prompts in self.prompts)))

    def match(self, row, scores, index):
        labels = self.labels.get((row["asset_id"], row["hit_time"]), {})
        rival_label = max((value for kind, value in labels.items() if kind not in self.targets), default=0)
        rival_score = max(values[index] for kind, values in scores.items() if kind not in self.targets)
        for kind in self.targets:
            if labels.get(kind, 0) >= 0.33:
                continue
            # A confirmed competing class prevents generic vehicle resemblance from passing.
            if rival_label >= 0.35 or scores[kind][index] < 0.095 or scores[kind][index] - rival_score < 0.02:
                return False
        return True


def query_embedding(model, query):
    threshold = model.config["minimum_cosine"]
    vector = model.encode_text(query)
    if not model.config.get("use_scene_evidence") or len(query) > 18:
        return vector, threshold
    for pattern, phrase, threshold in PROMPTS:
        if re.search(pattern, query):
            english = model.encode_text(f"this is a photo of {phrase}")
            vector = vector * 0.18 + english * 0.82
            return vector / model.np.linalg.norm(vector), threshold
    return vector, model.config["minimum_cosine"]


def profile(path):
    return json.loads((path / "profile.json").read_text(encoding="utf-8"))


def has_embeddings(db):
    return db.execute(
        "SELECT 1 FROM sqlite_master WHERE name = 'embedding_assets' AND type = 'table'"
    ).fetchone() is not None


class Model:
    def __init__(self, directory, purpose, *, threads=4):
        self.directory = directory
        self.config = profile(directory)
        self.kind = self.config["kind"]
        self.engine = self.config["engine"]
        sys.path.insert(0, str(DIST_PACKAGES))
        try:
            import numpy
            import onnxruntime
        except ImportError as error:
            raise ValueError("请在「模型与推理库」安装推理库，并使用 Python 3.14。") from error
        self.np = numpy
        self.ort = onnxruntime
        options = onnxruntime.SessionOptions()
        options.intra_op_num_threads = threads
        options.inter_op_num_threads = 1
        options.log_severity_level = 3
        onnxruntime.disable_telemetry_events()
        filename = "model.onnx" if self.kind == "chinese-clip" else f"{purpose}.onnx"
        graph = directory / filename
        model_input = graph.read_bytes() if self.config.get("self_contained") else str(graph)
        self.session = onnxruntime.InferenceSession(
            model_input, options, providers=["CPUExecutionProvider"]
        )
        self.inputs = {item.name: item for item in self.session.get_inputs()}
        self.outputs = [item.name for item in self.session.get_outputs()]
        self.run_options = onnxruntime.RunOptions()
        self.run_options.only_execute_path_to_fetches = True

    @functools.cached_property
    def vocabulary(self):
        return {token: num for num, token in enumerate(
            (self.directory / "vocab.txt").read_text(encoding="utf-8").splitlines()
        )}

    @functools.cached_property
    def sentencepiece(self):
        import sentencepiece
        return sentencepiece.SentencePieceProcessor(model_file=str(self.directory / "tokenizer.model"))

    def text_inputs(self, query):
        np = self.np
        if self.kind == "chinese-clip":
            vocab = self.vocabulary
            tokens = []
            text = unicodedata.normalize("NFD", query.lower())
            text = "".join(c for c in text if unicodedata.category(c) not in ("Mn", "Cc", "Cf"))
            for item in re.findall(r"[\u3400-\u9fff]|[^\W\d_\u3400-\u9fff]+|\d+|[^\s\w]|_", text):
                pieces, i = [], 0
                while i < len(item):
                    for end in range(len(item), i, -1):
                        key = ("" if i == 0 else "##") + item[i:end]
                        if key in vocab:
                            pieces.append(vocab[key])
                            i = end
                            break
                    else:
                        pieces = [vocab["[UNK]"]]
                        break
                tokens.extend(pieces)
            ids = [vocab["[CLS]"], *tokens[:50], vocab["[SEP]"]]
            mask = [1] * len(ids)
            padding = vocab["[PAD]"]
        else:
            token = self.sentencepiece
            # SigLIP 2 uses a normalized SentencePiece input with the EOS token.
            text = " ".join(unicodedata.normalize("NFKC", query).lower().split())
            ids = [*token.encode(text, out_type=int)[:63], token.eos_id()]
            mask = [1] * len(ids)
            padding = token.pad_id() if token.pad_id() >= 0 else token.eos_id()
        reported = self.inputs["input_ids"].shape[-1]
        length = reported if isinstance(reported, int) else (64 if self.kind != "chinese-clip" else len(ids))
        ids = (ids + [padding] * length)[:length]
        mask = (mask + [0] * length)[:length]
        return {
            "input_ids": np.array([ids], dtype=np.int64),
            "attention_mask": np.array([mask], dtype=np.int64),
            "token_type_ids": np.zeros((1, length), dtype=np.int64),
        }

    def _run(self, inputs, name):
        wanted = "pooler_output" if self.kind == "siglip2" else name
        if wanted not in self.outputs:
            raise ValueError(f"模型没有预期的向量输出：{name}")
        filtered = {}
        for key, spec in self.inputs.items():
            data = inputs[key]
            if spec.type == "tensor(int32)":
                data = data.astype(self.np.int32)
            elif spec.type == "tensor(float16)":
                data = data.astype(self.np.float16)
            filtered[key] = data
        values = self.session.run([wanted], filtered, self.run_options)[0].astype(self.np.float32)
        if values.ndim != 2 or not self.np.isfinite(values).all():
            raise ValueError("模型输出的向量尺寸不符")
        return values / self.np.maximum(self.np.linalg.norm(values, axis=-1, keepdims=True), 1e-8)

    def encode_text(self, query):
        inputs = self.text_inputs(query)
        if "pixel_values" in self.inputs:
            inputs["pixel_values"] = self.np.zeros((1, 3, 224, 224), dtype=self.np.float32)
        return self._run(inputs, "text_embeds")[0]

    def encode_image(self, jpeg):
        from PIL import Image
        np = self.np
        with Image.open(io.BytesIO(base64.b64decode(jpeg))) as image:
            image = image.convert("RGB")
            scaled = image.resize((224, 224), resample=Image.Resampling.BICUBIC)
            if self.kind == "chinese-clip":
                mean = np.array([0.48145466, 0.4578275, 0.40821073], dtype=np.float32)
                std = np.array([0.26862954, 0.26130258, 0.27577711], dtype=np.float32)
            else:
                mean = std = np.float32(0.5)
        pixel_values = ((np.asarray(scaled, dtype=np.float32) / 255 - mean) / std).transpose(2, 0, 1)[None]
        inputs = self.text_inputs("图片") if "input_ids" in self.inputs else {}
        inputs["pixel_values"] = np.ascontiguousarray(pixel_values)
        return self._run(inputs, "image_embeds")[0].astype("<f4").tobytes()


def index(db, worker, resolve, directory=PROFILE, source=None, progress=None, *, writer=nullcontext):
    config = profile(directory)
    with_scenes = config.get("use_scene_evidence", False)
    with writer():
        db.executescript(SCHEMA + (visual_catalog.SCHEMA if with_scenes else ""))
    rows = db.execute(
        """
        SELECT l.asset_id, l.source_id, l.relative_path FROM locations l
        LEFT JOIN embedding_assets v ON v.asset_id = l.asset_id AND v.engine = ?
        WHERE l.last_state = 'present' AND v.asset_id IS NULL AND (? IS NULL OR l.source_id = ?)
        ORDER BY l.asset_id, l.source_id, l.relative_path
        """, (config["engine"], source, source)
    ).fetchall()
    result = {"analyzed": 0, "failed": 0, "frames": 0, "missed": 0, "video_seconds": 0.0}
    if not rows:
        return result

    if progress:
        progress("正在载入画面分析模型…")
    model = Model(directory, "image")
    order = {asset: i for i, asset in enumerate(dict.fromkeys(row["asset_id"] for row in rows), 1)}
    failed, done = set(), set()
    native = [worker, "--embedding-frames", "--stream-frames"]
    if with_scenes:
        native.append("--scene-labels")
    with subprocess.Popen(native, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, encoding="utf-8", text=True) as process:
        for row in rows:
            asset = row["asset_id"]
            if asset in done:
                continue
            location = (row["source_id"], row["relative_path"])
            try:
                path = resolve(db, *location)["path"]
            except ValueError:
                failed.add(asset)
                continue
            title = f"画面索引 {order[asset]}/{len(order)} · {Path(path).name}"
            if progress:
                progress(title)
            clip, vectors = encode_clip(process, path, model, progress, title)
            if clip.get("error") or not vectors:
                failed.add(asset)
                print(clip.get("error", "无法取帧"), file=sys.stderr)
                continue
            try:
                resolve(db, *location)
            except ValueError:
                failed.add(asset)
                continue
            with writer(), db:
                db.execute("BEGIN IMMEDIATE")
                db.execute("INSERT INTO embedding_assets VALUES (?, ?, ?)",
                           (model.engine, asset, clip["duration"]))
                db.executemany("INSERT INTO embedding_frames VALUES (?, ?, ?, ?)",
                               [(model.engine, asset, point, blob) for point, blob in vectors.items()])
                if with_scenes:
                    visual_catalog.store_frames(db, asset, clip)
            done.add(asset)
            result["analyzed"] += 1
            result["frames"] += len(vectors)
            result["missed"] += clip["missed"]
            result["video_seconds"] += clip["duration"]
        process.stdin.close()
        if process.wait() != 0:
            raise ValueError("本机取帧组件执行失败")
    result["failed"] = len(failed - done)
    return result


def encode_clip(process, path, model, progress, title, *, sample_request=None, on_frame=None):
    process.stdin.write(json.dumps(path if sample_request is None else sample_request) + "\n")
    process.stdin.flush()
    vectors, evidence = {}, []
    for line in process.stdout:
        item = json.loads(line)
        if "time" not in item:
            item["frames"] = evidence
            return item, vectors
        point, jpeg = round(item["time"], 6), item.pop("jpeg")
        vectors[point] = model.encode_image(jpeg)
        if on_frame is not None:
            on_frame(point, jpeg)
        evidence.append(item)
        if progress and len(evidence) % 12 == 0:
            progress(f"{title} · 已分析 {len(evidence)} 帧")
    raise ValueError("本机取帧组件意外退出")


def find(db, query, source, page, days, directory=PROFILE, group_by_video=False, *, favorites_only=False):
    start = time.perf_counter()
    result = dict(videos=[], total=0, page=0, page_size=PAGE_SIZE, concepts=[], search_ms=0)
    if group_by_video:
        result["matched_frames"] = 0
    query = query.strip()
    if not query or not has_embeddings(db):
        return result
    # Phrase negation is unreliable for these embedding models.
    if any(term in query for term in ("不要", "没有", "不含", "除了", "without ", "no ")):
        return result
    model = Model(directory, "text")
    # Blob reads dominate large libraries; map the catalog instead of copying pages.
    db.execute("PRAGMA mmap_size=4398046511104")
    vector, threshold = query_embedding(model, query[:256])
    vehicle = VehicleEvidence(db, model, query[:256])
    scene_evidence = {}
    if model.config.get("use_scene_evidence") and not vehicle.bare_query:
        scenes = visual_catalog.find(db, query, source, 0, days)
        scene_evidence = {(row["asset_id"], row["hit_time"]): row["score"] for row in scenes["videos"]}
    cutoff = time.time_ns() - days * 86400 * 1_000_000_000 if days > 0 else 0
    favorite_sql, favorite_args = favorite_filter(favorites_only)
    source_sql = "" if source is None else "AND source_id = ?"
    source_args = () if source is None else (source,)
    filters = (model.engine, *source_args, cutoff, *favorite_args, model.engine)
    cursor = db.execute(
        f"""
        WITH targets AS (
            SELECT DISTINCT asset_id FROM embedding_frames WHERE engine = ?
        ), paths AS (
            SELECT *, row_number() OVER (
                PARTITION BY asset_id ORDER BY modified_ns DESC, source_id, relative_path
            ) AS position
            FROM locations WHERE last_state = 'present' AND asset_id IN (SELECT asset_id FROM targets)
                {source_sql} AND modified_ns >= ? {favorite_sql}
        )
        SELECT l.asset_id, l.source_id, s.root AS folder, l.relative_path, a.size_bytes,
               l.modified_ns, l.changed_ns, l.device, l.inode, f.time AS hit_time,
               v.duration, f.embedding
        FROM embedding_frames f JOIN paths l ON l.asset_id = f.asset_id AND l.position = 1
        JOIN embedding_assets v ON v.engine = f.engine AND v.asset_id = f.asset_id
        JOIN sources s ON s.id = l.source_id JOIN assets a ON a.id = l.asset_id
        WHERE f.engine = ?
        """, filters
    )
    largest = []
    groups = visual_catalog.GroupedHits(
        similarity=lambda left, right: float(model.np.frombuffer(left, dtype="<f4") @
                                              model.np.frombuffer(right, dtype="<f4"))
    ) if group_by_video else None
    next_id = 0
    while rows := cursor.fetchmany(2048):
        np = model.np
        matrix = np.frombuffer(b"".join(row["embedding"] for row in rows), dtype="<f4")
        matrix = matrix.reshape(len(rows), len(vector))
        vehicle_scores = vehicle.scores(matrix) if vehicle.targets else None
        values = matrix @ vector
        if vehicle.bare_query:
            values = vehicle_scores[next(iter(vehicle.targets))]
        for index, (score, row) in enumerate(zip(values, rows)):
            next_id += 1
            score = float(score)
            evidence = scene_evidence.get((row["asset_id"], row["hit_time"]))
            if not math.isfinite(score):
                continue
            if vehicle_scores is not None and not vehicle.match(row, vehicle_scores, index):
                continue
            if not vehicle.bare_query and score < threshold and evidence is None:
                continue
            if vehicle.bare_query:
                label = vehicle.labels.get((row["asset_id"], row["hit_time"]), {})
                score += 0.11 * math.sqrt(label.get(next(iter(vehicle.targets)), 0))
            if evidence is not None:
                score += 0.11 * math.sqrt(evidence)
            if groups is not None:
                groups.add(row, score)
                continue
            if len(largest) >= LIMIT * 4 and score <= largest[0][0]:
                continue
            item = dict(row)
            del item["embedding"]
            item.update(score=score, frame_id=next_id)
            entry = (score, next_id, item)
            if len(largest) < LIMIT * 4:
                heapq.heappush(largest, entry)
            else:
                heapq.heapreplace(largest, entry)
    result.update(concepts=["本地图文模型"], search_ms=round((time.perf_counter() - start) * 1000, 2))
    if groups is not None:
        result.update(groups.page(page), search_ms=round((time.perf_counter() - start) * 1000, 2))
        return result
    accepted, times = [], {}
    for _, _, item in sorted(largest, reverse=True):
        taken = times.setdefault(item["asset_id"], [])
        if any(abs(item["hit_time"] - other) < visual_catalog.MIN_HIT_SPACING for other in taken):
            continue
        taken.append(item["hit_time"])
        accepted.append(item)
        if len(accepted) >= LIMIT:
            break
    page = max(0, min(page, (len(accepted) - 1) // PAGE_SIZE))
    result.update(videos=accepted[page * PAGE_SIZE:(page + 1) * PAGE_SIZE], page=page,
                  total=len(accepted), concepts=["本地图文模型"],
                  search_ms=round((time.perf_counter() - start) * 1000, 2))
    return result
