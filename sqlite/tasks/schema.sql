-- Task-result table for SqliteTaskBackend
-- (KKKIIO/moondark_sqlite/tasks). Apply it with the sqlite3 CLI,
-- `Conn::batch_execute`, or your own migration tool, e.g.
-- `sqlite3 app.db < schema.sql`.
-- If you pass a different `table~` name to the backend, rename the
-- table and the index here too.

-- Per-connection: concurrent writers retry instead of failing with
-- SQLITE_BUSY. It only affects the connection that runs this script;
-- pool connections opened later need their own.
PRAGMA busy_timeout = 5000;

CREATE TABLE IF NOT EXISTS task_results (
    id TEXT PRIMARY KEY NOT NULL,
    task_name TEXT NOT NULL,
    queue_name TEXT NOT NULL DEFAULT 'default' CHECK (queue_name <> ''),
    status TEXT NOT NULL DEFAULT 'ready',
    args TEXT NOT NULL,
    run_after INTEGER NOT NULL,
    enqueued_at INTEGER NOT NULL,
    started_at INTEGER,
    lease_expires_at INTEGER,
    finished_at INTEGER,
    attempts INTEGER NOT NULL DEFAULT 0,
    max_attempts INTEGER NOT NULL,
    return_value TEXT,
    errors TEXT NOT NULL DEFAULT '[]',
    worker_ids TEXT NOT NULL DEFAULT '[]',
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
