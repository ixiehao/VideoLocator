import math
from pathlib import Path
import struct
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from visual_catalog import GroupedHits


def similarity(left, right):
    a = struct.unpack("<2f", left)
    b = struct.unpack("<2f", right)
    return sum(x * y for x, y in zip(a, b))


def vector(angle):
    return struct.pack("<2f", math.cos(angle), math.sin(angle))


class GroupedHitTests(unittest.TestCase):
    def test_similar_nearby_hits_keep_best_and_distant_hits(self):
        group = GroupedHits(similarity)
        for time, score, angle in [(0, 0.8, 0), (8, 0.9, 0.05), (15, 0.7, 0.45), (45, 0.75, 0)]:
            group.add({"asset_id": 1, "hit_time": time, "embedding": vector(angle)}, score)
        result = group.page(0)
        self.assertEqual(result["matched_frames"], 3)
        self.assertEqual(result["videos"][0]["hit_times"], [8, 15, 45])
        self.assertEqual(result["videos"][0]["hit_time"], 8)

    def test_separate_videos_are_never_merged(self):
        group = GroupedHits(similarity)
        for asset in (1, 2):
            group.add({"asset_id": asset, "hit_time": 5, "embedding": vector(0)}, 0.9)
        self.assertEqual(group.page(0)["total"], 2)
        self.assertEqual(group.page(0)["matched_frames"], 2)

    def test_short_distinct_insert_survives_nearby_higher_scoring_shot(self):
        group = GroupedHits(similarity)
        for at, score, angle in [(10, 0.9, 0), (11, 0.8, 0.65), (12, 0.7, 0.1)]:
            group.add({"asset_id": 1, "hit_time": at, "embedding": vector(angle)}, score)
        self.assertEqual(group.page(0)["videos"][0]["hit_times"], [10, 11])

    def test_labels_only_keep_existing_spacing(self):
        group = GroupedHits()
        for time in (1, 2, 7):
            group.add({"asset_id": 1, "hit_time": time}, 0.9)
        self.assertEqual(group.page(0)["videos"][0]["hit_times"], [1, 7])


if __name__ == "__main__":
    unittest.main()
