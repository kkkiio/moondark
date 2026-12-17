///|
/// Stores task attempts and fences writes by attempt and lease ownership.
pub(open) trait TaskStore {
  /// Claim the earliest due task in this queue for a lease in milliseconds.
  async fn claim(
    Self,
    queue_name~ : String,
    worker_id~ : String,
    lease_duration~ : Int64,
  ) -> TaskResult?
  /// Extend a live attempt. Return false on ownership loss.
  async fn renew(Self, id~ : String, attempt~ : Int32, lease_duration~ : Int64) -> Bool
  /// Finish an attempt or retry after a delay in ms (default zero). False means ownership was lost.
  async fn save(Self, result : TaskResult, retry_delay? : Int64) -> Bool
  /// Requeue or fail up to limit expired attempts and return their count.
  async fn recover(Self, queue_name~ : String, limit~ : Int32) -> Int32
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
  queue_name : String
  priv slots : @async.Semaphore
  /// sleep between polls when the queue is empty, in ms.
  poll_interval : Int32
  /// attempt number -> delay before the next attempt, in ms.
  backoff : (Int32) -> Int64
  /// Rolling lease in ms.
  lease_duration : Int64
  /// A store outage longer than this many ms escalates from `warn`
  /// to one `error` log and makes `is_healthy` false — the window a
  /// `/healthz` probe should use.
  unhealthy_after : Int64
  /// ms timestamp of the last successful store round-trip; doubles as
  /// the worker heartbeat for liveness probes.
  mut last_success : Int64
  mut active_tasks : Int32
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
/// The worker runs up to `concurrency` tasks from `queue_name` (default "default").
/// Empty queue names, concurrency below one and leases below 3 ms raise InvalidTask.
pub fn Worker::new(
  store~ : &TaskStore,
  tasks~ : Array[TaskHandler],
  id~ : String = "",
  queue_name~ : String = "default",
  concurrency~ : Int32 = 1,
  poll_interval~ : Int32 = 200,
  backoff~ : (Int32) -> Int64 = default_backoff,
  lease_duration~ : Int64 = 300_000,
  unhealthy_after~ : Int64 = 60_000,
  now~ : () -> Int64 = () => @env.now().reinterpret_as_int64(),
) -> Worker raise InvalidTask {
  validate_queue(queue_name)
  if concurrency < 1 {
    raise InvalidTask("tasks: concurrency must be at least 1")
  }
  if lease_duration < 3 {
    raise InvalidTask("tasks: lease_duration must be at least 3 ms")
  }
  Worker::{
    store,
    queue_name,
    slots: @async.Semaphore(concurrency),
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
    active_tasks: 0,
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
  self.active_tasks > 0 ||
  (self.now)() - self.last_success <= self.unhealthy_after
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
fn elapsed_ms(start : @bench.Timestamp) -> Int64 {
  (@bench.monotonic_clock_end(start) / 1000.0).to_int64()
}

///|
async fn Worker::keep_lease(
  self : Self,
  attempt : TaskResult,
  claimed : @bench.Timestamp,
) -> Unit {
  let duration = self.lease_duration
  let interval = duration / 3
  let mut start = claimed
  while true {
    let wait = interval - elapsed_ms(start)
    if wait > 0 {
      @async.sleep(sleep_ms(wait))
      continue
    }
    let next = @bench.monotonic_clock_start()
    let remaining = duration - elapsed_ms(start)
    guard remaining > 0 else { return }
    let renewed = @async.with_timeout_opt(sleep_ms(remaining), () => {
      self.store.renew(
        id=attempt.id,
        attempt=attempt.attempts,
        lease_duration=duration,
      )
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
              "queue_name": self.queue_name,
              "worker": self.id,
              "task": attempt.task_name,
              "error": e.to_string(),
            } : Json),
        )
        let remaining = duration - elapsed_ms(start)
        guard remaining > 0 else { return }
        @async.sleep(
          sleep_ms(if interval < remaining { interval } else { remaining }),
        )
        continue
      }
    }
    guard renewed is Some(true) else { return }
    self.last_success = (self.now)()
    start = next
  }
}

///|
async fn Worker::execute(
  self : Self,
  task : TaskHandler,
  context : TaskContext,
  claimed : @bench.Timestamp,
) -> Result[Json, Error]? {
  let attempt = context.task_result
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      self.keep_lease(attempt, claimed)
      group.return_immediately(None)
    })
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
/// Recover one batch and execute at most one task, returning false when none is due.
pub async fn Worker::run_once(self : Self) -> Bool {
  self.slots.acquire()
  defer self.slots.release()
  ignore(self.store.recover(queue_name=self.queue_name, limit=100))
  guard self.claim() is Some((result, claimed)) else { return false }
  self.process(result, claimed)
  true
}

///|
async fn Worker::claim(self : Self) -> (TaskResult, @bench.Timestamp)? {
  if @async.is_being_cancelled() {
    return None
  }
  let claimed = @bench.monotonic_clock_start()
  let result = self.store.claim(
    queue_name=self.queue_name,
    worker_id=self.id,
    lease_duration=self.lease_duration,
  )
  self.last_success = (self.now)()
  result.map(row => (row, claimed))
}

///|
async fn Worker::process(
  self : Self,
  result : TaskResult,
  claimed : @bench.Timestamp,
) -> Unit {
  if @async.is_being_cancelled() || elapsed_ms(claimed) >= self.lease_duration {
    return
  }
  guard self.tasks.get(result.task_name) is Some(task) else {
    @slog.warn(
      "unknown task claimed, marking failed",
      category="moondark.tasks",
      attrs=(
        {
          "task": result.task_name,
          "queue_name": self.queue_name,
          "worker": self.id,
        } : Json),
    )
    ignore(
      self.store.save(TaskResult::{
        ..result,
        status: Failed,
        errors: [
          ..result.errors,
          TaskError::{
            exception: "tasks: unknown task '\{result.task_name}'",
            traceback: "",
          },
        ],
      }),
    )
    return
  }
  let context = TaskContext::{
    task_result: result,
    attempt: result.attempts,
    tags: Map([]),
  }
  self.active_tasks += 1
  defer {
    self.active_tasks -= 1
  }
  let start = @bench.monotonic_clock_start()
  guard self.execute(task, context, claimed) is Some(outcome) else {
    @slog.warn(
      "task lease lost",
      category="moondark.tasks",
      attrs=(
        {
          "queue_name": self.queue_name,
          "worker": self.id,
          "task": result.task_name,
          "attempt": result.attempts,
        } : Json),
    )
    return
  }
  let tags = context.tags
  tags["task"] = Json(result.task_name)
  tags["attempt"] = Json(result.attempts)
  tags["queue_name"] = Json(self.queue_name)
  tags["worker"] = Json(self.id)
  tags["duration"] = Json(elapsed_ms(start).to_double() / 1000.0)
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
      TaskResult::{ ..result, status: Successful, return_value: Some(value), }
    Err(e) => {
      let errors = [
        ..result.errors,
        TaskError::{ exception: e.to_string(), traceback: "", },
      ]
      if result.attempts < result.max_attempts {
        TaskResult::{ ..result, status: Ready, errors, }
      } else {
        TaskResult::{ ..result, status: Failed, errors, }
      }
    }
  }
  if @async.is_being_cancelled() {
    return
  }
  let retry_delay = if finished.status is Ready {
    Some((self.backoff)(result.attempts))
  } else {
    None
  }
  let saved = self.store.save(finished, retry_delay?)
  self.last_success = (self.now)()
  if !saved {
    @slog.warn(
      "task lease lost before save",
      category="moondark.tasks",
      attrs=Json::object(tags),
    )
    return
  }
  @slog.log(
    level,
    "task executed",
    category="moondark.tasks",
    attrs=Json::object(tags),
  )
}

///|
async fn Worker::recover_loop(self : Self) -> Unit {
  while true {
    let count = self.store.recover(queue_name=self.queue_name, limit=100) catch {
      e => {
        if @async.is_being_cancelled() {
          raise e
        }
        @slog.warn(
          "task recovery failed",
          category="moondark.tasks",
          attrs=(
            {
              "queue_name": self.queue_name,
              "worker": self.id,
              "error": e.to_string(),
            } : Json),
        )
        0
      }
    }
    if count == 100 {
      @async.pause()
    } else {
      @async.sleep(1000)
    }
  }
}

///|
async fn Worker::dispatch(self : Self, group : @async.TaskGroup[Unit]) -> Bool {
  self.slots.acquire()
  let mut handed_off = false
  defer (if !handed_off { self.slots.release() })
  guard self.claim() is Some((result, claimed)) else { return false }
  handed_off = true
  group.spawn_bg(() => {
    defer self.slots.release()
    self.process(result, claimed) catch {
      e => {
        if @async.is_being_cancelled() {
          raise e
        }
        @slog.warn(
          "task result could not be saved; it may run again",
          category="moondark.tasks",
          attrs=(
            {
              "queue_name": self.queue_name,
              "worker": self.id,
              "task": result.task_name,
              "attempt": result.attempts,
              "error": e.to_string(),
            } : Json),
        )
      }
    }
  })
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
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => self.recover_loop())
    let mut failures = 0
    while true {
      let outcome : Result[Bool, Error] = Ok(self.dispatch(group)) catch {
        e => {
          if @async.is_being_cancelled() {
            raise e
          }
          Err(e)
        }
      }
      match outcome {
        Ok(ran) => {
          if failures > 0 {
            if self.unhealthy_logged {
              @slog.info(
                "task store recovered",
                category="moondark.tasks",
                attrs=(
                  {
                    "queue_name": self.queue_name,
                    "worker": self.id,
                    "consecutive_failures": failures,
                  } : Json),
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
                "queue_name": self.queue_name,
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
                  "queue_name": self.queue_name,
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
  })
}
