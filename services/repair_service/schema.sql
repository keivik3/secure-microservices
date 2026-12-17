CREATE TABLE IF NOT EXISTS tickets (
    id            BIGSERIAL PRIMARY KEY,
    track_section TEXT        NOT NULL,
    defect_type   TEXT        NOT NULL,
    description   TEXT        NOT NULL,
    priority      TEXT        NOT NULL,
    status        TEXT        NOT NULL DEFAULT 'NEW',
    reporter      TEXT        NOT NULL,
    crew          TEXT        NOT NULL DEFAULT '',
    planned_date  TEXT        NOT NULL DEFAULT '',
    comment       TEXT        NOT NULL DEFAULT '',
    created_at    BIGINT      NOT NULL,
    updated_at    BIGINT      NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_tickets_status   ON tickets (status);
CREATE INDEX IF NOT EXISTS idx_tickets_priority ON tickets (priority);
