# moondark_postgresql/tasks

PostgreSQL backend for `KKKIIO/moondark/tasks`, storing enqueued tasks and execution results in a PostgreSQL table.

## Quick Start

Apply [`schema.sql`](./schema.sql) to create the `task_results` table and indexes, then enqueue tasks and run a worker:

```mbt nocheck
///|
async test {
  @async.with_task_group(group => {
    let (db, executor) = @postgresql_database.open_db(
      "postgres://user:pass@localhost:5432/app?sslmode=disable",
    )
    group.spawn_bg(no_wait=true, () => executor.run())
    db.ready()
    defer db.close()

    let backend = @postgresql_tasks.PostgresTaskBackend::new(db)
    let email : @moondark_tasks.Task[Json] = @moondark_tasks.Task::new(
      name="send_email",
      queue_name="mail",
    )
    let _id = db.with_transaction(tx => {
      email.enqueue(backend, tx, args={ "to": "user@example.com" })
    })

    let worker = @moondark_tasks.Worker::new(
      store=backend,
      queue_name="mail",
      tasks=[email.bind((_ctx, args) => args)],
      concurrency=4,
    )
    worker.run()
  })
}
```

## Upgrading an existing queue

Stop producers and workers before applying [upgrade.sql](./upgrade.sql) once to the previous schema. Existing tasks move to the `default` queue. Interrupted tasks without a lease become eligible for recovery. Adapt the table and index names if you use a custom table.
