# tasks

Transactional background task queue and worker backed by `database`.

## Quick Start

```mbt check
///|
async test {
  let email : @tasks.Task[Json] = @tasks.Task::new(
    name="send_email",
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
    let worker = @tasks.Worker::new(store=backend, tasks=[
      email.bind((_ctx, args) => Json::object({ "sent": args })),
    ])
    assert_true(worker.run_once())
    assert_true(
      email.get_result(backend, id) is Some({ status: Successful, .. }),
    )
  })
}
```

## Observability

The worker emits one canonical log line per attempt (`category="moondark.tasks"`,
message `"task executed"`) with `task.name`/`task.id`/`attempt`/`worker`/
`duration`/`outcome` — `info` on success, `warn` while retries remain,
`error` when the budget is exhausted. Task functions add their own
dimensions through `ctx.event`:

```mbt check
///|
async test {
  let def : @tasks.Task[Json] = @tasks.Task::new(name="charge")
  let handler = def.bind((ctx, _args) => {
    ctx.event.set("order.id", "o42")
    Json::object({})
  })
  ignore(handler)
}
```
