# lazygram feature comparison (Ruby target)

The Ruby launcher supports ordinary Ruby bots and shortest-syntax source stored in `.rb` files. It detects source syntax, loads the runtime, and starts the bot without a user-authored import or startup call. This guide records the supported behavior and implementation boundaries.

## Implemented and verified shortest-syntax behavior

- Exact slash-command routes, `text`, Telegram event names, and exact event payload filters.
- Quoted/multiline replies, escaped strings, recursively delimited JSON values, booleans/numbers/bare atoms, supported placeholders, and local-file `file(...)` references.
- In normal shortest-syntax auto-start, route aliases, API positional fields, requiredness, and available primitive types are derived from the fetched in-memory upstream `api.min.json`; a bounded native Ruby catalog remains only as a deterministic offline/library fallback. Schema data is not written to disk.
- Callback/inline query answer forms, media caption ordering, typed-media sequences, polls, albums, inline-keyboard `/send` and direct quoted replies, modifiers, and reply/forward/copy shortcuts.
- Native Ruby callback/library entrypoints, automatic CLI startup, `before_update` policy gates, nested update-field placeholders (for example `{message.from.id}`), Telegram polling/webhook mode, TOML configuration, TLS options, durable update queue, retries/dead-letter handling, polling-offset persistence, webhook update-ID high-water persistence, graceful stop, and basic health/readiness/metrics endpoints.
- Native Ruby policy stages (`transform_update`, `use`/`middleware`, `authorize`, and `rate_limit`), fail-closed `ACL` and durable `AuditLog`, expiring process-safe `Lease` ownership for polling, dead-letter inspection/replay, and `HotReloader`/`TLSReloader` primitives with atomic certificate replacement.
- `Bot#every` registers process-local repeating callbacks that start with `Bot#run` and are joined during runtime cleanup; the standalone `IntervalScheduler` remains available.

The parser/API/route/CLI/runtime reliability tests cover the above subset. This guide is the maintained implementation checklist and test reference; the old completion report is not shipped.

## Explicit block scope

Embedded `@language` blocks, Ruby or foreign, and named `language:name` block dispatch are not part of this Ruby parser or launcher. They are rejected; there is no block permission option, foreign-language runtime, or cross-language dispatch. Use idiomatic Ruby callbacks and DSL blocks in normal `.rb` bot source.

## Known applicable gaps

- No foreign-language policy manager is shipped. Ruby-native policy hooks cover transform, middleware, authorization, and rate admission; policy metrics remain application-owned.
- Numeric `minimum`/`maximum` (or `min`/`max`) constraints supplied for a schema parameter are now enforced by native outbound API validation. This is limited to numeric bounds represented in the loaded schema; unsupported conditional and cross-field semantics are not inferred.
- Ruby ecosystem gems are supported through ordinary `Gemfile` declarations, `require`, and Bundler execution (`bundle exec`); the framework does not auto-install packages. See the README example. No foreign-language package loading is provided.
- The native Ruby Telegram client supports form-encoded POST (`call`/`call_form`), URL-query GET (`call_get`), and explicit schema-checked entrypoints (`call_checked`/`call_get_checked`). Loaded schema parameter names, requiredness, supported types, and numeric bounds are validated for both verbs. Per-client pacing applies to outbound calls. Telegram errors expose `error_code`, `retry_after`, `migrate_to_chat_id`, and response parameters, and error text redacts the bot token. Existing bounded retry policy remains limited to `retry_after` responses on form POST and recognized pre-send connection-establishment failures; GET adds no automatic retry, nor are ambiguous read/write and TLS failures retried. Queue retries remain separate.
- No cluster membership/heartbeat registry, consistent-hash poller routing, or full cluster coordinator is shipped. An injectable `SharedDurableQueue` can coordinate durable at-least-once claims between Ruby processes on storage with reliable shared file locks; it is not a database/consensus backend. Polling leases are renewed while the poller runs and stop polling when renewal is lost. A supervised foreign-language source-runner bridge is also not shipped.
- The process-local interval scheduler does not provide persisted task configuration, service management, or distributed/cluster scheduling.
- `HotReloader` and `TLSReloader` are standalone helpers, but the Ruby launcher does not wire source/policy file watching or live TLS certificate replacement into its service lifecycle. The reference daemon does wire reloaders into runtime startup.
- The webhook exposes `/healthz`, `/readyz`, and `/metrics`, but the Ruby metrics response currently contains only queue size and worker count; the reference exposes queue, webhook, polling, Telegram, policy, deduplication, dead-letter, and uptime metrics.
- The reference includes systemd installation, rolling-deployment, and TLS-renewal tooling. This repository has no corresponding service unit or deployment helper commands; real host deployment has not been validated here.
- The offline fallback and parser validation remain intentionally bounded; upstream descriptions do not encode every semantic constraint, and detailed Telegram API cross-field/conditional rules are not exhaustively validated. Numeric schema bounds are enforced at outbound API request validation, not universally at DSL parse time.

The method catalog is fetched from the authoritative HTTPS schema at runtime; no local API catalog snapshot is shipped. Queue, dead-letter, and webhook deduplication persistence now use Ruby `PStore` files rather than JSON. Existing JSON-format persistence files need operator-managed drain/removal during upgrade; no automatic migration is provided. This still cannot be a literal JSON-zero implementation: Telegram updates and API requests/responses use JSON on the wire, and shortest-syntax structured object values use JSON-compatible syntax. Eliminating those uses would require changing the protocol or the supported DSL grammar.

## Deployment and test reference

Telegram API retry configuration uses the documented top-level `api_retry_max_attempts`, `api_retry_base_delay`, and `api_retry_max_delay` keys. The prior nested `api_retry.max_attempts`, `.base_delay`, and `.max_delay` form remains accepted as a compatibility fallback; top-level values take precedence when both forms are present. Webhook deployments require the configured secret and TLS settings, while older JSON persistence files are not compatible with the PStore format and must be migrated deliberately.

The complete local test set is `ruby test/test_ll_rb.rb`, `ruby test/conformance_test.rb`, and `ruby test/native_runtime_test.rb`. CI should run all three when runtime/conformance coverage is required. The old completion report referenced by this document is not shipped in the repository; this guide is the maintained implementation reference.
