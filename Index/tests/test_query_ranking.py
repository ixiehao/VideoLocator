import unittest

import embedding_search

try:
    import numpy as np
except ImportError:
    np = None


class StubModel:
    kind = "siglip2"
    config = {"minimum_cosine": 0.079, "use_scene_evidence": True}
    np = np

    def encode_text(self, text):
        if text in embedding_search.ARCHERY_PROMPTS:
            return np.array([0.0, 1.0], dtype=np.float32)
        return np.array([1.0, 0.0], dtype=np.float32)


@unittest.skipIf(np is None, "optional model runtime is unavailable")
class QueryRankingTests(unittest.TestCase):
    def test_warning_ranking_requires_a_device_and_a_message(self):
        for query in ("屏幕上的红色报错", "a red warning on an electronic display"):
            with self.subTest(query=query):
                self.assertIsNotNone(embedding_search.QueryRanking(StubModel(), query).screen_status)
        for query in ("红色警告路牌", "sunset over a machine"):
            with self.subTest(query=query):
                self.assertIsNone(embedding_search.QueryRanking(StubModel(), query).screen_status)

    def test_requested_credits_bypass_title_card_downranking(self):
        frame = np.array([[0.14, 0.0]], dtype=np.float32)
        for query in ("搜索片尾演员名单", "end credits listing cast and crew"):
            with self.subTest(query=query):
                requested = embedding_search.QueryRanking(StubModel(), query)
                self.assertIsNone(requested.title_card)
                self.assertAlmostEqual(float(requested.scores(frame)[0]), 0.14)
        scene = embedding_search.QueryRanking(StubModel(), "a mountain")
        self.assertLess(float(scene.scores(frame)[0]), 0.14)

    def test_archery_needs_both_the_actor_and_the_drawn_bow(self):
        portrait, aiming, bow_alone = np.array([[0.15, 0.03], [0.06, 0.11], [0.03, 0.13]], dtype=np.float32)
        for query in ("拉弓瞄准的灰兔", "a rabbit aiming a bow"):
            with self.subTest(query=query):
                ranking = embedding_search.QueryRanking(StubModel(), query)
                self.assertIsNotNone(ranking.bow_subject)
                scores = ranking.scores(np.array([portrait, aiming, bow_alone]))
                self.assertFalse(np.isfinite(scores[0]))
                self.assertTrue(ranking.admitted(scores[1], scene=None))
                self.assertFalse(np.isfinite(scores[2]))
