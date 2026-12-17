///|
/// Exercise concurrent consumption, cancellation and the shared run_once limit.
pub async fn check_concurrency(
  db : @database.DB,
  producer : &@tasks.DBTaskBackend,
  store : &@tasks.TaskStore,
) -> Unit {
  let task : @tasks.Task[Int32] = @tasks.Task::new(
    name="parallel",
    queue_name="parallel",
  )
  let ids = db.with_transaction(tx => {
    let ids = []
    for i in 0..<4 {
      ids.push(task.enqueue(producer, tx, args=i, run_after=i.to_int64()))
    }
    ids
  })
  let gate = @async.Semaphore(1, initial_value=0)
  let started = @async.Semaphore(4, initial_value=0)
  let mut active = 0
  let mut peak = 0
  let mut cancelled = 0
  let mut now = 1000L
  let handler = task.bind((_ctx, n) => {
    active += 1
    if active > peak {
      peak = active
    }
    defer {
      active -= 1
      if @async.is_being_cancelled() {
        cancelled += 1
      }
    }
    started.release()
    gate.acquire()
    Json(n)
  })
  let worker = @tasks.Worker::new(
    store~,
    queue_name="parallel",
    tasks=[handler],
    concurrency=2,
    poll_interval=5,
    now=() => now,
    unhealthy_after=50,
  )
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      let running = group.spawn(() => worker.run())
      started.acquire()
      started.acquire()
      now += 100
      assert_true(worker.is_healthy())
      assert_eq(task.get_result(producer, ids[2]).unwrap().attempts, 0)
      gate.release()
      started.acquire()
      assert_eq(active, 2)
      assert_eq(task.get_result(producer, ids[2]).unwrap().attempts, 1)
      let once = group.spawn(() => worker.run_once())
      @async.sleep(20)
      assert_eq(task.get_result(producer, ids[3]).unwrap().attempts, 0)
      once.cancel()
      running.cancel()
    })
  })
  assert_eq(peak, 2)
  assert_eq(cancelled, 2)
  assert_eq(active, 0)
  now += 100
  assert_false(worker.is_healthy())
  let mut succeeded = 0
  let mut pending = 0
  for i in 0..<3 {
    let row = task.get_result(producer, ids[i]).unwrap()
    match row.status {
      Successful => succeeded += 1
      Running => pending += 1
      _ => fail("unexpected state after cancellation")
    }
  }
  assert_eq(succeeded, 1)
  assert_eq(pending, 2)
  gate.release()
  assert_true(@async.with_timeout(2000, () => worker.run_once()))
  assert_true(worker.is_healthy())
  assert_eq(
    task.get_result(producer, ids[3]).unwrap().status,
    @tasks.TaskResultStatus::Successful,
  )
}
