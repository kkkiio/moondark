///|
/// Exercise renewal, recovery and attempt ownership on an empty task queue.
/// Pass the same backend for producer and store and its database for enqueue.
/// Raises on storage errors or a violated lease guarantee.
pub async fn check_leases(
  db : @database.DB,
  producer : &@tasks.DBTaskBackend,
  store : &@tasks.TaskStore,
) -> Unit {
  let task : @tasks.Task[Json] = @tasks.Task::new(name="leased", max_attempts=2)
  let enqueue = () => {
    db.with_transaction(tx => task.enqueue(producer, tx, args=Json::null()))
  }
  let id = enqueue()
  let first = store
    .claim(worker_id="w", now=100, lease_expires_at=Some(200))
    .unwrap()
  assert_true(store.renew(first, now=150, lease_expires_at=250))
  let renewed = task.get_result(producer, id).unwrap()
  assert_eq(renewed.started_at, Some(100))
  assert_eq(renewed.lease_expires_at, Some(250))
  assert_eq(renewed.attempts, 1)
  assert_true(
    store.claim(worker_id="other", now=200, lease_expires_at=Some(300)) is None,
  )
  assert_false(store.renew(first, now=250, lease_expires_at=350))
  assert_false(store.save({ ..first, status: Successful, }, now=250))
  let second = store
    .claim(worker_id="w", now=250, lease_expires_at=Some(350))
    .unwrap()
  assert_eq(second.attempts, 2)
  assert_eq(second.errors.length(), 1)
  assert_false(store.renew(first, now=260, lease_expires_at=360))
  assert_false(store.save({ ..first, status: Successful, }, now=260))
  assert_true(store.renew(second, now=260, lease_expires_at=360))
  let pending = enqueue()
  let next = store
    .claim(worker_id="other", now=360, lease_expires_at=Some(460))
    .unwrap()
  assert_eq(next.id, pending)
  let failed = task.get_result(producer, id).unwrap()
  assert_eq(failed.status, @tasks.TaskResultStatus::Failed)
  assert_eq(failed.finished_at, Some(360))
  assert_eq(failed.lease_expires_at, None)
  assert_eq(failed.attempts, 2)
  assert_eq(failed.errors.length(), 2)
  assert_true(store.save({ ..next, status: Successful, }, now=361))
  assert_false(store.renew(next, now=362, lease_expires_at=462))
  let long = enqueue()
  let duration = 3000L
  let interval = duration / 3
  let mut now = 0L
  let worker = @tasks.Worker::new(
    store~,
    now=() => now,
    lease_duration=Some(duration),
    tasks=[
      task.bind((_context, args) => {
        for tick in 1..<6 {
          now = tick.to_int64() * interval
          @async.with_timeout(10000, () => {
            while task.get_result(producer, long).unwrap().lease_expires_at !=
                  Some(now + duration) {
              @async.sleep(2)
            }
          })
          assert_true(
            store.claim(
              worker_id="competitor",
              now~,
              lease_expires_at=Some(now + duration),
            )
            is None,
          )
        }
        args
      }),
    ],
  )
  assert_true(worker.run_once())
  let completed = task.get_result(producer, long).unwrap()
  assert_eq(completed.status, @tasks.TaskResultStatus::Successful)
  assert_eq(completed.attempts, 1)
  assert_eq(completed.started_at, Some(0))
  assert_eq(completed.finished_at, Some(5 * interval))
  assert_eq(completed.lease_expires_at, None)
}
