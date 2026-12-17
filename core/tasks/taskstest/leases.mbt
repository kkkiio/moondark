///|
/// Exercise bounded recovery, renewal and stale writes against an empty, real-time store.
pub async fn check_leases(
  db : @database.DB,
  producer : &@tasks.DBTaskBackend,
  store : &@tasks.TaskStore,
) -> Unit {
  let task : @tasks.Task[Json] = @tasks.Task::new(
    name="leased",
    queue_name="jobs",
    max_attempts=2,
  )
  let enqueue = () => {
    db.with_transaction(tx => task.enqueue(producer, tx, args=Json::null()))
  }
  let claim = () => {
    store.claim(queue_name="jobs", worker_id="w", lease_duration=40)
  }
  let id = enqueue()
  let first = claim().unwrap()
  assert_eq(first.attempts, 1)
  @async.sleep(60)
  assert_false(store.renew(id~, attempt=1, lease_duration=5000))
  assert_false(store.save({ ..first, status: Successful, }))
  assert_eq(store.recover(queue_name="other", limit=10), 0)
  assert_true(claim() is None)
  assert_eq(store.recover(queue_name="jobs", limit=1), 1)
  let ready = task.get_result(producer, id).unwrap()
  assert_eq(ready.status, @tasks.TaskResultStatus::Ready)
  assert_eq(ready.started_at, None)
  assert_eq(ready.lease_expires_at, None)
  assert_eq(ready.errors.length(), 1)
  let second = claim().unwrap()
  assert_eq(second.attempts, 2)
  assert_eq(second.worker_ids, ["w", "w"])
  assert_false(store.renew(id~, attempt=1, lease_duration=5000))
  assert_false(store.save({ ..first, status: Successful, }))
  let pending = enqueue()
  let old = claim().unwrap()
  @async.sleep(60)
  assert_eq(store.recover(queue_name="jobs", limit=1), 1)
  assert_eq(store.recover(queue_name="jobs", limit=10), 1)
  assert_eq(store.recover(queue_name="jobs", limit=10), 0)
  let failed = task.get_result(producer, id).unwrap()
  assert_eq(failed.status, @tasks.TaskResultStatus::Failed)
  assert_true(failed.finished_at is Some(_))
  assert_eq(failed.lease_expires_at, None)
  assert_eq(failed.attempts, 2)
  assert_eq(failed.errors.length(), 2)
  let live = store
    .claim(queue_name="jobs", worker_id="new", lease_duration=5000)
    .unwrap()
  assert_eq(live.id, pending)
  assert_false(store.save({ ..old, status: Failed, }))
  assert_true(store.renew(id=pending, attempt=2, lease_duration=10000))
  assert_true(store.renew(id=pending, attempt=2, lease_duration=100))
  let renewed = task.get_result(producer, pending).unwrap()
  assert_true(
    renewed.lease_expires_at.unwrap() > live.lease_expires_at.unwrap(),
  )
  assert_eq(renewed.started_at, live.started_at)
  assert_true(store.save({ ..live, status: Successful, }))
  assert_false(store.save({ ..old, status: Failed, }))
  assert_false(store.renew(id=pending, attempt=2, lease_duration=5000))
  let long = enqueue()
  let worker = @tasks.Worker::new(
    store~,
    queue_name="jobs",
    lease_duration=600,
    tasks=[
      task.bind((_ctx, args) => {
        @async.sleep(850)
        assert_eq(store.recover(queue_name="jobs", limit=10), 0)
        assert_true(claim() is None)
        args
      }),
    ],
  )
  assert_true(worker.run_once())
  let completed = task.get_result(producer, long).unwrap()
  assert_eq(completed.status, @tasks.TaskResultStatus::Successful)
  assert_eq(completed.attempts, 1)
  assert_eq(completed.lease_expires_at, None)
}
