///|
/// Check routing, scheduling, concurrent claims and retry bookkeeping in an empty queue.
pub async fn check_queues(
  db : @database.DB,
  producer : &@tasks.DBTaskBackend,
  store : &@tasks.TaskStore,
) -> Unit {
  let task : @tasks.Task[Json] = @tasks.Task::new(
    name="test",
    queue_name="normal",
    max_attempts=2,
  )
  let (later, first, high, future) = db.with_transaction(tx => {
    let later = task.enqueue(producer, tx, args=1, run_after=20)
    let first = task.enqueue(producer, tx, args=2, run_after=10)
    let high = task.enqueue(producer, tx, args=3, queue_name="high")
    let future = task.enqueue(producer, tx, args=4, run_after=9_000_000_000_000)
    (later, first, high, future)
  })
  let row = task.get_result(producer, high).unwrap()
  assert_eq(row.queue_name, "high")
  assert_eq(row.run_after, row.enqueued_at)
  let worker = @tasks.Worker::new(store~, queue_name="normal", tasks=[
    task.bind((_ctx, args) => args),
  ])
  assert_true(worker.run_once())
  assert_eq(
    task.get_result(producer, first).unwrap().status,
    @tasks.TaskResultStatus::Successful,
  )
  assert_eq(
    task.get_result(producer, later).unwrap().status,
    @tasks.TaskResultStatus::Ready,
  )
  assert_true(worker.run_once())
  assert_false(worker.run_once())
  assert_eq(task.get_result(producer, future).unwrap().attempts, 0)
  let retry = @tasks.Worker::new(store~, queue_name="high", backoff=_ => 300, tasks=[
    task.bind((_ctx, _) => fail("boom")),
  ])
  assert_true(retry.run_once())
  let delayed = task.get_result(producer, high).unwrap()
  assert_eq(delayed.queue_name, "high")
  assert_eq(delayed.status, @tasks.TaskResultStatus::Ready)
  assert_eq(delayed.started_at, None)
  assert_true(delayed.run_after >= row.enqueued_at + 300)
  assert_false(retry.run_once())
  @async.sleep(320)
  assert_true(retry.run_once())
  let failed = task.get_result(producer, high).unwrap()
  assert_eq(failed.status, @tasks.TaskResultStatus::Failed)
  assert_eq(failed.attempts, 2)
  assert_eq(failed.errors.length(), 2)
  assert_true(failed.finished_at.unwrap() >= delayed.run_after)
  db.with_transaction(tx => {
    for i in 0..<2 {
      ignore(task.enqueue(producer, tx, args=Json(i)))
    }
  })
  let claim = () => {
    store.claim(queue_name="normal", worker_id="w", lease_duration=5000)
  }
  let results = @async.all([claim, claim, claim], max_concurrent=3)
  let ids = []
  for r in results {
    if r is Some(row) {
      ids.push(row.id)
    }
  }
  assert_eq(ids.length(), 2)
  assert_true(ids[0] != ids[1])
}
