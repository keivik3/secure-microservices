# Rail Repair

Веб-приложение для регистрации и обработки заявок на ремонт железнодорожной
инфраструктуры. Проект закрывает 10 этапов итоговой защиты по безопасности
вычислительных систем.

## Требования

- Docker с `docker compose` или Podman с `podman compose`;
- OpenSSL;
- не менее 6 ГБ свободной памяти;
- свободные порты `8443` и `9443-9448`.

Память Podman VM:

```sh
podman machine stop
podman machine set --memory 6144
podman machine start
```

## Обычный запуск

Docker:

```sh
git pull --ff-only origin main
sh scripts/start.sh docker
```

Podman:

```sh
git pull --ff-only origin main
sh scripts/start.sh podman
```

Если Podman VM остановлена, `start.sh` запустит её сам и дождётся готовности.

`start.sh` выполняет четыре действия:

1. создаёт недостающие секреты в `.env`;
2. создаёт локальный CA и сертификаты в `.tls`;
3. собирает и запускает приложение, мониторинг и ИБ-контур;
4. создаёт клиент и роли в Keycloak.

Повторный запуск выполняется той же командой. Существующие секреты, сертификаты
и данные не меняются.

## Проверка

```sh
curl --cacert .tls/ca.crt https://localhost:8443/api/health
```

Ожидаемый ответ:

```json
{"status":"ok"}
```

Контейнеры Docker:

```sh
docker ps
```

Контейнеры Podman:

```sh
podman ps
```

## Вход в контейнер

Сначала найдите точное имя:

```sh
docker ps --format '{{.Names}}'
```

или:

```sh
podman ps --format '{{.Names}}'
```

Docker:

```sh
docker exec -it secure-microservices-waf-1 sh
```

Podman:

```sh
podman exec -it secure-microservices_waf_1 sh
```

Для другого сервиса замените имя контейнера. Выход:

```sh
exit
```

## Остановка

Docker:

```sh
sh scripts/stop.sh docker
```

Podman:

```sh
sh scripts/stop.sh podman
```

Остановка не удаляет volumes, `.env` и `.tls`.
Если Podman VM уже остановлена, команда завершается успешно без лишних ошибок.

## Логи

Docker:

```sh
docker compose \
  -f docker-compose.yml \
  -f compose.monitoring.yml \
  -f compose.ha.yml \
  -f compose.security.yml \
  --profile security-monitoring logs -f
```

Podman:

```sh
podman compose \
  -f docker-compose.yml \
  -f compose.monitoring.yml \
  -f compose.ha.yml \
  -f compose.security.yml \
  --profile security-monitoring logs -f
```

## Полный сброс

Удалить контейнеры и данные Docker:

```sh
CONTAINER_ENGINE=docker COMPOSE_PROFILES=security-monitoring \
  sh scripts/compose.sh down -v --remove-orphans
```

Удалить контейнеры и данные Podman:

```sh
CONTAINER_ENGINE=podman COMPOSE_PROFILES=security-monitoring \
  sh scripts/compose.sh down -v --remove-orphans
```

`down -v` удаляет БД, Redis, RabbitMQ, Keycloak, Grafana и Graylog. Локальные
`.env` и `.tls` остаются. Для выпуска новых секретов и сертификатов:

```sh
rm -f .env
rm -rf .tls
sh scripts/start.sh docker
```

Для Podman в последней команде замените `docker` на `podman`.

## Ручной запуск

То же самое без `start.sh`:

```sh
export CONTAINER_ENGINE=docker
export COMPOSE_PROFILES=security-monitoring

sh scripts/init_env.sh
sh scripts/init_tls.sh
sh scripts/compose.sh up -d --build
sh scripts/keycloak-setup.sh
sh scripts/compose.sh ps
```

Для Podman замените `CONTAINER_ENGINE=docker` на `CONTAINER_ENGINE=podman`.

## Настройки и данные

- `.env` создаётся один раз; существующие значения не перезаписываются.
- `.tls` содержит локальный CA, серверные и клиентские сертификаты.
- Keycloak настраивается при каждом запуске идемпотентно.
- PostgreSQL, Redis, RabbitMQ, Keycloak, Grafana и Graylog используют volumes.
- `docker system prune` и `podman system prune` для запуска не нужны.

После ручного изменения паролей в `.env` выполните полный сброс volumes. Пароли
PostgreSQL, RabbitMQ и Keycloak сохраняются внутри их данных.

Локальные учётные записи:

| Система | Логин | Пароль в `.env` |
|---|---|---|
| Приложение и Keycloak | `admin` | `KEYCLOAK_ADMIN_PASSWORD` |
| Grafana | `admin` | `GRAFANA_ADMIN_PASSWORD` |
| Graylog | `admin` | `GRAYLOG_PASSWORD` |

`.env`, `.tls` и их содержимое нельзя добавлять в Git.

## Демонстрация защиты

Обычный запуск поднимает рабочий стенд с PostgreSQL primary/standby и кластером
RabbitMQ. Полная демонстрация проверяет их отказоустойчивость вместе с остальными
требованиями.

```sh
sh scripts/demo.sh docker
```

или:

```sh
sh scripts/demo.sh podman
```

## Архитектура

```text
Browser -> TLS/WAF -> Frontend -> HAProxy -> API Gateway x2 -> mTLS gRPC
                                                        |
                                                        +-> PostgreSQL primary/standby TLS
                                                        +-> Redis TLS
                                                        +-> RabbitMQ x3 TLS -> Notification Service
```

- PostgreSQL хранит заявки и является источником истины.
- Redis хранит страницы коротких карточек `TicketCard` с TTL около минуты.
- PostgreSQL синхронно копирует данные на standby. При отказе primary standby
  повышается автоматически, а приложение выбирает доступный read-write узел.
- RabbitMQ передаёт события через quorum queue из трёх узлов.
- Keycloak хранит пользователей и роли `viewer`, `operator`, `admin`.

## Требования защиты

| Этап | Реализация | Проверка |
|---:|---|---|
| 1 | Описание назначения проекта | интерфейс и этот README |
| 2 | Frontend, API Gateway, gRPC-сервисы, Compose | `sh scripts/compose.sh ps` |
| 3 | PostgreSQL, Redis, RabbitMQ | `scripts/demo_product.sh` |
| 4 | Сегментация сетей и запрещённые связи | `scripts/check_network.sh`, `scripts/demo_network_failure.sh` |
| 5 | PostgreSQL/RabbitMQ failover, backup/restore, SLO | `scripts/demo_ha.sh`, `scripts/demo_backup_restore.sh` |
| 6 | Две реплики, HAProxy, k6 | `scripts/demo_load_balancing.sh` |
| 7 | RBAC, ACL, TLS и ротация сертификатов | `scripts/demo_rbac.sh`, `scripts/demo_acl.sh`, `scripts/demo_tls.sh` |
| 8 | WAF: 10 запросов в минуту, SQL-инъекции, XSS | `scripts/demo_waf.sh` |
| 9 | Prometheus и Grafana | `scripts/demo_monitoring.sh` |
| 10 | Graylog, warning и alert | `scripts/demo_security_monitoring.sh` |

`scripts/demo.sh` запускает эти проверки в том же порядке. Подробный порядок
показа: [docs/DEFENSE.md](docs/DEFENSE.md). Параметры SLO, MTBF, MTTR, RPO и
RTO: [docs/reliability.md](docs/reliability.md).

Compose разделён по назначению:

- `docker-compose.yml` - основной стенд;
- `compose.monitoring.yml` - Prometheus, Grafana и exporters;
- `compose.ha.yml` - standby PostgreSQL и два дополнительных узла RabbitMQ;
- `compose.security.yml` - Graylog, OpenSearch, MongoDB и Vector;
- `compose.load.yml` - k6.

## Интерфейсы

После успешного запуска:

- приложение: <https://localhost:8443/>;
- Swagger: <https://localhost:8443/docs>;
- Grafana: <https://127.0.0.1:9443/>;
- Prometheus: <https://127.0.0.1:9444/>;
- Graylog: <https://127.0.0.1:9447/>;
- принятые alert-уведомления: <https://127.0.0.1:9448/notifications>.

Браузер должен доверять локальному CA `.tls/ca.crt`. Пароли создаются в `.env`
командой `scripts/init_env.sh` и не хранятся в Git.

## Кэш

В Redis не записывается полная `RepairTicket`. Кэш содержит только поля списка:
`id`, `track_section`, `defect_type`, сокращённое `description`, `priority`,
`status`, `updated_at` и общее число записей.

Ключ страницы включает фильтры и номер поколения. Любое изменение заявки
увеличивает поколение, поэтому устаревшие страницы больше не читаются. Redis
ограничен 64 МБ и использует `allkeys-lru`.

## Ограничения

- Автоматическое переключение PostgreSQL предназначено для демонстрации. В
  промышленной системе нужны координатор узлов и гарантированная изоляция
  старого primary, например Patroni с etcd.
- SLO и MTBF являются целями до накопления эксплуатационной статистики.
- Vector читает socket контейнерного движка; в промышленной системе его нужно
  изолировать.
- В учебном single-node OpenSearch отключён disk watermark. В промышленной
  системе нужны контроль свободного места и штатные пороги.
