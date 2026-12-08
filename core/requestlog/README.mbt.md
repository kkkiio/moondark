# moondark/requestlog

Per-request logging middleware: access log with OTel fields plus error capture, one canonical log line per request.

## Quick Start

```mbt check
///|
/// Register first (outermost) so it also catches errors raised by
/// downstream middlewares.
pub fn logging_middleware() -> @moonback.Middleware {
  @requestlog.middleware()
}
```

```mbt nocheck
ctx.add_middleware(@requestlog.middleware())
```

Every request produces a single canonical log line: besides the base fields, dimensions attached with `tag` during the handler land on the same entry —

```mbt check
///|
pub fn handler(req : @moonback.Request) -> Unit {
  @requestlog.tag(req, "user.id", "u42")
}
```

- successful requests log one `info` entry with `http.request.method`,
  `url.path`, `http.response.status_code`, `http.server.request.duration`,
  `client.address`, `user_agent.original`;
- a raised handler error logs one `error` entry (with an `error` field)
  and re-raises, so moonback still answers 500;
- sensitive `?query` parameters (`token`/`code`/`state` etc.) are redacted
  to `[FILTERED]` by default (`QueryLog::Full`); `QueryLog::None` omits
  the query string entirely.

Output goes through the `KKKIIO/slog` global logger — configure `MOON_SLOG` or `set_handler`/`set_level` in main. Conventions live in `docs/logging.md`.
