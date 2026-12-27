# Verifying HikaTube

Use a disposable checkout and library for smoke tests. Keep credentials, real account responses, screenshots of signed-in sessions, device logs and test result bundles private.

## Reproduce

With Docker Compose running, start in the repository root.

```sh
./scripts/setup.sh
./scripts/check.sh
```

The checks exercise storage, backup and restore, HTTPS configuration and gateway helpers. They run the backend in a container with networking disabled, including media processing, overview generation with simulated provider responses, and watch-based cleanup. The script also checks the Swift core and builds for the iOS simulator when the toolchain is available.

For native playback tests and Android checks, follow the [iOS](../ios/README.md#verification) and [Android](../android/README.md#build-and-test) guides. The [workflows](../.github/workflows) list the exact CI steps.

## End-to-end checks

With a fresh configuration and no production service using the same Compose project or port, run the following.

```sh
docker compose up -d --build
curl --fail http://127.0.0.1:8765/readyz
python3 scripts/smoke_test.py
```

The smoke test imports a short synthetic MP4, checks signed byte ranges, restarts the API to test persistence, and removes the test entry. It uses the local `.env` file and needs no provider account.

The optional network test runs in a temporary library.

```sh
docker compose exec -T api python < scripts/download_smoke_test.py
```

The test uses the *Sintel* trailer, © Blender Foundation, under [CC BY 3.0](https://durian.blender.org/sharing/). Previous checks verified download, preparation, signed ranges and deletion for this fixture. Other sources have their own rights, access and format constraints.

## Device checklist

- Connect to your own HTTPS origin. Verify that unauthenticated requests to `/api/v1/config` fail and the app can connect with a valid API token.
- Play a short imported video. Check scrubbing, speed, rotation, mini-player, Picture in Picture, queue ordering and autoplay on the target device.
- Save a second video, disconnect, relaunch, and play it offline. Reconnect and check that playback events sync and replay does not extend the removal deadline.
- If enabled, test Google consent and playlists with a test account. Check AI output using material you can share with the configured providers. Live calls may incur costs.
- Verify backup and restore with a separate, empty data directory. With external storage, also test an unavailable drive before relying on unattended operation.

## Selected iOS regression results

These are historical results for specific builds. Rerun the checks above after changing the app or deployment.

### Build 12 — sequential iPhone downloads

The download queue processes one transfer at a time. Tests covered cancellation, retry and advancing after failure. The build passed 161 native tests and 76 portable tests.

### Build 13 — search-first feeds and cheaper overviews

The backend suite passed 407 tests, and the app passed 161 native tests and 76 portable tests. A separate live summary request completed with the configured model. One request cannot establish general summary quality or cost.

### Build 15 — interaction reliability and full-stack review

The review covered queue menu interactions, stale account responses, offline thumbnails, duplicate search requests and avoiding unnecessary transcript reads. The container suite passed 420 tests. The final native run passed 179 playback and library tests. SQLite write contention and provider response buffering remain considerations for larger deployments.

### Builds 16–18 — fullscreen and mini-player

Build 16 removed duplicate fullscreen controls. Build 17 fixed an orientation change when restoring the mini-player and passed 191 native and six UI tests. Build 18 added fullscreen swipe minimization and clipboard queueing. It passed 26 focused device tests. The new touch-driven fullscreen swipe test compiled but still needs a simulator or device run.

See [platform limitations](FEASIBILITY.md) and [design decisions](DECISIONS.md) for the scope of the integrations.
