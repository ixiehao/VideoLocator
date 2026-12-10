"""Recommend local frame marks using only confirmed manual examples in a library."""

from collections import defaultdict
from dataclasses import dataclass
from itertools import islice, zip_longest
from pathlib import Path
import base64
import binascii
import json
import signal
import subprocess
import sys
import time

import auto_tag_calibration
import embedding_search

SYSTEM_LABELS = ("封面", "\x1fvideolocator.favorite")
MIN_EXAMPLE_ASSETS = 2
MAX_EXAMPLES_PER_LABEL = 8
MIN_SIMILARITY = 0.73
NEIGHBOR_AGREEMENT = 0.12
RIVAL_MARGIN = 0.035
COHERENT_EXAMPLES = 0.90
COHERENT_RIVAL_MARGIN = 0.045
VARIANT_AGREEMENT = 0.88
VARIANT_MARGIN = 0.075
VARIANT_MIN_GAP = 0.15
VARIANT_MAX_GAP = 2.25
SEMANTIC_VISUAL_FLOOR = 0.82
SEMANTIC_VISUAL_MARGIN = 0.015
MAX_RECHECK_POINTS = 3
RECHECK_OFFSET = 0.55
ANCHOR_TOLERANCE = 0.12
FEATURE_SIZE = 768 * 4
MAX_CACHED_FEATURES = 768
FEATURE_CACHE_LIMIT = 8 * 1024 * 1024
CALIBRATED_PILOT_FILMS = 3
ACTIVITY_INTERVAL = 0.5
PREVIEW_LIMIT = 96 * 1024


@dataclass
class Label:
    name: str
    vectors: object
    threshold: float
    mean_threshold: float
    distinct_examples: object
    rival_floor: object = 0


class StaleMedia(Exception):
    pass


@dataclass
class ClipFeatures:
    vectors: dict
    vision: dict
    reused: bool
    stamp: dict


class ActivityStream:
    """Show frames already decoded for this film, with no extra media reads."""

    def __init__(self, send):
        self.send = send
        self.last_update = self.last_suggestion = float("-inf")
        self.latest = None
        self.preview_phase = None

    def begin(self, phase, number, total, row):
        self.clip = dict(phase=phase, position=number, total=total, name=Path(row["relative_path"]).name)
        self.frames = {}
        self.last_frame = {}
        self.update("checking", force=number == 1)

    def frame(self, point, jpeg):
        # Keep frames only for the current film so a suggestion shows its
        # exact winning image, including images from a closer follow-up scan.
        self.last_frame = dict(time=point)
        if len(jpeg) <= PREVIEW_LIMIT:
            self.frames[point] = jpeg
            self.last_frame["jpeg"] = jpeg
        phase = self.clip["phase"]
        self.update("frame", force=self.preview_phase != phase)
        self.preview_phase = phase

    def update(self, state, *, force=False):
        now = time.monotonic()
        if force or now - self.last_update >= ACTIVITY_INTERVAL:
            preview = {} if state in ("checking", "unverified", "unreadable") else self.last_frame
            self.emit(dict(self.clip, state=state, **preview))
            self.last_update = now
        self.flush_suggestion()

    def suggest(self, video, label, point, count):
        self.latest = dict(self.clip, state="suggested", time=point, label=label,
                           video=video, jpeg=self.frames.get(point), count=count)
        self.flush_suggestion()

    def flush_suggestion(self, *, force=False):
        now = time.monotonic()
        if self.latest is not None and (force or now - self.last_suggestion >= ACTIVITY_INTERVAL):
            self.emit(self.latest)
            self.latest = None
            self.last_suggestion = now

    def emit(self, event):
        self.send("AUTO_TAG_ACTIVITY " + json.dumps(event, ensure_ascii=False, separators=(",", ":")))


class SessionFeatures:
    """Reuse recently read manual examples within one app session."""

    def __init__(self, source, engine, payload):
        self.scope = [source, engine]
        self.previous = {}
        self.current = {}
        if payload:
            try:
                saved = json.loads(payload)
                if saved.get("scope") == self.scope and isinstance(saved.get("vectors"), dict):
                    self.previous = saved["vectors"]
            except (AttributeError, UnicodeError, ValueError):
                pass

    def get(self, key):
        return self.decode(self.previous.get(key))

    @staticmethod
    def decode(encoded):
        if not isinstance(encoded, str) or len(encoded) != FEATURE_SIZE * 4 // 3:
            return None
        try:
            return base64.b64decode(encoded, validate=True)
        except (ValueError, binascii.Error):
            return None

    def get_frame(self, key, requested):
        saved = self.current.get(key, self.previous.get(key))
        if isinstance(saved, dict):
            point = saved.get("time")
            if (isinstance(point, (int, float)) and point >= 0 and abs(point - requested) <= ANCHOR_TOLERANCE
                    and (vector := self.decode(saved.get("vector"))) is not None):
                return point, vector
        return None

    def get_vision(self, key, timecode):
        for frames in (self.current, self.previous):
            saved = frames.get(key)
            if isinstance(saved, dict) and saved.get("time") == timecode:
                if (vector := self.decode(saved.get("vision"))) is not None:
                    return vector
        return None

    def remember(self, key, vector, *, timecode=None, vision=None):
        if len(self.current) < MAX_CACHED_FEATURES or key in self.current:
            encoded = base64.b64encode(vector.astype("<f4", copy=False).tobytes()).decode("ascii")
            if timecode is None:
                self.current[key] = encoded
            else:
                frame = {"time": timecode, "vector": encoded}
                companion = vision if vision is not None else self.get_vision(key, timecode)
                if companion is not None:
                    frame["vision"] = base64.b64encode(companion).decode("ascii")
                self.current[key] = frame

    def export(self):
        return json.dumps({"scope": self.scope, "vectors": self.current}, ensure_ascii=False, separators=(",", ":"))


def stored_vectors(db, engine, asset):
    return dict(db.execute(
        "SELECT time, embedding FROM embedding_frames WHERE engine=? AND asset_id=? ORDER BY time",
        (engine, asset),
    ))


def train(np, examples):
    learned = []
    for name, samples in examples.items():
        if len(samples) < MIN_EXAMPLE_ASSETS:
            continue
        matrix = np.stack(list(samples.values()))
        cross_video = matrix @ matrix.T
        np.fill_diagonal(cross_video, -1)
        closest_example = cross_video.max(axis=1)
        positive_floor = float(closest_example.min())
        if positive_floor < MIN_SIMILARITY - NEIGHBOR_AGREEMENT:
            continue
        other = [vector for label, items in examples.items() if label != name
                 for asset, vector in items.items() if asset not in samples]
        # Apply the competitor floor to the manual example it resembles. A
        # collision on one view should not raise the bar for every other view.
        negative_ceiling = (matrix @ np.stack(other).T).max(axis=1) if other else np.zeros(len(matrix))
        rival_floor = negative_ceiling + RIVAL_MARGIN
        threshold = np.maximum(max(MIN_SIMILARITY, positive_floor - 0.05), rival_floor)
        if (threshold <= 1).any():
            mean_threshold = negative_ceiling + COHERENT_RIVAL_MARGIN if other and positive_floor >= COHERENT_EXAMPLES else 0
            learned.append(Label(name, matrix, threshold, mean_threshold, closest_example < VARIANT_AGREEMENT,
                                 rival_floor))
    return learned


def match(np, vectors, learned, semantic=None, *, recheck=None, allowed=None):
    times = sorted(vectors)
    frames = np.stack([vectors[point] for point in times])
    comparisons = [frames @ label.vectors.T for label in learned]
    scores = np.stack([value.max(axis=1) for value in comparisons], axis=1)
    winners = scores.argmax(axis=1)
    peaks = scores.max(axis=1)
    runners_up = np.partition(scores, -2, axis=1)[:, -2] if len(learned) > 1 else np.zeros(len(times))
    margins = peaks - runners_up
    gaps = np.diff(times)
    adjacent = (gaps >= VARIANT_MIN_GAP) & (gaps <= VARIANT_MAX_GAP) & (
        np.einsum("ij,ij->i", frames[:-1], frames[1:]) >= VARIANT_AGREEMENT
    )
    matches = []
    for index, (label, similarities) in enumerate(zip(learned, comparisons)):
        if allowed is not None and label.name not in allowed:
            continue
        second = np.partition(similarities, -2, axis=1)[:, -2]
        exemplar = similarities.argmax(axis=1)
        thresholds = np.broadcast_to(label.threshold, (len(label.vectors),))
        threshold = thresholds[exemplar]
        mean_threshold = np.broadcast_to(label.mean_threshold, (len(label.vectors),))[exemplar]
        rival_floor = np.broadcast_to(label.rival_floor, (len(label.vectors),))[exemplar]
        won = winners == index
        agreement = (peaks + second) * 0.5
        local = (won & (margins >= RIVAL_MARGIN) & (peaks >= threshold)
                 & (second >= threshold - NEIGHBOR_AGREEMENT) & (agreement >= mean_threshold))
        global_threshold = thresholds.max()
        standard = (local & (peaks >= global_threshold) & (second >= global_threshold - NEIGHBOR_AGREEMENT)
                    & (agreement >= np.max(label.mean_threshold)))
        variant = (won & label.distinct_examples[exemplar] & (peaks >= COHERENT_EXAMPLES)
                   & (peaks >= rival_floor) & (margins >= VARIANT_MARGIN))
        # Both an unusual view and a match relying on the local calibration
        # need a nearby, consistent frame anchored to the same manual example.
        evidence = local | variant
        confirmed = neighbor_confirmed(np, evidence, adjacent & (exemplar[:-1] == exemplar[1:]))
        if (valid := np.flatnonzero(standard | confirmed)).size:
            best = valid[peaks[valid].argmax()]
            matches.append((label.name, times[best]))
            continue
        if semantic is not None and label.distinct_examples.any():
            # Text can verify an unfamiliar view only when the same local
            # scene resembles the library's examples in more than one frame.
            plausible = (won & (peaks >= SEMANTIC_VISUAL_FLOOR) & (peaks >= rival_floor)
                         & (margins >= SEMANTIC_VISUAL_MARGIN))
            candidates = plausible if recheck is not None else neighbor_confirmed(np, plausible, adjacent)
            if candidates.any() and (check := semantic(label)) is not None:
                direction, threshold = check
                text_scores = frames @ direction
                supported = plausible & (text_scores >= threshold)
                valid = np.flatnonzero(neighbor_confirmed(np, supported, adjacent))
                if valid.size:
                    matches.append((label.name, times[valid[text_scores[valid].argmax()]]))
                    continue
                evidence |= supported
        if recheck is not None and (valid := np.flatnonzero(evidence)).size:
            best = valid[peaks[valid].argmax()]
            recheck.append((float(peaks[best]), times[best]))
    return matches


def validate_examples(np, examples, windows, learned, semantic_for, progress):
    """Use entire held-out films to test whether the matcher can recover their manual marks."""
    candidates = {label.name for label in learned}
    hits = defaultdict(set)
    other_predictions = defaultdict(set)
    checks = 0
    context_span = RECHECK_OFFSET + ANCHOR_TOLERANCE
    for number, (asset, (vectors, marks)) in enumerate(windows.items(), 1):
        progress("validation", number, len(windows))
        fold = train(np, {name: {key: vector for key, vector in samples.items() if key != asset}
                          for name, samples in examples.items()})
        semantic = semantic_for(fold)
        for point, names in marks.items():
            eligible = {name for name in names & candidates if len(examples[name]) > MIN_EXAMPLE_ASSETS}
            checks += len(eligible)
            if not fold:
                continue
            clip = {timecode: vector for timecode, vector in vectors.items() if abs(timecode - point) <= context_span}
            for name, position in match(np, clip, fold, semantic):
                if name in eligible:
                    hits[name].add(asset)
                elif not any(name in labels and abs(timecode - position) <= context_span
                             for timecode, labels in marks.items()):
                    other_predictions[name].add(asset)

    verified = set()
    for label in learned:
        count = len(examples[label.name])
        false_hits = len(other_predictions[label.name])
        if count == MIN_EXAMPLE_ASSETS:
            # There are only two films, so reserve this path for mutually
            # close examples that also separate from the other labels.
            pair = float(label.vectors[0] @ label.vectors[1])
            competitors = [float((label.vectors @ rival.vectors.T).max())
                           for rival in learned if rival.name != label.name]
            floor = max(COHERENT_EXAMPLES, float(np.max(label.rival_floor)), max(competitors, default=0) + RIVAL_MARGIN)
            if pair >= floor and not false_hits:
                verified.add(label.name)
        else:
            true_hits = len(hits[label.name])
            if true_hits >= 2 and 2 * true_hits >= count and true_hits >= 3 * false_hits:
                verified.add(label.name)
    return verified, checks, sum(len(assets) for assets in hits.values())


def match_calibrated(np, vectors, classifier, *, recheck=None):
    times = sorted(vectors)
    frames = np.stack([vectors[point] for point in times])
    scores = classifier.score(np, frames)
    gaps = np.diff(times)
    adjacent = ((gaps >= VARIANT_MIN_GAP) & (gaps <= VARIANT_MAX_GAP)
                & (np.einsum("ij,ij->i", frames[:-1], frames[1:]) >= VARIANT_AGREEMENT))
    matches = []
    for label, values, threshold in zip(classifier.labels, scores.T, classifier.thresholds):
        plausible = values >= threshold
        if (paired := np.flatnonzero(neighbor_confirmed(np, plausible, adjacent))).size:
            matches.append((label, times[paired[values[paired].argmax()]]))
        elif recheck is not None and plausible.any():
            position = values.argmax()
            recheck.append((float(values[position] - threshold), times[position]))
    return matches


def combine_vision(np, vectors, shape_vectors):
    return {timecode: np.concatenate((vectors[timecode], shape)) * np.float32(2 ** -0.5)
            for timecode, shape in shape_vectors.items() if timecode in vectors}


def recheck_points(seeds):
    centers = []
    for _, timecode in sorted(seeds, reverse=True):
        if all(abs(timecode - other) > 2 * RECHECK_OFFSET for other in centers):
            centers.append(timecode)
            if len(centers) == MAX_RECHECK_POINTS:
                break
    return sorted(round(point + offset, 6) for point in centers for offset in (-RECHECK_OFFSET, RECHECK_OFFSET)
                  if point + offset >= 0)


def neighbor_confirmed(np, hits, adjacent):
    pairs = hits[:-1] & hits[1:] & adjacent
    confirmed = np.zeros_like(hits)
    confirmed[1:] = pairs
    confirmed[:-1] |= pairs
    return confirmed


def inference_threads():
    if sys.platform == "darwin":
        try:
            physical = subprocess.check_output(
                ["/usr/sbin/sysctl", "-n", "hw.perflevel0.physicalcpu"], timeout=0.5, stderr=subprocess.DEVNULL)
            return max(1, min(6, int(physical)))
        except (ValueError, OSError, subprocess.SubprocessError):
            pass
    return 4


def mounted_observations(db, source, item, volume):
    if (not isinstance(volume, dict) or volume.get("library_id") != item["library_id"]
            or volume.get("root") != item["root"] or type(volume.get("device")) is not int):
        return {}, {}
    keys = volume.get("keys")
    if not isinstance(keys, list) or not 1 <= len(keys) <= 2 or not all(isinstance(key, str) and key for key in keys):
        return {}, {}
    observations = {}
    if db.execute("SELECT 1 FROM sqlite_master WHERE name='file_observations' AND type='table'").fetchone():
        slots = ",".join("?" for _ in keys)
        rows = db.execute(f"""
            SELECT relative_path,sha256,inode,modified_ns,changed_ns,size_bytes
            FROM file_observations WHERE source_id=? AND platform='macos' AND volume_key IN ({slots})
            ORDER BY CASE WHEN volume_key=? THEN 0 ELSE 1 END
            """, (source, *keys, keys[0])).fetchall()
        for row in rows:
            observations.setdefault((row["relative_path"], row["sha256"]), row)
    return {"device": volume["device"], "known_volume": volume.get("known") is True}, observations


def suggest(db, source, item, directory, worker, resolve, progress, previous_features=None, *, volume=None, dense=False,
            full_calibrated=False):
    started = time.monotonic()
    root = Path(item["root"])
    config = embedding_search.profile(directory)
    engine = config["engine"]
    features = SessionFeatures(item["library_id"], engine, previous_features)
    indexed = embedding_search.has_embeddings(db)
    rows = db.execute("""
        WITH paths AS (
            SELECT asset_id, MIN(relative_path) AS relative_path FROM locations
            WHERE source_id=? AND last_state='present' GROUP BY asset_id
        )
        SELECT l.asset_id, l.relative_path, l.device, l.inode, l.modified_ns, l.changed_ns, a.size_bytes, a.sha256
        FROM paths p JOIN locations l
        ON l.source_id=? AND l.relative_path=p.relative_path AND l.asset_id=p.asset_id
        JOIN assets a ON a.id=l.asset_id ORDER BY l.relative_path
        """, (source, source)).fetchall()
    media = {row["asset_id"]: dict(row) for row in rows}
    marks = db.execute("""
        SELECT asset_id, time, label, id FROM library_marks
        WHERE source_id=? AND deleted=0 AND label NOT IN (?,?)
        ORDER BY updated_ns DESC, id
        """, (source, *SYSTEM_LABELS)).fetchall()
    labeled = {mark["asset_id"] for mark in marks}
    targets = [row for key, row in media.items() if key not in labeled]
    manual = defaultdict(dict)
    for asset, point, label, mark_id in marks:
        if asset in media and not is_automatic_id(mark_id):
            manual[label].setdefault(asset, point)
    eligible = {label: dict(list(assets.items())[:MAX_EXAMPLES_PER_LABEL])
                for label, assets in manual.items() if len(assets) >= MIN_EXAMPLE_ASSETS}
    result = dict(library_id=item["library_id"], suggestions=[], eligible=len(targets), dense=dense,
                  analyzed=0, reused=0, failed=0, learned_labels=0, untrained_labels=len(manual), frames=0,
                  sample_labels=len(manual), eligible_sample_labels=len(eligible), readable_sample_labels=0,
                  sample_videos=0, unreadable_sample_videos=0, unverified_sample_videos=0, unverified_videos=0,
                  preflight_labels=0, preflight_checks=0, preflight_correct=0, validated_labels=[],
                  calibrated_pilot=False)
    if not eligible or not targets:
        return result

    volume_match, observations = mounted_observations(db, source, item, volume)
    activity = ActivityStream(progress) if progress else None

    def report(phase, position, total):
        if progress:
            progress(f"AUTO_TAG_PROGRESS {phase} {position} {total}")

    def path_for(row):
        try:
            observation = observations.get((row["relative_path"], row["sha256"]))
            return resolve(root, row["relative_path"], row, observation=observation, **volume_match)
        except ValueError as error:
            raise StaleMedia from error

    def read_clip(row, times, *, dense=False, include_vision=False):
        nonlocal reader, model
        path, stamp = path_for(row)
        cached = {}
        vision = {}
        if (indexed and times is None and not dense and not include_vision
                and (cached := stored_vectors(db, engine, row["asset_id"]))):
            return ClipFeatures(cached, vision, True, stamp)
        if times is not None:
            missing = []
            for point in times:
                key = anchor_key(row, point)
                saved = features.get_frame(key, point)
                if saved is None and indexed and not include_vision:
                    # Indexed frames can substitute for equal times only.
                    saved = db.execute("""
                        SELECT time,embedding FROM embedding_frames WHERE engine=? AND asset_id=? AND time BETWEEN ? AND ?
                        LIMIT 1
                        """, (engine, row["asset_id"], point - 1e-6, point + 1e-6)).fetchone()
                if saved is not None and len(saved[1]) == FEATURE_SIZE:
                    cached[saved[0]] = saved[1]
                    companion = features.get_vision(key, saved[0]) if include_vision else None
                    if include_vision and companion is None:
                        missing.append(point)
                    if companion is not None:
                        vision[saved[0]] = companion
                else:
                    missing.append(point)
            times = missing
            if not times:
                return ClipFeatures(cached, vision, True, stamp)
        if reader is None:
            reader = subprocess.Popen(
                [worker, "--embedding-frames", "--stream-frames", "--tag-sample-frames"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, encoding="utf-8",
            )
            model = embedding_search.Model(directory, "image", threads=threads)
        clip, vectors = embedding_search.encode_clip(
            reader, path, model, None, None, sample_request={"path": path, "times": times, "dense": dense,
                                                             "vision": include_vision},
            on_frame=activity.frame if activity else None)
        if path_for(row) != (path, stamp):
            raise StaleMedia
        if not clip.get("error"):
            cached.update(vectors)
            for frame in clip["frames"]:
                if (raw := SessionFeatures.decode(frame.get("vision"))) is not None:
                    sample = np.frombuffer(raw, dtype="<f4")
                    norm = np.linalg.norm(sample)
                    if np.isfinite(norm) and norm > 0:
                        vision[round(frame["time"], 6)] = (sample / norm).tobytes()
        return ClipFeatures(cached, vision, False, stamp)

    def vectorize(vectors):
        converted = {}
        for point, blob in vectors.items():
            if len(blob) != FEATURE_SIZE:
                continue
            sample = np.frombuffer(blob, dtype="<f4")
            if np.isfinite(sample).all() and np.linalg.norm(sample) > 0.5:
                converted[point] = sample
        return converted

    sys.path.insert(0, str(embedding_search.DIST_PACKAGES))
    try:
        import numpy as np
    except ImportError as error:
        raise ValueError("请在「模型与推理库」安装推理库，并使用 Python 3.14。") from error

    def anchor_key(row, point):
        return f"{row['sha256']}:{point:.9f}"

    def save_frames(row, points, vectors, vision=None):
        if previous_features is not None and vectors:
            for point in points:
                closest = min(vectors, key=lambda captured: abs(captured - point))
                if abs(closest - point) <= ANCHOR_TOLERANCE:
                    companion = vision.get(closest) if vision is not None else None
                    features.remember(anchor_key(row, point), vectors[closest], timecode=closest, vision=companion)

    def calibration_samples():
        by_film = defaultdict(dict)
        for asset, point, label, mark_id in marks:
            if asset in media and not is_automatic_id(mark_id):
                by_film[asset].setdefault(round(point, 6), set()).add(label)
        # Rotate through films so a densely marked film cannot use the entire budget.
        grouped = [[(asset, point, labels) for point, labels in points.items()]
                   for asset, points in by_film.items()]
        selected = defaultdict(dict)
        visited = (value for row in zip_longest(*grouped) for value in row if value is not None)
        for asset, point, labels in islice(visited, auto_tag_calibration.MAX_MARKED_FRAMES):
            selected[asset][point] = labels

        rows, shape_rows = [], []
        for number, (asset, positions) in enumerate(selected.items(), 1):
            report("calibration_frames", number, len(selected))
            if activity:
                activity.begin("examples", number, len(selected), media[asset])
            try:
                frames = read_clip(media[asset], sorted(positions), include_vision=True)
            except StaleMedia:
                continue
            vectors = vectorize(frames.vectors)
            save_frames(media[asset], positions, vectors, frames.vision)
            if not vectors:
                continue
            confirmed = defaultdict(set)
            for marked, names in positions.items():
                actual = min(vectors, key=lambda captured: abs(captured - marked))
                if abs(actual - marked) <= ANCHOR_TOLERANCE:
                    confirmed[actual].update(names)
            rows.extend((asset, vectors[point], names) for point, names in confirmed.items())
            combined = combine_vision(np, vectors, vectorize(frames.vision))
            shape_rows.extend((asset, combined[point], names)
                              for point, names in confirmed.items() if point in combined)
        return rows, shape_rows

    threads = inference_threads()
    requested = defaultdict(list)
    for label, assets in eligible.items():
        for asset, point in assets.items():
            requested[asset].append((label, point))
    result["sample_videos"] = len(requested)

    def terminate(signum, frame):
        raise KeyboardInterrupt

    previous_handler = signal.signal(signal.SIGTERM, terminate)
    reader = model = text_model = None
    try:
        examples = defaultdict(dict)
        windows = {}
        for number, (asset, samples) in enumerate(requested.items(), 1):
            report("examples", number, len(requested))
            if activity:
                activity.begin("examples", number, len(requested), media[asset])
            times = sorted({round(point + offset, 6) for _, point in samples
                            for offset in (-RECHECK_OFFSET, 0, RECHECK_OFFSET) if point + offset >= 0})
            try:
                frames = read_clip(media[asset], times)
            except StaleMedia:
                result["unverified_sample_videos"] += 1
                if activity:
                    activity.update("unverified")
                continue
            vectors = vectorize(frames.vectors)
            found = defaultdict(set)
            for label, point in samples:
                if vectors:
                    closest = min(vectors, key=lambda captured: abs(captured - point))
                    if abs(closest - point) <= ANCHOR_TOLERANCE:
                        vector = vectors[closest]
                        examples[label][asset] = vector
                        found[closest].add(label)
            if found:
                windows[asset] = (vectors, found)
            else:
                result["unreadable_sample_videos"] += 1
            save_frames(media[asset], times, vectors)
            if activity:
                activity.update(("reused" if frames.reused else "frame") if found else "unreadable")
        learned = train(np, examples)
        result["readable_sample_labels"] = sum(len(assets) >= MIN_EXAMPLE_ASSETS for assets in examples.values())
        result["learned_labels"] = len(learned)
        result["untrained_labels"] -= len(learned)
        text_directions = {}

        def direction_for(name):
            nonlocal text_model
            if name in text_directions:
                return text_directions[name]
            key = "text:" + name
            direction = vectorize({0: saved}).get(0) if (saved := features.get(key)) is not None else None
            if direction is None:
                if text_model is None:
                    text_model = embedding_search.Model(directory, "text", threads=threads)
                direction = text_model.encode_text(name)
            if previous_features is not None:
                features.remember(key, direction)
            text_directions[name] = direction
            return direction

        def semantic_for(labels):
            checks = {}

            def check(label):
                if label.name not in checks:
                    direction = direction_for(label.name)
                    similarity = label.vectors @ direction
                    rival = max((float((other.vectors @ direction).max())
                                 for other in labels if label.name != other.name), default=0.0)
                    agrees = (similarity >= max(config["minimum_cosine"] - 0.025, rival + 0.01)).sum()
                    threshold = max(config["minimum_cosine"] + 0.01, float(similarity.max()) - 0.005, rival + 0.025)
                    checks[label.name] = (direction, threshold) if agrees >= MIN_EXAMPLE_ASSETS else None
                return checks[label.name]

            return check

        def finish():
            result["seconds"] = round(time.monotonic() - started, 4)
            if previous_features is not None:
                result["feature_cache"] = features.export()
            return result

        allowed = set()
        if learned:
            allowed, checked, correct = validate_examples(np, examples, windows, learned, semantic_for, report)
            result.update(preflight_labels=len(allowed), preflight_checks=checked, preflight_correct=correct,
                          validated_labels=sorted(allowed))
        classifier = shape_classifier = None
        queue = targets
        if not allowed:
            if any(len(items) >= auto_tag_calibration.MIN_FILMS for items in examples.values()):
                samples, shape_samples = calibration_samples()
                classifier = auto_tag_calibration.fit(np, samples, report)
                if samples and len(shape_samples) == len(samples):
                    shape_classifier = auto_tag_calibration.fit(np, shape_samples, report, shape=True,
                        excluding=classifier.labels if classifier is not None else ())
                models = [model for model in (classifier, shape_classifier) if model is not None]
                if models:
                    validated = sorted(label for model in models for label in model.labels)
                    result.update(preflight_labels=sum(len(model.labels) for model in models),
                                  preflight_checks=len(samples), preflight_correct=sum(model.correct for model in models),
                                  calibrated_proposed=sum(model.proposed for model in models),
                                  shape_labels=len(shape_classifier.labels) if shape_classifier else 0,
                                  validated_labels=validated)
            if classifier is None and shape_classifier is None:
                return finish()
            if not full_calibrated and len(targets) > CALIBRATED_PILOT_FILMS:
                queue = [targets[round(i * (len(targets) - 1) / (CALIBRATED_PILOT_FILMS - 1))]
                         for i in range(CALIBRATED_PILOT_FILMS)]
                result["calibrated_pilot"] = True
        semantic = semantic_for(learned)

        def match_target(vectors, vision, seeds=None):
            if classifier is None and shape_classifier is None:
                return match(np, vectors, learned, semantic, recheck=seeds, allowed=allowed)
            matches = []
            if classifier is not None:
                matches.extend(match_calibrated(np, vectors, classifier, recheck=seeds))
            if shape_classifier is not None and (combined := combine_vision(np, vectors, vision)):
                matches.extend(match_calibrated(np, combined, shape_classifier, recheck=seeds))
            return matches

        last_report = 0.0
        for number, row in enumerate(queue, 1):
            moment = time.monotonic()
            if moment - last_report >= 0.25:
                report("targets", number, len(queue))
                last_report = moment
            if activity:
                activity.begin("targets", number, len(queue), row)
            try:
                frames = read_clip(row, None, dense=dense, include_vision=shape_classifier is not None)
                vectors, vision = vectorize(frames.vectors), vectorize(frames.vision)
                matches = []
                if vectors:
                    seeds = []
                    matches = match_target(vectors, vision, seeds)
                    nearby = [point for point in recheck_points(seeds) if point not in vectors]
                    if nearby:
                        extra = read_clip(row, nearby, include_vision=shape_classifier is not None)
                        if extra.stamp != frames.stamp:
                            raise StaleMedia
                        if (rechecked := vectorize(extra.vectors)):
                            vectors.update(rechecked)
                            vision.update(vectorize(extra.vision))
                            matches = match_target(vectors, vision)
            except StaleMedia:
                result["failed"] += 1
                result["unverified_videos"] += 1
                if activity:
                    activity.update("unverified")
                continue
            if not vectors:
                result["failed"] += 1
                if activity:
                    activity.update("unreadable")
                continue
            result["analyzed"] += 1
            result["reused"] += int(frames.reused)
            result["frames"] += len(vectors)
            video = dict(row, source_id=item["id"], folder=item["root"], is_indexed=frames.reused)
            video.update(frames.stamp)
            video.pop("sha256")
            if activity and frames.reused:
                activity.update("reused")
            for label, point in matches:
                result["suggestions"].append(dict(video=video, label=label, time=point))
            if activity:
                if matches:
                    label, point = matches[0]
                    activity.suggest(video, label, point, len(result["suggestions"]))
                else:
                    activity.update("no_match")
        if activity:
            activity.flush_suggestion(force=True)
        return finish()
    finally:
        if reader is not None:
            reader.terminate()
            reader.wait()
            reader.stdin.close()
            reader.stdout.close()
        signal.signal(signal.SIGTERM, previous_handler)


def is_automatic_id(value):
    # UUIDv8 application namespace. See AutoTagBatch in CatalogAutoTags.swift.
    return len(value) == 36 and value[13:24] == "-8a17-bade-"
