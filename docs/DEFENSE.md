# Сценарий итоговой защиты

## Подготовка

За 10-15 минут до защиты:

```sh
sh scripts/init_env.sh
sh scripts/init_tls.sh
sh scripts/compose.sh config --quiet
sh scripts/demo.sh podman
```

Не показывайте содержимое `.env`. Оставьте открытыми приложение, Grafana,
Prometheus и Graylog.

## Этап 1. Назначение проекта

Скажите: «Rail Repair регистрирует дефекты железнодорожной инфраструктуры и
помогает диспетчеру вести заявку от создания до завершения ремонта».

Покажите интерфейс и создайте одну заявку.

## Этап 2. Микросервисы и развёртывание

Покажите запущенные контейнеры:

```sh
sh scripts/compose.sh ps
```

Кратко назовите путь запроса: WAF -> Frontend -> HAProxy -> API Gateway -> gRPC
сервисы. Откройте Swagger: <https://localhost:8443/docs>.

## Этап 3. База данных, кэш и брокер

```sh
CONTAINER_ENGINE=podman sh scripts/demo_product.sh
```

Скрипт создаёт, читает, изменяет и удаляет заявку; показывает применённую
SQL-схему; проверяет запись и повторное чтение `TicketCard` из Redis; подтверждает
получение события через RabbitMQ.

В Redis хранится не полная заявка, а карточка списка без пользователя,
комментария, бригады и плановой даты. PostgreSQL остаётся источником истины.

## Этап 4. Сети и firewall

```sh
CONTAINER_ENGINE=podman sh scripts/check_network.sh
CONTAINER_ENGINE=podman sh scripts/demo_network_failure.sh
```

Первая команда печатает разрешённые и запрещённые связи. Вторая отключает
`repair-service` от сети с PostgreSQL, получает ожидаемый `503` и восстанавливает
связь.

## Этап 5. Надёжность

```sh
CONTAINER_ENGINE=podman sh scripts/demo_backup_restore.sh
CONTAINER_ENGINE=podman sh scripts/demo_ha.sh
```

Покажите три результата:

1. Дамп PostgreSQL восстановлен в отдельную базу.
2. После аварийной остановки primary PostgreSQL приложение записывает заявку в
   автоматически повышенный standby.
3. После остановки leader RabbitMQ приложение создаёт заявку, а уведомление
   проходит через оставшиеся узлы quorum queue.

Цели SLO, MTBF, MTTR, RPO и RTO находятся в `docs/reliability.md`.

## Этап 6. Балансировка и нагрузка

```sh
CONTAINER_ENGINE=podman sh scripts/demo_load_balancing.sh
```

HAProxy распределяет 20 запросов в секунду между двумя API Gateway. Проверка
падает, если одна реплика не получила запросы, доля ошибок достигла 1% или 95%
запросов не уложились в одну секунду.

## Этап 7. RBAC, ACL и TLS

```sh
CONTAINER_ENGINE=podman sh scripts/demo_rbac.sh
CONTAINER_ENGINE=podman sh scripts/demo_acl.sh
CONTAINER_ENGINE=podman sh scripts/demo_tls.sh
```

- `viewer` только читает;
- `operator` создаёт и изменяет заявки;
- `admin` также удаляет заявки и назначает роли;
- ACL блокирует запрещённый IP-адрес источника;
- внешний трафик использует TLS, внутренний gRPC - mTLS;
- PostgreSQL, Redis и RabbitMQ отклоняют незашифрованные соединения.

Ротация сертификата: `CONTAINER_ENGINE=podman sh scripts/rotate_tls.sh`.

## Этап 8. WAF

```sh
CONTAINER_ENGINE=podman sh scripts/demo_waf.sh
```

Обычный запрос получает `200`, SQL injection и XSS - `403`, одиннадцатый запрос
за минуту - `429`.

## Этап 9. Технический мониторинг

```sh
CONTAINER_ENGINE=podman sh scripts/demo_monitoring.sh
```

Откройте Grafana и покажите дашборды приложения и инфраструктуры. В Prometheus
покажите обе реплики API Gateway со значением `up = 1`.

## Этап 10. Мониторинг безопасности

```sh
CONTAINER_ENGINE=podman sh scripts/demo_security_monitoring.sh
```

Скрипт создаёт три неуспешных входа и проверяет warning в Graylog. Затем временно
останавливает вторую реплику API Gateway и проверяет alert вместе с
HTTP-уведомлением.
Реплика запускается снова автоматически.

## Завершение

Скажите: «Все 10 минимальных сценариев воспроизводятся одной командой. Docker и
Podman проверяются отдельными заданиями CI».

Не называйте учебный стенд готовым к промышленной эксплуатации: для PostgreSQL
нужны координатор узлов и гарантированная изоляция старого primary, а значения
SLO и MTBF требуют эксплуатационной статистики.
