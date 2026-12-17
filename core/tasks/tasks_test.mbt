///|
/// Run `f` with a `DB` over the fake `sqltest` driver. The pool
/// executor and readiness dance is identical to a real driver; the
/// connector is returned so tests can inspect recorded statements.
async fn run_db(
  f : async (@database.DB, @databasetest.FakeConnector) -> Unit,
) -> Unit {
  let connector = @databasetest.FakeConnector::new()
  let (db, executor) = connector.open_db()
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => executor.run())
    db.ready()
    defer db.close()
    f(db, connector)
  })
}

///|
test "Task::new rejects an empty retry budget" {
  try {
    let _d : @tasks.Task[Json] = @tasks.Task::new(name="t", max_attempts=0)
  } catch {
    e => assert_true(e is @tasks.InvalidTask(_))
  } noraise {
    _ => fail("expected InvalidTask")
  }
}

///|
async test "enqueue stores a ready row and returns its id" {
  run_db((db, _connector) => {
    let backend = @tasks.DummyBackend::new(now=() => 1000)
    let email : @tasks.Task[Json] = @tasks.Task::new(
      name="send_email",
      max_attempts=3,
    )
    let id = db.with_transaction(tx => {
      email.enqueue(backend, tx, args={ "to": "a@b.c" }, run_after=2000)
    })
    guard email.get_result(backend, id) is Some(stored) else {
      fail("expected the enqueued row")
    }
    assert_eq(stored.id, id)
    assert_eq(stored.task_name, "send_email")
    assert_eq(stored.status, @tasks.TaskResultStatus::Ready)
    assert_eq(stored.args, Json::object({ "to": "a@b.c" }))
    assert_eq(stored.run_after, 2000)
    assert_eq(stored.enqueued_at, 1000)
    assert_eq(stored.started_at, None)
    assert_eq(stored.attempts, 0)
    assert_eq(stored.max_attempts, 3)
    assert_eq(stored.return_value, None)
    assert_eq(stored.errors, [])
    assert_eq(stored.worker_ids, [])
    // a different task name is a miss, not a leak
    let other : @tasks.Task[Json] = @tasks.Task::new(name="other")
    assert_true(other.get_result(backend, id) is None)
    assert_true(email.get_result(backend, "missing") is None)
  })
}

///|
async test "enqueue rolls back with the caller transaction" {
  run_db((db, connector) => {
    let backend = @tasks.DummyBackend::new()
    let email : @tasks.Task[Json] = @tasks.Task::new(name="send_email")
    try
      (
        db.with_transaction(tx => {
          ignore(email.enqueue(backend, tx, args=Json::object({})))
          fail("rollback")
        }) : Unit)
    catch {
      _ => ()
    } noraise {
      _ => fail("expected the transaction to propagate the error")
    }
    assert_eq(connector.conns[0].rollback_count, 1)
    assert_eq(connector.conns[0].commit_count, 0)
  })
}

///|
async test "worker runs a claimed task with typed args" {
  run_db((db, _connector) => {
    let backend = @tasks.DummyBackend::new(now=() => 5000L)
    let def : @tasks.Task[Json] = @tasks.Task::new(name="echo")
    let id = db.with_transaction(tx => {
      def.enqueue(backend, tx, args={ "n": 21 })
    })
    let handler = def.bind((ctx, args : Json) => {
      Json::object({ "attempt": ctx.attempt, "got": args })
    })
    let worker = @tasks.Worker::new(store=backend, tasks=[handler], now=() => {
      5000
    })
    assert_true(worker.run_once())
    assert_true(!worker.run_once())
    guard def.get_result(backend, id) is Some(stored) else {
      fail("expected the stored result")
    }
    assert_eq(stored.status, @tasks.TaskResultStatus::Successful)
    assert_eq(
      stored.return_value,
      Some(Json::object({ "attempt": 1, "got": { "n": 21 } })),
    )
    assert_eq(stored.attempts, 1)
    assert_eq(stored.started_at, Some(5000))
    assert_eq(stored.finished_at, Some(5000))
    assert_eq(stored.worker_ids, [worker.id])
  })
}

///|
async test "worker reschedules failures and exhausts the attempt budget" {
  run_db((db, _connector) => {
    let mut now = 1000L
    let backend = @tasks.DummyBackend::new(now=() => now)
    let def : @tasks.Task[Json] = @tasks.Task::new(name="flaky", max_attempts=2)
    let id = db.with_transaction(tx => {
      def.enqueue(backend, tx, args=Json::object({}))
    })
    let handler = def.bind((_ctx, _args : Json) => fail("boom"))
    let worker = @tasks.Worker::new(
      store=backend,
      tasks=[handler],
      now=() => now,
      backoff=attempt => attempt.to_int64() * 100,
    )
    // first failure: back to Ready at now + backoff(1)
    assert_true(worker.run_once())
    guard def.get_result(backend, id) is Some(first) else {
      fail("expected the stored result")
    }
    assert_eq(first.status, @tasks.TaskResultStatus::Ready)
    assert_eq(first.run_after, 1100)
    assert_eq(first.started_at, None)
    assert_eq(first.attempts, 1)
    assert_eq(first.errors.length(), 1)
    assert_true(first.errors[0].exception.contains("boom"))
    // not runnable before run_after
    now = 1050
    assert_true(!worker.run_once())
    // due: the second attempt exhausts the budget
    now = 1100
    assert_true(worker.run_once())
    guard def.get_result(backend, id) is Some(second) else {
      fail("expected the stored result")
    }
    assert_eq(second.status, @tasks.TaskResultStatus::Failed)
    assert_eq(second.attempts, 2)
    assert_eq(second.errors.length(), 2)
    assert_eq(second.finished_at, Some(1100))
    assert_eq(second.worker_ids, [worker.id, worker.id])
  })
}

///|
async test "worker skips rows that are not due yet" {
  run_db((db, _connector) => {
    let mut now = 1000L
    let backend = @tasks.DummyBackend::new(now=() => now)
    let def : @tasks.Task[Json] = @tasks.Task::new(name="later")
    let id = db.with_transaction(tx => {
      def.enqueue(backend, tx, args=Json::object({}), run_after=10_000)
    })
    let worker = @tasks.Worker::new(
      store=backend,
      tasks=[def.bind((_c, a : Json) => a)],
      now=() => now,
    )
    assert_true(!worker.run_once())
    now = 10_000
    assert_true(worker.run_once())
    guard def.get_result(backend, id) is Some(stored) else {
      fail("expected the stored result")
    }
    assert_eq(stored.status, @tasks.TaskResultStatus::Successful)
  })
}

///|
async test "worker marks a row with an unknown task name failed" {
  run_db((db, _connector) => {
    let backend = @tasks.DummyBackend::new()
    let def : @tasks.Task[Json] = @tasks.Task::new(name="ghost")
    let id = db.with_transaction(tx => {
      def.enqueue(backend, tx, args=Json::object({}))
    })
    // no handler registered for "ghost"
    let worker = @tasks.Worker::new(store=backend, tasks=[])
    assert_true(worker.run_once())
    guard def.get_result(backend, id) is Some(stored) else {
      fail("expected the stored result")
    }
    assert_eq(stored.status, @tasks.TaskResultStatus::Failed)
    assert_eq(stored.errors.length(), 1)
    assert_true(stored.errors[0].exception.contains("unknown task"))
  })
}

///|
async test "args that fail to decode fail the attempt" {
  run_db((db, _connector) => {
    let backend = @tasks.DummyBackend::new()
    // producer and worker disagree on the args type — e.g. they were
    // deployed with different versions of the def. Enqueue writes a
    // Json object; the handler expects an Int and fails to decode.
    let producer : @tasks.Task[Json] = @tasks.Task::new(
      name="typed",
      max_attempts=1,
    )
    let worker_def : @tasks.Task[Int32] = @tasks.Task::new(name="typed")
    let id = db.with_transaction(tx => {
      producer.enqueue(backend, tx, args={ "wrong": "shape" })
    })
    let handler = worker_def.bind((_c, a) => Json(a))
    let worker = @tasks.Worker::new(store=backend, tasks=[handler])
    assert_true(worker.run_once())
    guard producer.get_result(backend, id) is Some(stored) else {
      fail("expected the stored result")
    }
    assert_eq(stored.status, @tasks.TaskResultStatus::Failed)
    assert_eq(stored.errors.length(), 1)
  })
}

///|
test "default backoff doubles to a cap" {
  assert_eq(@tasks.default_backoff(1), 1000)
  assert_eq(@tasks.default_backoff(2), 2000)
  assert_eq(@tasks.default_backoff(3), 4000)
  assert_eq(@tasks.default_backoff(10), 512_000)
  assert_eq(@tasks.default_backoff(11), 600_000)
  assert_eq(@tasks.default_backoff(30), 600_000)
}

///|
priv struct TaskLogHandler {
  entries : Array[@slog.Entry]
}

///|
impl @slog.Handler for TaskLogHandler with fn handle(self, entry) {
  self.entries.push(entry)
}

///|
let task_log_entries : Array[@slog.Entry] = []

///|
fn init {
  @slog.global().set_handler(TaskLogHandler::{ entries: task_log_entries, })
  @slog.global().set_level(@slog.Trace)
}

///|
async test "worker emits one log line per attempt with base fields and tags" {
  run_db((db, _connector) => {
    let backend = @tasks.DummyBackend::new()
    let def : @tasks.Task[Json] = @tasks.Task::new(
      name="tagged",
      max_attempts=2,
    )
    ignore(
      db.with_transaction(tx => def.enqueue(backend, tx, args=Json::object({}))),
    )
    let handler = def.bind((ctx, _args : Json) => {
      ctx.tag("order.id", "o42")
      if ctx.attempt == 1 {
        fail("boom")
      }
      Json::object({})
    })
    let worker = @tasks.Worker::new(
      store=backend,
      tasks=[handler],
      now=() => 1000L,
      backoff=_ => 0L,
    )
    // Filter by task name: other tests share the binary's entry array.
    let tagged = () => {
      task_log_entries.filter(e => {
        e.attrs.get("task") == Some(Json::string("tagged"))
      })
    }
    assert_true(worker.run_once())
    guard tagged().get(0) is Some(first) else {
      fail("expect a log line for the first attempt")
    }
    assert_true(first.level == @slog.Warn)
    assert_eq(first.message, "task executed")
    assert_eq(first.attrs.get("order.id"), Some(Json::string("o42")))
    assert_eq(first.attrs.get("task"), Some(Json::string("tagged")))
    assert_eq(first.attrs.get("queue_name"), Some(Json::string("default")))
    assert_eq(first.attrs.get("attempt"), Some(Json::number(1.0)))
    guard first.attrs.get("error") is Some(String(msg)) && msg.contains("boom") else {
      fail("expect the failure on the attempt line")
    }
    // second attempt succeeds at info, without error
    assert_true(worker.run_once())
    guard tagged().get(1) is Some(second) else {
      fail("expect a log line for the second attempt")
    }
    assert_true(second.level == @slog.Info)
    assert_eq(second.attrs.get("order.id"), Some(Json::string("o42")))
    assert_eq(second.attrs.get("error"), None)
  })
}

///|
async test "leases renew during execution and fence expired attempts" {
  run_db((db, _) => {
    let backend = @tasks.DummyBackend::new()
    @taskstest.check_leases(db, backend, backend)
  })
}

///|
async test "a competing claim cancels the former handler without reporting a result" {
  run_db((db, _) => {
    let mut now = 0L
    let backend = @tasks.DummyBackend::new(now=() => now)
    let task : @tasks.Task[Json] = @tasks.Task::new(name="transfer")
    let id = db.with_transaction(tx => {
      task.enqueue(backend, tx, args=Json::null())
    })
    let mut cancelled = false
    let worker = @tasks.Worker::new(
      store=backend,
      lease_duration=90,
      now=() => now,
      tasks=[
        task.bind((_ctx, args) => {
          now = 90
          ignore(backend.recover(queue_name="default", limit=1))
          ignore(
            backend.claim(
              worker_id="replacement",
              queue_name="default",
              lease_duration=90,
            ),
          )
          defer {
            cancelled = @async.is_being_cancelled()
          }
          @async.sleep(3000)
          args
        }),
      ],
    )
    assert_true(@async.with_timeout(1000, () => worker.run_once()))
    assert_true(cancelled)
    let stored = task.get_result(backend, id).unwrap()
    assert_eq(stored.status, @tasks.TaskResultStatus::Running)
    assert_eq(stored.worker_ids, [worker.id, "replacement"])
    assert_eq(stored.lease_expires_at, Some(180))
  })
}

///|
priv struct FlakyLeaseStore {
  backend : @tasks.DummyBackend
  mut calls : Int32
  stall : Bool
}

///|
impl @tasks.TaskStore for FlakyLeaseStore with fn claim(
  self,
  queue_name~,
  worker_id~,
  lease_duration~,
) {
  self.backend.claim(worker_id~, queue_name~, lease_duration~)
}

///|
impl @tasks.TaskStore for FlakyLeaseStore with fn renew(
  self,
  id~,
  attempt~,
  lease_duration~,
) {
  self.calls += 1
  if self.stall {
    @async.sleep(3000)
  }
  if self.calls == 1 {
    fail("temporarily unavailable")
  }
  self.backend.renew(id~, attempt~, lease_duration~)
}

///|
impl @tasks.TaskStore for FlakyLeaseStore with fn save(
  self,
  result,
  retry_delay?,
) {
  self.backend.save(result, retry_delay?)
}

///|
async test "a transient renewal failure retries within the same attempt" {
  run_db((db, _) => {
    let store = FlakyLeaseStore::{
      backend: @tasks.DummyBackend::new(),
      calls: 0,
      stall: false,
    }
    let task : @tasks.Task[Json] = @tasks.Task::new(name="retry")
    let id = db.with_transaction(tx => {
      task.enqueue(store.backend, tx, args=Json::null())
    })
    let mut now = 0L
    let worker = @tasks.Worker::new(store~, lease_duration=90, now=() => now, tasks=[
      task.bind((_ctx, args) => {
        now = 30
        while store.calls < 2 {
          @async.sleep(1)
        }
        args
      }),
    ])
    assert_true(@async.with_timeout(1000, () => worker.run_once()))
    let stored = task.get_result(store.backend, id).unwrap()
    assert_eq(stored.status, @tasks.TaskResultStatus::Successful)
    assert_eq(stored.attempts, 1)
  })
}

///|
async test "a stalled renewal cannot keep an expired handler alive" {
  run_db((db, _) => {
    let store = FlakyLeaseStore::{
      backend: @tasks.DummyBackend::new(),
      calls: 0,
      stall: true,
    }
    let task : @tasks.Task[Json] = @tasks.Task::new(name="stall")
    let id = db.with_transaction(tx => {
      task.enqueue(store.backend, tx, args=Json::null())
    })
    let mut cancelled = false
    let worker = @tasks.Worker::new(store~, lease_duration=150, tasks=[
      task.bind((_ctx, args) => {
        defer {
          cancelled = @async.is_being_cancelled()
        }
        @async.sleep(3000)
        args
      }),
    ])
    assert_true(@async.with_timeout(1500, () => worker.run_once()))
    assert_true(cancelled)
    assert_eq(store.calls, 1)
    let stored = task.get_result(store.backend, id).unwrap()
    assert_eq(stored.status, @tasks.TaskResultStatus::Running)
    assert_eq(stored.errors.length(), 0)
  })
}

///|
impl @tasks.TaskStore for FlakyLeaseStore with fn recover(
  self,
  queue_name~,
  limit~,
) {
  self.backend.recover(queue_name~, limit~)
}

///|
async test "task queues" {
  run_db((db, _) => {
    let backend = @tasks.DummyBackend::new()
    @taskstest.check_queues(db, backend, backend)
    @taskstest.check_concurrency(db, backend, backend)
  })
}

///|
async test "invalid queues, worker capacity and lease durations are rejected" {
  run_db((db, _) => {
    let backend = @tasks.DummyBackend::new()
    let task : @tasks.Task[Json] = @tasks.Task::new(name="t")
    try {
      let _invalid : @tasks.Task[Json] = @tasks.Task::new(
        name="t",
        queue_name="",
      )
    } catch {
      e => assert_true(e is @tasks.InvalidTask(_))
    } noraise {
      _ => fail("expected InvalidTask")
    }
    try
      ignore(
        db.with_transaction(tx => {
          task.enqueue(backend, tx, args=Json::null(), queue_name="")
        }),
      )
    catch {
      e => assert_true(e is @tasks.InvalidTask(_))
    } noraise {
      _ => fail("expected InvalidTask")
    }
    for
      (queue_name, concurrency, lease_duration) in [
        ("", 1, 100L),
        ("q", 0, 100L),
        ("q", 1, 2L),
      ] {
      try
        ignore(
          @tasks.Worker::new(
            store=backend,
            tasks=[],
            queue_name~,
            concurrency~,
            lease_duration~,
          ),
        )
      catch {
        e => assert_true(e is @tasks.InvalidTask(_))
      } noraise {
        _ => fail("expected InvalidTask")
      }
    }
  })
}

///|
async test "run recovers expired attempts while all execution slots are occupied" {
  run_db((db, _) => {
    let mut now = 0L
    let backend = @tasks.DummyBackend::new(now=() => now)
    let task : @tasks.Task[Int32] = @tasks.Task::new(
      name="recover",
      queue_name="jobs",
    )
    let abandoned = db.with_transaction(tx => task.enqueue(backend, tx, args=1))
    ignore(backend.claim(queue_name="jobs", worker_id="old", lease_duration=10))
    let busy = db.with_transaction(tx => task.enqueue(backend, tx, args=2))
    let gate = @async.Semaphore(1, initial_value=0)
    let worker = @tasks.Worker::new(store=backend, queue_name="jobs", tasks=[
      task.bind((_ctx, n) => {
        if n == 2 {
          gate.acquire()
        }
        Json(n)
      }),
    ])
    @async.with_timeout(4000, () => {
      @async.with_task_group(group => {
        let running = group.spawn(() => worker.run())
        while task.get_result(backend, busy).unwrap().status != Running {
          @async.sleep(2)
        }
        now = 10
        while task.get_result(backend, abandoned).unwrap().status != Ready {
          @async.sleep(2)
        }
        gate.release()
        while task.get_result(backend, abandoned).unwrap().status != Successful {
          @async.sleep(2)
        }
        running.cancel()
      })
    })
    let row = task.get_result(backend, abandoned).unwrap()
    assert_eq(row.attempts, 2)
    assert_eq(row.errors.length(), 1)
    assert_eq(row.worker_ids, ["old", worker.id])
  })
}
