# HikaTube

HikaTube is a self-hosted video library for iPhone, Android, and Android XR. Your Mac prepares videos in the background so you can stream them at home or save them for a flight.

## Highlights

- **No ads in the native player.** HikaTube adds no pre-rolls, mid-rolls, or banners to your library.
- **Picture in Picture.** Keep watching in a floating window on supported devices, or use the mini-player while you browse.
- **Offline downloads.** Save ready videos to your device and watch without a connection to your Mac.
- **AI previews.** Reveal a transcript-based summary before you commit to a long video. Spoilers stay hidden until you ask.
- **A shared queue.** Reorder videos from either device, change playback speed, and autoplay the next ready item.
- **YouTube browsing.** Search, explore channels, and connect your account for subscriptions and playlists.

## Quick start

Install Python 3 and Docker with Compose on your Mac. Start Docker, then run these commands from the repository root.

```sh
./scripts/setup.sh
docker compose up -d --build --wait
curl --fail http://127.0.0.1:8765/readyz
```

Setup generates private credentials in the Git-ignored `.env` file. The server listens on the Mac’s loopback address by default.

1. [Import your first MP4](backend/README.md#import-an-owned-or-licensed-mp4). Local playback works without Google or AI credentials.
2. [Set up HTTPS access](docs/OPERATIONS.md#iphone-and-remote-access) for your device. The iOS simulator can use `http://127.0.0.1:8765`.
3. Build the [iPhone app](ios/README.md) or [Android and XR app](android/README.md). Enter your server URL and the `HIKATUBE_API_TOKEN` from `.env` in the app.

## Good to know

**Downloads expire** one hour after you finish watching or 48 hours after playback starts, whichever comes first. Unplayed items stay in the queue.

[AI previews](backend/README.md#transcript-and-overview-behavior) are optional. Configured providers may receive audio or transcript text and charge for processing. Remote downloads and experimental YouTube features are off by default. Only download content you’re authorized to save. See [source and platform limits](docs/FEASIBILITY.md).

[Configuration and backups](docs/OPERATIONS.md) · [Backend API](backend/README.md#http-contract) · [Tests](docs/VERIFICATION.md)
