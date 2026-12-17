import importlib.util
import pathlib
import sys
import types
import unittest


class RedisError(Exception):
    pass


redis_module = types.ModuleType("redis")
redis_module.Redis = object
redis_module.RedisError = RedisError
sys.modules.setdefault("redis", redis_module)

CACHE_PATH = pathlib.Path(__file__).resolve().parents[1] / "services/repair_service/cache.py"
SPEC = importlib.util.spec_from_file_location("repair_cache", CACHE_PATH)
cache = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(cache)


class FakeRedis:
    def __init__(self):
        self.data = {}
        self.expiry = {}

    def get(self, key):
        return self.data.get(key)

    def delete(self, key):
        return int(self.data.pop(key, None) is not None)

    def incr(self, key):
        value = int(self.data.get(key, 0)) + 1
        self.data[key] = str(value)
        return value

    def setex(self, key, ttl, payload):
        self.data[key] = payload
        self.expiry[key] = int(ttl)
        return True


CARD = {
    "id": 42,
    "track_section": "Москва — Тверь",
    "defect_type": "RAIL",
    "description": "Трещина",
    "priority": "HIGH",
    "status": "NEW",
    "updated_at": 100,
}
QUERY = {
    "status": "NEW",
    "priority": None,
    "track_section": "Москва",
    "page": 1,
    "page_size": 20,
}
PAGE = {"cards": [CARD], "total": 1}


class CacheTest(unittest.TestCase):
    def setUp(self):
        self.redis = FakeRedis()
        cache._client = self.redis
        cache.TTL_JITTER_SECONDS = 0

    def tearDown(self):
        cache._client = None

    def test_payload_contains_only_ticket_card_fields(self):
        page = {"cards": [dict(CARD, reporter="must-not-be-cached", comment="secret")], "total": 1}
        self.assertTrue(cache.set_card_page(QUERY, page, generation=0))

        cached, generation = cache.get_card_page(QUERY)

        self.assertEqual(PAGE, cached)
        self.assertEqual(0, generation)
        self.assertNotIn("reporter", cached["cards"][0])
        self.assertNotIn("comment", cached["cards"][0])

    def test_corrupted_payload_is_deleted_and_treated_as_miss(self):
        key = cache._page_key(QUERY, generation=0)
        self.redis.data[key] = "not-json"

        cached, generation = cache.get_card_page(QUERY)

        self.assertIsNone(cached)
        self.assertEqual(0, generation)
        self.assertNotIn(key, self.redis.data)

    def test_old_generation_page_is_invisible_after_invalidation(self):
        self.assertTrue(cache.set_card_page(QUERY, PAGE, generation=0))
        cache.invalidate_card_pages()

        cached, generation = cache.get_card_page(QUERY)

        self.assertIsNone(cached)
        self.assertEqual(1, generation)

    def test_page_keys_are_namespaced_and_query_specific(self):
        first = cache._page_key(QUERY, generation=3)
        second = cache._page_key(dict(QUERY, page=2), generation=3)

        self.assertTrue(first.startswith("rail-repair:v2:ticket-card-page:g3:"))
        self.assertNotEqual(first, second)


if __name__ == "__main__":
    unittest.main()
