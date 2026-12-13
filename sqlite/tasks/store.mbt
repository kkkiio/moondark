///|
/// `@moondark_tasks.DBTaskBackend` and `@moondark_tasks.TaskStore`
/// backed by a SQLite table — one row per `TaskResult`, written in
/// SQLite's native SQL (`?` placeholders).
///
/// `args`, `return_value`, `errors` and `worker_ids` are stored as
/// JSON text. `claim` is a single `UPDATE ... WHERE id = (SELECT ...
/// LIMIT 1) RETURNING ...`: SQLite serializes writers, so the
/// row-picking subselect and the update cannot race — there is no
/// `FOR UPDATE` and none is needed.
struct SqliteTaskBackend {
  db : @moondark_database.DB
  table : String
  now : () -> Int64
}

///|
/// `table` is the name of the task-results table, see `schema.sql` for
/// its schema (including the claim index and the recommended
/// `busy_timeout` pragma). It is interpolated into SQL statements
/// verbatim, so it must be a trusted identifier. `now` supplies the
/// unix-ms timestamp stamped into `enqueued_at`; inject it in tests
/// for a deterministic clock.
pub fn SqliteTaskBackend::new(
  db : @moondark_database.DB,
  table~ : String = "task_results",
  now~ : () -> Int64 = () => @env.now().reinterpret_as_int64(),
) -> SqliteTaskBackend {
  SqliteTaskBackend::{ db, table, now, }
}

///|
/// Store `task` as a `Ready` row inside the caller's transaction — a
/// single `INSERT` that commits atomically with the transaction's
/// other writes, so a worker can only ever see both or neither.
/// Returns the new task id.
pub impl @moondark_tasks.DBTaskBackend for SqliteTaskBackend with fn enqueue(
  self,
  tx,
  task,
  args,
) {
  let id = result_id()
  ignore(
    tx.execute(
      self.insert_sql(),
      params=insert_params(id, task, args, (self.now)()),
    ),
  )
  id
}

///|
/// Fetch a result row by task name and id.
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
  worker_id~,
  now~,
  lease_expires_at~,
) {
  let sql =
    $|UPDATE \{self.table} SET
    #|  status = CASE WHEN attempts >= max_attempts THEN 'failed' ELSE 'running' END,
    #|  finished_at = CASE WHEN attempts >= max_attempts THEN ?1 END,
    #|  started_at = CASE WHEN attempts >= max_attempts THEN started_at ELSE ?1 END,
    #|  lease_expires_at = CASE WHEN attempts < max_attempts THEN ?3 END,
    #|  worker_ids = CASE WHEN attempts >= max_attempts THEN worker_ids ELSE json_insert(worker_ids, '$[#]', ?2) END,
    #|  errors = CASE WHEN status = 'running' THEN json_insert(errors, '$[#]', json_object('exception','task lease expired','traceback','')) ELSE errors END,
    #|  attempts = CASE WHEN attempts >= max_attempts THEN attempts ELSE attempts + 1 END
    $|WHERE id = (SELECT id FROM \{self.table}
    #|  WHERE (status = 'ready' AND (run_after IS NULL OR run_after <= ?1))
    #|     OR (status = 'running' AND ?3 IS NOT NULL AND lease_expires_at <= ?1)
    #|  ORDER BY enqueued_at LIMIT 1)
    #|RETURNING *
  while self.db.query_opt(sql, params=[now, worker_id, lease_expires_at])
        is Some(row) {
    let result = result_of_row(row)
    if result.status is Running {
      return Some(result)
    }
  }
  None
}

///|
pub impl @moondark_tasks.TaskStore for SqliteTaskBackend with fn renew(
  self,
  attempt,
  now~,
  lease_expires_at~,
) {
  let sql =
    $|UPDATE \{self.table} SET lease_expires_at = ?1
    #|WHERE id = ?2 AND status = 'running' AND attempts = ?3 AND worker_ids = ?4
    #|  AND lease_expires_at > ?5 AND lease_expires_at < ?1
  self.db.execute(sql, params=[
    lease_expires_at,
    attempt.id,
    attempt.attempts,
    Json(attempt.worker_ids),
    now,
  ]).rows_affected ==
  Some(1)
}

///|
pub impl @moondark_tasks.TaskStore for SqliteTaskBackend with fn save(
  self,
  result,
  now~,
) {
  let sql =
    $|UPDATE \{self.table} SET status = ?1, run_after = ?2, started_at = ?3,
    #|  finished_at = ?4, return_value = ?5, errors = ?6, lease_expires_at = NULL
    #|WHERE id = ?7 AND status = 'running' AND attempts = ?8 AND worker_ids = ?9
    #|  AND (lease_expires_at IS NULL OR lease_expires_at > ?10)
  self.db.execute(sql, params=[
    status_text(result.status),
    result.run_after,
    result.started_at,
    result.finished_at,
    result.return_value,
    Json(result.errors),
    result.id,
    result.attempts,
    Json(result.worker_ids),
    now,
  ]).rows_affected ==
  Some(1)
}

///|
pub extend SqliteTaskBackend with @moondark_tasks.TaskStore::{
  claim,
  renew,
  save,
}

///|
/// Columns supplied when inserting a new task.
const RESULT_COLUMNS : String = "id, task_name, status, args, run_after, enqueued_at, started_at, finished_at, attempts, max_attempts, return_value, errors, worker_ids"

///|
/// The `INSERT` used by `enqueue`, in the column order of
/// `insert_params`.
fn SqliteTaskBackend::insert_sql(self : Self) -> String {
  "INSERT INTO \{self.table} (\{RESULT_COLUMNS}) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
}

///|
/// The `INSERT` parameters of a fresh `Ready` row, in
/// `RESULT_COLUMNS` order.
fn insert_params(
  id : String,
  task : @moondark_tasks.TaskArgs,
  args : Json,
  enqueued_at : Int64,
) -> Array[&@moondark_database.ToSql] {
  [
    id,
    task.name,
    "ready",
    args,
    task.run_after,
    enqueued_at,
    (None : Int64?),
    (None : Int64?),
    0,
    task.max_attempts,
    (None : Int64?),
    "[]",
    "[]",
  ]
}

///|
/// Rebuild the `TaskResult` of one row selected with
/// `RESULT_COLUMNS`.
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
    task_name: (row.get_name("task_name") : String),
    status: status_of((row.get_name("status") : String)),
    args: row.get_name("args"),
    run_after: (row.get_name("run_after") : Int64?),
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
