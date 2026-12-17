# Финальная защита: краткий сценарий

Этот документ отвечает на три вопроса: что реализовано, как это показать и как
объяснить решение. Полная автоматическая проверка одна:

```sh
sh scripts/demo.sh podman
```

В CI тот же сценарий выполняется отдельно с Docker и Podman. Локально используйте
Podman; на машине должно быть не менее 4 ГБ памяти.

## Перед защитой

```sh
sh scripts/init_env.sh
sh scripts/init_tls.sh
podman compose config --quiet
sh scripts/demo.sh podman
```

Повторный прогон без пересборки образов:

```sh
SKIP_BUILD=1 sh scripts/demo.sh podman
```

После успешного запуска:

- приложение: <https://localhost:8443/>;
- Swagger: <https://localhost:8443/docs>;
- Grafana: <https://127.0.0.1:9443/>;
- Prometheus: <https://127.0.0.1:9444/>;
- Graylog: <https://127.0.0.1:9447/>;
- принятые alert-уведомления: <https://127.0.0.1:9448/notifications>.

Браузер должен доверять локальному CA `.tls/ca.crt`. Пароли находятся только в
локальном `.env`; не показывайте содержимое файла на защите.

## Что делает система

Rail Repair регистрирует дефекты железнодорожной инфраструктуры. Пользователь
создаёт заявку, назначает бригаду, меняет статус, фильтрует и удаляет заявки в
пределах своей роли. Внешний запрос проходит по цепочке:

```text
Browser -> TLS/WAF -> Frontend -> HAProxy -> API Gateway -> mTLS gRPC
                                                   -> PostgreSQL TLS
                                                   -> Redis TLS
                                                   -> RabbitMQ TLS -> Notification Service
```

PostgreSQL - источник истины. Redis хранит только короткие страницы `TicketCard`,
а RabbitMQ доставляет доменные события `repair.*`.

## Карта требований

| Этап | Что реализовано | Чем доказать |
|---|---|---|
| 1. Проект | Rail Repair: регистрация и обработка заявок на дефекты железнодорожной инфраструктуры | открыть UI и кратко объяснить пользу системы |
| 2. Микросервисы | Frontend, два API Gateway, Central, Repair, Auth, User и Notification Service; сборка Compose | открыть Swagger; `podman compose ps` |
| 3. БД, кэш, брокер | CRUD и SQL-схема PostgreSQL; cache-aside Redis; publisher/consumer RabbitMQ | `sh scripts/demo_product.sh` |
| 4. Сети и firewall | пять изолированных Compose-сетей, явная матрица разрешений, контролируемый разрыв легитимной связи | `sh scripts/check_network.sh`; `sh scripts/demo_network_failure.sh` |
| 5. Надёжность | синхронный PostgreSQL standby с автоматическим promotion; RabbitMQ quorum queue; backup/restore; SLO, MTBF, MTTR, RPO/RTO | `sh scripts/demo_ha.sh`; `sh scripts/demo_backup_restore.sh`; `docs/reliability.md` |
| 6. Балансировка | две реплики API Gateway, HAProxy round-robin, k6 20 RPS | `sh scripts/demo_load_balancing.sh` |
| 7. Встроенная защита | Keycloak RBAC, IP ACL, внешний TLS, внутренний gRPC mTLS, TLS-only data plane, ротация сертификата | `sh scripts/demo_rbac.sh`; `sh scripts/demo_acl.sh`; `sh scripts/demo_tls.sh` |
| 8. WAF | лимит 10 запросов в минуту, блокировка SQLi и XSS через OWASP CRS | `sh scripts/demo_waf.sh` |
| 9. Технический мониторинг | Prometheus, Grafana, 17 jobs, системные экспортёры, метрики приложения, два дашборда | `sh scripts/demo_monitoring.sh` |
| 10. Мониторинг ИБ | Graylog, Vector для логов всех контейнеров, warning о трёх ошибках входа, alert о недоступности компонента и webhook | `sh scripts/demo_security_monitoring.sh` |

Все команды запускаются из корня репозитория после основного `demo.sh`. Они
печатают `[PASS]` для каждого проверяемого контракта и завершаются ненулевым кодом
при ошибке.

## Порядок показа

1. За 10 минут до защиты запустите полный `demo.sh podman` и оставьте стенд
   работающим.
2. Покажите `podman compose ps`: основные контейнеры должны быть `healthy` или
   `Up`.
3. В UI войдите администратором, создайте заявку, назначьте бригаду, поменяйте
   статус и удалите заявку. Покажите ограничения роли `viewer` или `operator`.
4. Откройте Grafana и Prometheus: покажите две реплики API Gateway и метрики
   приложения.
5. Запустите короткие проверки WAF, сетей и TLS.
6. Запустите `demo_ha.sh`: сначала PostgreSQL master -> standby, затем RabbitMQ
   leader -> standby. Обратите внимание, что скрипт не вызывает promotion вручную.
7. Покажите Graylog warning, alert и полученный webhook.
8. Завершите таблицей требований выше и ограничениями ниже.

Если времени мало, не запускайте повторно весь `demo.sh`: покажите его финальный
`ИТОГ`, а вживую выполните продуктовый сценарий, WAF, HA и мониторинг ИБ.

## Как объяснить кэш

В Redis не хранится полная доменная сущность `RepairTicket`. Кэшируется отдельная
проекция `TicketCard`: `id`, участок, тип дефекта, короткое описание, приоритет,
статус и `updated_at`.

Почему так:

- UI списка не нужны `reporter`, комментарии, бригада и плановая дата;
- меньше риск утечки и меньше объём кэша;
- PostgreSQL остаётся единственным источником истины;
- create/update/assign/delete увеличивают generation, поэтому старые страницы
  перестают читаться сразу и удаляются по TTL;
- повреждённый JSON удаляется и обрабатывается как cache miss.

Ключ имеет вид `rail-repair:v2:ticket-card-page:g{generation}:{query_hash}`, TTL -
60 +/- 10 секунд, память ограничена 64 МБ, политика вытеснения - `allkeys-lru`.

## Короткие ответы на вопросы

**Почему gRPC?** Контракт задан protobuf, клиенты генерируются, межсервисные вызовы
типизированы. Внутренние каналы используют mTLS.

**Где источник истины?** В PostgreSQL. Redis можно полностью очистить без потери
заявок.

**Как доказан failover PostgreSQL?** Запись реплицируется синхронно, master
аварийно завершается, standby самостоятельно выходит из recovery и принимает
новую запись. RPO для подтверждённых транзакций в демо равен нулю.

**Как доказан failover RabbitMQ?** Persistent-сообщение записывается с publisher
confirm в quorum queue из трёх узлов. После остановки leader сообщение читается,
а новый узел принимает публикацию.

**Что контролирует сети?** Compose networks задают сегменты и разрешённые связи.
WAF отдельно реализует IP ACL на внешнем ingress. Скрипты проверяют и разрешения,
и запреты, и ожидаемый HTTP 503 после разрыва нужной связи.

**Какие WAF-правила?** Rate limit 10 запросов с IP за 60 секунд, SQL injection и
XSS. Обычный запрос должен пройти, атаки получают 403, 11-й запрос - 429.

**Чем alert отличается от warning?** Warning priority 3 означает три ошибки входа
за 30 секунд. Alert priority 5 означает недоступность компонента и отправляется в
webhook.

## Честные границы решения

- Это сильный учебный стенд, а не готовая production-платформа.
- PostgreSQL promotion автоматизирован, но production требует DCS и fencing
  (например, Patroni/etcd), иначе при сетевом разделении возможен split-brain.
- SLO и MTBF являются целями. Без длительной эксплуатации нельзя утверждать, что
  они достигнуты.
- Обычный профиль компактен и содержит по одному PostgreSQL и RabbitMQ; полный HA
  проверяется отдельным профилем `ha-demo`.
- Vector читает container socket. В production его нужно изолировать и ограничить
  средствами container runtime.

На защите формулируйте вывод так: «Все минимальные сценарии воспроизводятся
автоматически, а production-ограничения явно описаны и не выдаются за решённые».
