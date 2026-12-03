# Security and deployment notes

- Keep `TELEGRAM_BOT_TOKEN` and webhook secrets in an environment manager; never commit them.
- Use HTTPS for Telegram webhooks. The webhook accepts POST only, checks Telegram's secret-token header using a constant-time comparison, and rejects bodies over 1 MiB. `Bot#run` accepts `cert`, `key`, `ca`, and `verify_client` for Ruby WEBrick TLS/mTLS; client verification requires a configured CA and requests a client certificate.
- Put health and metrics endpoints behind an internal firewall or authenticated reverse proxy.
- Run under a dedicated unprivileged user with a private, writable spool directory.
- Ruby callbacks are trusted code and are not sandboxed.
- `bot.use`/`bot.middleware`, `transform_update`, `authorize`, and `rate_limit` are native Ruby hooks. They can reject or transform updates but cannot bypass Telegram/schema checks; exceptions follow the queue retry path.
- `LL::RB::ACL` is authoritative and fail-closed. `LL::RB::AuditLog` records allow/deny decisions in bounded memory and, when configured, append-only mode-0600 tab-separated records. Audit persistence failures deny the decision.
- `LL::RB::Lease` provides an expiring process-safe owner lock for polling. Use one shared lease path for competing processes; only the current owner may release it.
- Local Telegram uploads are disabled unless `file_root` is configured. Relative upload paths are confined to that root; absolute paths, traversal, symlinks escaping the root, non-regular files, unreadable files, and files larger than 16 MiB are rejected. Treat the configured upload directory and its contents as application-controlled input.
- The spool, DLQ, and polling offset can contain update metadata or payloads; protect them as operational sensitive data and rotate them according to retention policy. The spool is created with restrictive file permissions, but deployment directories still need appropriate ownership and access controls.
- `LL::RB::TLSReloader` validates a replacement certificate/key pair before atomically swapping the in-memory pair. Invalid replacements leave the last valid certificate active; client verification still requires a CA.
