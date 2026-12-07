///|
/// A wide-event accumulator: attributes collected during one unit of
/// work (an HTTP request, a task execution) and emitted as a single
/// dense log entry when the unit of work ends — Stripe's canonical
/// log line. Create one at the boundary, hand it to the code doing
/// the work, and let it `set` dimensions as they become known.
pub struct WideEvent {
  attrs : Map[String, Json]
}

///|
pub fn WideEvent::new() -> WideEvent {
  WideEvent::{ attrs: Map([], capacity=16), }
}

///|
/// Set dimension `key` to `value`, overwriting any previous value.
pub fn[T : ToJson] WideEvent::set(
  self : WideEvent,
  key : String,
  value : T,
) -> Unit {
  self.attrs[key] = value.to_json()
}

///|
/// Mark the event as errored: `error=true` plus the exception message
/// under `exception.message`. MoonBit errors expose no type or cause
/// accessors yet, so `e.to_string()` is all there is to record.
pub fn WideEvent::error(self : WideEvent, e : Error) -> Unit {
  self.set("error", true)
  self.set("exception.message", e.to_string())
}

///|
/// Read a dimension back — mostly for the boundary merging its own
/// fields without clobbering unrelated ones.
pub fn WideEvent::get(self : WideEvent, key : String) -> Json? {
  self.attrs.get(key)
}

///|
/// The collected dimensions as a JSON object, ready for `attrs=`.
pub fn WideEvent::to_json(self : WideEvent) -> Json {
  Json::object(self.attrs)
}
