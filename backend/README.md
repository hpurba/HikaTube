# HikaTube backend

Private FastAPI companion service with a persistent SQLite queue, one media worker,
one overview worker, automatic watched-video cleanup, byte-range MP4 playback,
an official YouTube Data API proxy, and a separately enabled experimental TV Home probe.
Start with the repository's [setup instructions](../README.md). The Docker service is
the supported deployment; this document describes the implementation and API.

## Run and test

Python 3.12 or newer, ffmpeg, and ffprobe are required. From this directory:

```sh
python -m venv .venv
.venv/bin/pip install --require-hashes -r requirements.lock
# Export the secrets and settings described below before starting.
.venv/bin/uvicorn app.main:app --host 127.0.0.1 --port 8000 --workers 1 --no-access-log
```

For development, install `.[test]` into your environment, then run:

```sh
python -m pytest -q
ruff check app tests
```

Use exactly one server process for worker ownership and cancellation. The container
includes ffmpeg/ffprobe. Runtime dependencies are hash-locked in `requirements.lock`;
`pyproject.toml` and `requirements.txt` describe supported update bounds.

## Configuration

Environment variables are read at startup. Every secret also supports a `_FILE`
variant containing a Docker secret path; a configured file takes precedence. Never
put keys in URLs, source code, or the iOS app. Restart after changing settings.

| Variable | Default / purpose |
| --- | --- |
| `HIKATUBE_API_TOKEN` | Required, at least 32 characters; bearer token used by the app. |
| `HIKATUBE_STREAM_SECRET` | Required, different from the API token, at least 32 characters; signs playback URLs. |
| `HIKATUBE_DATA_DIR` | `./data`; Docker sets `/data`. SQLite lives here; `media` and `imports` can be separate external bind mounts. |
| `HIKATUBE_STORAGE_ID` | Empty for local storage. External storage requires this ID to match the `.hikatube-storage-id` regular file in both `media` and `imports`. |
| `HIKATUBE_PUBLIC_BASE_URL` | Empty; use request origin when constructing signed URLs. Set the reachable private HTTPS base URL behind a proxy. |
| `HIKATUBE_DOWNLOADS_ENABLED` | `false`; explicitly enable permitted downloads. Imports do not need this setting. |
| `HIKATUBE_ALLOWED_MEDIA_HOSTS` | Empty, comma-separated exact hostnames of trusted public MP4 sources. Redirect destinations must also be allowlisted. |
| `HIKATUBE_YOUTUBE_DOWNLOADS_APPROVED` | `false`; exceptional operator attestation of prior written YouTube permission and content rights. Leave disabled in ordinary use. |
| `HIKATUBE_EXPERIMENTAL_YOUTUBE_ENABLED` | `false`; separate owner-selected experimental TV Home/public-video download opt-in. Does not assert written platform approval; downloads also require the global download switch. |
| `HIKATUBE_MAX_DOWNLOAD_BYTES` | `10737418240` (10 GiB) per prepared item; allow temporary storage for source and prepared copies. |
| `HIKATUBE_MAX_QUEUE_ITEMS` | `200`. |
| `HIKATUBE_DOWNLOAD_TIMEOUT_SECONDS` | `7200`, including preparation. |
| `HIKATUBE_STREAM_TTL_SECONDS` | `3600`, valid range 60–86400; request a new URL after expiry. |
| `HIKATUBE_YOUTUBE_API_KEY` | Empty; enables public popular videos, search, details, and comments. |
| `HIKATUBE_YOUTUBE_REGION` | `US`; popular-video region. |
| `OPENAI_API_KEY` | Empty; overviews report unavailable until configured. |
| `HIKATUBE_OPENAI_MODEL` | `gpt-6-luna`; configurable Responses API model. Luna requests use reasoning `none` and explicit caching without breakpoints. Account/model access and API billing apply. |
| `HIKATUBE_TRANSCRIPT_PROVIDER_URL` | Empty; optional HTTPS endpoint. Supadata: `https://api.supadata.ai/v1/transcript`. |
| `HIKATUBE_TRANSCRIPT_API_KEY` | Empty; provider key, never the YouTube OAuth token. |
| `HIKATUBE_TRANSCRIPT_MODE` | `supadata`; `groq` for owned-media audio transcription, or `generic` for a trusted compatible URL-based service. |
| `HIKATUBE_GROQ_API_KEY` | Empty; optional Groq API key for audio transcription, also supports `_FILE`. |
| `HIKATUBE_GROQ_MODEL` | `whisper-large-v3-turbo`; configurable Groq transcription model. |
| `HIKATUBE_MAX_TRANSCRIPTION_SECONDS` | `7200`; automatic audio transcription rejects longer videos. Valid range 60–7200. |
| `HIKATUBE_MAX_TRANSCRIPT_CHARS` | `120000`; longer transcripts use distributed excerpts including the ending, with incomplete-coverage disclosure. |

Public source URLs must use HTTP(S), standard ports, no credentials, no query string,
and resolve exclusively to public addresses. Exact allowlisting, validation of each
redirect, pinned IP connections, and preserved TLS hostname verification protect the
direct downloader against SSRF and DNS rebinding. Private network media hosts are not
enabled by environment configuration. Local file import provides the offline path.

External-drive deployments keep SQLite on the Mac and bind the drive's directories
at `/data/media` and `/data/imports`; existing relative media paths remain valid.
Use the repository's [external-storage setup](../docs/OPERATIONS.md) for host paths
and Docker mount configuration. Each storage marker must contain the configured
ID (an optional trailing newline is accepted) and be at most 256 bytes. The backend
never creates or replaces markers. With an ID configured, a missing or mismatched
marker prevents startup before database recovery or directory creation.

If the drive disconnects while running, `/readyz` reports `media_storage: false`
with HTTP 503. Downloads and overview work wait in the queue and automatically
retry when both markers return; unavailable storage does not mark the library's
prepared videos as failed. Playback and manual deletion return 503, and automatic
cleanup retains rows and deadlines until storage is available. CLI imports fail
before starting when storage is unavailable. Reconnect the original drive, then
restart the service if the container runtime requires its mounts to be refreshed.

## Import an owned or licensed MP4

Place an unprotected H.264 MP4 with AAC or MP3 audio under
`HIKATUBE_DATA_DIR/imports`, then run within the backend/container:

```sh
python -m app.cli import /data/imports/my-video.mp4 --title "My video"
```

The CLI prints one JSON queue item to stdout. It verifies the codec, prepares a
separate MP4 with a leading seek index, and marks the item ready. Identical file bytes
deduplicate. Files outside `imports`, including symlinks escaping it, are rejected.
The original stays in `imports`; remove it yourself when no longer needed. MP4
inspection and preparation force the MOV/MP4 demuxer and file-only protocols, so a
playlist disguised as media cannot make ffmpeg fetch network resources.

## HTTP contract

Except health/readiness and scoped playback URLs, send
`Authorization: Bearer <HIKATUBE_API_TOKEN>`. JSON mutations require `Content-Length`
and are limited to 2 MiB. Responses use `Cache-Control: no-store`. Interactive API
docs are disabled; an authenticated schema is at `GET /api/v1/openapi.json`.

| Route | Behavior |
| --- | --- |
| `GET /healthz` | Public process health. |
| `GET /readyz` | Public SQLite, worker (including `cleanup_worker`), `media_storage`, and required media-tool readiness; 503 on failure. |
| `GET /api/v1/config` | Capabilities, notices, limits, and 19 rates from 0.5× through 5×. |
| `GET /api/v1/feed?source=popular` | Official public popular videos. `source=subscriptions` requires OAuth and shows recent channel uploads. |
| `POST /api/v1/recommendations` | HikaTube recommendations from existing playback and optional OAuth subscriptions. Body `{}` or `{ "page_token": "opaque" }`. Response includes source, basis, partial/notice and optional empty_reason. Snapshot cursors expire after ten minutes; 410 means refresh the first page. No TV grant or queue/history writes. |
| `POST /api/v1/experimental/youtube/home` | Experimental flag and current OAuth token required. Body `{}` or `{ "page_token": "opaque" }`, token cap 8192. Requires explicit TV login proof; unsupported authorization/format fails clearly without Popular fallback. |
| `GET /api/v1/search?q=...` | Official video search. |
| `GET /api/v1/videos/{video_id}` | Video details. |
| `GET /api/v1/videos/{video_id}/comments` | Read top-level comments; comments-disabled errors are explicit. |
| `GET /api/v1/playlists` | Account playlists; requires OAuth. |
| `GET /api/v1/playlists/{id}/items` | Account playlist videos; requires OAuth. |
| `POST /api/v1/playlists/{id}/items` | Save `{ "video_id": "abcdefghijk" }` using OAuth. |
| `GET /api/v1/queue` | `{ "items": [...] }`, newest first. |
| `POST /api/v1/queue` | `{ "url": "https://allowed.example/video.mp4", "download_requested": true }`; 201 with an individual queue item. Legacy `permission_confirmed` is accepted but never inferred as ownership attestation. |
| `GET /api/v1/queue/{id}` | Individual item. |
| `DELETE /api/v1/queue/{id}` | Cancel active work and remove the row and prepared files; 204. |
| `POST /api/v1/queue/{id}/playback` | `{ "event": "started\|finished", "occurred_at": "optional ISO-8601 with timezone" }`; ready items only, 409 otherwise. Returns the updated queue item. |
| `POST /api/v1/queue/{id}/retry` | Requeue a failed download; re-import failed local files through the CLI. |
| `POST /api/v1/queue/{id}/stream-url` | `{ "url": "absolute scoped URL", "expires_at": "ISO-8601 UTC" }`; item must be ready. |
| `GET, HEAD /api/v1/queue/{id}/stream` | Bearer or signed access; single byte ranges, suffix/open ranges, 206/416, and `Accept-Ranges: bytes`. |
| `GET /api/v1/queue/{id}/overview` | `{ "status": "unavailable|queued|generating|ready|failed", "summary": null, "error": null }`. |
| `POST /api/v1/queue/{id}/overview` | Persist explicit-open generation intent; 202. Queued intent waits for ready media, then runs once. Poll GET for completion; repeated requests are idempotent while queued/active/ready. |
| `POST /api/v1/queue/{id}/transcript` | `{ "text": "Authorized transcript" }`; saves text privately and clears an older summary. The current client then POSTs overview intent automatically. |

YouTube list routes accept optional `page_token` and return `next_page_token`.
Forward an authorized, refreshed OAuth access token in
`X-YouTube-Access-Token` for account access. The backend retains it only for that
request and never writes it to SQLite. Tokens are not used for media acquisition.
The official API does not expose personalized Home; subscription uploads remain
labelled accordingly. The separate experimental TV route may reject the existing
short-lived token or differ from the standard app. It stores no Google refresh
credentials/cookies and performs no watch-history writes. It does not claim exact
YouTube interface or ad-free-player parity.

A queue item contains `id`, `video_id`, `title`, `thumbnail_url`, `channel`,
`duration_seconds`, `status`, `progress`, `downloaded_bytes`, `total_bytes`, `error`,
`created_at`, `updated_at`, `overview_status`, `overview`, `first_started_at`,
`finished_at`, and `delete_after`. Playback dates are nullable ISO-8601 UTC strings.
Optional metadata may
be null. Progress is 0–1. Queue states are queued/downloading/ready/failed. Direct
and imported files use a `local_` prefixed video identifier. Internal paths, source
URLs, transcripts, and credentials are omitted from public queue JSON.

## Transcript and overview behavior

The build 4 client POSTs overview intent when a video is opened, including while
its download is queued or active. SQLite persists `overview_status=queued`; the
worker polls once a second and claims only ready media. Cached/in-flight requests
deduplicate atomically. GET polling and catalog rendering never create intent,
so unopened queue entries are not automatically processed. Download failure
produces a safe failed overview without provider calls. Retry the download and
POST the intent again; provider failures require explicit Retry rather than an
unbounded automatic loop. Worker restart preserves intent. If removal cancels
generation but file deletion fails, the retained row becomes retryable failed
without automatically restarting provider work.

Preference order is pasted text, permitted downloaded captions, then the optional
configured provider. Supadata uses `text=true&mode=native` and is restricted to
valid YouTube URLs. **Supadata always generates for direct file URLs even when
`mode=native` is sent**, so direct MP4s/imports require pasted text; the backend
does not send them to Supadata. The free plan needs a key, has limits, and can change.
The generic provider receives GET `url` and `text=true`, an optional bearer key,
and must return JSON `text`, `transcript`, or `content` containing text or text segments.
Only enable a generic service after checking its privacy, rights, and pricing terms.

For automatic transcripts of your own imported/downloaded files, choose
`HIKATUBE_TRANSCRIPT_MODE=groq` and set `HIKATUBE_GROQ_API_KEY`. A provider URL is
not needed in this mode. The backend requires ready managed media and an audio track,
then uses file-only ffmpeg to make mono 16 kHz, 32 kbps MP3 chunks of approximately
14 minutes, each capped at 20 MB. It uploads these sequentially to Groq's fixed
[audio transcription endpoint](https://console.groq.com/docs/speech-to-text),
using `response_format=json`. Original MP4s, local paths, and account credentials
are not uploaded. Pasted text and authorized caption files still take precedence.

Groq currently offers a free plan with a 25 MB upload limit and model-specific
[rate limits](https://console.groq.com/docs/rate-limits); availability and actual
organization limits can change. A key does not prove an account is on a free plan.
HikaTube never upgrades an account or chooses its billing plan. The two-hour maximum
per request bounds usage; other organization usage can still cause 429 responses.
Completed chunks are checkpointed as private text in the item's directory so a
retry resumes without sending those chunks again. Temporary MP3s are removed on
success, failure, and cancellation; startup removes staging left by a hard stop.
The complete transcript is cached in SQLite, and deleting the item removes its
checkpoint too. A canceled in-flight provider request may still consume provider
quota. Check Groq's [data handling terms](https://console.groq.com/docs/your-data)
before enabling uploads; do not assume zero external retention.

OpenAI receives the title and transcript through the
[Responses API](https://developers.openai.com/api/docs/guides/migrate-to-responses),
with `store:false`. Instructions explicitly request spoilers and treat transcript
content as untrusted source material. Provider/API failures never prevent playing
prepared media. No live API keys are bundled or required by tests. The optional
Supadata path for YouTube requires a supported queued source; YouTube acquisition
is gated independently of transcript-provider configuration. The current watch
page reveals spoiler text separately from automatic generation on open.

## Persistence and privacy

SQLite uses WAL and parameterized statements. Restarted downloads requeue; missing
prepared files fail with a retry message. Interrupted local imports fail and must
be re-imported. Interrupted overviews requeue. Orphan item directories are removed
on startup. Existing databases upgrade in place without starting an expiry timer
for existing unwatched entries.

Automatic cleanup is always enabled. Once playback starts, the prepared queue entry
expires **48 hours after its first start**, or **one hour after its first finish**,
whichever deadline is earlier. Replaying a video or resending events never extends
the deadline. Unwatched entries have no automatic expiry. The service checks every
60 seconds and removes overdue entries at startup, independently of whether the
iOS app is open. When the backend is stopped, overdue cleanup runs on its next start.

Playback events use the backend clock when `occurred_at` is omitted. The optional
timestamp supports delayed delivery from an offline app: it must include a timezone,
be no more than five seconds before the queue item's creation, and be no more than
five minutes in the future. Invalid timestamps return 422 without changing retention.
Small phone-clock offsets or millisecond rounding before creation are clamped to
the creation time; permitted slightly future timestamps are clamped to server time.
Earlier valid delayed events
can move first-start/finish dates and the deadline earlier; they cannot extend them.
A finish received without a start also establishes a first-start date. Playback
reports are explicit app observations; requesting a stream or seeking does not
infer completion.

Manual deletion and automatic cleanup cancel active media/overview work and remove
prepared files, captions, transcription checkpoints, the stored transcript, and summary. They
do not remove import originals, external provider retention, host backups, or
promise forensic erasure of filesystem/SQLite history. Keep the data volume private
and use host encryption. Signed playback URLs are temporary bearer capabilities;
avoid copying them to logs or third parties. Use `--no-access-log` and configure
proxies to omit authorization headers and query strings. Expose the service only
through the private network/TLS setup in the repository deployment guide.
