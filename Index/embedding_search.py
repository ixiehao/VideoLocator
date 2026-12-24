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
LONG_VIDEO_SECONDS = 480
SHOT_ENGINE_SUFFIX = "-shots-v2"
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
ARCHERY = re.compile(
    r"拉.{0,2}弓|挽弓|开弓|開弓|张弓|張弓|弓弦|搭箭|射箭|弓箭|"
    r"\b(?:archery|archers?|bowstrings?|bow and arrows?)\b|"
    r"\b(?:aim\w*|draw\w*|pull\w*|nock\w*|shoot\w*)\b[^,.]{0,28}\b(?:bows?|arrows?)\b",
    re.IGNORECASE,
)
TITLE_CARDS = re.compile(
    r"片尾|片头|片頭|演职员|演職員|制作人员名单|製作人員名單|字幕|黑底白字|标题卡|標題卡|"
    r"\b(?:credits?|subtitles?|title cards?|intertitles?|rolling text)\b",
    re.IGNORECASE,
)
TITLE_PROMPTS = (
    "end credits of a film listing cast and crew names",
    "a black screen with white titles and movie credits",
)
ARCHERY_PROMPTS = (
    "drawing a bow",
    "pulling back a taut bowstring",
    "an arrow nocked on a drawn bow",
)
DEVICE = re.compile(
    r"控制(?:台|臺|面板)|主控台|[顯显]示[屏器]|屏幕|螢幕|设备|設備|儀表|仪表|"
    r"\b(?:consoles?|screens?|displays?|machines?|devices?|(?:control|instrument) panels?)\b",
    re.IGNORECASE,
)
ERROR_MESSAGE = re.compile(
    r"报错|報錯|错误|錯誤|故障|警告|警報|警报|\b(?:errors?|warnings?|faults?|alarms?)\b",
    re.IGNORECASE,
)
STATUS_MESSAGE = re.compile(
    r"提示|訊息|信息|状态|狀態|回放|\b(?:messages?|status|indicators?|playback)\b",
    re.IGNORECASE,
)
STATUS_COLORS = {
    "red": r"红|紅|\bred\b",
    "green": r"绿|綠|\bgreen\b",
    "blue": r"蓝|藍|\bblue\b",
    "white": r"白|\bwhite\b",
    "orange": r"橙|\borange\b",
}
DEVICE_PROMPTS = (
    "a physical control panel with a built-in screen and buttons",
    "an electronic instrument display in a machine",
    "a computer console with a screen",
)
STATUS_PROMPTS = (
    "a status message on a display",
    "an electronic control panel with illuminated words",
    "a closeup of a screen with a status message in large letters",
)
ERROR_PROMPTS = (
    "a device displaying an error message on its control panel",
    "an illuminated error indicator on an electronic control panel",
    "an error message displayed on a machine",
)
SCREEN_FOILS = (
    (0.08, 1.0, (
        "a dark or unlit red object without visible lettering",
        "a dark scene with no artificial light sources",
        "a red object in a dark environment with no display",
        "a red glow in a dark scene with no electronic screen",
    )),
    (0.066, 1.3, (
        "film credits with columns of cast and crew names over a background image",
        "several columns of names in the movie credits over a colored background",
        "rolling movie credits listing the production crew",
        "a title card with small white lines of text over the movie picture",
    )),
)
ALERT_TEXT = (
    "large dark lettering on a bright rectangular warning sign",
    "an illuminated rectangle with a large word in dark letters",
    "bold text on a single colored bar in an electronic interface",
)
DISPLAY_GRAPHICS = (
    "a computer display showing blue text and green charts",
    "a status display with green or blue indicators",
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
        if match := re.search(pattern, query):
            english = model.encode_text(f"this is a photo of {phrase}")
            # Preserve modifiers in a longer description, such as the setting
            # or the object involved in the translated action.
            original = 0.18 if match.span() == (0, len(query)) else 0.72
            vector = vector * original + english * (1 - original)
            return vector / model.np.linalg.norm(vector), threshold
    return vector, model.config["minimum_cosine"]


class ScreenStatusEvidence:
    def __init__(self, model, query):
        self.np = model.np
        self.device = self.mean_text(model, DEVICE_PROMPTS)
        self.status = self.mean_text(model, STATUS_PROMPTS)
        self.foils = [(self.mean_text(model, phrases), floor, weight)
                      for floor, weight, phrases in SCREEN_FOILS]
        error = bool(ERROR_MESSAGE.search(query))
        if error:
            self.status = 0.69 * self.mean_text(model, ERROR_PROMPTS) + 0.31 * self.status
        self.original_weight = 0.15 if error else 0.20
        self.rival_color = None
        self.color_contrast = None
        self.alert_text_contrast = None
        colors = [name for name, pattern in STATUS_COLORS.items() if re.search(pattern, query, re.IGNORECASE)]
        if len(colors) == 1:
            color = colors[0]
            references = [other for other in STATUS_COLORS if other != color and other != "orange"]
            requested = self.color_embedding(model, color)
            average = self.np.mean([self.color_embedding(model, other) for other in references], axis=0)
            self.color_contrast = (requested - average) * (0.74 if error else 0.40)
            if color == "red":
                self.rival_color = self.color_embedding(model, "orange") - requested
                if error:
                    # Separate a warning word from charts and normal status displays.
                    self.alert_text_contrast = self.mean_text(model, ALERT_TEXT) - self.mean_text(model, DISPLAY_GRAPHICS)

    @staticmethod
    def mean_text(model, phrases):
        return model.np.mean([model.encode_text(phrase) for phrase in phrases], axis=0)

    @classmethod
    def color_embedding(cls, model, color):
        return cls.mean_text(model, (
            f"a {color} message on a screen",
            f"{color} lettering on an electronic display",
            f"a {color} indicator on a control panel",
        ))

    def scores(self, matrix, full):
        device = matrix @ self.device
        status = matrix @ self.status
        score = self.original_weight * full + 0.38 * device + (0.62 - self.original_weight) * status
        if self.color_contrast is not None:
            score += matrix @ self.color_contrast
        if self.rival_color is not None:
            # Orange skies can be similar to red display warnings in the text model.
            score -= 0.24 * self.np.clip(matrix @ self.rival_color, 0, 0.08)
        for vector, floor, weight in self.foils:
            score -= weight * self.np.clip(matrix @ vector - floor, 0, 0.07)
        if self.alert_text_contrast is not None:
            score += 0.35 * self.np.clip(matrix @ self.alert_text_contrast, -0.06, 0.08)
        return self.np.where((device >= 0.053) & (status >= 0.062), score, -self.np.inf)


class QueryRanking:
    def __init__(self, model, query):
        self.model = model
        self.vector, self.threshold = query_embedding(model, query)
        self.subject = None
        self.caption = None
        self.title_card = None
        self.screen_status = None
        self.archery = None
        self.bow_subject = None
        self.detailed = False
        self.chinese = bool(re.search(r"[\u3400-\u9fff]", query))
        if model.kind != "siglip2" or not model.config.get("use_scene_evidence"):
            return

        if self.chinese:
            modifier, separator, subject = query.rpartition("的")
            self.detailed = len(query) >= 7
            translated = any(re.search(pattern, query) for pattern, _, _ in PROMPTS)
            if separator and len(modifier) >= 3 and 2 <= len(subject) <= 8 and not translated:
                self.caption = model.encode_text(f"一张描绘{query}的图像")
                self.subject = model.encode_text(subject)
        else:
            relation = re.search(r"\b(?:above|below|beside|behind|against|near|inside|under|in|on|with|at)\b",
                                 query, re.IGNORECASE)
            self.detailed = len(query.split()) >= 5
            if self.detailed:
                self.caption = model.encode_text(f"this is a photo of {query}")
            if relation and len(query[:relation.start()].split()) >= 2:
                subject = query[:relation.start()].strip()
                # A clause that introduces an action carries information of its
                # own. Only a short noun phrase supplies independent evidence.
                if len(subject.split()) <= 4 and not re.search(r"\b\w+(?:ing|ed)\b", subject):
                    self.subject = model.encode_text(f"this is a photo of {subject}")
        if not TITLE_CARDS.search(query):
            self.title_card = model.np.mean([model.encode_text(prompt) for prompt in TITLE_PROMPTS], axis=0)
            if DEVICE.search(query) and (ERROR_MESSAGE.search(query) or STATUS_MESSAGE.search(query)):
                self.screen_status = ScreenStatusEvidence(model, query)
                self.threshold = 0.072
                self.detailed = True
        if action := ARCHERY.search(query):
            self.detailed = True
            self.archery = model.np.stack([model.encode_text(prompt) for prompt in ARCHERY_PROMPTS], axis=1)
            if self.chinese:
                self.bow_subject = self.subject
            else:
                actor = query[:action.start()].strip()
                if 2 <= len(actor.split()) <= 6:
                    self.bow_subject = model.encode_text(actor)

    def scores(self, matrix):
        full = matrix @ self.vector
        if self.caption is not None:
            full = full * 0.55 + (matrix @ self.caption) * 0.45
        if self.archery is not None:
            action = matrix @ self.archery
            strongest = action.max(axis=1)
            actor = matrix @ self.bow_subject if self.bow_subject is not None else full
            # A stationary subject can match the sentence well. Give the
            # drawn bow evidence independent control over candidate admission.
            score = strongest * 0.80 + action.mean(axis=1) * 0.20
            score += self.model.np.clip(actor - 0.07, -0.036, 0.036) * 0.18
            actor_supported = self.bow_subject is None or actor >= 0.052
            full = self.model.np.where((strongest >= 0.078) & actor_supported, score, -self.model.np.inf)
        elif self.screen_status is not None:
            full = self.screen_status.scores(matrix, full)
        elif self.subject is not None:
            subject = matrix @ self.subject
            if self.chinese:
                full = self.model.np.minimum(full, subject)
            else:
                full += 0.5 * self.model.np.clip(subject - full, -0.035, 0.035)
        if self.title_card is not None:
            card = matrix @ self.title_card
            full -= self.model.np.clip(card - 0.085, 0, 0.06)
        return full

    def admitted(self, score, scene):
        if self.detailed:
            return score >= self.threshold or (scene is not None and score >= self.threshold - 0.006)
        return score >= self.threshold or scene is not None

    def scene_bonus(self, confidence):
        # A recognized background can support a description. On its own it
        # cannot establish a subject, action or relationship in that description.
        return (0.016 if self.detailed else 0.11) * math.sqrt(confidence)


def profile(path):
    return json.loads((path / "profile.json").read_text(encoding="utf-8"))


def has_embeddings(db):
    return db.execute(
        "SELECT 1 FROM sqlite_master WHERE name = 'embedding_assets' AND type = 'table'"
    ).fetchone() is not None


def index_join(engine):
    return ("LEFT JOIN embedding_assets v ON v.asset_id = l.asset_id AND v.engine = coalesce("
            "(SELECT engine FROM embedding_assets newer WHERE newer.asset_id = l.asset_id AND newer.engine = ?), ?)",
            (engine + SHOT_ENGINE_SUFFIX, engine))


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
    shot_sampling = config["kind"] == "siglip2"
    engine = config["engine"]
    shot_engine = engine + SHOT_ENGINE_SUFFIX
    with writer():
        db.executescript(SCHEMA + (visual_catalog.SCHEMA if with_scenes else ""))
    rows = db.execute(
        """
        SELECT l.asset_id, l.source_id, l.relative_path FROM locations l
        LEFT JOIN embedding_assets v ON v.asset_id = l.asset_id AND v.engine = ?
        LEFT JOIN embedding_assets newer ON newer.asset_id = l.asset_id AND newer.engine = ?
        WHERE l.last_state = 'present' AND newer.asset_id IS NULL
              AND (v.asset_id IS NULL OR (? AND v.duration > ?))
              AND (? IS NULL OR l.source_id = ?)
        ORDER BY l.asset_id, l.source_id, l.relative_path
        """, (engine, shot_engine, shot_sampling, LONG_VIDEO_SECONDS, source, source)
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
    if shot_sampling:
        native.append("--shot-sampling")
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
            version = shot_engine if shot_sampling and clip["duration"] > LONG_VIDEO_SECONDS else engine
            with writer(), db:
                db.execute("BEGIN IMMEDIATE")
                db.execute("INSERT INTO embedding_assets VALUES (?, ?, ?)",
                           (version, asset, clip["duration"]))
                db.executemany("INSERT INTO embedding_frames VALUES (?, ?, ?, ?)",
                               [(version, asset, point, blob) for point, blob in vectors.items()])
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
    ranking = QueryRanking(model, query[:256])
    vehicle = VehicleEvidence(db, model, query[:256])
    scene_evidence = {}
    if model.config.get("use_scene_evidence") and not vehicle.bare_query:
        scenes = visual_catalog.find(db, query, source, 0, days)
        scene_evidence = {(row["asset_id"], row["hit_time"]): row["score"] for row in scenes["videos"]}
    cutoff = time.time_ns() - days * 86400 * 1_000_000_000 if days > 0 else 0
    favorite_sql, favorite_args = favorite_filter(favorites_only)
    source_sql = "" if source is None else "AND source_id = ?"
    source_args = () if source is None else (source,)
    shot_engine = model.engine + SHOT_ENGINE_SUFFIX
    filters = (model.engine, shot_engine, *source_args, cutoff, *favorite_args, shot_engine, model.engine)
    cursor = db.execute(
        f"""
        WITH targets AS (
            SELECT DISTINCT asset_id FROM embedding_assets WHERE engine IN (?, ?)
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
        WHERE f.engine = coalesce(
            (SELECT engine FROM embedding_assets newer WHERE newer.asset_id = f.asset_id AND newer.engine = ?), ?)
        """, filters
    )
    largest = []

    def similarity(left, right):
        return float(model.np.frombuffer(left, dtype="<f4") @ model.np.frombuffer(right, dtype="<f4"))

    groups = visual_catalog.GroupedHits(similarity=similarity) if group_by_video else None
    next_id = 0
    while rows := cursor.fetchmany(2048):
        np = model.np
        matrix = np.frombuffer(b"".join(row["embedding"] for row in rows), dtype="<f4")
        matrix = matrix.reshape(len(rows), len(ranking.vector))
        vehicle_scores = vehicle.scores(matrix) if vehicle.targets else None
        values = ranking.scores(matrix)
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
            if not vehicle.bare_query and not ranking.admitted(score, evidence):
                continue
            if vehicle.bare_query:
                label = vehicle.labels.get((row["asset_id"], row["hit_time"]), {})
                score += 0.11 * math.sqrt(label.get(next(iter(vehicle.targets)), 0))
            if evidence is not None:
                score += ranking.scene_bonus(evidence)
            if groups is not None:
                groups.add(row, score)
                continue
            if len(largest) >= LIMIT * 4 and score <= largest[0][0]:
                continue
            item = dict(row)
            features = item.pop("embedding")
            item.update(score=score, frame_id=next_id)
            entry = (score, next_id, item, features)
            if len(largest) < LIMIT * 4:
                heapq.heappush(largest, entry)
            else:
                heapq.heapreplace(largest, entry)
    result.update(concepts=["本地图文模型"], search_ms=round((time.perf_counter() - start) * 1000, 2))
    if groups is not None:
        result.update(groups.page(page), search_ms=round((time.perf_counter() - start) * 1000, 2))
        return result
    accepted, times = [], {}
    for _, _, item, features in sorted(largest, reverse=True):
        taken = times.setdefault(item["asset_id"], {})
        if visual_catalog.repeats_visual_hit(item["hit_time"], features, taken, similarity):
            continue
        taken[item["hit_time"]] = features
        accepted.append(item)
        if len(accepted) >= LIMIT:
            break
    page = max(0, min(page, (len(accepted) - 1) // PAGE_SIZE))
    result.update(videos=accepted[page * PAGE_SIZE:(page + 1) * PAGE_SIZE], page=page,
                  total=len(accepted), concepts=["本地图文模型"],
                  search_ms=round((time.perf_counter() - start) * 1000, 2))
    return result
