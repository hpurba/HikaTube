# HikaTube decisions

Date: **November 6, 2026**. These decisions resolve the specification's feasibility questions. They describe intended architecture; the verification report records what was actually exercised. Evidence and the current limitations are in [FEASIBILITY.md](FEASIBILITY.md).

## D1 — Original official-only integration boundary; revised by D10

YouTube search, comments, and account/library operations use the documented APIs. YouTube playback stays in the official player or opens YouTube. Local queue/preload/streaming accepts only media whose acquisition and use are permitted. YouTube download requests are rejected by default; ownership confirmation alone does not override platform restrictions. No cookie collection, DRM bypass, paywall bypass, or ad suppression is part of the architecture.

This changes the original all-YouTube-preload aspiration into an operational personal-media queue plus supported YouTube integrations. A local item becoming ready is never presented as a YouTube video having been downloaded successfully.

**Historical decision:** D10 records the owner's later explicit choice to investigate an experimental personal client. Its separately enabled TV Home and public-video acquisition path supersede D1's official-only integration boundary. D1 does not describe the complete current implementation; the cookie/access-control restrictions and truthful completion reporting remain.

## D2 — Label feeds truthfully

Discovery and followed channels are useful alternatives to personalized Home missing from the official API. Label the separately enabled experimental TV Home explicitly and retain its unsupported state when authentication cannot be proved. Never name a public popular-video chart “Your YouTube recommendations” or simulate account history. Keep an Open in YouTube path for features unavailable through public APIs.

## D3 — Native authorization; local secrets

Use Google Sign-In for iOS and incremental scopes. Keep the minimum short-lived Google authorization on the client where practical; do not persist Google access tokens in ordinary preferences or backend logs. Offline backend refresh tokens are outside the initial minimum architecture unless genuinely required and protected. Google Cloud project/consent configuration and the user's actual sign-in remain necessary setup.

Use an independent strong credential for HikaTube's private backend. Keep OpenAI, transcript-service, and server credentials in excluded configuration/secrets. The iOS credential belongs in Keychain. Prefer HTTPS or an authenticated private overlay; no public port forwarding by default.

## D4 — Durable queue and seekable native playback

Persist queue metadata and media in explicit Docker-mounted storage. Recover interrupted work after restarts; preserve completed files until user deletion or a documented retention action. Do not mark a file ready until it is fully prepared. Failed acquisition or summary generation exposes a reason and allows recovery.

Use iOS-compatible media and HTTP range delivery with native playback, scrubbing, skip controls, and full screen. Provide all 19 rates from 0.5× through 5× in 0.25× increments, but surface actual media/device limitations instead of silently claiming a requested rate succeeded. Avoid promising identical speed behavior for YouTube embeds and native local playback.

## D5 — AirPlay first; Chromecast is separate work

Integrate and label native AirPlay output for supported receivers. Do not advertise Chromecast support until a sender, receiver, authenticated receiver-reachable media, and hardware test exist. A later Cast implementation must use expiring media-specific access and never share the backend's permanent credential with a receiver.

## D6 — Optional free audio transcription and manual fallback

For permitted imported/direct media, select optional Groq speech-to-text using a dedicated API key. Opt in explicitly with transcript mode `groq`; upload bounded MP3 audio chunks from ready managed media only. Use the configurable Whisper model, sequential requests, the two-hour processing cap, resumable completed-chunk text, and automatic temporary-audio cleanup. The app never changes account billing or promises unlimited free usage.

User-supplied transcript text remains the first choice and no-provider fallback. Supadata is an additional option for permitted platform videos, with a backend-only key and native-caption mode. Its public-file mode forces metered generation, so direct media URLs must not be sent through that adapter. Keep retrieval disabled when unconfigured or unauthorized; return “transcript unavailable” without blocking the video. Never treat a provider's availability as permission to access a platform. See [the verified provider limits and privacy properties](FEASIBILITY.md#transcript-service).

## D7 — Bounded, explicit spoiler overviews

Use OpenAI Responses with `store:false`, no tools, bounded transcript input/output, a configurable model, and a prompt that treats transcript instructions as data. A summary includes spoilers and is identified as AI-generated. Prefer `gpt-5.4-mini` as the initial configured example; account access is verified only through a real authorized API call. No other application's credentials are read or copied.

Build 13 uses GPT-6 Luna by default. Its configuration disables reasoning and avoids explicit provider cache writes. The app reuses completed summaries. [Verification](VERIFICATION.md#build-13--search-first-feeds-and-cheaper-overviews) records the result and its quality limits.

Generating an overview sends transcript content to OpenAI. Under D11, explicitly opening a video requests generation automatically; there is no additional Generate step. Groq mode sends extracted audio; URL-based providers receive the source URL. Reflect this trigger in setup/privacy copy. Delete local transcript/summary/checkpoint artifacts when their associated local item is deleted; external retention follows the respective provider's terms.

## D8 — Distinct branding and honest delivery status

Build with HikaTube branding and original visual assets. Familiar video-app navigation is an interaction reference, not a claim of YouTube affiliation. Document any credentials, signing, host services, device checks, and distribution steps that remain before personal installation. Do not call App Store approval, a physical-device test, remote hosting, or GitHub publication complete unless it has actually occurred.

## D9 — Remove watched or abandoned prepared videos automatically

The owner requested automatic removal one hour after finishing or two days after first starting. Use the earlier applicable deadline, persist first-start/completion/deadline timestamps in SQLite, and never extend them on replay. Unstarted items have no deadline. Native actual playback and end-of-video events drive the policy; simply opening or buffering a player does not.

The backend performs periodic and startup cleanup independently of the app. D12 extends the same earlier-deadline policy to optional iPhone copies, with app-active/relaunch enforcement and explicit iOS suspension limits. The client keeps a durable pending-event queue for transient connection failures and sends original occurrence times, validated against server time and the queue entry. Cleanup uses the same cancellation and deletion path as manual removal. Preserve import originals and backups; remove the managed prepared media and associated transcript/summary/cache data. External official YouTube viewing cannot be observed by the native local player.

## D10 — Owner-selected experimental personal client

Changed **November 6, 2026**, after the owner explicitly selected “Investigate an experimental personal client” for native personalized YouTube Home and Mac mini YouTube downloads. This revises D1's official-only integration constraint. It does not establish written approval from YouTube, App Store approval, or reliable extraction for every public video. The underlying service-policy and maintenance tradeoffs remain documented in [FEASIBILITY.md](FEASIBILITY.md).

Use a separate `HIKATUBE_EXPERIMENTAL_YOUTUBE_ENABLED` opt-in, default `false`, rather than falsely setting `HIKATUBE_YOUTUBE_DOWNLOADS_APPROVED`. Remote acquisition also requires `HIKATUBE_DOWNLOADS_ENABLED`. Keep exact-host checks for direct media and bounded, single-video extraction for experimental YouTube downloads. No cookies, browser profile access, account-only acquisition, DRM/paywall bypass, remote code components or automatic provider upgrades are introduced.

Native Home uses a read-only, request-scoped TV Innertube probe with the existing short-lived iOS Google access token. First verify that Google accepts an authorized `channels.list(mine=true)` request; an empty channel list is valid. Then require explicit signed-in proof from TV Home before returning personal recommendations. Keep `personalized_home_feed=false` for the official API and expose experimental capability separately. The token may not support TV OAuth; fail clearly without a Popular fallback. Do not request TV device-code scopes, collect cookies, store backend refresh credentials or access unrelated account data automatically. The official browser Home alternative has its own YouTube sign-in session whose cookies HikaTube cannot inspect.

Make the user's Download on Mac mini action explicit without an ownership checkbox. Send `download_requested=true`; preserve `permission_confirmed` only for old-client compatibility and never infer a rights attestation from the action. Show preparation progress, then route ready entries into the native player. Playlist contents use per-page Load More with retained results and recoverable pagination failures. Autoplay follows the downloaded snapshot without wrapping; each item resets playback observation and reports its own start and natural finish for D9 retention.

Prepare experimental YouTube downloads as H.264/AAC fast-start MP4, at most 720 pixels high and 30 fps, with 1200 kbps video, 96 kbps audio and two encoding threads. This reduces stream demand; the free CloudFront/Funnel gateway still has a bandwidth ceiling and depends on the Mac being awake and online. Imported/direct media retain their existing preparation behavior.

Implementation and mocked tests alone do not establish live extraction or owner OAuth compatibility. On November 6, the deployed public API successfully acquired the official Blender 53-second Sintel trailer, prepared compatible media, served signed ranges and deleted only its test copy while preserving the original queue/watch state. Normal DNS and original-hostname TLS verification were used; no AI or watch events were sent. This proves one public acquisition, not universal downloading or physical-phone playback. See [verification](VERIFICATION.md) for device checks.

## D11 — One watch page and preparation on explicit open

Changed **November 6, 2026**, for the build 4 source. Tapping a catalog video or queue row opens one watch page, reuses an existing queue item or requests a supported enabled download, displays preparation progress and starts native playback when ready. Keep the player pinned above scrollable details, description, spoiler overview and paginated comments in portrait. Landscape or the Full screen action expands the same session; exit restores the page without requesting a new stream or resetting playback observation solely for that transition. Expose confirmed Delete controls on watch and queue views. Opening a page is an explicit download request, not an ownership attestation.

An explicit video open also requests transcription and a spoiler overview automatically. Persist `overview_status=queued` in SQLite while media is still preparing, and claim provider work only after the media is ready. Reuse cached/in-flight work atomically. Feed rendering and GET polling do not create new intent; do not generate overviews for every existing queued item. A failed download exposes a safe failed overview, and retrying the download reissues overview intent. Provider failures require an explicit Retry rather than an endless automatic retry loop. A cancelled overview remains retryable if deletion fails, without restarting provider work automatically. Retention and provider limits remain unchanged.

Show relative publication ages from valid official timestamps. Experimental cards may supply only bounded explicit publication-age text; do not invent absolute dates or infer them from unrelated metadata. Invalid, missing or future official timestamps do not become fabricated “ago” labels.

D12 describes the subsequently installed build 5 follow-up; record its CI/device results separately in [VERIFICATION.md](VERIFICATION.md).

## D12 — Optional iPhone copies and playback priority

Build 5 added offline downloads. Keep the single watch page and reuse its player session across fullscreen, autoplay and view-task re-entry.

Use an explicit **Save to iPhone** action for ready Mac-prepared MP4 files and show completed copies under **On this iPhone** even while disconnected. Prefer a usable same-origin local copy before any network request. Show progress, Cancel and Retry, explain cellular use and the need to keep HikaTube open, and transfer one foreground save at a time. Build 12 queues additional requests in tap order and starts the next after completion, cancellation or failure. Only the active request refreshes metadata and obtains a fresh signed link; waiting requests remain cancellable and retain their original backend and removal deadline. Completed files persist, while pending requests and partial transfers must be added again after app termination. Enforce an 8 GB per-video limit and a 512 MB free-space reserve, including periodic transfer checks. Do not promise background transfer continuation or partial-transfer resume. This adds a copy of already-prepared media; it does not widen acquisition permissions or account access.

Persist completed files with an atomic metadata manifest in private Application Support, protected until first device unlock and marked for backup exclusion. Retain clean original origin/queue identity and useful metadata/available overview, without source/thumbnail URLs, signed URLs or permanent credentials. Distinguish **Remove from iPhone** from **Delete from Mac**. The latter requires the original backend and does not silently wipe a disconnected phone copy. A full left Queue swipe deletes immediately at the owner’s request; the separate menu action retains confirmation.

Inherit the earliest known first-play/finish/server deadline. Record actual local watch events immediately, enforce the earlier 48-hour/one-hour removal policy locally and preserve original timestamps in the existing durable Mac-report outbox. Queue reconciliation can shorten, never extend, a phone deadline. A changed backend must never receive another origin's watch events or deletion requests. If a shortened clock cannot be saved durably, disable the affected copy. Revoke expired/missing files through a network-independent player monitor, including native fullscreen; purge at activity/relaunch. State that iOS may delay physical deletion while suspended. Saved metadata and available overview work offline; fresh comments/transcripts/overviews need the original connection.

For a known ready server item, initiate its signed stream before optional queue validation/metadata/comments/overview work; retain early durable overview intent for media still downloading. Warm authorization metadata for at most two ready entries, with at most four origin/settings-scoped tickets in RAM, expiry safety margin and shared in-flight requests. Never persist links or call this media preloading. Explicit playback Retry bypasses the cache. Prefer an eight-second AVPlayer network forward buffer (default for local files) and coalesced quarter-second-tolerant app seeks. These are scheduling preferences, not proven startup/seek guarantees.

Use closed GOPs with a two-second keyframe interval for newly prepared experimental downloads. The prepared backend image was activated on November 6, 2026, with public readiness/auth/range checks and preservation of existing unexpired ready items and watch clocks verified. Existing media was not re-encoded. The public gateway's bandwidth ceiling, device/codec behavior and actual network still govern performance. Separate implementation, simulator/native test results, actual installation and owner acceptance in the verification report.


## D13 — Channel navigation, feed previews and retained playback

Changed **November 7, 2026**, at the owner’s request. Channel avatars and names open a native profile with Recent and Popular video lists. Recent follows the channel uploads playlist; an unavailable first uploads page can use date-sorted channel search with a channel-bound continuation. Popular follows the official API’s view-count ordering, subject to its 500-result channel-search limit. Subscribe/Unsubscribe uses the existing HikaTube Google account with incremental library-write consent. Resolve the actual subscription ID under the current caller token on every write; never reuse another account’s subscription ID. Keep Save to playlist prominent and guard consent, refreshed tokens and responses against account/backend changes.

For you must remain selected when its provider fails. Popular is a separate user choice. Live diagnostics accepted a test token through the official API (HTTP 200) and rejected it through TV Home (HTTP 403), before parsing. This is an unresolved authorization limitation, not a verified personal feed. Any separate TV authorization proof needs the owner’s actual Google consent after explaining the TV client identity and broader legacy scope. A private, inactive proof helper exists outside production source; no device grant, token polling, refresh storage or revocation has been initiated.

Muted feed previews use their own single AVPlayer, separate from normal watch sessions. A mostly visible thumbnail must settle before resolution, and losing visibility cancels the request and clears the item. Default to Wi-Fi only, with Always on and Off available. Stop under sheets, app inactivity, active watch playback, Low Power/Low Data modes and Reduce Motion. Reuse existing ready files without watch events, or resolve ephemeral video-only H.264 at up to 360p/30fps. The backend keeps only bounded, short-lived source metadata in memory and relays signed byte ranges over validated public HTTPS connections. Browsing never creates queue items, AI intent, history events or retention deadlines. Unsupported previews keep their thumbnails.

Playback belongs to the app, so swiping down, restoring, opening a channel and Picture in Picture preserve the coordinator, AVPlayer and current item. Enable the native AVKit automatic PiP capability and background audio for supported playback; do not claim actual iOS activation until exercised on the owner’s phone. Minimize above the measured tab bar, keep pause/close controls available, and ignore horizontal scrubbing/control touches for the downward gesture. Close and replacement release the session, and deleting its Mac item from Queue also stops buffered playback. Old callbacks or delete completions cannot close a newer session. Existing autoplay, offline-copy and watch-retention rules continue while minimized or in PiP.


## D14 — HikaTube recommendations through supported Data API requests

Changed **November 7, 2026**, after the owner requested an alternative to the failing For you feed. Replace native For you’s TV Home dependency with an explicitly HikaTube-generated feed. Use the two newest distinct valid YouTube videos with actual `first_started_at` observations in the connected Mac library as search seeds, plus recent uploads from up to 25 subscriptions under the current optional Google token. This is shared HikaTube library playback, not Google account watch history. Queue additions, previews and AI work are not viewing signals; do not add durable history or an inferred interest profile. Existing retention and deletion continue to remove the source activity.

Use read-only official requests and the existing short-lived token or configured public API key. No broader Google consent or TV device grant is needed. Mix sources, deduplicate, exclude already-started library videos and cap each channel at three candidates. Filter explicit Shorts titles/tags; the Data API has no authoritative Shorts field, so this is not a guarantee that every short-form video is detectable. Never substitute the Popular chart. Empty states invite watching/searching or signing in; provider failures remain retryable without changing the selected feed.

Bound collection and provider calls: at most two topic searches, 25 subscription channels with three uploads each, four concurrent upload requests, at most 100 candidates and pages of 20. Coalesce concurrent builds; keep at most 16 ten-minute snapshots and 32 one-hour topic results in RAM. An hourly topic cache avoids repeating searches on every feed refresh. Cursors are opaque, token-hash-bound and expire with their snapshot; stale or wrong-account cursors return 410 with a refresh action. Current account/backend scope checks discard late native responses. Raw tokens are not persisted. Authentication rejection is fatal; other source failures may return usable recommendations marked partial. No queue, watch, media or AI mutations occur during feed generation.

The info sheet identifies HikaTube recommendations and their actual contributing sources; the main feed stays concise. Keep `personalized_home_feed=false` because the official API still cannot supply YouTube’s own Home algorithm, and expose `hikatube_recommendations` separately. The experimental TV Home endpoint may remain for diagnostics but is no longer the default native path. The supported API’s Home limitation is documented in [activities.list](https://developers.google.com/youtube/data/reference/rest/v3/activities/list); bounded discovery also accounts for the separate search quota described in [quota costs](https://developers.google.com/youtube/data/determine_quota_cost). Tests and actual deployment evidence belong in [verification](VERIFICATION.md).
