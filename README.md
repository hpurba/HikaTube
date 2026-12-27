# HikaTube

HikaTube is a self-hosted video library for iPhone, Android, and Android XR. Your Mac prepares videos in the background. Watch **without ads** in the native player, switch to **Picture in Picture**, or save a copy for **offline playback**.

**Variable playback speed.** Choose speeds from **0.5× to 5×** in 0.25× steps, well beyond YouTube’s 2× limit for free accounts. Higher speeds depend on the video and device.

**AI previews** turn a transcript into a short summary. Tap **AI overview** on the watch page to reveal it, spoilers included.

## HikaTube on iPhone

<p align="center">
  <a href="docs/images/iphone/home.jpg"><img src="docs/images/iphone/home.jpg" alt="Home feed with YouTube search and a three-dot menu beside each video" width="32%"></a>
  <a href="docs/images/iphone/queue.jpg"><img src="docs/images/iphone/queue.jpg" alt="Queue with Ready and Preparing filters, reorder handles, and the mini-player above the tabs" width="32%"></a>
  <a href="docs/images/iphone/library.jpg"><img src="docs/images/iphone/library.jpg" alt="Library in the You tab with Playlists selected and a Downloads shortcut" width="32%"></a>
</p>

- **Home.** Search YouTube, then tap **••• → Add to queue** beside a video.
- **Queue.** Drag videos into order or filter by **Ready**. The mini-player stays above the tabs while you browse.
- **Library.** Browse playlists under **You** or open **Downloads** to watch saved videos offline.

<p align="center">
  <a href="docs/images/iphone/fullscreen.jpg"><img src="docs/images/iphone/fullscreen.jpg" alt="Landscape player with Picture in Picture and AirPlay at the top left, ten-second skip controls, and a speed control at the bottom right" width="80%"></a>
  <a href="docs/images/iphone/picture-in-picture.jpg"><img src="docs/images/iphone/picture-in-picture.jpg" alt="Video floating above the iPhone Home Screen in Picture in Picture" width="17%"></a>
</p>

- **Ad-free playback.** Skip ten seconds in either direction, change speed with the dial, or stream to a TV with AirPlay.
- **Picture in Picture.** Tap the overlapping rectangles next to **×** to keep watching while you use another app.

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
