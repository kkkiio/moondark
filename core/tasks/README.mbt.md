# tasks

Transactional background task queue and worker backed by `database`.

## Quick Start

```mbt check
///|
async test {
  let email : @tasks.Task[Json] = @tasks.Task::new(
    name="send_email",
    queue_name="mail",
    max_attempts=3,
  )
  let backend = @tasks.DummyBackend::new()
  let (db, executor) = @databasetest.FakeConnector::new().open_db()
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => executor.run())
    db.ready()
    // Enqueue inside the caller's database transaction
    let id = db.with_transaction(tx => {
      email.enqueue(backend, tx, args={ "to": "user@example.com" })
    })
    let worker = @tasks.Worker::new(
      store=backend,
      queue_name="mail",
      concurrency=4,
      tasks=[email.bind((_ctx, args) => Json::object({ "sent": args }))],
    )
    assert_true(worker.run_once())
    assert_true(
      email.get_result(backend, id) is Some({ status: Successful, .. }),
    )
  })
}
```

## Queues and concurrency

Use `worker.run()` for continuous processing. The example worker runs up to four tasks concurrently from `mail`. Each worker consumes one queue and should register all task types routed to it. The defaults are queue `"default"` and concurrency `1`.

Pass `queue_name="urgent"` to `email.enqueue` to route one message to a separate worker. Retries stay on that queue. Tasks are picked by earliest `run_after`, which defaults to the enqueue time and advances on retry.

## Worker leases

Workers renew each running task automatically. The default five-minute lease renews every 100 seconds. Set `lease_duration=60_000` on `Worker::new` for a one-minute lease with 20-second renewals. A task can run for as many renewals as it needs.

When a worker loses its lease, MoonDark requests cancellation. Another worker can recover the expired task during periodic recovery, or mark it failed if the retry budget is exhausted. Use the task ID as an idempotency key for external writes that could be repeated after a crash.

## Observability

The worker emits one log line per attempt (`category="moondark.tasks"`,
message `"task executed"`) with `queue_name`/`task`/`attempt`/`worker`/`duration` —
`info` on success, `warn` while retries remain, `error` when the budget
is exhausted. Task functions attach their own dimensions with `ctx.tag`:

```mbt check
///|
async test {
  let def : @tasks.Task[Json] = @tasks.Task::new(name="charge")
  let handler = def.bind((ctx, _args) => {
    ctx.tag("order.id", "o42")
    Json::object({})
  })
  ignore(handler)
}
```
