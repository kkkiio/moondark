///|
/// The contract between `Task` and a database-backed
/// queue store. `enqueue` inserts one task row into the caller's
/// transaction — the task commits atomically with the transaction's
/// other writes, which is the basis of at-least-once delivery.
/// `get_result` reads a stored row back by task name and id.
///
/// DB backends additionally implement `TaskStore`, which `Worker`
/// polls to actually run tasks.
pub(open) trait DBTaskBackend {
  /// Insert one `Ready` task row into `tx`, returning its id.
  async fn enqueue(
    Self,
    tx : @database.Transaction,
    task : TaskArgs,
    args : Json,
  ) -> String
  /// Fetch a stored result row by task name and id; `None` when the
  /// row does not exist.
  async fn get_result(Self, task_name : String, id : String) -> TaskResult?
}

///|
/// The enqueue-time fields of a task row, as `DBTaskBackend::enqueue`
/// receives them: everything the store needs that isn't the id or
/// the serialized `args`.
pub(all) struct TaskArgs {
  /// unique name used by workers to resolve the row back to a
  /// `TaskHandler`.
  name : String
  /// unix timestamp in ms; `None` runs as soon as a worker claims it.
  run_after : Int64?
  /// claim budget: total attempts allowed, counting the first (>= 1).
  max_attempts : Int32
}

///|
/// An in-memory task store: `enqueue` records a `Ready` row and
/// `Worker` can actually claim and run tasks from it — Django's
/// `DummyBackend` grown into a usable single-process queue.
///
/// `tx` is accepted but ignored: nothing is written to any database,
/// so there is no real atomicity with the transaction's other
/// writes. For development, tests and executable examples.
pub struct DummyBackend {
  results : Array[TaskResult]
  now : () -> Int64
}

///|
/// `now` defaults to wall-clock epoch ms; inject it in tests for
/// deterministic timestamps.
pub fn DummyBackend::new(
  now~ : () -> Int64 = () => @env.now().reinterpret_as_int64(),
) -> DummyBackend {
  DummyBackend::{ results: [], now, }
}

///|
/// Record the task as a `Ready` row without touching `tx`, returning
/// its new id.
pub impl DBTaskBackend for DummyBackend with fn enqueue(self, _tx, task, args) {
  let id = task_id()
  self.results.push(TaskResult::{
    id,
    task_name: task.name,
    status: Ready,
    args,
    run_after: task.run_after,
    enqueued_at: (self.now)(),
    started_at: None,
    lease_expires_at: None,
    finished_at: None,
    attempts: 0,
    max_attempts: task.max_attempts,
    return_value: None,
    errors: [],
    worker_ids: [],
  })
  id
}

///|
/// Find a recorded row by task name and id.
pub impl DBTaskBackend for DummyBackend with fn get_result(self, task_name, id) {
  self.results
  .iter()
  .find_first(result => result.id == id && result.task_name == task_name)
}

///|
pub extend DummyBackend with DBTaskBackend::{enqueue, get_result}

///|
pub impl TaskStore for DummyBackend with fn claim(
  self,
  worker_id~,
  now~,
  lease_expires_at~,
) {
  for i, result in self.results {
    let mut errors = result.errors
    match result.status {
      Ready => if result.run_after is Some(due) && due > now { continue }
      Running => {
        guard lease_expires_at is Some(_) &&
          result.lease_expires_at is Some(expiry) &&
          expiry <= now else {
          continue
        }
        errors = [..errors, { exception: "task lease expired", traceback: "", }]
        if result.attempts >= result.max_attempts {
          self.results[i] = {
            ..result,
            status: Failed,
            finished_at: Some(now),
            lease_expires_at: None,
            errors,
          }
          continue
        }
      }
      _ => continue
    }
    let claimed = TaskResult::{
      ..result,
      status: Running,
      attempts: result.attempts + 1,
      started_at: Some(now),
      lease_expires_at,
      errors,
      worker_ids: [..result.worker_ids, worker_id],
    }
    self.results[i] = claimed
    return Some(claimed)
  }
  None
}

///|
fn DummyBackend::owned(
  self : Self,
  attempt : TaskResult,
  now : Int64,
) -> Int32? {
  for i, stored in self.results {
    if stored.id == attempt.id &&
      stored.status is Running &&
      stored.attempts == attempt.attempts &&
      stored.worker_ids == attempt.worker_ids &&
      stored.lease_expires_at.map_or(true, expiry => now < expiry) {
      return Some(i)
    }
  }
  None
}

///|
pub impl TaskStore for DummyBackend with fn renew(
  self,
  attempt,
  now~,
  lease_expires_at~,
) {
  guard self.owned(attempt, now) is Some(i) else { return false }
  let stored = self.results[i]
  guard stored.lease_expires_at is Some(old) && lease_expires_at > old else {
    return false
  }
  self.results[i] = { ..stored, lease_expires_at: Some(lease_expires_at), }
  true
}

///|
pub impl TaskStore for DummyBackend with fn save(self, result, now~) {
  guard self.owned(result, now) is Some(i) else { return false }
  self.results[i] = { ..result, lease_expires_at: None, }
  true
}

///|
pub extend DummyBackend with TaskStore::{claim, renew, save}

///|
/// Drop all stored results.
pub fn DummyBackend::clear(self : Self) -> Unit {
  self.results.clear()
}
