///|
/// Transactional task queue backed by SQLite.
struct SqliteTaskBackend {
  db : @moondark_database.DB
  table : String
}

///|
/// Open an existing queue table created with `schema.sql`. Use a trusted SQL identifier for `table`.
pub fn SqliteTaskBackend::new(
  db : @moondark_database.DB,
  table~ : String = "task_results",
) -> SqliteTaskBackend {
  { db, table, }
}

///|
const NOW_MS : String = "CAST(unixepoch('subsec') * 1000 AS INTEGER)"

///|
pub impl @moondark_tasks.DBTaskBackend for SqliteTaskBackend with fn enqueue(
  self,
  tx,
  task,
  args,
) {
  let id = result_id()
  let sql =
    $|INSERT INTO \{self.table} (id, task_name, queue_name, args, run_after, enqueued_at, max_attempts)
    $|VALUES (?1, ?2, ?3, ?4, COALESCE(?5, \{NOW_MS}), \{NOW_MS}, ?6)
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
pub impl @moondark_tasks.DBTaskBackend for SqliteTaskBackend with fn get_result(
  self,
  task_name,
  id,
) {
  let rows = self.db.query_opt(
    "SELECT * FROM \{self.table} WHERE id = ? AND task_name = ?",
    params=[id, task_name],
  )

  guard rows is Some(row) else { return None }
  Some(result_of_row(row))
}

///|
pub extend SqliteTaskBackend with @moondark_tasks.DBTaskBackend::{
  enqueue,
  get_result,
}

///|
pub impl @moondark_tasks.TaskStore for SqliteTaskBackend with fn claim(
  self,
  queue_name~,
  worker_id~,
  lease_duration~,
) {
  let sql =
    $|UPDATE \{self.table}
    #|SET status = 'running', attempts = attempts + 1,
    $|    started_at = \{NOW_MS}, lease_expires_at = \{NOW_MS} + ?3,
    #|    worker_ids = json_insert(worker_ids, '$[#]', ?2)
    #|WHERE id = (
    $|  SELECT id FROM \{self.table}
    $|  WHERE queue_name = ?1 AND status = 'ready' AND run_after <= \{NOW_MS}
    #|  ORDER BY run_after, enqueued_at, id LIMIT 1
    #|)
    #|RETURNING *
  guard self.db.query_opt(sql, params=[queue_name, worker_id, lease_duration])
    is Some(row) else {
    return None
  }
  Some(result_of_row(row))
}

///|
pub impl @moondark_tasks.TaskStore for SqliteTaskBackend with fn renew(
  self,
  id~,
  attempt~,
  lease_duration~,
) {
  let sql =
    $|UPDATE \{self.table}
    $|SET lease_expires_at = max(lease_expires_at, \{NOW_MS} + ?3)
    #|WHERE id = ?1 AND attempts = ?2 AND status = 'running'
    $|  AND lease_expires_at > \{NOW_MS}
  self.db.execute(sql, params=[id, attempt, lease_duration]).rows_affected ==
  Some(1)
}

///|
pub impl @moondark_tasks.TaskStore for SqliteTaskBackend with fn save(
  self,
  result,
  retry_delay?,
) {
  let sql =
    $|UPDATE \{self.table}
    #|SET status = ?3, lease_expires_at = NULL, return_value = ?4, errors = ?5,
    $|    run_after = CASE WHEN ?3 = 'ready' THEN \{NOW_MS} + ?6 ELSE run_after END,
    #|    started_at = CASE WHEN ?3 <> 'ready' THEN started_at END,
    $|    finished_at = CASE WHEN ?3 <> 'ready' THEN \{NOW_MS} END
    #|WHERE id = ?1 AND attempts = ?2 AND status = 'running'
    $|  AND lease_expires_at > \{NOW_MS}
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
pub impl @moondark_tasks.TaskStore for SqliteTaskBackend with fn recover(
  self,
  queue_name~,
  limit~,
) {
  let sql =
    $|UPDATE \{self.table}
    #|SET status = CASE WHEN attempts < max_attempts THEN 'ready' ELSE 'failed' END,
    $|    run_after = CASE WHEN attempts < max_attempts THEN \{NOW_MS} ELSE run_after END,
    #|    started_at = CASE WHEN attempts >= max_attempts THEN started_at END,
    $|    finished_at = CASE WHEN attempts >= max_attempts THEN \{NOW_MS} END,
    #|    lease_expires_at = NULL,
    #|    errors = json_insert(errors, '$[#]', json_object('exception','task lease expired','traceback',''))
    #|WHERE id IN (
    $|  SELECT id FROM \{self.table}
    $|  WHERE queue_name = ?1 AND status = 'running' AND lease_expires_at <= \{NOW_MS}
    #|  ORDER BY lease_expires_at, id LIMIT ?2
    #|)
  if limit <= 0 {
    return 0
  }
  let count = self.db.execute(sql, params=[queue_name, limit]).rows_affected
  guard count is Some(n) else { fail("tasks: missing recovery count") }
  n.to_int()
}

///|
pub extend SqliteTaskBackend with @moondark_tasks.TaskStore::{
  claim,
  renew,
  save,
  recover,
}

///|
fn result_of_row(
  row : @moondark_database.Row,
) -> @moondark_tasks.TaskResult raise {
  let return_value = (row.get_name("return_value") : Json?)
  let errors : Array[@moondark_tasks.TaskError] = @json.from_json(
    row.get_name("errors"),
  )
  let worker_ids : Array[String] = @json.from_json(row.get_name("worker_ids"))
  @moondark_tasks.TaskResult::{
    id: (row.get_name("id") : String),
    queue_name: row.get_name("queue_name"),
    task_name: (row.get_name("task_name") : String),
    status: status_of((row.get_name("status") : String)),
    args: row.get_name("args"),
    run_after: (row.get_name("run_after") : Int64),
    enqueued_at: (row.get_name("enqueued_at") : Int64),
    started_at: (row.get_name("started_at") : Int64?),
    lease_expires_at: row.get_name("lease_expires_at"),
    finished_at: (row.get_name("finished_at") : Int64?),
    attempts: (row.get_name("attempts") : Int64).to_int(),
    max_attempts: (row.get_name("max_attempts") : Int64).to_int(),
    return_value,
    errors,
    worker_ids,
  }
}

///|
/// The stored status text of each `TaskResultStatus`.
fn status_text(status : @moondark_tasks.TaskResultStatus) -> String {
  match status {
    Ready => "ready"
    Running => "running"
    Successful => "successful"
    Failed => "failed"
  }
}

///|
/// Inverse of `status_text`; fails on an unrecognized stored value.
fn status_of(text : String) -> @moondark_tasks.TaskResultStatus raise {
  match text {
    "ready" => @moondark_tasks.TaskResultStatus::Ready
    "running" => @moondark_tasks.TaskResultStatus::Running
    "successful" => @moondark_tasks.TaskResultStatus::Successful
    "failed" => @moondark_tasks.TaskResultStatus::Failed
    _ => fail("tasks: unknown stored status '\{text}'")
  }
}

///|
/// A random result id (UUIDv4).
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
