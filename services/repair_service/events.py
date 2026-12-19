import json
import logging
import os
import ssl
import time

import pika
import pika.exceptions

logger = logging.getLogger("repair.events")

EXCHANGE = "repair.events"
QUEUE = "notifications"
BINDING_KEY = "repair.#"

_connection: pika.BlockingConnection | None = None
_channel = None


def _connect() -> None:
    global _connection, _channel
    credentials = pika.PlainCredentials(
        os.getenv("RABBITMQ_USER", "app"),
        os.environ["RABBITMQ_PASS"],
    )
    hosts = os.getenv("RABBITMQ_HOSTS", os.getenv("RABBITMQ_HOST", "localhost")).split(",")
    params = [
        pika.ConnectionParameters(
            host=host.strip(),
            port=int(os.getenv("RABBITMQ_PORT", "5671")),
            credentials=credentials,
            ssl_options=pika.SSLOptions(
                ssl.create_default_context(cafile="/run/grpc-tls/ca.crt"),
                host.strip(),
            ),
            connection_attempts=3,
            retry_delay=2,
        )
        for host in hosts if host.strip()
    ]
    if not params:
        raise ValueError("RABBITMQ_HOSTS не содержит адресов")
    last_error = None
    _connection = None
    for candidate in params:
        try:
            _connection = pika.BlockingConnection(candidate)
            break
        except (OSError, pika.exceptions.AMQPError) as error:
            last_error = error
            logger.warning("RabbitMQ endpoint %s недоступен: %s", candidate.host, error)
    if _connection is None:
        raise pika.exceptions.AMQPConnectionError(last_error)
    _channel = _connection.channel()
    _channel.confirm_delivery()
    _channel.exchange_declare(exchange=EXCHANGE, exchange_type="topic", durable=True)
    _channel.queue_declare(
        queue=QUEUE,
        durable=True,
        arguments={"x-queue-type": "quorum"},
    )
    _channel.queue_bind(exchange=EXCHANGE, queue=QUEUE, routing_key=BINDING_KEY)
    logger.info("RabbitMQ подключён, exchange '%s' объявлен", EXCHANGE)


def init_events() -> None:
    try:
        _connect()
    except pika.exceptions.AMQPError as e:
        logger.warning("RabbitMQ недоступен при старте, переподключимся при отправке: %s", e)


def publish(routing_key: str, ticket: dict) -> None:
    global _channel
    payload = {
        "event": routing_key,
        "ticket_id": ticket["id"],
        "track_section": ticket["track_section"],
        "priority": ticket["priority"],
        "status": ticket["status"],
        "crew": ticket.get("crew", ""),
        "reporter": ticket["reporter"],
        "ts": int(time.time()),
    }
    for attempt in range(2):
        try:
            if _channel is None or _channel.is_closed:
                _connect()
            _channel.basic_publish(
                exchange=EXCHANGE,
                routing_key=routing_key,
                body=json.dumps(payload, ensure_ascii=False),
                mandatory=True,
                properties=pika.BasicProperties(
                    delivery_mode=2,
                    content_type="application/json",
                ),
            )
            logger.info("событие %s опубликовано: ticket_id=%s", routing_key, ticket["id"])
            return
        except pika.exceptions.AMQPError as e:
            logger.error("не удалось опубликовать %s (попытка %d): %s", routing_key, attempt + 1, e)
            _channel = None
