"""Cache-aside для страниц TicketCard — безопасной проекции списка заявок."""

import hashlib
import json
import logging
import os
import random

import redis

logger = logging.getLogger("repair.cache")

KEY_PREFIX = "rail-repair:v2:ticket-card-page"
GENERATION_KEY = f"{KEY_PREFIX}:generation"
CACHE_SCHEMA_VERSION = 1
TTL_SECONDS = int(os.getenv("CACHE_TTL_SECONDS", "60"))
TTL_JITTER_SECONDS = int(os.getenv("CACHE_TTL_JITTER_SECONDS", "10"))
DESCRIPTION_LIMIT = 240
CARD_FIELDS = (
    "id", "track_section", "defect_type", "description", "priority", "status", "updated_at",
)

_client: redis.Redis | None = None


def init_cache() -> None:
    global _client
    _client = redis.Redis(
        host=os.getenv("REDIS_HOST", "localhost"),
        port=int(os.getenv("REDIS_PORT", "6379")),
        password=os.environ["REDIS_PASSWORD"],
        decode_responses=True,  # работаем со строками, а не байтами
        socket_connect_timeout=2,
        socket_timeout=2,
        health_check_interval=30,
        retry_on_timeout=True,
        ssl=True,
        ssl_ca_certs="/run/grpc-tls/ca.crt",
        ssl_check_hostname=True,
    )
    try:
        _client.ping()
        logger.info("Redis подключён")
    except redis.RedisError as e:
        logger.warning("Redis недоступен, работаем без кэша: %s", e)


def _page_key(query: dict, generation: int) -> str:
    canonical_query = json.dumps(query, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
    query_hash = hashlib.sha256(canonical_query.encode()).hexdigest()[:20]
    return f"{KEY_PREFIX}:g{generation}:{query_hash}"


def _encode_page(page: dict) -> str:
    cards = []
    for source in page["cards"]:
        card = {field: source[field] for field in CARD_FIELDS}
        card["description"] = card["description"][:DESCRIPTION_LIMIT]
        cards.append(card)
    return json.dumps(
        {"schema_version": CACHE_SCHEMA_VERSION, "cards": cards, "total": page["total"]},
        ensure_ascii=False,
        separators=(",", ":"),
    )


def _decode_page(raw: str) -> dict | None:
    try:
        document = json.loads(raw)
    except (TypeError, json.JSONDecodeError):
        return None
    if not isinstance(document, dict):
        return None
    cards = document.get("cards")
    if document.get("schema_version") != CACHE_SCHEMA_VERSION or not isinstance(cards, list):
        return None
    if not isinstance(document.get("total"), int):
        return None
    if any(not isinstance(card, dict) or set(card) != set(CARD_FIELDS) for card in cards):
        return None
    return {"cards": cards, "total": document["total"]}


def get_card_page(query: dict) -> tuple[dict | None, int | None]:
    if _client is None:
        return None, None
    try:
        generation = int(_client.get(GENERATION_KEY) or 0)
        key = _page_key(query, generation)
        raw = _client.get(key)
        if raw is None:
            logger.info("cache MISS: %s", key)
            return None, generation
        page = _decode_page(raw)
        if page is None:
            _client.delete(key)
            logger.warning("cache INVALID PAYLOAD удалён: %s", key)
            return None, generation
        logger.info("cache HIT: %s", key)
        return page, generation
    except (redis.RedisError, TypeError, ValueError) as e:
        logger.warning("ошибка чтения кэша: %s", e)
        return None, None


def set_card_page(query: dict, page: dict, generation: int | None) -> bool:
    if _client is None or generation is None:
        return False
    try:
        jitter = random.randint(-TTL_JITTER_SECONDS, TTL_JITTER_SECONDS)
        ttl = max(1, TTL_SECONDS + jitter)
        stored = _client.setex(_page_key(query, generation), ttl, _encode_page(page))
        return bool(stored)
    except redis.RedisError as e:
        logger.warning("ошибка записи в кэш: %s", e)
        return False


def invalidate_card_pages() -> None:
    if _client is None:
        return
    try:
        pipeline = _client.pipeline(transaction=True)
        pipeline.incr(GENERATION_KEY)
        pipeline.execute()
        logger.info("cache INVALIDATE: %s", KEY_PREFIX)
    except redis.RedisError as e:
        logger.warning("ошибка инвалидации кэша: %s", e)
