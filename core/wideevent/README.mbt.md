# wideevent

Wide-event accumulator for canonical log lines: one dense event per unit of work instead of scattered log lines.

## Quick Start

```mbt check
///|
test {
  let ev = @wideevent.WideEvent::new()
  ev.set("user.id", "u42")
  ev.set("cart.total", 9900)
  // at the end of the unit of work, emit once:
  @slog.info("http request", attrs=ev.to_json())
}
```
