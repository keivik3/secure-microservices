# Rail Repair gRPC — заявки на ремонт железной дороги

Безопасное прикладное приложение в микросервисной архитектуре (Python, gRPC).

Перед финальной защитой начните с [краткого сценария и карты требований](docs/DEFENSE.md).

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
Repair Service ─┬─► PostgreSQL TLS (заявки)
                ├─► Redis TLS (страницы TicketCard, TTL около 1 мин)
                └─► RabbitMQ TLS (события repair.*)
                             │
                             ▼
                Notification Service (консьюмер)
```

## Домен: заявка на ремонт (RepairTicket)

Поля: id, track_section (участок пути), defect_type (рельс/шпалы/стрелка/контактная
сеть/СЦБ/переезд), description, priority (LOW..CRITICAL),
status (NEW → ASSIGNED → IN_PROGRESS → DONE / REJECTED / CANCELLED),
reporter, crew (бригада), planned_date, created_at, updated_at, comment.

## Redis-кэш

Frontend получает список через отдельную проекцию `TicketCard`. В Redis кэшируются
страницы таких карточек: `id`, участок, тип дефекта, сокращённое описание, приоритет,
статус и `updated_at`. Полная `RepairTicket`, `reporter`, комментарии, бригада,
плановая дата, токены и роли в кэш не попадают. Полные данные всегда читаются из PostgreSQL.

Страница хранится в версионированном JSON envelope с ключом
`rail-repair:v2:ticket-card-page:g{generation}:{query_hash}`. TTL составляет 60 ± 10 секунд.
Create/update/assign/delete увеличивают общую generation, поэтому старые страницы сразу
перестают читаться и удаляются по TTL. Redis защищён паролем, ограничен `64mb` и
использует `allkeys-lru`. Источником истины остаётся PostgreSQL.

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
sh scripts/demo.sh podman
# или
sh scripts/demo.sh docker
```

Проверяются REST API Gateway, балансировка HAProxy, нагрузочный тест, валидация ввода,
CRUD, SQL-схема, Redis, RabbitMQ, сети, backup/restore, failover, технический мониторинг
и мониторинг ИБ с alert/warning. Docker Compose и Podman Compose поддерживаются одинаково
и проверяются отдельными CI jobs.
В командах ниже указан Podman; для Docker замените `CONTAINER_ENGINE=podman` на
`CONTAINER_ENGINE=docker`.

После запуска <https://localhost:8443/> открывает веб-интерфейс. Для доверия
локальному CA импортируйте `.tls/ca.crt` в браузер. В интерфейсе можно
создать заявку, назначить бригаду, изменить статус, отфильтровать и удалить
заявку в пределах своей роли. Swagger UI: <https://localhost:8443/docs>.
Внутренние gRPC-вызовы защищены взаимным TLS. PostgreSQL, Redis и RabbitMQ принимают
только TLS-соединения. Plain HTTP/gRPC наружу не публикуются.

## Технический мониторинг

В стенд входят Prometheus и Grafana с автоматически настроенным источником данных и
двумя готовыми дашбордами. Prometheus собирает:

- собственные HTTP/gRPC/event-метрики `api-gateway`, `central-server`,
  `repair-service`, `auth-service`, `user-service` и `notification-service`;
- Linux-метрики через Node Exporter;
- PostgreSQL, Redis, frontend Nginx и WAF через профильные экспортёры;
- встроенные метрики RabbitMQ и Keycloak;
- доступность Graylog, MongoDB, OpenSearch и Vector через `security_component_up`;
- метрики Grafana и самого Prometheus.

После `sh scripts/init_env.sh`, `sh scripts/init_tls.sh` и `podman compose up --build -d`
административные интерфейсы доступны только через TLS gateway:

- Prometheus: <https://127.0.0.1:9444/>;
- Grafana: <https://127.0.0.1:9443/>, логин `admin`, пароль из
  `GRAFANA_ADMIN_PASSWORD` в локальном `.env`.

Отдельная проверка для защиты (после запуска стенда):

```sh
CONTAINER_ENGINE=podman sh scripts/demo_monitoring.sh
```

Скрипт проверяет 17 jobs, обе реплики API Gateway со статусом `UP`, собственные серии и загрузку
обоих дашбордов в Grafana.

## Мониторинг ИБ

Профиль `security-monitoring` запускает Graylog 7.2, MongoDB, OpenSearch и Vector.
Vector через read-only socket Docker/Podman автоматически читает `stdout/stderr` всех
запущенных контейнеров только этого Compose-проекта и отправляет записи в Graylog по
GELF TCP. Поэтому новые реплики также подключаются без ручного изменения списка
источников. Доступ к socket даёт агенту возможность читать журналы контейнеров; в
production его следует запускать на выделенном узле и ограничивать средствами движка.
Prometheus получает метрику доступности каждого компонента из `security-probe`.

`scripts/graylog_setup.py` идемпотентно создаёт GELF input и два события:

- `Repeated failed logins` — warning с priority `3`, если за 30 секунд появилось не
  менее трёх ошибок аутентификации `UNAUTHENTICATED`;
- `Component unavailable` — alert с priority `5`, если probe обнаружил недоступный
  компонент. Уведомление отправляется в локальный HTTP receiver. В URL allowlist
  Graylog добавляется только точный URL receiver, сама SSRF-защита не отключается.

Полная проверка запускает профиль, подтверждает подключение Vector ко всем компонентам,
создаёт warning тремя ошибками входа, временно останавливает вторую реплику API Gateway,
проверяет alert и webhook и затем восстанавливает реплику:

```sh
# Podman machine должна иметь не менее 4 ГБ памяти
CONTAINER_ENGINE=podman sh scripts/demo_security_monitoring.sh
```

После проверки доступны:

- Graylog: <https://127.0.0.1:9447/>, логин `admin`, пароль `GRAYLOG_PASSWORD` из `.env`;
- полученные уведомления: <https://127.0.0.1:9448/notifications>.

Порты MongoDB, OpenSearch и GELF наружу не публикуются. Данные Graylog сохраняются в
именованных volumes; секреты генерируются локально командой `sh scripts/init_env.sh` и
не коммитятся. Файл `.env` нужно резервировать вместе с Graylog volumes: потеря
`GRAYLOG_PASSWORD_SECRET` делает зашифрованные значения в MongoDB нечитаемыми. Для
осознанного запуска с новым пустым набором данных задайте, например,
`SECURITY_DATA_NAMESPACE=graylog-fresh`; прежние volumes при этом не удаляются.

## Балансировка и нагрузочный тест

Две реплики `api-gateway` обрабатывают HTTP-запросы. Frontend обращается к HAProxy,
который балансирует запросы алгоритмом `roundrobin` и исключает нездоровые backend-сервисы
по `GET /api/health`. Prometheus собирает метрики обеих реплик и HAProxy.

Нагрузочный тест k6 создаёт 20 RPS в течение 10 секунд. Тест завершается ошибкой, если
доля HTTP-ошибок достигла 1%, p95 превысил 1 секунду или какая-либо реплика не получила запросов.

```sh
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

`scripts/init_tls.sh` создаёт локальный CA, внешний сертификат с SAN
`localhost`/`127.0.0.1`, отдельные сертификаты server/client для внутреннего mTLS и CRL
в игнорируемом каталоге `.tls`. Пользовательский ingress публикуется на `8443`,
административные интерфейсы — на TLS-портах `9443`–`9448`; прежние plain HTTP-порты
на хост не публикуются. Тем же локальным CA проверяются TLS-соединения с PostgreSQL,
Redis и RabbitMQ.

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

## Надёжность и цели обслуживания

Целевые SLO, MTBF, MTTR, RPO/RTO, параметры backup retention и границы учебного
HA-профиля описаны в [docs/reliability.md](docs/reliability.md). PostgreSQL- и RabbitMQ-клиенты
в HA-проверке используют один и тот же список endpoints до и после аварии.

Без сборки:

```sh
SKIP_BUILD=1 sh scripts/demo.sh podman
# или
SKIP_BUILD=1 sh scripts/demo.sh docker
```
