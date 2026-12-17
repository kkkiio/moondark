///|
/// Open a `SqliteTaskBackend` against a fresh per-test database in a
/// temporary directory and run `f` with the pool executor running; the
/// package's `tasks/schema.sql` (which also sets `busy_timeout` on
/// that connection) has already run.
async fn with_backend(
  f : async (@tasks.SqliteTaskBackend, @moondark_database.DB) -> Unit,
) -> Unit {
  @async.with_task_group(group => {
    let dir = @fs.tmpdir(prefix="moondark-sqlite-tasks")
    let (db, executor) = @sqlite_database.open_db("\{dir}/tasks.db")
    group.spawn_bg(no_wait=true, () => executor.run())
    db.ready()
    defer db.close()
    db.batch_execute(@fs.read_file("tasks/schema.sql").text())
    let backend = @tasks.SqliteTaskBackend::new(db)
    ignore(db.execute("DELETE FROM task_results"))
    f(backend, db)
  })
}

///|
async test "enqueue stores a ready row that get_result round-trips" {
  with_backend((backend, db) => {
    let email : @moondark_tasks.Task[Json] = @moondark_tasks.Task::new(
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
    assert_eq(stored.status, @moondark_tasks.TaskResultStatus::Ready)
    assert_eq(stored.args, Json::object({ "to": "a@b.c" }))
    assert_eq(stored.run_after, 2000)
    assert_true(stored.enqueued_at > 0)
    assert_eq(stored.started_at, None)
    assert_eq(stored.finished_at, None)
    assert_eq(stored.attempts, 0)
    assert_eq(stored.max_attempts, 3)
    assert_eq(stored.return_value, None)
    assert_eq(stored.errors, [])
    assert_eq(stored.worker_ids, [])
    assert_true(email.get_result(backend, "missing") is None)
  })
}

///|
async test "rolling back the transaction removes the task row" {
  with_backend((backend, db) => {
    let email : @moondark_tasks.Task[Json] = @moondark_tasks.Task::new(
      name="send_email",
    )
    // the task row commits atomically with the business writes
    let committed = db.with_transaction(tx => {
      email.enqueue(backend, tx, args={ "n": 1 })
    })
    assert_true(email.get_result(backend, committed) is Some(_))
    // rolling back removes the task row too — the outbox is atomic
    let mut rolled_id = ""
    try
      (
        db.with_transaction(tx => {
          rolled_id = email.enqueue(backend, tx, args={ "n": 2 })
          fail("rollback")
        }) : Unit)
    catch {
      _ => ()
    } noraise {
      _ => fail("expected the transaction to propagate the error")
    }
    assert_true(email.get_result(backend, rolled_id) is None)
  })
}

///|
async test "worker runs a claimed row to successful and persists bookkeeping" {
  with_backend((backend, db) => {
    let def : @moondark_tasks.Task[Json] = @moondark_tasks.Task::new(name="t")
    let id = db.with_transaction(tx => def.enqueue(backend, tx, args={ "x": 1 }))
    let handler = def.bind((ctx, args) => {
      Json::object({ "attempt": ctx.attempt, "got": args })
    })
    let worker = @moondark_tasks.Worker::new(store=backend, tasks=[handler])
    assert_true(worker.run_once())
    assert_true(!worker.run_once())
    guard def.get_result(backend, id) is Some(stored) else {
      fail("expected the stored result")
    }
    assert_eq(stored.status, @moondark_tasks.TaskResultStatus::Successful)
    assert_eq(
      stored.return_value,
      Some(Json::object({ "attempt": 1, "got": { "x": 1 } })),
    )
    assert_eq(stored.attempts, 1)
    assert_eq(stored.worker_ids, [worker.id])
    assert_true(stored.started_at.unwrap() >= stored.enqueued_at)
    assert_true(stored.finished_at.unwrap() >= stored.started_at.unwrap())
    assert_eq(stored.errors, [])
  })
}

///|
async test "task store leases" {
  with_backend((backend, db) => @taskstest.check_leases(db, backend, backend))
}

///|
async test "task store queues" {
  with_backend((backend, db) => {
    @taskstest.check_queues(db, backend, backend)
    @taskstest.check_concurrency(db, backend, backend)
  })
}
