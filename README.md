# Rail Repair

Веб-приложение для регистрации и обработки заявок на ремонт железнодорожной
инфраструктуры. Проект закрывает 10 этапов итоговой защиты по безопасности
вычислительных систем.

## Запуск

Локально используется Podman:

```sh
sh scripts/init_env.sh
sh scripts/init_tls.sh
sh scripts/demo.sh podman
```

Docker также поддерживается:

```sh
sh scripts/demo.sh docker
```

Повторный запуск без пересборки образов:

```sh
SKIP_BUILD=1 sh scripts/demo.sh podman
```

Для полного стенда нужно не менее 6 ГБ памяти.

## Архитектура

```text
Browser -> TLS/WAF -> Frontend -> HAProxy -> API Gateway x2 -> mTLS gRPC
                                                        |
                                                        +-> PostgreSQL TLS
                                                        +-> Redis TLS
                                                        +-> RabbitMQ TLS -> Notification Service
```

- PostgreSQL хранит заявки и является источником истины.
- Redis хранит страницы коротких карточек `TicketCard` с TTL около минуты.
- RabbitMQ передаёт события `repair.created`, `repair.assigned`,
  `repair.status_changed` и `repair.deleted`.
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
- `compose.ha.yml` - PostgreSQL и RabbitMQ HA;
- `compose.security.yml` - Graylog, OpenSearch, MongoDB и Vector;
- `compose.load.yml` - k6.

Для ручных команд используйте `sh scripts/compose.sh ...`, например
`sh scripts/compose.sh ps`. Для Docker задайте `CONTAINER_ENGINE=docker`.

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
