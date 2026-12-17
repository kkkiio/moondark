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
  queue_name : String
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
  let now = (self.now)()
  self.results.push(TaskResult::{
    id,
    task_name: task.name,
    queue_name: task.queue_name,
    status: Ready,
    args,
    run_after: task.run_after.unwrap_or(now),
    enqueued_at: now,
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
  queue_name~,
  worker_id~,
  lease_duration~,
) {
  let now = (self.now)()
  let mut candidate : Int32? = None
  for i, row in self.results {
    if row.queue_name != queue_name ||
      row.status != Ready ||
      row.run_after > now {
      continue
    }
    if candidate is Some(j) {
      let prev = self.results[j]
      if (row.run_after, row.enqueued_at, row.id) >=
        (prev.run_after, prev.enqueued_at, prev.id) {
        continue
      }
    }
    candidate = Some(i)
  }
  guard candidate is Some(i) else { return None }
  let row = self.results[i]
  let claimed = {
    ..row,
    status: Running,
    attempts: row.attempts + 1,
    started_at: Some(now),
    lease_expires_at: Some(now + lease_duration),
    worker_ids: [..row.worker_ids, worker_id],
  }
  self.results[i] = claimed
  Some(claimed)
}

///|
fn DummyBackend::owned(
  self : Self,
  id : String,
  attempt : Int32,
  now : Int64,
) -> Int32? {
  for i, row in self.results {
    if row.id == id &&
      row.status is Running &&
      row.attempts == attempt &&
      row.lease_expires_at is Some(expiry) &&
      expiry > now {
      return Some(i)
    }
  }
  None
}

///|
pub impl TaskStore for DummyBackend with fn renew(
  self,
  id~,
  attempt~,
  lease_duration~,
) {
  let now = (self.now)()
  guard self.owned(id, attempt, now) is Some(i) else { return false }
  let row = self.results[i]
  if row.lease_expires_at.unwrap() < now + lease_duration {
    self.results[i] = { ..row, lease_expires_at: Some(now + lease_duration), }
  }
  true
}

///|
pub impl TaskStore for DummyBackend with fn save(self, result, retry_delay?) {
  let now = (self.now)()
  guard self.owned(result.id, result.attempts, now) is Some(i) else {
    return false
  }
  if result.status is Running {
    return false
  }
  let row = self.results[i]
  let retry = result.status == Ready
  self.results[i] = {
    ..row,
    status: result.status,
    errors: result.errors,
    return_value: result.return_value,
    lease_expires_at: None,
    started_at: if retry {
      None
    } else {
      row.started_at
    },
    run_after: if retry {
      now + retry_delay.unwrap_or(0)
    } else {
      row.run_after
    },
    finished_at: if retry {
      None
    } else {
      Some(now)
    },
  }
  true
}

///|
pub impl TaskStore for DummyBackend with fn recover(self, queue_name~, limit~) {
  let now = (self.now)()
  let expired = []
  for i, row in self.results {
    if row.queue_name == queue_name &&
      row.status is Running &&
      row.lease_expires_at is Some(deadline) &&
      deadline <= now {
      expired.push((deadline, row.id, i))
    }
  }
  expired.sort()
  let mut count = 0
  for (_, _, i) in expired {
    if count >= limit {
      break
    }
    let row = self.results[i]
    let retry = row.attempts < row.max_attempts
    self.results[i] = {
      ..row,
      status: if retry {
        Ready
      } else {
        Failed
      },
      run_after: if retry {
        now
      } else {
        row.run_after
      },
      started_at: if retry {
        None
      } else {
        row.started_at
      },
      finished_at: if retry {
        None
      } else {
        Some(now)
      },
      lease_expires_at: None,
      errors: [
        ..row.errors,
        { exception: "task lease expired", traceback: "", },
      ],
    }
    count += 1
  }
  count
}

///|
pub extend DummyBackend with TaskStore::{claim, renew, save, recover}

///|
/// Drop all stored results.
pub fn DummyBackend::clear(self : Self) -> Unit {
  self.results.clear()
}
