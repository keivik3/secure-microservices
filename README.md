# Rail Repair gRPC — заявки на ремонт железной дороги

Безопасное прикладное приложение в микросервисной архитектуре (Python, gRPC).

## Архитектура

```
Браузер
   │  HTTP :8000
   ▼
Frontend (Nginx) — интерфейс заявок
   │  HTTP/JSON /api
   ▼
API Gateway (FastAPI) — валидация HTTP-ввода
   │  gRPC :50054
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
services/frontend/      веб-интерфейс и reverse proxy к API Gateway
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

Проверяются REST API Gateway, валидация ввода, CRUD, SQL-схема, Redis,
RabbitMQ, сети, backup/restore и failover.

После запуска <http://127.0.0.1:8000/> открывает веб-интерфейс. В нём можно
создать заявку, назначить бригаду, изменить статус, отфильтровать и удалить
заявку. Swagger UI доступен по адресу <http://127.0.0.1:8000/docs>.
Если порт `8000` занят, остановите стенд другого движка: `podman compose down` или
`docker compose down`.

Без сборки:

```sh
SKIP_BUILD=1 sh scripts/demo.sh docker
SKIP_BUILD=1 sh scripts/demo.sh podman
```


Мы все сможем и сдадим на отлично !! <3
