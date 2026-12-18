import json
import logging
import os
import ssl
import time

import pika
import pika.exceptions
from prometheus_client import Counter, Gauge, Histogram, start_http_server

logging.basicConfig(
    level=logging.INFO,
    format='{"ts": "%(asctime)s", "level": "%(levelname)s", "logger": "%(name)s", "msg": "%(message)s"}',
)
logger = logging.getLogger("notification")

EXCHANGE = "repair.events"
QUEUE = "notifications"
BINDING_KEY = "repair.#"
METRICS_PORT = int(os.getenv("METRICS_PORT", "8011"))

EVENTS = Counter(
    "notification_events_total",
    "RabbitMQ events handled by Notification Service.",
    ("event", "result"),
)
EVENT_DURATION = Histogram(
    "notification_event_duration_seconds",
    "Notification event processing duration in seconds.",
    ("event",),
)
BROKER_CONNECTED = Gauge(
    "notification_broker_connected",
    "Whether Notification Service is connected to RabbitMQ.",
)

AUDIENCE = {
    "repair.created": "диспетчеру",
    "repair.assigned": "бригаде",
    "repair.status_changed": "диспетчеру и автору заявки",
    "repair.deleted": "диспетчеру",
}


def format_notification(event: dict) -> str:
    kind = event.get("event", "?")
    audience = AUDIENCE.get(kind, "диспетчеру")
    text = (f"Уведомление {audience}: событие '{kind}', заявка №{event.get('ticket_id')} "
            f"(участок: {event.get('track_section')}, приоритет: {event.get('priority')}, "
            f"статус: {event.get('status')})")
    if kind == "repair.assigned" and event.get("crew"):
        text += f", бригада: {event['crew']}"
    if event.get("priority") == "CRITICAL":
        text = "!!! СРОЧНО !!! " + text
    return text


def on_message(channel, method, properties, body: bytes) -> None:
    started = time.perf_counter()
    kind = "unknown"
    try:
        event = json.loads(body)
        kind = event.get("event", "unknown")
        logger.info(format_notification(event))
        channel.basic_ack(delivery_tag=method.delivery_tag)
        EVENTS.labels(kind, "processed").inc()
    except (json.JSONDecodeError, KeyError) as e:
        logger.error("битое сообщение, отклоняем без повтора: %s", e)
        channel.basic_nack(delivery_tag=method.delivery_tag, requeue=False)
        EVENTS.labels(kind, "rejected").inc()
    finally:
        EVENT_DURATION.labels(kind).observe(time.perf_counter() - started)


def run() -> None:
    credentials = pika.PlainCredentials(
        os.getenv("RABBITMQ_USER", "app"),
        os.environ["RABBITMQ_PASS"],
    )
    hosts = os.getenv("RABBITMQ_HOSTS", "localhost").split(",")

    while True:
        for host in hosts:
            host = host.strip()
            if not host:
                continue
            try:
                connection = pika.BlockingConnection(pika.ConnectionParameters(
                    host=host,
                    port=int(os.getenv("RABBITMQ_PORT", "5671")),
                    credentials=credentials,
                    ssl_options=pika.SSLOptions(
                        ssl.create_default_context(cafile="/run/grpc-tls/ca.crt"), host,
                    ),
                    connection_attempts=3,
                    retry_delay=2,
                ))
                channel = connection.channel()
                BROKER_CONNECTED.set(1)
                channel.exchange_declare(exchange=EXCHANGE, exchange_type="topic", durable=True)
                channel.queue_declare(
                    queue=QUEUE,
                    durable=True,
                    arguments={"x-queue-type": "quorum"},
                )
                channel.queue_bind(exchange=EXCHANGE, queue=QUEUE, routing_key=BINDING_KEY)
                channel.basic_qos(prefetch_count=1)
                channel.basic_consume(queue=QUEUE, on_message_callback=on_message)
                logger.info("слушаем очередь '%s' через %s", QUEUE, host)
                channel.start_consuming()
            except (OSError, pika.exceptions.AMQPError) as e:
                BROKER_CONNECTED.set(0)
                logger.warning("RabbitMQ %s недоступен: %s", host, e)
        time.sleep(2)


if __name__ == "__main__":
    start_http_server(METRICS_PORT)
    logger.info("Prometheus metrics on :%d", METRICS_PORT)
    run()
