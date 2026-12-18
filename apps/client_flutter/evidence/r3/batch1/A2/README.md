# R3 / A2 — 普通文件按来源下载

Date: 2026-12-18 (local Windows verification). No UI changed; Before/After screenshots are not applicable.

## Scope

- Host metadata: `GET /api/v1/content-refs/{refId}`.
- Host bytes: `GET /api/v1/content-refs/{refId}/content?version=<n>&offset=<n>&length=<n>`.
- Ordinary `kind=file` attachments only. Every request resolves live A1 source visibility again. A reference is not a download capability.
- Reference revision is the immutable transfer version. Editing the source slot to new immutable bytes bumps the version; stale chunk reads return conflict.
- Client accepts an explicitly supplied `refId`. Discovering refIds and adding message-card download UI belongs to A3; there is no inline HTML/SVG preview in A2.
- Completed files remain active-account staging, not durable offline authorization. Account switch deletes the old account directory. External files a user later exports through another feature are outside remote revocation, as usual.

## Acceptance matrix

| Requirement | Verified scenario / entry point | Result |
| --- | --- | --- |
| refId metadata and byte reads | `apps/host/test/content_download_http_test.dart` — owner/member/non-member metadata and exact ranges | Passed |
| ≤128 MiB ceiling | `apps/client_flutter/test/content_download_test.dart` — real 128 MiB multi-chunk file with whole-file digest | Passed |
| 0 bytes | Host zero-byte HTML route and client empty file with no chunk requests | Passed |
| >128 MiB | Client rejects metadata before creating staging; host upload admission retains its existing 128 MiB cap | Passed |
| Immutable versions | Message edit replaces the attachment; version changes 1→2 and a stale chunk read returns 409 | Passed |
| Per-chunk SHA256 | Host emits chunk digest + whole digest headers; client verifies headers and bytes before committing | Passed |
| Atomic commit | Client `.part` + JSON ledger replaced directly by atomic rename (no delete-before-rename gap); whole-file digest before same-directory rename | Passed |
| Slow network / disconnect / resume | Two committed chunks survive; next run reuses them, truncates an uncommitted suffix, and resumes at offset 8 | Passed |
| Corruption | Committed-prefix re-hash finds a changed byte and redownloads from the first bad chunk; wrong chunk/full digests purge staging | Passed |
| Read-half revocation | Host returns 404 on the next chunk after message recall; client purges resumable bytes on revocation | Passed |
| Cancellation | Explicit cancellation aborts bounded metadata reads and in-flight chunks and removes `.part`, ledger and temporary ledger files; final verification/commit rechecks cancellation before returns/rename | Passed |
| Account switch | Prior work is cancelled and awaited; old-account directory is removed; new-account bytes cannot mix | Passed |
| Temporary files / concurrency | Same reference work is serialized with no duplicate chunks; at most three distinct transfers run, queued cancel/completion release slots, and success/cancel/revoke/digest cases leave no staging files | Passed |
| HTML / XHTML / SVG | `downloadOnly=true`; bytes use `application/octet-stream`, `Content-Disposition: attachment`, `nosniff`, `Cache-Control: no-store` | Passed |
| Group file transfer limit | New generic path keeps the existing 8 MiB ceiling for `group_file` refs rather than widening it | Implemented; dedicated group suites remain covered by the host regression run |
| Shared `VisibleContent` | In-process `openContent` requires a principal-bound adapter and re-authorizes every chunk | Passed |

## Commands run

Host (offline native hook cache reused):

```text
cd apps/host && dart analyze --fatal-infos
No issues found!

cd apps/host && dart test -r compact \
  test/attachments_test.dart test/attachments_list_test.dart \
  test/message_attachment_content_test.dart test/content_references_test.dart \
  test/content_visibility_http_test.dart test/content_ref_backfill_test.dart \
  test/content_download_http_test.dart
79 tests passed.

python tool/architecture/check_imports.py --repo-root . \
  --policy tool/architecture/import_policy.json \
  --baseline tool/architecture/import_baseline.json
0 new cross-module edges; baseline 106, current 106.
```

Client:

```text
cd apps/client_flutter && flutter analyze --fatal-infos \
  lib/net/content_download_api.dart lib/attachments/content_downloader.dart \
  test/content_download_test.dart test/content_download_api_test.dart
No issues found!

flutter test test/content_download_test.dart test/content_download_api_test.dart --reporter compact
20 tests passed.
```

Tests are real SQLite/Pipeline host tests and Flutter tests with a loopback HTTP server. No physical Android/iOS device, system file picker, or UI export was exercised.
