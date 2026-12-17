///|
/// Transactional task queue backed by PostgreSQL.
pub struct PostgresTaskBackend {
  db : @moondark_database.DB
  table : String
}

///|
/// Open an existing queue table created with `schema.sql`. Use a trusted SQL identifier for `table`.
pub fn PostgresTaskBackend::new(
  db : @moondark_database.DB,
  table~ : String = "task_results",
) -> PostgresTaskBackend {
  { db, table, }
}

///|
const NOW_MS : String = "floor(extract(epoch FROM statement_timestamp()) * 1000)::bigint"

///|
const CLOCK_MS : String = "floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint"

///|
pub impl @moondark_tasks.DBTaskBackend for PostgresTaskBackend with fn enqueue(
  self,
  tx,
  task,
  args,
) {
  let id = result_id()
  let sql =
    $|INSERT INTO \{self.table} (id, task_name, queue_name, args, run_after, enqueued_at, max_attempts)
    $|VALUES ($1, $2, $3, $4, COALESCE($5, \{NOW_MS}), \{NOW_MS}, $6)
  ignore(
    tx.execute(sql, params=[
      id,
      task.name,
      task.queue_name,
      args,
      task.run_after,
      task.max_attempts,
    ]),
  )
  id
}

///|
pub impl @moondark_tasks.DBTaskBackend for PostgresTaskBackend with fn get_result(
  self,
  task_name,
  id,
) {
  let rows = self.db.query_opt(
    "SELECT * FROM \{self.table} WHERE id = $1 AND task_name = $2",
    params=[id, task_name],
  )

  guard rows is Some(row) else { return None }
  Some(result_from_row(row))
}

///|
pub extend PostgresTaskBackend with @moondark_tasks.DBTaskBackend::{
  enqueue,
  get_result,
}

///|
pub impl @moondark_tasks.TaskStore for PostgresTaskBackend with fn claim(
  self,
  queue_name~,
  worker_id~,
  lease_duration~,
) {
  let sql =
    #|WITH candidate AS (
    $|  SELECT id FROM \{self.table}
    $|  WHERE queue_name = $1 AND status = 'ready' AND run_after <= \{NOW_MS}
    #|  ORDER BY run_after, enqueued_at, id LIMIT 1 FOR UPDATE SKIP LOCKED
    #|)
    $|UPDATE \{self.table} AS t
    #|SET status = 'running', attempts = t.attempts + 1,
    $|    started_at = \{NOW_MS}, lease_expires_at = \{NOW_MS} + $3,
    #|    worker_ids = t.worker_ids || jsonb_build_array($2::text)
    #|FROM candidate WHERE t.id = candidate.id
    #|RETURNING t.*
  guard self.db.query_opt(sql, params=[queue_name, worker_id, lease_duration])
    is Some(row) else {
    return None
  }
  Some(result_from_row(row))
}

///|
pub impl @moondark_tasks.TaskStore for PostgresTaskBackend with fn renew(
  self,
  id~,
  attempt~,
  lease_duration~,
) {
  let sql =
    #|WITH locked AS (
    $|  SELECT id, lease_expires_at AS deadline FROM \{self.table}
    #|  WHERE id = $1 AND attempts = $2 AND status = 'running' FOR UPDATE
    #|)
    $|UPDATE \{self.table} AS t
    $|SET lease_expires_at = GREATEST(lease_expires_at, \{CLOCK_MS} + $3)
    $|FROM locked WHERE t.id = locked.id AND locked.deadline > \{CLOCK_MS}
  self.db.execute(sql, params=[id, attempt, lease_duration]).rows_affected ==
  Some(1)
}

///|
pub impl @moondark_tasks.TaskStore for PostgresTaskBackend with fn save(
  self,
  result,
  retry_delay?,
) {
  let sql =
    #|WITH locked AS (
    $|  SELECT id, lease_expires_at AS deadline FROM \{self.table}
    #|  WHERE id = $1 AND attempts = $2 AND status = 'running' FOR UPDATE
    #|)
    $|UPDATE \{self.table} AS t
    #|SET status = $3, lease_expires_at = NULL, return_value = $4, errors = $5,
    $|    run_after = CASE WHEN $3 = 'ready' THEN \{CLOCK_MS} + $6 ELSE run_after END,
    #|    started_at = CASE WHEN $3 <> 'ready' THEN started_at END,
    $|    finished_at = CASE WHEN $3 <> 'ready' THEN \{CLOCK_MS} END
    $|FROM locked WHERE t.id = locked.id AND locked.deadline > \{CLOCK_MS}
  if result.status is Running {
    return false
  }
  self.db.execute(sql, params=[
    result.id,
    result.attempts,
    status_text(result.status),
    result.return_value,
    Json(result.errors),
    retry_delay.unwrap_or(0),
  ]).rows_affected ==
  Some(1)
}

///|
pub impl @moondark_tasks.TaskStore for PostgresTaskBackend with fn recover(
  self,
  queue_name~,
  limit~,
) {
  let sql =
    #|WITH expired AS (
    $|  SELECT id FROM \{self.table}
    $|  WHERE queue_name = $1 AND status = 'running' AND lease_expires_at <= \{NOW_MS}
    #|  ORDER BY lease_expires_at, id LIMIT $2 FOR UPDATE SKIP LOCKED
    #|)
    $|UPDATE \{self.table} AS t
    #|SET status = CASE WHEN attempts < max_attempts THEN 'ready' ELSE 'failed' END,
    $|    run_after = CASE WHEN attempts < max_attempts THEN \{NOW_MS} ELSE run_after END,
    #|    started_at = CASE WHEN attempts >= max_attempts THEN started_at END,
    $|    finished_at = CASE WHEN attempts >= max_attempts THEN \{NOW_MS} END,
    #|    lease_expires_at = NULL,
    #|    errors = errors || '[{"exception":"task lease expired","traceback":""}]'::jsonb
    #|FROM expired WHERE t.id = expired.id
  if limit <= 0 {
    return 0
  }
  let count = self.db.execute(sql, params=[queue_name, limit]).rows_affected
  guard count is Some(n) else { fail("tasks: missing recovery count") }
  n.to_int()
}

///|
pub extend PostgresTaskBackend with @moondark_tasks.TaskStore::{
  claim,
  renew,
  save,
  recover,
}

///|
fn result_from_row(
  row : @moondark_database.Row,
) -> @moondark_tasks.TaskResult raise {
  let id : String = row.get_name("id")
  let task_name : String = row.get_name("task_name")
  let status : String = row.get_name("status")
  let args : Json = row.get_name("args")
  let run_after = (row.get_name("run_after") : Int64)
  let enqueued_at : Int64 = row.get_name("enqueued_at")
  let started_at = (row.get_name("started_at") : Int64?)
  let finished_at = (row.get_name("finished_at") : Int64?)
  let attempts : Int64 = row.get_name("attempts")
  let max_attempts : Int64 = row.get_name("max_attempts")
  let return_value = (row.get_name("return_value") : Json?)
  let errors : Json = row.get_name("errors")
  let worker_ids : Json = row.get_name("worker_ids")
  @moondark_tasks.TaskResult::{
    id,
    queue_name: row.get_name("queue_name"),
    task_name,
    status: match status {
      "ready" => Ready
      "running" => Running
      "successful" => Successful
      "failed" => Failed
      _ => fail("tasks: unknown status '\{status}'")
    },
    args,
    run_after,
    enqueued_at,
    started_at,
    lease_expires_at: row.get_name("lease_expires_at"),
    finished_at,
    attempts: attempts.to_int(),
    max_attempts: max_attempts.to_int(),
    return_value,
    errors: @json.from_json(errors),
    worker_ids: @json.from_json(worker_ids),
  }
}

///|
/// The `status` column's text form of a `TaskResultStatus`.
fn status_text(status : @moondark_tasks.TaskResultStatus) -> String {
  match status {
    Ready => "ready"
    Running => "running"
    Successful => "successful"
    Failed => "failed"
  }
}

///|
fn result_id() -> String {
  // rand(16) always yields exactly 16 bytes, so from_bytes cannot fail
  try
    @uuid.from_bytes(@env.rand(16).unwrap()).as_version(V4).to_string()
  catch {
    _ => abort("tasks: uuid encoding failed")
  } noraise {
    s => s
  }
}
