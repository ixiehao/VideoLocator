import json
import math
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch

from auto_tag_calibration import fit
from auto_tags import (ActivityStream, Label, PREVIEW_LIMIT, SessionFeatures, combine_vision, match, match_calibrated,
                       mounted_observations, recheck_points, train, validate_examples)
from video_index import FILE_STAMP_FIELDS, checked_video_location, signature

try:
    import numpy as np
except ImportError:
    np = None


class AutoTagActivityTests(unittest.TestCase):
    def test_latest_suggestion_uses_its_exact_frame_and_survives_throttling(self):
        events = []
        stream = ActivityStream(lambda line: events.append(json.loads(line.removeprefix("AUTO_TAG_ACTIVITY "))))
        with patch("auto_tags.time.monotonic", return_value=0):
            stream.begin("targets", 1, 2, {"relative_path": "scene/甲.mp4"})
            stream.frame(0.5, "frame-a")
            stream.suggest({}, "标签", 0.5, 1)
            stream.begin("targets", 2, 2, {"relative_path": "scene/乙.mp4"})
            stream.frame(0.5, "frame-b")
            stream.frame(2.0, "frame-c")
            stream.suggest({}, "标签", 0.5, 2)
            self.assertEqual(len(events), 3)
            stream.flush_suggestion(force=True)
        self.assertEqual([event["jpeg"] for event in events if event["state"] == "suggested"], ["frame-a", "frame-b"])
        self.assertEqual((events[-1]["name"], events[-1]["time"], events[-1]["count"]), ("乙.mp4", 0.5, 2))

    def test_reused_or_oversized_frames_do_not_reuse_another_clips_image(self):
        events = []
        stream = ActivityStream(lambda line: events.append(json.loads(line.removeprefix("AUTO_TAG_ACTIVITY "))))
        with patch("auto_tags.time.monotonic", return_value=0):
            stream.begin("examples", 1, 1, {"relative_path": "sample.mp4"})
            stream.frame(1.0, "sample")
            stream.begin("targets", 1, 2, {"relative_path": "indexed.mp4"})
            stream.suggest({}, "标签", 1.0, 1)
            self.assertIsNone(events[-1]["jpeg"])
            stream.begin("targets", 2, 2, {"relative_path": "large-frame.mp4"})
            stream.frame(1.0, "x" * (PREVIEW_LIMIT + 1))
            stream.suggest({}, "标签", 1.0, 2)
            stream.flush_suggestion(force=True)
            self.assertIsNone(events[-1]["jpeg"])


class AutoTagVolumeTests(unittest.TestCase):
    def test_only_a_scoped_mac_observation_for_the_same_content_can_verify_a_remount(self):
        with tempfile.TemporaryDirectory() as directory, sqlite3.connect(":memory:") as db:
            root = Path(directory).resolve()
            path = root / "sample.mp4"
            path.write_bytes(b"sample")
            current = dict(zip(FILE_STAMP_FIELDS, signature(path.lstat())))
            old = dict(current, device=current["device"] + 1, inode=current["inode"] + 1)
            db.row_factory = sqlite3.Row
            db.execute("""CREATE TABLE file_observations (
                source_id, relative_path, platform, volume_key, sha256, inode, modified_ns, changed_ns, size_bytes
            )""")
            db.executemany("INSERT INTO file_observations VALUES (?,?,?,?,?,?,?,?,?)", [
                (1, path.name, "macos", "legacy", "same",
                 *[current[key] for key in FILE_STAMP_FIELDS[1:]]),
                (1, path.name, "windows", "current", "different",
                 *[current[key] for key in FILE_STAMP_FIELDS[1:]]),
            ])
            item = {"root": str(root), "library_id": "library"}
            volume = dict(item, device=current["device"], keys=["current", "legacy"], known=False)
            options, observations = mounted_observations(db, 1, item, volume)
            self.assertEqual(list(observations), [(path.name, "same")])
            self.assertEqual(checked_video_location(
                root, path.name, old, observation=observations[path.name, "same"], **options),
                (str(path), current))
            with self.assertRaises(ValueError):
                checked_video_location(root, path.name, old, **options)
            path.write_bytes(b"modified")
            with self.assertRaises(ValueError):
                checked_video_location(root, path.name, old, observation=observations[path.name, "same"], **options)
            self.assertEqual(mounted_observations(db, 1, item, dict(volume, library_id="other")), ({}, {}))


@unittest.skipIf(np is None, "Install the optional NumPy inference runtime")
class AutoTagTests(unittest.TestCase):
    def test_session_cache_is_scoped_to_the_library_and_model(self):
        feature = np.zeros(768, dtype=np.float32)
        feature[-1] = 1
        cache = SessionFeatures("library-a", "engine", None)
        cache.remember("example:1.0", feature)
        exported = cache.export()
        self.assertEqual(SessionFeatures("library-a", "engine", exported).get("example:1.0"), feature.tobytes())
        self.assertIsNone(SessionFeatures("library-b", "engine", exported).get("example:1.0"))
        self.assertIsNone(SessionFeatures("library-a", "other-engine", exported).get("example:1.0"))

    def test_cached_frame_preserves_actual_time(self):
        feature = np.ones(768, dtype=np.float32)
        original = SessionFeatures("library", "engine", None)
        original.remember("mark:0.55", feature, timecode=0.542)
        cached = SessionFeatures("library", "engine", original.export())
        self.assertEqual(cached.get_frame("mark:0.55", 0.55), (0.542, feature.tobytes()))
        self.assertIsNone(cached.get_frame("mark:0.55", 1.0))

    def test_cached_vision_feature_keeps_the_actual_timestamp(self):
        embed = np.ones(768, dtype=np.float32)
        vision = np.zeros(768, dtype=np.float32)
        cache = SessionFeatures("library", "engine", None)
        cache.remember("mark", embed, timecode=0.542, vision=vision.tobytes())
        loaded = SessionFeatures("library", "engine", cache.export())
        loaded.remember("mark", embed, timecode=0.542)
        self.assertEqual(loaded.get_vision("mark", 0.542), vision.tobytes())
        self.assertIsNone(loaded.get_vision("mark", 0.55))

    def test_local_calibration_holds_out_entire_films_and_requires_nearby_evidence(self):
        red = np.array([1.0, 0.0], dtype=np.float32)
        blue = np.array([0.0, 1.0], dtype=np.float32)
        frames = [(film, vector, {name}) for film in range(7)
                  for name, vector in (("红", red), ("蓝", blue))]
        classifier = fit(np, frames, lambda *_: None)
        self.assertIsNotNone(classifier)
        self.assertEqual(set(classifier.labels), {"红", "蓝"})
        self.assertEqual(classifier.correct, classifier.proposed)
        self.assertEqual(match_calibrated(np, {1.0: red, 9.0: red}, classifier), [])
        self.assertEqual(match_calibrated(np, {1.0: red, 1.6: red}, classifier), [("红", 1.0)])
        self.assertIsNone(fit(np, [(0, vector, names) for _, vector, names in frames], lambda *_: None))
        self.assertIsNone(fit(np, [(film, red, {"红"}) for film in range(7)], lambda *_: None))

    def test_shape_classifier_uses_matching_timestamps_and_excludes_established_tags(self):
        first = np.array([1.0, 0.0], dtype=np.float32)
        second = np.array([0.0, 1.0], dtype=np.float32)
        vectors = {1.0: first, 2.0: first}
        shape = combine_vision(np, vectors, {1.0: first, 2.0: second, 3.0: second})
        self.assertEqual(set(shape), {1.0, 2.0})
        samples = [(film, vector, {label}) for film in range(9)
                   for label, vector in (("甲", shape[1.0]), ("乙", shape[2.0]))]
        classifier = fit(np, samples, lambda *_: None, shape=True, excluding={"甲"})
        self.assertIsNotNone(classifier)
        self.assertEqual(classifier.labels, ["乙"])
        scores = classifier.score(np, np.stack([shape[1.0], shape[2.0]]))
        self.assertLess(scores[0, 0], classifier.thresholds[0])
        self.assertGreaterEqual(scores[1, 0], classifier.thresholds[0])

    def test_local_calibration_rejects_indistinguishable_labels(self):
        identical = np.array([1.0, 0.0], dtype=np.float32)
        frames = [(film, identical, {name}) for film in range(7) for name in ("甲", "乙")]
        self.assertIsNone(fit(np, frames, lambda *_: None))

    def test_preflight_rejects_overlapping_labels_using_held_out_films(self):
        vectors = {}
        for asset in range(1, 9):
            vector = np.zeros(9)
            vector[0], vector[asset] = math.sqrt(0.95), math.sqrt(0.05)
            vectors[asset] = vector
        examples = {"甲": {a: vectors[a] for a in range(1, 5)}, "乙": {a: vectors[a] for a in range(5, 9)}}
        windows = {asset: ({1.0: feature}, {1.0: {label}})
                   for label, samples in examples.items() for asset, feature in samples.items()}
        learned = train(np, examples)
        self.assertEqual(len(learned), 2)
        self.assertEqual(validate_examples(np, examples, windows, learned, lambda _: None, lambda *_: None),
                         (set(), 8, 0))

    def test_preflight_preserves_distinct_labels_and_keeps_rivals_in_matching(self):
        examples = {"甲": {asset: np.array([1.0, 0]) for asset in (1, 2, 3)},
                    "乙": {asset: np.array([0, 1.0]) for asset in (4, 5)}}
        windows = {asset: ({1.0: feature}, {1.0: {label}})
                   for label, samples in examples.items() for asset, feature in samples.items()}
        learned = train(np, examples)
        self.assertEqual(validate_examples(np, examples, windows, learned, lambda _: None, lambda *_: None),
                         ({"甲", "乙"}, 3, 3))
        frame = np.array([1.0, 0])
        close = np.array([0.99, math.sqrt(1 - 0.99 ** 2)])
        first = Label("甲", np.stack([frame, frame]), 0.9, 0, np.zeros(2, dtype=bool))
        rival = Label("近似标签", np.stack([close, close]), 0.9, 0, np.zeros(2, dtype=bool))
        self.assertEqual(match(np, {1.0: frame}, [first], allowed={"甲"}), [("甲", 1.0)])
        self.assertEqual(match(np, {1.0: frame}, [first, rival], allowed={"甲"}), [])

    def test_a_variant_requires_adjacent_frames_for_the_same_view(self):
        label = Label("风景", np.eye(2, 3), 0.98, 0, np.array([True, True]))
        first = np.array([0.96, 0, 0.28])
        neighbor = np.array([0.94, 0, math.sqrt(1 - 0.94 ** 2)])
        different = np.array([0, 0.96, 0.28])

        self.assertEqual(match(np, {0.0: first, 1.0: different}, [label]), [])
        self.assertEqual(match(np, {0.0: first, 3.0: neighbor}, [label]), [])
        self.assertEqual(match(np, {0.0: first, 4.0: neighbor, 5.0: neighbor}, [label]), [("风景", 4.0)])

    def test_sparse_matches_request_close_frames_without_accepting_the_seed(self):
        label = Label("山景", np.eye(2, 3), 0.98, 0, np.array([True, True]))
        peak = np.array([0.96, 0, 0.28])
        near = np.array([0.94, 0, math.sqrt(1 - 0.94 ** 2)])
        frames = {10.0: peak, 15.0: near}
        seeds = []

        self.assertEqual(match(np, frames, [label], recheck=seeds), [])
        self.assertEqual(recheck_points(seeds), [9.45, 10.55])
        self.assertEqual(match(np, {**frames, 10.55: near}, [label]), [("山景", 10.0)])
        self.assertEqual(match(np, {**frames, 10.55: np.array([0, 0, 1])}, [label]), [])
        self.assertEqual(len(recheck_points([(0.9, point) for point in range(10)])), 6)

    def test_a_confusing_view_does_not_disable_a_separate_well_supported_view(self):
        peak = np.array([1.0, 0, 0])
        support = np.array([0.94, math.sqrt(1 - 0.94 ** 2), 0])
        crowded = np.array([0.64, 0, math.sqrt(1 - 0.64 ** 2)])
        other = np.array([0.65, 0.02, math.sqrt(1 - 0.65 ** 2 - 0.02 ** 2)])
        learned = train(np, {"风景": {1: peak, 2: support, 3: crowded}, "相近": {4: crowded, 5: other}})
        self.assertEqual([label.name for label in learned], ["风景"])
        self.assertEqual(match(np, {1.0: peak}, learned), [])
        self.assertEqual(match(np, {1.0: peak, 1.6: peak}, learned), [("风景", 1.0)])
        self.assertEqual(match(np, {1.0: crowded, 1.6: crowded}, learned), [])

    def test_two_example_agreement_filters_a_single_strong_lookalike(self):
        label = Label("电缆", np.array([[1.0, 0, 0], [0.93, 0.3676, 0]]),
                      0.93, 0.948, np.array([False, False]))
        lookalike = np.array([0.96, 0.11, math.sqrt(1 - 0.96 ** 2 - 0.11 ** 2)])
        supported = np.array([0.975, 0.12, math.sqrt(1 - 0.975 ** 2 - 0.12 ** 2)])
        self.assertEqual(match(np, {1.0: lookalike}, [label]), [])
        self.assertEqual(match(np, {1.0: lookalike, 2.0: supported}, [label]), [("电缆", 2.0)])

    def test_training_excludes_one_video_and_detects_distinct_views(self):
        samples = {
            "单部": {1: np.array([0, 0, 1.0])},
            "风景": {2: np.array([1.0, 0, 0]), 3: np.array([0.82, math.sqrt(1 - 0.82 ** 2), 0])},
        }
        learned = train(np, samples)
        self.assertEqual([label.name for label in learned], ["风景"])
        self.assertEqual(learned[0].distinct_examples.tolist(), [True, True])

    def test_semantic_check_requires_visual_support_and_two_confirmed_frames(self):
        label = Label("风景", np.eye(2, 3), 0.98, 0, np.array([True, True]))
        plausible = np.array([0.86, 0, math.sqrt(1 - 0.86 ** 2)])
        text_only = np.array([0.55, 0, math.sqrt(1 - 0.55 ** 2)])

        def semantic(_label):
            return np.array([0, 0, 1.0]), 0.49

        self.assertEqual(match(np, {0.0: plausible, 1.0: text_only}, [label], semantic), [])
        self.assertEqual(match(np, {0.0: text_only, 1.0: text_only}, [label], semantic), [])
        self.assertEqual(match(np, {0.0: plausible, 1.0: plausible}, [label], lambda _: None), [])
        self.assertEqual(match(np, {0.0: plausible, 1.0: plausible}, [label], semantic), [("风景", 0.0)])
