# NotchDrop JSON-lines protocol

Swift shell ⇄ Python engine over subprocess stdio. One JSON object per line, UTF-8, `\n` terminated.

## Swift → engine

| kind | fields | meaning |
|---|---|---|
| `ping` | `id` | liveness probe |
| `convert` | `id`, `target`, `options` | convert `target` (path or URL) per `options` |

## engine → Swift

| kind | fields | meaning |
|---|---|---|
| `pong` | `id` | ping reply |
| `result` | `id`, `text` | conversion succeeded; `text` is the markdown body |
| `progress` | `id`, `frac` | 0..1 overall progress hint (optional) |
| `error` | `id`, `reason` | human-readable failure reason; no retry |

## Rules

- Serial queue: Swift sends one `convert` at a time; engine answers fully before the next.
- `stderr` is logged to `~/Library/Logs/NotchDrop/engine.log`; **never** log API keys or file bodies there.
- Engine runs from `engine/.venv` (python ≥ 3.10); `NOTCH_ENGINE_DIR` env overrides the location; inside the bundle it is `Contents/Resources/engine`.