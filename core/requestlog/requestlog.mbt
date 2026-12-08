///|
extenum @moonback.TypedBox += {
  RequestTags(Map[String, Json])
}

///|
let tags_key : @moonback.TypedKey[Map[String, Json]] = TypedKey(
  box=id => RequestTags(id),
  unbox=err => {
    match err {
      RequestTags(t) => Some(t)
      _ => None
    }
  },
)

///|
/// Attach dimension `key` to the current request, drained onto the
/// canonical log line `middleware` emits when the request ends — e.g.
/// `tag(req, "user.id", user_id)`. Base fields (`http.*`, `url.*`)
/// win key collisions. Without `middleware` installed dimensions are
/// never drained.
pub fn[T : ToJson] tag(
  req : @moonback.Request,
  key : String,
  value : T,
) -> Unit {
  let tags = match req.ctx.get_userdata(tags_key) {
    Some(t) => t
    None => {
      let t : Map[String, Json] = Map([])
      req.ctx.set_userdata(tags_key, t)
      t
    }
  }
  tags[key] = value.to_json()
}

///|
/// Query-string logging policy for `middleware`: presign tokens, OAuth
/// `code`/`state` and other credentials routinely travel in `?query`,
/// so values are redacted Rails-`filter_parameters`-style by default.
#derive(Debug)
pub(all) enum QueryLog {
  /// Log `url.query` with `redact` matches replaced by `[FILTERED]`
  /// (case-insensitive substring match on the parameter name).
  Full(redact~ : Array[String])
  /// Omit the query string entirely.
  None
}

///|
pub extend QueryLog with Debug::{to_repr}

///|
/// Default denylist for `QueryLog::Full` — credentials and single-use
/// tokens that must never reach a log backend.
pub let default_query_redact : Array[String] = [
  "password", "token", "secret", "signature", "sig", "key", "code", "state", "credential",
  "authorization",
]

///|
/// Access-log + error-log middleware emitting one canonical log line
/// per request: OTel HTTP semconv base fields plus dimensions handlers
/// attached with `tag`. Register **first** (outermost) so it also
/// catches errors raised downstream.
///
/// Success logs at `info`; a completed 5xx or a raised error logs at
/// `error` — raises are re-raised so moonback still answers 500, and
/// `status_code` 0 means the handler never started a response.
///
/// - `category`: log category, default `moondark.http`
/// - `query`: query-string redaction policy, default `Full` with
///   `default_query_redact`
/// - `path_redact`: prefixes whose final path segment logs as
///   `[FILTERED]` (presign capability tokens), default `/_files`;
///   keep in sync with `Presigner`'s `url_prefix`
///
/// `moonback` exposes no route template, so `url.path` is the concrete
/// path — beware cardinality on id-bearing routes.
pub fn middleware(
  category~ : String = "moondark.http",
  query~ : QueryLog = Full(redact=default_query_redact),
  path_redact~ : Array[String] = ["/_files"],
) -> @moonback.Middleware {
  @moonback.Middleware(next => {
    (req, res) => {
      let start = @env.now()
      let mut status = 0
      let outcome : Result[Unit, Error] = Ok(
        next(req, (code, headers) => {
          status = code
          res.respond(status=code, headers~)
        }),
      ) catch {
        e => Err(e)
      }
      let duration = (@env.now() - start).reinterpret_as_int64().to_double() /
        1000.0
      let build_attrs = (error : String?) => {
        let attrs = match req.ctx.get_userdata(tags_key) {
          Some(t) => t
          None => Map([])
        }
        attrs["http.request.method"] = Json(method_name(req.meth))
        attrs["url.path"] = Json(redact_path(req.path, path_redact[:]))
        attrs["http.response.status_code"] = Json(status)
        attrs["http.server.request.duration"] = Json(duration)
        match query {
          Full(redact~) =>
            if req.search is Some(search) && !search.is_empty() {
              attrs["url.query"] = Json(redact_query(req.query(), redact[:]))
            }
          None => ()
        }
        if req.ip() is Some(ip) {
          attrs["client.address"] = Json(ip.to_owned())
        }
        if req.headers.get("user-agent") is Some(ua) {
          attrs["user_agent.original"] = Json(ua.to_owned())
        }
        if error is Some(e) {
          attrs["error"] = Json(e)
        }
        Json::object(attrs)
      }
      match outcome {
        Err(e) => {
          @slog.error(
            "http request",
            category~,
            attrs=build_attrs(Some(e.to_string())),
          )
          raise e
        }
        Ok(_) =>
          if status >= 500 {
            @slog.error("http request", category~, attrs=build_attrs(None))
          } else {
            @slog.info("http request", category~, attrs=build_attrs(None))
          }
      }
    }
  })
}

///|
fn method_name(meth : @http.RequestMethod) -> String {
  match meth {
    Get => "GET"
    Head => "HEAD"
    Post => "POST"
    Put => "PUT"
    Delete => "DELETE"
    Connect => "CONNECT"
    Options => "OPTIONS"
    Trace => "TRACE"
    Patch => "PATCH"
  }
}

///|
/// Paths starting with `prefix/` carry a capability token as their
/// final segment (presigned file URLs) — mask only that segment so
/// the operation (`put`/`get`) stays visible.
fn redact_path(path : StringView, prefixes : ArrayView[String]) -> String {
  for p in prefixes {
    if path.has_prefix("\{p}/") && path.rev_find("/") is Some(i) {
      return "\{path[:i]}/[FILTERED]"
    }
  }
  path.to_owned()
}

///|
/// Rebuild `k=v&...` from the **decoded** pairs: matching against
/// decoded keys keeps `%63ode=abc` from slipping `code` past the
/// denylist. Log-only rendering — decoded values may contain `&`.
fn redact_query(
  params : @moonback.QueryParams,
  deny : ArrayView[String],
) -> String {
  let out = StringBuilder()
  let mut first = true
  for pair in params.iter() {
    let (key, value) = pair
    if !first {
      out.write_char('&')
    }
    first = false
    out.write_string(key)
    out.write_char('=')
    let key_lower = key.to_lower()
    let redacted = deny.iter().any(d => key_lower.contains(d.to_lower()))
    out.write_string(if redacted { "[FILTERED]" } else { value })
  }
  out.to_string()
}
