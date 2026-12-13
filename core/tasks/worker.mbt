///|
/// Stores task attempts and fences writes by attempt and lease ownership.
pub(open) trait TaskStore {
  /// Claim the oldest due or expired task, marking exhausted attempts failed.
  /// Times are Unix milliseconds. None disables leasing and reclaim for this poll.
  async fn claim(
    Self,
    worker_id~ : String,
    now~ : Int64,
    lease_expires_at~ : Int64?,
  ) -> TaskResult?
  /// Extend a live attempt until lease_expires_at. Return false on ownership loss.
  async fn renew(
    Self,
    attempt : TaskResult,
    now~ : Int64,
    lease_expires_at~ : Int64,
  ) -> Bool
  /// Save a terminal result or retry and release its lease. Return false if the
  /// attempt expired or another worker has already claimed it.
  async fn save(Self, result : TaskResult, now~ : Int64) -> Bool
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
  /// Rolling lease in ms. None leaves claims unleased and skips recovery.
  lease_duration : Int64?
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
/// Leases default to five minutes and renew every third of the duration.
/// Pass None for unleased execution. Durations below 3 ms raise InvalidTask.
pub fn Worker::new(
  store~ : &TaskStore,
  tasks~ : Array[TaskHandler],
  id~ : String = "",
  poll_interval~ : Int32 = 200,
  backoff~ : (Int32) -> Int64 = default_backoff,
  lease_duration~ : Int64? = Some(300_000),
  unhealthy_after~ : Int64 = 60_000,
  now~ : () -> Int64 = () => @env.now().reinterpret_as_int64(),
) -> Worker raise InvalidTask {
  if lease_duration is Some(ms) && ms < 3 {
    raise InvalidTask("tasks: lease_duration must be at least 3 ms")
  }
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
    lease_duration,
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
fn sleep_ms(ms : Int64) -> Int32 {
  if ms > 2_147_483_647L {
    2_147_483_647
  } else {
    ms.to_int()
  }
}

///|
async fn Worker::keep_lease(
  self : Self,
  attempt : TaskResult,
  duration : Int64,
  expires : Int64,
) -> Unit {
  let interval = duration / 3
  let mut deadline = expires
  while true {
    let next = deadline - duration + interval
    let wait = next - (self.now)()
    if wait > 0 {
      @async.sleep(sleep_ms(wait))
      continue
    }
    let now = (self.now)()
    guard now < deadline else { return }
    let renewed = @async.with_timeout_opt(sleep_ms(deadline - now), () => {
      self.store.renew(attempt, now~, lease_expires_at=now + duration)
    }) catch {
      e => {
        if @async.is_being_cancelled() {
          raise e
        }
        @slog.warn(
          "task lease renewal failed",
          category="moondark.tasks",
          attrs=(
            {
              "worker": self.id,
              "task": attempt.task_name,
              "error": e.to_string(),
            } : Json),
        )
        let remaining = deadline - (self.now)()
        guard remaining > 0 else { return }
        @async.sleep(
          sleep_ms(if interval < remaining { interval } else { remaining }),
        )
        continue
      }
    }
    guard renewed is Some(true) else { return }
    self.last_success = (self.now)()
    deadline = now + duration
  }
}

///|
async fn Worker::execute(
  self : Self,
  task : TaskHandler,
  context : TaskContext,
) -> Result[Json, Error]? {
  let attempt = context.task_result
  @async.with_task_group(group => {
    if self.lease_duration is Some(duration) &&
      attempt.lease_expires_at is Some(expires) {
      group.spawn_bg(no_wait=true, () => {
        self.keep_lease(attempt, duration, expires)
        group.return_immediately(None)
      })
    }
    Some(Ok((task.func)(context, attempt.args))) catch {
      e => {
        if @async.is_being_cancelled() {
          raise e
        }
        Some(Err(e))
      }
    }
  })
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
    lease_expires_at=self.lease_duration.map(d => now + d),
  )
  self.last_success = (self.now)()
  guard claimed is Some(result) else { return false }
  guard self.tasks.get(result.task_name) is Some(task) else {
    @slog.warn(
      "unknown task claimed, marking failed",
      category="moondark.tasks",
      attrs=({ "task": result.task_name, "worker": self.id } : Json),
    )
    ignore(
      self.store.save(
        TaskResult::{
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
        },
        now=(self.now)(),
      ),
    )
    return true
  }
  let context = TaskContext::{
    task_result: result,
    attempt: result.attempts,
    tags: Map([]),
  }
  self.executing = true
  defer {
    self.executing = false
  }
  let start = (self.now)()
  guard self.execute(task, context) is Some(outcome) else {
    @slog.warn(
      "task lease lost",
      category="moondark.tasks",
      attrs=(
        {
          "worker": self.id,
          "task": result.task_name,
          "attempt": result.attempts,
        } : Json),
    )
    return true
  }
  let tags = context.tags
  tags["task"] = Json(result.task_name)
  tags["attempt"] = Json(result.attempts)
  tags["worker"] = Json(self.id)
  tags["duration"] = Json(((self.now)() - start).to_double() / 1000.0)
  let level = match outcome {
    Ok(_) => @slog.Info
    Err(e) => {
      tags["error"] = Json(e.to_string())
      if result.attempts < result.max_attempts {
        @slog.Warn
      } else {
        @slog.Error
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
  let saved : Result[Bool, Error] = Ok(
    self.store.save(finished, now=(self.now)()),
  ) catch {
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
  if saved is Ok(false) {
    @slog.warn(
      "task lease lost before save",
      category="moondark.tasks",
      attrs=Json::object(tags),
    )
    return true
  }
  @slog.log(
    level,
    "task executed",
    category="moondark.tasks",
    attrs=Json::object(tags),
  )
  true
}

///|
/// Poll-execute loop: drain the queue, sleep `poll_interval`, repeat.
/// Runs until cancelled — spawn it on a task group and cancel the
/// group to stop it:
///
/// ```moonbit nocheck
/// group.spawn_bg(no_wait=true, () => worker.run())
/// ```
///
/// Store failures do not kill the worker: it warns, backs off
/// exponentially, and keeps polling. A sustained outage past
/// `unhealthy_after` emits one `error` and flips `is_healthy`;
/// recovery logs at `info`.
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
