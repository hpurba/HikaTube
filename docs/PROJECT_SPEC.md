# HikaTube — Project Specification

## Project overview

Build **HikaTube**, a personal iOS video-streaming application with a companion backend hosted as a Dockerized service on the user's local Mac mini. The iOS app should closely reproduce the familiar YouTube iOS experience while adding a queue for videos that the backend preloads for streaming and an AI-generated, spoiler-inclusive video overview.

The complete source code will live in a new GitHub repository named **`hikatube`**.

## Product goals

1. Preserve the familiar YouTube iOS browsing and viewing experience as closely as feasible.
2. Let the user queue videos of interest and see when each one is ready to stream from the local backend.
3. Provide reliable local streaming of queued, preloaded videos.
4. Offer a transcript-based AI summary—including spoilers—so the user can decide whether to keep watching.
5. Deliver an operational iOS app and backend service, not just a prototype or design.

## Target system

- **Client:** iOS application named HikaTube.
- **Backend:** Dockerized service running on the user's local Mac mini.
- **Repository:** New GitHub repository named `hikatube`, containing all project code and setup/deployment documentation.
- **Media acquisition:** Backend uses `yt-dlp` to retrieve queued videos when permitted and technically supported.
- **Transcription:** Use a free web-service API to obtain a video's audio transcript when available.
- **AI overview:** Send transcript content to the user's existing OpenAI API account for a spoiler-inclusive summary. Use dedicated credentials in the backend environment. Keep them out of source control.

## iOS application requirements

### YouTube-like experience

Retain the major YouTube iOS application features and familiar interaction patterns, including:

- Home/feed content that reflects what the user would normally see in YouTube.
- Video browsing and detail/viewing screens.
- Comments.
- Casting to supported devices.
- Full-screen viewing.
- Playback metrics and standard player controls.
- Timeline scrubbing and fast-forwarding.
- Playlist access and saving videos to the user's playlists.
- A queue/preload status indicator showing whether a video is queued, downloading, ready to stream, or failed.
- An AI overview/summary entry point for a video.
- No ad slots in the HikaTube app experience.

The visual and interaction target is close YouTube iOS parity, with HikaTube branding and the queue, local-streaming, and AI-overview additions.

### Playback speed

- Provide playback speeds from **0.5× through 5×**, in **0.25× increments**.
- Make the selected speed visible and easy to change during playback.
- Ensure playback speed works with streamed/preloaded content and standard player controls.

### YouTube account and library

- The user wants to use their YouTube login.
- Preserve the user's normal feed and allow videos to be saved into their YouTube playlists.
- Retain comments and other account-linked functionality where feasible.
- Use an authorized sign-in/authorization flow; never collect or store the user's YouTube password directly.

## Backend requirements

### Queue and download lifecycle

- Accept videos queued from the iOS app.
- Track and expose queue/download state to the client.
- Use `yt-dlp` to download or prepare the requested content for local streaming, subject to source availability, user authorization, and applicable platform restrictions.
- Store media durably on the Mac mini using a documented, configurable storage location.
- Expose a readiness status and stream endpoint for each successfully prepared video.
- Report failures clearly (for example, unavailable video, unsupported source, transcript unavailable, or download failure) and support retry/removal where appropriate.

### Streaming

- Stream prepared video from the Mac mini backend to the iOS app.
- Support seeking/scrubbing and playback-rate changes, including the full requested 0.5×–5× range.
- Define secure local-network access and document any remote-access setup separately; do not expose the service publicly by default.

### Transcript and AI overview

- Obtain transcripts through a free transcript web-service API when available.
- Submit transcript text to the user's OpenAI API for a concise overview that includes spoilers and helps assess whether to continue watching.
- Display the overview in the app and associate it with the corresponding video.
- Handle missing transcripts, API errors, rate limits, and summary failures gracefully; the video should remain usable without an overview.
- Make the spoiler-inclusive nature clear in the UI before the user opens the summary.

## Deployment and operations

- Run the backend and its required dependencies through Docker on the local Mac mini.
- Provide reproducible setup, configuration, startup, update, backup, and troubleshooting instructions in the repository.
- Provide health/readiness checks and useful logs without leaking tokens, API keys, or private account data.
- Document required ports, storage needs, environment variables, and recovery behavior.
- Keep the service operational after ordinary container or host restarts, with queue and media persistence configured intentionally.

## Security, permissions, and content handling

- Store OpenAI and other service credentials outside Git and protect them using the host's secret/configuration mechanism.
- Use secure authentication between HikaTube and the Mac mini backend.
- Respect content ownership, authorization, service terms, and technical access controls. Do not bypass DRM, paywalls, or other access restrictions.
- Treat downloaded videos, transcripts, and generated summaries as private user data; define retention and deletion behavior.
- Clearly surface unavailable or restricted content instead of implying that every YouTube video can be downloaded or streamed.

## Feasibility items to validate before implementation

These requirements are product goals, not assumptions that every YouTube capability is available to a third-party client. Before committing to the architecture, verify the current authorized options and applicable platform rules for:

- YouTube account sign-in and access to the user's feed, playlists, and playlist writes.
- Comments and other account-linked actions.
- Casting from a third-party player.
- Preloading/streaming YouTube-hosted media through `yt-dlp`, including content, account, and device restrictions.
- Omitting ad slots while presenting a YouTube-like feed and playback experience.
- App Store requirements, branding/trade-dress considerations, and distribution constraints.
- Availability, terms, limits, and privacy properties of the chosen free transcript API.

If a requested integration is unsupported or disallowed, document the limitation and propose a compliant alternative rather than bypassing restrictions.

## Definition of done

The project is done when all of the following are true:

1. The HikaTube iOS app is installable and usable for its intended user.
2. The Dockerized Mac mini backend is operational, documented, and survives routine restarts without losing its configured queue/media state.
3. The app can queue a supported video, show its preparation status, and stream it from the backend when ready.
4. The player supports the requested controls, including playback speeds from 0.5× to 5× in 0.25× steps, scrubbing, fast-forwarding, and full-screen viewing.
5. The transcript-to-OpenAI overview flow produces and displays a spoiler-inclusive summary when transcript and API access are available, and degrades gracefully when they are not.
6. Supported account/library features work through authorized integrations, and any unavailable YouTube parity features are documented with their compliant alternatives.
7. All source code and operational documentation are in the GitHub repository `hikatube`.
8. Relevant tests, deployment checks, and an end-to-end smoke test pass and are documented.

## Implementation notes for the future builder

- Treat this document as the initial product specification; confirm open feasibility items before designing around an unverified YouTube capability.
- Keep the iOS client, backend API, queue/worker, media storage, transcript provider, and AI summary integration modular enough to test and replace independently.
- Record any necessary scope changes or product decisions in this document or in a linked decision log in the `hikatube` repository.
