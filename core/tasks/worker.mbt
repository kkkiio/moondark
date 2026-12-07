///|
/// The storage half a DB-backed `DBTaskBackend` implements so a
/// `Worker` can execute tasks — the queue-store operations of the
/// worker protocol (claim → run → save).
pub(open) trait TaskStore {
  /// Atomically claim the next runnable task for `worker_id`: pick
  /// the `Ready` row with the earliest `enqueued_at` whose `run_after`
  /// is unset or `<= now`, and transition it to `Running` —
  /// incrementing `attempts`, setting `started_at`, and appending
  /// `worker_id` to `worker_ids`. Returns the claimed `TaskResult`,
  /// or `None` when nothing is runnable.
  ///
  /// `Running` rows whose `started_at <= stale_before` are considered
  /// abandoned by a dead worker and are claimed too (filtered by the
  /// row's `max_attempts` budget). Pass `None` to never reclaim, for
  /// at-most-once delivery.
  async fn claim(
    Self,
    worker_id~ : String,
    now~ : Int64,
    stale_before~ : Int64?,
  ) -> TaskResult?
  /// Persist `result` as the row's new state: a terminal
  /// `Successful`/`Failed`, or a `Ready` reschedule for a retry. Only
  /// update a Running row whose attempts and worker_ids still match;
  /// silently ignore completion from an attempt that was reclaimed.
  async fn save(Self, result : TaskResult) -> Unit
}

///|
/// A polling worker that claims tasks from a `TaskStore` and runs them
/// outside the request-response cycle.
///
/// `tasks` is the registry resolving `TaskResult.task_name` back to a
/// `TaskHandler`; workers and producers can run in the same process or
/// different ones — only the table is shared.
pub struct Worker {
  store : &TaskStore
  tasks : Map[String, TaskHandler]
  /// identifier recorded in `TaskResult.worker_ids` on each claim.
  id : String
  /// sleep between polls when the queue is empty, in ms.
  poll_interval : Int32
  /// attempt number -> delay before the next attempt, in ms.
  backoff : (Int32) -> Int64
  /// `Running` rows idle longer than this many ms are reclaimed for
  /// re-execution — they belong to a worker that died mid-task.
  /// `None` never reclaims: at-most-once delivery.
  reclaim_after : Int64?
  /// A store outage longer than this many ms escalates from `warn`
  /// to one `error` log and makes `is_healthy` false — the window a
  /// `/healthz` probe should use.
  unhealthy_after : Int64
  /// ms timestamp of the last successful store round-trip; doubles as
  /// the worker heartbeat for liveness probes.
  mut last_success : Int64
  /// `true` while a task function is executing — a busy worker is
  /// healthy however old the heartbeat is, otherwise a task longer
  /// than `unhealthy_after` would flap `/healthz` and invite a
  /// restart that re-executes it.
  mut executing : Bool
  /// Whether the current outage already emitted its `error` entry.
  mut unhealthy_logged : Bool
  now : () -> Int64
}

///|
/// Default retry backoff: `min(1s * 2^(attempt-1), 10min)` in ms —
/// 1s, 2s, 4s, ..., capped at 600000.
pub fn default_backoff(attempt : Int32) -> Int64 {
  let ms = if attempt > 10 { 600_000L } else { 1000L << (attempt - 1) }
  if ms > 600_000L {
    600_000L
  } else {
    ms
  }
}

///|
/// The worker-side half of a task: its name plus the function to run,
/// built via `Task::bind`. Retry policy is not stored here — it lives
/// on the task row, as snapshotted by `Task` at enqueue time.
pub struct TaskHandler {
  name : String
  func : async (TaskContext, Json) -> Json
}

///|
/// Create a worker. `tasks` maps task names to handlers; a claimed
/// result whose `task_name` is missing is marked `Failed`.
pub fn Worker::new(
  store~ : &TaskStore,
  tasks~ : Array[TaskHandler],
  id~ : String = "",
  poll_interval~ : Int32 = 200,
  backoff~ : (Int32) -> Int64 = default_backoff,
  reclaim_after~ : Int64? = Some(300_000),
  unhealthy_after~ : Int64 = 60_000,
  now~ : () -> Int64 = () => @env.now().reinterpret_as_int64(),
) -> Worker {
  Worker::{
    store,
    tasks: Map::from_iter(tasks.iter().map(task => (task.name, task))),
    id: if id.is_empty() {
      "worker-\{task_id()}"
    } else {
      id
    },
    poll_interval,
    backoff,
    reclaim_after,
    unhealthy_after,
    last_success: now(),
    executing: false,
    unhealthy_logged: false,
    now,
  }
}

///|
/// ms timestamp of the last successful store round-trip — wire it into
/// a `/healthz` probe so a stuck worker is visible to k8s.
pub fn Worker::last_heartbeat(self : Self) -> Int64 {
  self.last_success
}

///|
/// Whether the store has answered within `unhealthy_after` — or a
/// task is executing right now. `false` means the worker is alive
/// but blind: it keeps retrying with backoff, yet the queue is
/// effectively stalled.
pub fn Worker::is_healthy(self : Self) -> Bool {
  self.executing || (self.now)() - self.last_success <= self.unhealthy_after
}

///|
/// Claim and execute a single task. Returns `false` when nothing was
/// runnable. This is the unit `run` loops over, and is useful for
/// batch-mode drivers and tests.
///
/// On failure the result is rescheduled to `Ready` at
/// `now + backoff(attempt)` while the attempt count is within the
/// row's `max_attempts`, and marked `Failed` once the budget is spent.
pub async fn Worker::run_once(self : Self) -> Bool {
  let now = (self.now)()
  let claimed = self.store.claim(
    worker_id=self.id,
    now~,
    stale_before=self.reclaim_after.map(d => now - d),
  )
  self.last_success = (self.now)()
  guard claimed is Some(result) else { return false }
  guard self.tasks.get(result.task_name) is Some(task) else {
    @slog.warn(
      "unknown task claimed, marking failed",
      category="moondark.tasks",
      attrs=({ "task": result.task_name, "worker": self.id } : Json),
    )
    self.store.save(TaskResult::{
      ..result,
      status: Failed,
      finished_at: Some((self.now)()),
      errors: [
        ..result.errors,
        TaskError::{
          exception: "tasks: unknown task '\{result.task_name}'",
          traceback: "",
        },
      ],
    })
    return true
  }
  let event = @wideevent.WideEvent::new()
  let context = TaskContext::{
    task_result: result,
    attempt: result.attempts,
    event,
  }
  self.executing = true
  defer {
    self.executing = false
  }
  let start = (self.now)()
  let outcome : Result[Json, Error] = Ok((task.func)(context, result.args)) catch {
    e => Err(e)
  }
  // One canonical log line per attempt: worker-known dimensions plus
  // whatever the task function set on `context.event`.
  event.set("task.name", result.task_name)
  event.set("task.id", result.id)
  event.set("task.enqueued_at", result.enqueued_at)
  event.set("attempt", result.attempts)
  event.set("worker", self.id)
  event.set("duration", ((self.now)() - start).to_double() / 1000.0)
  match outcome {
    Ok(_) => {
      event.set("outcome", "success")
      @slog.info(
        "task executed",
        category="moondark.tasks",
        attrs=event.to_json(),
      )
    }
    Err(e) => {
      event.error(e)
      if result.attempts < result.max_attempts {
        event.set("outcome", "retry")
        @slog.warn(
          "task executed",
          category="moondark.tasks",
          attrs=event.to_json(),
        )
      } else {
        event.set("outcome", "dead")
        @slog.error(
          "task executed",
          category="moondark.tasks",
          attrs=event.to_json(),
        )
      }
    }
  }
  let finished = match outcome {
    Ok(value) =>
      TaskResult::{
        ..result,
        status: Successful,
        return_value: Some(value),
        finished_at: Some((self.now)()),
      }
    Err(e) => {
      let errors = [
        ..result.errors,
        TaskError::{ exception: e.to_string(), traceback: "", },
      ]
      if result.attempts < result.max_attempts {
        TaskResult::{
          ..result,
          status: Ready,
          started_at: None,
          run_after: Some((self.now)() + (self.backoff)(result.attempts)),
          errors,
        }
      } else {
        TaskResult::{
          ..result,
          status: Failed,
          finished_at: Some((self.now)()),
          errors,
        }
      }
    }
  }
  let saved : Result[Unit, Error] = Ok(self.store.save(finished)) catch {
    e => Err(e)
  }
  if saved is Err(e) {
    @slog.warn(
      "save failed after task executed; it may run again",
      category="moondark.tasks",
      attrs=(
        { "error": e.to_string(), "task": result.task_name, "worker": self.id } :
        Json),
    )
    raise e
  }
  self.last_success = (self.now)()
  true
}

///|
/// Poll-execute loop: drain the queue, sleep `poll_interval`, repeat.
/// Runs until cancelled — spawn it on a task group and cancel the
/// group (or the task) to stop it:
///
/// ```moonbit nocheck
/// group.spawn_bg(no_wait=true, () => worker.run())
/// ```
///
/// Store failures (`claim`/`save` raising) do **not** kill the worker:
/// it warns, backs off exponentially (capped at 30s), and keeps
/// polling — a blip must not become a dead queue. A sustained outage
/// past `unhealthy_after` emits one `error` and flips `is_healthy`,
/// which is the signal a `/healthz` probe should report; recovery is
/// logged at `info`.
pub async fn Worker::run(self : Self) -> Unit {
  let mut failures = 0
  while true {
    let outcome : Result[Bool, Error] = Ok(self.run_once()) catch {
      e => Err(e)
    }
    match outcome {
      Ok(ran) => {
        if failures > 0 {
          if self.unhealthy_logged {
            @slog.info(
              "task store recovered",
              category="moondark.tasks",
              attrs=(
                { "worker": self.id, "consecutive_failures": failures } : Json),
            )
          }
          failures = 0
          self.unhealthy_logged = false
        }
        if !ran {
          @async.sleep(self.poll_interval)
        }
      }
      Err(e) => {
        failures += 1
        @slog.warn(
          "task store poll failed",
          category="moondark.tasks",
          attrs=(
            {
              "error": e.to_string(),
              "worker": self.id,
              "consecutive_failures": failures,
            } : Json),
        )
        if !self.unhealthy_logged &&
          (self.now)() - self.last_success > self.unhealthy_after {
          self.unhealthy_logged = true
          @slog.error(
            "task store unavailable",
            category="moondark.tasks",
            attrs=(
              {
                "error": e.to_string(),
                "worker": self.id,
                "last_success": self.last_success,
              } : Json),
          )
        }
        let shift = if failures > 8 { 8 } else { failures }
        let delay = self.poll_interval.to_int64() * (1L << shift)
        @async.sleep(if delay > 30_000L { 30_000 } else { delay.to_int() })
      }
    }
  }
}
