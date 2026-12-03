# lazygram feature comparison (Ruby target)

`ll-rb` keeps the Ruby repository identity and supports ordinary Ruby bots as well as canonical shortest-syntax source stored in `.rb` files. The launcher detects source syntax, loads the runtime, and starts the bot without a user-authored import or startup call. This is partial parity, not a claim of full parity.

## Implemented and verified shortest-syntax behavior

- Exact slash-command routes, `text`, Telegram event names, and exact event payload filters.
- Quoted/multiline replies, escaped strings, recursively delimited JSON values, booleans/numbers/bare atoms, supported placeholders, and local-file `file(...)` references.
- In normal shortest-syntax auto-start, route aliases, API positional fields, requiredness, and available primitive types are derived from the fetched in-memory upstream `api.min.json`; a bounded native Ruby catalog remains only as a deterministic offline/library fallback. Schema data is not written to disk.
- Callback/inline query answer forms, media caption ordering, typed-media sequences, polls, albums, inline-keyboard `/send`, modifiers, and reply/forward/copy shortcuts.
- Native Ruby callback/library entrypoints, automatic CLI startup, `before_update` policy gates, nested update-field placeholders (for example `{message.from.id}`), Telegram polling/webhook mode, TOML configuration, TLS options, durable update queue, retries/dead-letter handling, polling-offset persistence, webhook update-ID high-water persistence, graceful stop, and basic health/readiness/metrics endpoints.
- Native Ruby policy stages (`transform_update`, `use`/`middleware`, `authorize`, and `rate_limit`), fail-closed `ACL` and durable `AuditLog`, expiring process-safe `Lease` ownership for polling, dead-letter inspection/replay, and `HotReloader`/`TLSReloader` primitives with atomic certificate replacement.

The parser/API/route/CLI/runtime reliability tests cover the above subset. This guide is the maintained parity checklist and test reference; the old completion report is not shipped.

## Explicit block scope

Lazygram `@language` blocks, Ruby or foreign, and named `language:name` block dispatch are not part of this Ruby parser or launcher. They are rejected; there is no block permission option, foreign-language runtime, or cross-language dispatch. Use idiomatic Ruby callbacks and DSL blocks in normal `.rb` bot source.

## Known applicable gaps

- No foreign-language policy manager is shipped. Ruby-native policy hooks cover transform, middleware, authorization, and rate admission; policy metrics remain application-owned.
- A configurable per-client outbound API request limiter and bounded `retry_after`-aware outbound Telegram retries are available, along with separate bounded retries for recognized pre-send connection-establishment failures. Ambiguous read/write and TLS failures are not retried. Queue processing retries remain a separate mechanism; other API errors are not automatically retried.
- No cluster membership/heartbeat registry, consistent-hash poller routing, or full cluster coordinator is shipped. An injectable `SharedDurableQueue` can coordinate durable at-least-once claims between Ruby processes on storage with reliable shared file locks; it is not a database/consensus backend. Polling leases are renewed while the poller runs and stop polling when renewal is lost. A supervised foreign-language source-runner bridge is also not shipped.
- The offline fallback and parser validation remain intentionally bounded; upstream descriptions do not encode every semantic constraint, and detailed Telegram API cross-field/conditional rules are not exhaustively validated.

The method catalog is fetched from the authoritative HTTPS schema at runtime; no local API catalog snapshot is shipped. Queue, dead-letter, and webhook deduplication persistence now use Ruby `PStore` files rather than JSON. Existing JSON-format persistence files need operator-managed drain/removal during upgrade; no automatic migration is provided. This still cannot be a literal JSON-zero implementation: Telegram updates and API requests/responses use JSON on the wire, and shortest-syntax structured object values use JSON-compatible syntax. Eliminating those uses would require changing the protocol or the supported DSL grammar.

## Deployment and test reference

The accepted retry configuration is nested under `deployment.api_retry.max_attempts`, `deployment.api_retry.base_delay`, and `deployment.api_retry.max_delay`; top-level retry keys are not read by the loader. Webhook deployments require the configured secret and TLS settings, while older JSON persistence files are not compatible with the PStore format and must be migrated deliberately.

The complete local test set is `ruby test/test_ll_rb.rb`, `ruby test/conformance_test.rb`, and `ruby test/native_runtime_test.rb`. CI should run all three when runtime/conformance coverage is required. The old completion report referenced by this document is not shipped in the repository; this guide is the maintained parity reference.

