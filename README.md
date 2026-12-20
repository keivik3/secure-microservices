# Rail Repair

Учебное веб-приложение для регистрации заявок на ремонт железнодорожной
инфраструктуры. Стенд покрывает 10 этапов итоговой защиты.

## Требования

- Docker Compose или Podman Compose;
- OpenSSL;
- не менее 6 ГБ RAM;
- свободные порты `8443` и `9443-9448`.

Для Podman VM:

```sh
podman machine stop
podman machine set --memory 6144 --disk-size 50
podman machine start
```

## Запуск

Docker:

```sh
git pull --ff-only origin main
sh scripts/start.sh docker
```

Podman:

```sh
git pull --ff-only origin main
podman machine start
sh scripts/start.sh podman
```

Скрипт создаёт `.env` и `.tls`, собирает контейнеры, настраивает Keycloak и
Graylog. Volumes, существующие секреты и сертификаты сохраняются.

Проверка:

```sh
curl --cacert .tls/ca.crt https://localhost:8443/api/health
```

Ответ:

```json
{"status":"ok"}
```

## Адреса

| Сервис | URL |
|---|---|
| Приложение | <https://localhost:8443/> |
| Swagger | <https://localhost:8443/docs> |
| Grafana | <https://127.0.0.1:9443/> |
| Prometheus | <https://127.0.0.1:9444/> |
| Graylog | <https://127.0.0.1:9447/> |
| Полученные alert-уведомления | <https://127.0.0.1:9448/notifications> |

Браузер должен доверять локальному CA `.tls/ca.crt`.

| Система | Логин | Переменная пароля |
|---|---|---|
| Приложение, Keycloak | `admin` | `KEYCLOAK_ADMIN_PASSWORD` |
| Grafana | `admin` | `GRAFANA_ADMIN_PASSWORD` |
| Graylog | `admin` | `GRAYLOG_PASSWORD` |

## Логи и контейнеры

Docker:

```sh
CONTAINER_ENGINE=docker COMPOSE_PROFILES=security-monitoring \
  sh scripts/compose.sh logs -f
```

Podman:

```sh
CONTAINER_ENGINE=podman COMPOSE_PROFILES=security-monitoring \
  sh scripts/compose.sh logs -f
```

Список контейнеров:

```sh
docker ps --format '{{.Names}}'
podman ps --format '{{.Names}}'
```

Вход в контейнер:

```sh
docker exec -it CONTAINER sh
podman exec -it CONTAINER sh
```

## Остановка

```sh
sh scripts/stop.sh docker
sh scripts/stop.sh podman
```

Volumes, `.env` и `.tls` сохраняются. Podman VM останавливается отдельно:

```sh
podman machine stop
```

## Полный сброс

Docker:

```sh
CONTAINER_ENGINE=docker COMPOSE_PROFILES=security-monitoring \
  sh scripts/compose.sh down -v --remove-orphans
```

Podman:

```sh
CONTAINER_ENGINE=podman COMPOSE_PROFILES=security-monitoring \
  sh scripts/compose.sh down -v --remove-orphans
```

`-v` удаляет данные PostgreSQL, Redis, RabbitMQ, Keycloak, Grafana и Graylog.
`.env` и `.tls` остаются.

Новые секреты и сертификаты:

```sh
rm -f .env
rm -rf .tls
sh scripts/start.sh docker
```

Для Podman в последней команде укажите `podman`.

## Ручной запуск

```sh
export CONTAINER_ENGINE=docker
export COMPOSE_PROFILES=security-monitoring

sh scripts/init_env.sh
sh scripts/init_tls.sh
sh scripts/compose.sh up -d --build
sh scripts/keycloak-setup.sh
sh scripts/compose.sh ps
```

Для Podman установите `CONTAINER_ENGINE=podman`.

## Демонстрация

```sh
sh scripts/demo.sh docker
sh scripts/demo.sh podman
```

| Этап | Реализация | Проверка |
|---:|---|---|
| 1 | Назначение проекта | интерфейс, README |
| 2 | Frontend, API Gateway, gRPC, Compose | `sh scripts/compose.sh ps` |
| 3 | PostgreSQL, Redis, RabbitMQ | `scripts/demo_product.sh` |
| 4 | Сегментация сетей | `scripts/check_network.sh`, `scripts/demo_network_failure.sh` |
| 5 | Failover, backup/restore, SLO | `scripts/demo_ha.sh`, `scripts/demo_backup_restore.sh` |
| 6 | Две реплики, HAProxy, k6 | `scripts/demo_load_balancing.sh` |
| 7 | RBAC, ACL, TLS, ротация | `scripts/demo_rbac.sh`, `scripts/demo_acl.sh`, `scripts/demo_tls.sh` |
| 8 | WAF | `scripts/demo_waf.sh` |
| 9 | Prometheus, Grafana | `scripts/demo_monitoring.sh` |
| 10 | Graylog, warning, alert | `scripts/demo_security_monitoring.sh` |

Порядок защиты: [docs/DEFENSE.md](docs/DEFENSE.md). Параметры SLO, MTBF, MTTR,
RPO и RTO: [docs/reliability.md](docs/reliability.md).

## Архитектура

```text
Browser -> TLS/WAF -> Frontend -> HAProxy -> API Gateway x2 -> mTLS gRPC
                                                        |
                                                        +-> PostgreSQL primary/standby TLS
                                                        +-> Redis TLS
                                                        +-> RabbitMQ x3 TLS -> Notification Service
```

- PostgreSQL — источник данных заявок.
- Redis — карточки `TicketCard` с TTL около минуты и лимитом 64 МБ.
- Standby PostgreSQL автоматически повышается при отказе primary.
- RabbitMQ использует quorum queue на трёх узлах.
- Keycloak хранит пользователей и роли `viewer`, `operator`, `admin`.

| Compose-файл | Содержимое |
|---|---|
| `docker-compose.yml` | приложение и основные хранилища |
| `compose.ha.yml` | PostgreSQL standby, RabbitMQ x3 |
| `compose.monitoring.yml` | Prometheus, Grafana, exporters |
| `compose.security.yml` | Graylog, OpenSearch, MongoDB, Vector |
| `compose.load.yml` | k6 |

## Данные

- `.env` и `.tls` создаются один раз и не добавляются в Git.
- После смены паролей в `.env` нужен полный сброс volumes.
- Redis хранит короткую карточку заявки: `id`, участок, дефект, сокращённое
  описание, приоритет, статус, время изменения и общее число.
- Изменение заявки повышает поколение ключей кэша; старые страницы не читаются.

## Ограничения

- PostgreSQL failover предназначен для демонстрации. Для production нужны
  Patroni/etcd и защита от split-brain.
- SLO и MTBF заданы как цели до накопления статистики.
- Vector читает socket контейнерного движка.
- Single-node OpenSearch запущен без disk watermark.
