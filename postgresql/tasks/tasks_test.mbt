///|
/// Apply the package's `tasks/schema.sql` on a pooled connection.
async fn apply_schema(db : @moondark_database.DB) -> Unit {
  db.batch_execute(@fs.read_file("tasks/schema.sql").text())
}

///|
/// Start a throwaway postgres container, open a `DB` against it, apply
/// the package's schema and run `f` with the pool executor running.
/// Both the pool and the container are cleaned up when `f` returns.
async fn run_db(
  f : async (@moondark_database.DB) -> Unit,
  max_open~ : Int32 = 10,
) -> Unit {
  let pg = @postgres.run()
  defer @async.protect_from_cancel(() => pg.cleanup())
  let dsn = pg.connection_string(ssl_mode="disable")
  @async.with_task_group(group => {
    let (db, executor) = @postgresql_database.open_db(dsn, max_open~)
    group.spawn_bg(no_wait=true, () => executor.run())
    db.ready()
    defer db.close()
    apply_schema(db)
    f(db)
  })
}

///|
async test "enqueue stores a ready result and get_result reads it back" {
  run_db(db => {
    let backend = @tasks.PostgresTaskBackend::new(db)
    // applying the schema is idempotent
    apply_schema(db)
    let email : @moondark_tasks.Task[Json] = @moondark_tasks.Task::new(
      name="send_email",
      max_attempts=3,
    )
    let id = db.with_transaction(tx => {
      email.enqueue(backend, tx, args={ "to": "a@b.c" }, run_after=9_000)
    })
    guard email.get_result(backend, id) is Some(stored) else {
      fail("expected a stored result")
    }
    assert_eq(stored.id, id)
    assert_eq(stored.task_name, "send_email")
    assert_eq(stored.status, @moondark_tasks.TaskResultStatus::Ready)
    assert_eq(stored.args, Json::object({ "to": "a@b.c" }))
    assert_eq(stored.run_after, 9_000)
    assert_true(stored.enqueued_at > 0)
    assert_eq(stored.started_at, None)
    assert_eq(stored.finished_at, None)
    assert_eq(stored.attempts, 0)
    assert_eq(stored.max_attempts, 3)
    assert_eq(stored.return_value, None)
    assert_true(stored.errors.is_empty())
    assert_true(stored.worker_ids.is_empty())
    assert_true(email.get_result(backend, "missing") is None)
  })
}

///|
async test "enqueue commits and rolls back with the transaction" {
  run_db(db => {
    let backend = @tasks.PostgresTaskBackend::new(db)
    let def : @moondark_tasks.Task[Json] = @moondark_tasks.Task::new(name="t")
    // committed: the task row is visible once with_transaction returns
    let committed = db.with_transaction(tx => {
      def.enqueue(backend, tx, args={ "k": 1 })
    })
    guard def.get_result(backend, committed) is Some(stored) else {
      fail("expected the committed task row")
    }
    assert_eq(stored.status, @moondark_tasks.TaskResultStatus::Ready)
    // rolled back: the outbox row disappears with the business writes
    let mut rolled_back = ""
    try
      (
        db.with_transaction(tx => {
          rolled_back = def.enqueue(backend, tx, args={ "k": 2 })
          fail("rollback")
        }) : Unit)
    catch {
      _ => ()
    } noraise {
      _ => fail("expected the transaction to propagate the error")
    }
    assert_true(def.get_result(backend, rolled_back) is None)
  })
}

///|
async test "worker runs a claimed task and persists the return value" {
  run_db(db => {
    let backend = @tasks.PostgresTaskBackend::new(db)
    let def : @moondark_tasks.Task[Json] = @moondark_tasks.Task::new(
      name="echo",
    )
    let id = db.with_transaction(tx => {
      def.enqueue(backend, tx, args={ "n": 21 })
    })
    let handler = def.bind((_c, a) => a)
    let worker = @moondark_tasks.Worker::new(
      store=backend,
      tasks=[handler],
      id="worker-1",
    )
    assert_true(worker.run_once())
    // the queue is drained
    assert_true(!worker.run_once())
    guard def.get_result(backend, id) is Some(stored) else {
      fail("expected a stored result")
    }
    assert_eq(stored.status, @moondark_tasks.TaskResultStatus::Successful)
    assert_eq(stored.return_value, Some(Json::object({ "n": 21 })))
    assert_eq(stored.attempts, 1)
    assert_true(stored.started_at.unwrap() >= stored.enqueued_at)
    assert_true(stored.finished_at.unwrap() >= stored.started_at.unwrap())
    assert_eq(stored.worker_ids, ["worker-1"])
    assert_eq(stored.errors.length(), 0)
  })
}

///|
async test "task store leases" {
  run_db(db => {
    let backend = @tasks.PostgresTaskBackend::new(db)
    @taskstest.check_leases(db, backend, backend)
  })
}

///|
async test "task store queues" {
  run_db(db => {
    let backend = @tasks.PostgresTaskBackend::new(db)
    @taskstest.check_queues(db, backend, backend)
    @taskstest.check_concurrency(db, backend, backend)
  })
}

///|
async test "lease ownership is checked after waiting for a row lock" {
  run_db(db => {
    let backend = @tasks.PostgresTaskBackend::new(db)
    let task : @moondark_tasks.Task[Json] = @moondark_tasks.Task::new(
      name="locked",
    )
    let id = db.with_transaction(tx => {
      task.enqueue(backend, tx, args=Json::null())
    })
    let row = backend
      .claim(queue_name="default", worker_id="w", lease_duration=300)
      .unwrap()
    @async.with_task_group(group => {
      db.with_transaction(tx => {
        ignore(
          tx.query_one("SELECT id FROM task_results WHERE id = $1 FOR UPDATE", params=[
            id,
          ]),
        )
        group.spawn_bg(() => {
          assert_false(backend.renew(id~, attempt=1, lease_duration=5000))
        })
        group.spawn_bg(() => {
          assert_false(backend.save({ ..row, status: Successful, }))
        })
        @async.sleep(450)
      })
    })
    assert_eq(backend.recover(queue_name="default", limit=1), 1)
  })
}
