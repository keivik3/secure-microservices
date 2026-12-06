# Rail Repair gRPC — заявки на ремонт железной дороги

Безопасное прикладное приложение в микросервисной архитектуре (Python, gRPC).

## Архитектура

```
Браузер
   │  HTTPS :8443
   ▼
WAF (ModSecurity + OWASP CRS)
   │  проверка rate limit, SQLi и XSS
   ▼
Frontend (Nginx) — интерфейс заявок
   │  HTTP/JSON /api
   ▼
HAProxy (round-robin)
   ├─► API Gateway 1 (FastAPI) ─┐
   └─► API Gateway 2 (FastAPI) ─┴─ gRPC :50054
                                  ▼
Repair Service ─┬─► PostgreSQL (заявки)
                ├─► Redis (кэш ticket:{id}, TTL 5 мин)
                └─► RabbitMQ (события repair.*)
                             │
                             ▼
                Notification Service (консьюмер)
```

## Домен: заявка на ремонт (RepairTicket)

Поля: id, track_section (участок пути), defect_type (рельс/шпалы/стрелка/контактная
сеть/СЦБ/переезд), description, priority (LOW..CRITICAL),
status (NEW → ASSIGNED → IN_PROGRESS → DONE / REJECTED / CANCELLED),
reporter, crew (бригада), planned_date, created_at, updated_at, comment.

## События брокера (RabbitMQ, exchange repair.events, topic)

- `repair.created` — создана заявка (CRITICAL — срочное уведомление диспетчеру)
- `repair.assigned` — назначена бригада
- `repair.status_changed` — смена статуса
- `repair.deleted` — удалена заявка

## Структура каталогов

```
proto/                  контракты gRPC и сгенерированные клиенты
services/frontend/      веб-интерфейс и reverse proxy к HAProxy
services/api_gateway/   REST → gRPC (FastAPI), валидация ввода
services/repair_service/ заявки: Postgres + Redis + RabbitMQ
services/notification_service/ консьюмер событий
scripts/                генерация pb2-кода, тестовые запросы
```

# Полная демонстрация

```sh
sh scripts/init_env.sh
sh scripts/demo.sh docker
sh scripts/demo.sh podman
```

Проверяются REST API Gateway, балансировка HAProxy, нагрузочный тест, валидация ввода,
CRUD, SQL-схема, Redis, RabbitMQ, сети, backup/restore и failover.

После запуска <https://localhost:8443/> открывает веб-интерфейс. Для доверия
локальному CA импортируйте `.tls/ca.crt` в браузер. В интерфейсе можно
создать заявку, назначить бригаду, изменить статус, отфильтровать и удалить
заявку в пределах своей роли. Swagger UI: <https://localhost:8443/docs>.
Если порт `8443` занят, остановите стенд другого движка: `podman compose down` или
`docker compose down`.

## Технический мониторинг

В стенд входят Prometheus и Grafana с автоматически настроенным источником данных и
двумя готовыми дашбордами. Prometheus собирает:

- собственные HTTP/gRPC/event-метрики `api-gateway`, `central-server`,
  `repair-service`, `auth-service`, `user-service` и `notification-service`;
- Linux-метрики через Node Exporter;
- PostgreSQL, Redis и Nginx через профильные экспортёры;
- встроенные метрики RabbitMQ и Keycloak.

После `sh scripts/init_env.sh` и `docker compose up --build -d` доступны:

- Prometheus: <http://127.0.0.1:9091/>;
- Grafana: <http://127.0.0.1:3000/>, логин `admin`, пароль из
  `GRAFANA_ADMIN_PASSWORD` в локальном `.env`.

Отдельная проверка для защиты (после запуска стенда):

```sh
CONTAINER_ENGINE=docker sh scripts/demo_monitoring.sh
# или
CONTAINER_ENGINE=podman sh scripts/demo_monitoring.sh
```

Скрипт проверяет 14 jobs, обе реплики API Gateway со статусом `UP`, собственные серии и загрузку
обоих дашбордов в Grafana.

## Балансировка и нагрузочный тест

Две реплики `api-gateway` обрабатывают HTTP-запросы. Frontend обращается к HAProxy,
который балансирует запросы алгоритмом `roundrobin` и исключает нездоровые backend-сервисы
по `GET /api/health`. Prometheus собирает метрики обеих реплик и HAProxy.

Нагрузочный тест k6 создаёт 20 RPS в течение 10 секунд. Тест завершается ошибкой, если
доля HTTP-ошибок достигла 1%, p95 превысил 1 секунду или какая-либо реплика не получила запросов.

```sh
CONTAINER_ENGINE=docker sh scripts/demo_load_balancing.sh
# или
CONTAINER_ENGINE=podman sh scripts/demo_load_balancing.sh
```

## WAF

Внешний HTTP-трафик проходит через ModSecurity v3 с OWASP Core Rule Set. Frontend не
публикует отдельный host-порт, поэтому обойти WAF снаружи нельзя. Настроены:

- не более 10 запросов с одного IP за 60 секунд; 11-й запрос получает `429`;
- блокировка SQL injection правилами OWASP CRS с ответом `403`;
- блокировка XSS правилами OWASP CRS с ответом `403`.

Процедура проверки после запуска стенда:

```sh
CONTAINER_ENGINE=docker sh scripts/demo_waf.sh
# или
CONTAINER_ENGINE=podman sh scripts/demo_waf.sh
```

Скрипт доказывает, что безопасный запрос проходит, а каждое из трёх правил блокирует
соответствующий запрос.

## RBAC

Keycloak хранит пользователей и namespaced-роли `rail-viewer`, `rail-operator`, `rail-admin`.
Наружу API возвращает краткие имена:

- `viewer` — чтение заявок;
- `operator` — чтение, создание, назначение бригады и смена статуса;
- `admin` — все права `operator`, удаление заявок и назначение ролей.

Саморегистрация всегда выдаёт `viewer`; повысить роль может только `admin`. После смены
роли пользователю нужно войти заново, чтобы получить токен с новой ролью.
`scripts/keycloak-setup.sh` для учебного стенда выдаёт service account техническую роль
`manage-realm`, необходимую для назначения realm-ролей. В production её следует заменить
точечными fine-grained permissions на управление только ролями `rail-*`.

```sh
CONTAINER_ENGINE=podman sh scripts/keycloak-setup.sh
CONTAINER_ENGINE=podman sh scripts/demo_rbac.sh
```

## ACL

WAF блокирует source IP из `infrastructure/waf/acl.conf`. Заголовки `X-Forwarded-For`
не используются для решения ACL, поэтому клиент не может обойти запрет подменой заголовка.

```sh
CONTAINER_ENGINE=podman sh scripts/demo_acl.sh
```

## TLS и ротация сертификатов

`scripts/init_tls.sh` создаёт локальный CA, server certificate с SAN `localhost`/`127.0.0.1` и CRL
в игнорируемом каталоге `.tls`. Снаружи публикуется только HTTPS-порт `8443`.

```sh
sh scripts/init_tls.sh
CONTAINER_ENGINE=podman sh scripts/demo_tls.sh
```

Отзыв и замена для локального стенда выполняются одной командой:

```sh
CONTAINER_ENGINE=podman sh scripts/rotate_tls.sh
```

Скрипт отзывает текущий сертификат в CRL с причиной `superseded`, сохраняет его в `.tls/archive`,
выпускает новую пару key/certificate, перезапускает WAF и ждёт готовности HTTPS. В production эти
шаги должен выполнять корпоративный CA: новый сертификат раскатывается до отзыва старого, а CRL/OCSP
обновляются у всех клиентов.

Без сборки:

```sh
SKIP_BUILD=1 sh scripts/demo.sh docker
SKIP_BUILD=1 sh scripts/demo.sh podman
```

Мы все сможем и сдадим на отлично !! <3
