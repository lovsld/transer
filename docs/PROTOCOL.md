# NotchDrop JSON-lines protocol

Swift shell ⇄ Python engine over subprocess stdio. One JSON object per line, UTF-8, `\n` terminated.

## Swift → engine

| kind | fields | meaning |
|---|---|---|
| `ping` | `id` | liveness probe |
| `convert` | `id`, `target`, `options` | convert `target` (path or URL) per `options` |
| `cancel` | `id` | stop the task with this `id`; see Rules |

## engine → Swift

| kind | fields | meaning |
|---|---|---|
| `pong` | `id` | ping reply |
| `result` | `id`, `text` | conversion succeeded; `text` is the markdown body |
| `progress` | `id`, `frac` | 0..1 overall progress hint (optional, any number of them) |
| `usage` | `id`, `capability`, `model`, `calls`, `tokens` | model spend inside a converter; one per capability, any number |
| `error` | `id`, `reason` | human-readable failure reason; no retry |
| `cancelled` | `id` | the task was cancelled; no `text`, no `reason` |

## Rules

- **Message order for one task:** `progress*` → `usage*` → exactly one of `result` / `error` / `cancelled`. Usage always precedes the end message, so a task that fails or is cancelled still costs what it spent.
- **Concurrency:** the engine runs tasks on a thread pool, so several `convert`s may be in flight at once and their lines interleave. Correlate every message by `id`; never assume the reply to the last `convert` you sent.
- **`cancel`:** sets an event the workers check between steps. It is registered when the `convert` arrives, so a cancel that lands before the pool picks the task up is not lost — the task reports `cancelled` without doing any work. A `cancel` for an unknown or already-finished `id` is ignored.
- `Cancelled` is not a failure: it must not be reported as an `error`, and converters must not catch it as a `ConverterError`.
- `stderr` is logged to `~/Library/Logs/NotchDrop/engine.log`; **never** log API keys or file bodies there.
- Engine runs from `engine/.venv` (python ≥ 3.10); `NOTCH_ENGINE_DIR` env overrides the location; inside the bundle it is `Contents/Resources/engine`.