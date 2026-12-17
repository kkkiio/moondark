BEGIN;
ALTER TABLE task_results ADD COLUMN queue_name TEXT NOT NULL DEFAULT 'default' CHECK (queue_name <> '');
UPDATE task_results SET run_after = enqueued_at WHERE run_after IS NULL;
UPDATE task_results SET lease_expires_at = 0 WHERE status = 'running' AND lease_expires_at IS NULL;
ALTER TABLE task_results
    ALTER COLUMN run_after SET NOT NULL,
    ALTER COLUMN status SET DEFAULT 'ready',
    ALTER COLUMN attempts SET DEFAULT 0,
    ALTER COLUMN errors SET DEFAULT '[]',
    ALTER COLUMN worker_ids SET DEFAULT '[]',
    ADD CHECK (max_attempts >= 1),
    ADD CHECK (attempts BETWEEN 0 AND max_attempts),
    ADD CHECK ((status = 'running') = (lease_expires_at IS NOT NULL));
DROP INDEX IF EXISTS task_results_claim_idx;

CREATE INDEX IF NOT EXISTS task_results_ready_idx
    ON task_results (queue_name, run_after, enqueued_at, id)
    WHERE status = 'ready';

CREATE INDEX IF NOT EXISTS task_results_lease_idx
    ON task_results (queue_name, lease_expires_at, id)
    WHERE status = 'running';
COMMIT;
