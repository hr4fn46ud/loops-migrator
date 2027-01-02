# Changelog

All notable changes to Loops Migrator are documented in this file.

## [0.4.1] - 2027-01-02

### Fixed

- An import from a backup directory that is not writable uploaded every post without recording it, so the next run created duplicates. It now stops before the first upload, and keeps the pending marker if a finished upload cannot be recorded.
- An export on a full disk could report "Backup complete" with an empty `posts.json`. Every write is now checked, and the index must contain all posts.
- An invalid instance URL or an unsafe directory now ends the script immediately instead of continuing with an empty value.
- The regression test for open token-file permissions could never fail.

### Security

- The OAuth client secret and authorization code are no longer visible in the process list while `jq` runs.

[0.4.1]: https://github.com/hr4fn46ud/loops-migrator/releases/tag/v0.4.1

## [0.4] - 2026-12-26

### Added

- `--skip-invalid` imports the valid posts even if others fail validation.
- Integration tests against a local mock of the Loops API, and a CI workflow for Linux and macOS.

### Changed

- Scheduled, processing and collab posts no longer block an export. They are saved as metadata only, and the import leaves them out.
- A published post without a public detail page no longer aborts the export; it is saved with its Studio data.
- Videos below 250 KB no longer fail the import validation; the target decides.

### Fixed

- Thumbnails that are not exactly 1080 x 1920 pixels made Loops reject the whole upload (HTTP 422), although Loops itself hands out smaller ones. Portrait thumbnails are now scaled; otherwise the target generates its own.
- An export with a full last page could abort for up to 7 days after a post was deleted, because Loops caches its post counter.
- The OAuth callback listener no longer gives up after a favicon request or an idle browser connection.
- Caption and alt text limits count characters instead of bytes in every locale.
- Placeholder images are no longer exported as thumbnails, and HTML or JSON error pages no longer as media.
- A partial export of another account or instance is no longer continued.
- `verify` detects a `posts.json` that does not match the manifest.
- Backup paths containing `;` or `,` work for imports.

### Security

- The bearer token is no longer visible in the process list while `curl` runs.
- Media downloads no longer follow redirects to plain HTTP.

[0.4]: https://github.com/hr4fn46ud/loops-migrator/releases/tag/v0.4

## [0.3.4] - 2026-11-21

### Fixed

- OAuth requests to `/api/v1/apps` and `/oauth/token` now honor HTTP 429 responses: they retry with exponential backoff and respect the `Retry-After` header, matching the rate limits Loops enforces during authentication (including the 2FA verification window).
- The local OAuth callback listener now binds its `127.0.0.1` port before reporting it, closing the race that could let another process claim the port named in the redirect URI.
- `read_token_file` warns when the token file is readable by group or others, using a permission probe that works on both BSD/macOS and Linux `stat`.

### Changed

- The regression suite grew to 23 tests: coverage for OAuth rate-limit retries and open token-file permissions was added, and the token-file permission check is now portable across platforms.

[0.3.4]: https://github.com/hr4fn46ud/loops-migrator/releases/tag/v0.3.4

## [0.3.3] - 2026-09-06

### Fixed

- Request the scopes implemented by Loops Server (`user:read`, `video:read` and, for `--write`, `video:create`) instead of the incompatible generic `read`/`write` scopes ([#2]).
- Clarify that the localhost page is the expected OAuth callback and displays authorization errors returned by the Loops instance.

[0.3.3]: https://github.com/hr4fn46ud/loops-migrator/releases/tag/v0.3.3
[#2]: https://github.com/hr4fn46ud/loops-migrator/issues/2

## [0.3.2] - 2026-09-06

### Fixed

- Replace the default out-of-band OAuth redirect with an automatic loopback callback, preventing Firefox's unsupported-address page after authorization ([#1]).
- Validate the returned OAuth state and code before exchanging the token.
- Keep `--manual-code` as an explicit fallback for remote or headless sessions and document its expected browser behavior.

[0.3.2]: https://github.com/hr4fn46ud/loops-migrator/releases/tag/v0.3.2
[#1]: https://github.com/hr4fn46ud/loops-migrator/issues/1

## [0.3.1] - 2026-09-06

### Fixed

- Send `redirect_uris` as the JSON array required by the current Loops app-registration endpoint, fixing HTTP 422 during `auth`.

[0.3.1]: https://github.com/hr4fn46ud/loops-migrator/releases/tag/v0.3.1

## [0.3] - 2026-09-06

### Added

- Interactive `auth` command that registers an OAuth client, opens the authorization page, exchanges the returned code and verifies the resulting account access.
- Read-only authorization by default and optional `--write` access for import tokens.
- Automatic secure token-file creation with mode `0600`, atomic writes and overwrite protection.
- `--no-browser` support for headless systems and `--client-name` customization.
- OAuth state validation when a complete redirected URL is pasted instead of a bare authorization code.
- Regression coverage for OAuth payloads, secret-free output and token overwrite protection.

### Changed

- Corrected the documented Loops OAuth scopes to the official `read` and `write` scopes.
- Updated authentication instructions to use the automated flow.

[0.3]: https://github.com/hr4fn46ud/loops-migrator/releases/tag/v0.3

## [0.2] - 2026-09-06

### Added

- Best-effort import through the Loops Studio upload endpoint.
- Restoration of captions, alt text, language, sensitivity and AI/ad labels, plus supported interaction permissions.
- Oldest-first upload order to retain relative chronology.
- Dry-run validation of backup integrity, video formats, file-size limits and metadata lengths.
- Target-scoped `.imported_posts` resume state and JSONL upload receipts.
- Optional thumbnail skipping and explicit same-instance override.
- A pending-upload marker that blocks automatic continuation after an ambiguous network or server failure, reducing duplicate risk.
- Regression coverage for dry-run isolation, metadata mapping, upload order, resume scoping and uncertain outcomes.

### Changed

- Clarified that import creates new posts and cannot restore original IDs, URLs, timestamps, engagement, federation identity or bit-identical video quality.
- Upload retries are deliberately conservative: definite rate limits and pre-connection failures are retried, while uncertain outcomes stop for manual inspection.

[0.2]: https://github.com/hr4fn46ud/loops-migrator/releases/tag/v0.2

## [0.1] - 2026-09-06

### Added

- Export of the authenticated account profile and Loops instance configuration.
- Complete cursor-paginated export of uploaded Studio posts.
- Detailed metadata for published posts, including captions, alt text, language, tags, mentions, permissions, dimensions, duration, sensitivity and AI/ad labels.
- Download of source videos and thumbnails with SHA-256 checksums and byte sizes.
- Raw API response archive and normalized JSON manifest.
- Resumable partial exports, metadata-only mode and integrity verification.
- Configurable retries for HTTP 429, HTTP 5xx and transient curl failures, including `Retry-After` support.
- Bearer-token authentication through a direct option, environment variable or permission-restricted token file.
- Dependency-light regression suite for Bash 3.2 and newer.

### Security

- Bearer tokens are never written to export files or forwarded to media/CDN hosts.
- Plain HTTP and unsafe local media schemes are rejected by default.
- Existing completed backups are never overwritten silently.

[0.1]: https://github.com/hr4fn46ud/loops-migrator/releases/tag/v0.1
