BEGIN IMMEDIATE;
CREATE TABLE task_results_new (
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

INSERT INTO task_results_new (
    id, task_name, status, args, run_after, enqueued_at, started_at,
    lease_expires_at, finished_at, attempts, max_attempts, return_value, errors, worker_ids
)
SELECT id, task_name, status, args, COALESCE(run_after, enqueued_at), enqueued_at, started_at,
       CASE WHEN status = 'running' THEN COALESCE(lease_expires_at, 0) END,
       finished_at, attempts, max_attempts, return_value, errors, worker_ids
FROM task_results;
DROP TABLE task_results;
ALTER TABLE task_results_new RENAME TO task_results;

CREATE INDEX IF NOT EXISTS task_results_ready_idx
    ON task_results (queue_name, run_after, enqueued_at, id)
    WHERE status = 'ready';

CREATE INDEX IF NOT EXISTS task_results_lease_idx
    ON task_results (queue_name, lease_expires_at, id)
    WHERE status = 'running';
COMMIT;
