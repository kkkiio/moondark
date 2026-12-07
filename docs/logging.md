# MoonDark 日志实践

## 核心原则

### 下层 wrap，上层 log

request–response 链路上，下层代码**不打印日志**：catch 到错误时，要么把原因
wrap 进 suberror 变体的 `Error` 载荷继续向上抛（如 `BadConn(e)`、
`ApplyFailed(name~, e)`），要么收窄 catch 只兜"预期的业务错误"。日志统一在
**边界**写：

- **HTTP 边界**：`core/logging` 的 middleware（第一个注册，`next() catch`
  后 `error` + `raise`），覆盖 handler 及所有下游 middleware 的 raise。
- **翻译边界**：把内部错误翻译成用户文案/HTTP 状态码的 catch 点
  （`SocialFlow::callback_handler`、csrf `deny_handler`、presigned 路由）。
- **后台边界**：Worker、连接池等无请求上下文的长循环，在"容错 or 死亡"
  的决策点记录。

catch 收窄到业务预期错误：基础设施故障应该表现为 500 + 日志，而不是被
catch-all 翻译成误导性的 4xx。包装错误必须携带 `Error` cause 载荷，
不只是文案。

### 级别与 category

告警卫生：`error` = 需要人工介入；能自愈的异常最高 `warn`。

| 级别 | 用于 |
|---|---|
| `error` | 请求 500（raise 或显式回 5xx）、翻译层收到的内部错误、worker store 持续不可用、后台任务真正死亡 |
| `warn` | 业务预期或瞬时失败：OAuth 握手失败、CSRF 拒绝、签名伪造/损坏、BadConn 重试、worker store 单次失败、bcrypt hash 损坏、迁移 records 写入失败 |
| `debug` | 正常竞争与过期：session 并发登出、presign token 过期/格式坏、清理类 close/rollback 失败 |
| `info` | 显著状态变化：worker 从持续故障恢复、启动摘要 |

启动期配置错误应该抛出错误，而不是打一条日志然后带着坏配置继续跑。

category 用模块路径：`moondark.auth`、`moondark.sessions`、`moondark.tasks`、
`moondark.database` 等。噪音控制靠 level + category 过滤
（`MOON_SLOG='warn,moondark.database=debug'`），不在代码里加开关。

## 写法

`KKKIIO/slog` 的 eager emit API——message 是一等参数，其余字段进 `attrs`：

```moonbit
@slog.warn("task execution failed", category="moondark.tasks", attrs=(
  { "error": e.to_string(), "task": task_name } : Json,
))
```

条件字段（有时存在有时不存在）先 build `Map[String, Json]` 再
`Json::object(attrs)` 一次 emit。

attrs 在级别关闭时**仍会构造**（eager 的代价）。真正高频的调用点用
`Emitter` 守卫——level/category 只写一次，`None` 时右侧不求值：

```moonbit
if @slog.emitter(@slog.Debug, category="moondark.database") is Some(em) {
  em.log("query plan", attrs=expensive_attrs())
}
```

## 错误在日志中的表示

attrs 的值类型是 `Json`，而 `Error` 不实现 `ToJson`、也没有 `cause()`
访问器，日志里只有 **`e.to_string()`** 一条路。编译器内建规则：

- 错误类型**实现了 `Show`** → 分派到该 `Show`（载荷按 Show 语义打印）；
- **没有 `Show`** → 退化成全限定构造子名 `pkg.Type.Variant`，**载荷不打印**。

推论：

- 想让错误"打得出来"就必须给错误类型手写 `impl Show`（配
  `pub extend X with Show::{to_string, output}`）；
- `derive(Debug)` **不能**替代：`Debug` 会原样输出载荷，
  `OAuthError` 的 provider 响应体（可能含 access/refresh token）会直接
  进日志。本仓库错误类型按输出安全手写 `Show`——变体 + upstream
  status + cause 保留，raw body 一律省略；
- `BadConn(e)`、`ApplyFailed(name~, e)` 这类 cause 包装器的 `Show`
  递归内层，错误链可打印。

等 MoonBit 官方提供 error cause 访问器后再升级为结构化链。
