-- Task-result table for PostgresTaskBackend
-- (KKKIIO/moondark_postgresql/tasks). Apply it with psql or your own
-- migration tool, e.g. `psql "$DATABASE_URL" -f schema.sql`.
-- If you pass a different `table~` name to the backend, rename the
-- table and the index here too.
CREATE TABLE IF NOT EXISTS task_results (
    id TEXT PRIMARY KEY NOT NULL,
    task_name TEXT NOT NULL,
    queue_name TEXT NOT NULL DEFAULT 'default' CHECK (queue_name <> ''),
    status TEXT NOT NULL DEFAULT 'ready',
    args JSONB NOT NULL,
    run_after BIGINT NOT NULL,
    enqueued_at BIGINT NOT NULL,
    started_at BIGINT,
    lease_expires_at BIGINT,
    finished_at BIGINT,
    attempts INTEGER NOT NULL DEFAULT 0,
    max_attempts INTEGER NOT NULL,
    return_value JSONB,
    errors JSONB NOT NULL DEFAULT '[]',
    worker_ids JSONB NOT NULL DEFAULT '[]',
    CHECK (max_attempts >= 1),
    CHECK (attempts BETWEEN 0 AND max_attempts),
    CHECK ((status = 'running') = (lease_expires_at IS NOT NULL))
);

CREATE INDEX IF NOT EXISTS task_results_ready_idx
    ON task_results (queue_name, run_after, enqueued_at, id)
    WHERE status = 'ready';

CREATE INDEX IF NOT EXISTS task_results_lease_idx
    ON task_results (queue_name, lease_expires_at, id)
    WHERE status = 'running';
