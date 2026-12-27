# HikaTube for Android

HikaTube uses the same Mac backend as the iOS app. The XR interface is a resizable Android panel designed for devices such as XREAL Aura. The playback surface accepts the device’s standard touch and hand-pointer input. Android 9 (API 28) or later is required.

## Install and connect

1. [Build the debug APK](#build-and-test) or [sign your own release](#sign-a-release). Transfer the APK to your device, open it from Downloads or Files, and select **Install**.
2. Open **HikaTube → Connection**. Enter your own backend’s HTTPS origin and its `HIKATUBE_API_TOKEN`. The example `https://video.example.org` is a placeholder. Verify the address before selecting **Save and test**. The app checks server health, readiness and authentication.
3. Open **Queue** to play a prepared video, or use **Browse** to search. For subscriptions, playlists and saves to YouTube, [configure Google access](#google-account-setup) and select **Sign in with Google** in Connection.

The device must be able to reach the backend over its network or VPN. The backend’s `HIKATUBE_PUBLIC_BASE_URL` must match the HTTPS origin entered in the app so signed video links resolve to the same server. The app encrypts the backend token using Android Keystore. See the [backend setup guide](../backend/README.md).

With USB or wireless debugging enabled and an authorized device connected, you can install the debug build directly from the `android/` directory.

```sh
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

## Playback on glasses

| Action | Control |
| --- | --- |
| Play or pause | Tap anywhere on the video. With the picture focused, press Space, Enter or the center button on a directional pad. |
| Rewind 10 seconds | Double-tap the left half of the picture or press Left. |
| Advance 10 seconds | Double-tap the right half or press Right. |
| Enlarge the picture | Choose **Full screen**. |
| Hide or show the playback controls | Select **Hide controls** at the bottom right of the player. Select **Controls** in the same corner to bring them back. |
| Browse while watching | Use **Back** to minimize the active player. Tap its title to expand it. |
| Switch playback speed | Select **1×** or **2×** beside **Options**. For quarter-step adjustments, open **Options → Playback speed**. |
| Choose audio output or play the next queue item | Open **Options** below the picture. Picture-in-picture is available on devices that support it. |

## Library and discovery

- **Browse** includes For you recommendations, Popular, search, subscriptions and channel pages. Feed options control muted previews and the subscription feed source. For you draws from HikaTube library playback and optionally your signed-in subscriptions.
- **Watch** includes related videos, top or newest comments, channel links, sharing and playlist saves. The spoiler overview uses the Mac’s configured transcript and summary services. You can also supply your own transcript.
- **Queue** supports adding permitted URLs, following preparation progress, retrying failed downloads, filtering, changing the order and deleting prepared media. YouTube acquisition depends on your backend configuration.
- **Library** contains playlists and device downloads. In a playlist, select **Add to queue** beside a video to queue it and keep browsing. **Save offline** copies a ready video to private device storage. Playback events sync to the original backend when connected. Played downloads expire at the earlier of 48 hours after first playback and one hour after completion.

## Build and test

Use JDK 21, the Android SDK platform for API 35 and Build Tools 35.0.0. Set `JAVA_HOME` and `ANDROID_HOME` for your installation. From the repository root, run the contract checks, unit tests, lint and debug build with the checked-in Gradle wrapper.

```sh
python3 android/scripts/test_contract.py
cd android
./gradlew testDebugUnitTest lintDebug assembleDebug assembleDebugAndroidTest
```

The debug APK is `app/build/outputs/apk/debug/app-debug.apk`. To run Android instrumentation tests with an authorized device or emulator connected, run `./gradlew connectedDebugAndroidTest` from this directory.

### Sign a release

Set `HIKATUBE_SIGNING_DIR` to an absolute directory outside the repository containing `hikatube-release.p12` and `store-password`. The PKCS#12 keystore uses the alias `hikatube` and the password in that file for both store and key. Keep the same signing key for updates installed over an existing release.

```sh
HIKATUBE_SIGNING_DIR=/absolute/path/to/signing ./gradlew assembleRelease
"$ANDROID_HOME/build-tools/35.0.0/apksigner" verify --print-certs app/build/outputs/apk/release/app-release.apk
```

With signing configured, the installable APK is `app/build/outputs/apk/release/app-release.apk`. A build without `HIKATUBE_SIGNING_DIR` produces an unsigned release for separate signing.

### Google account setup

In the app’s Google Cloud project, enable the YouTube Data API v3, configure the OAuth consent screen and register an **Android** OAuth client for the package `app.hikatube.hiketune` with the signing certificate’s **SHA-1** fingerprint. The `apksigner` command above prints the fingerprint for the actual APK. Register each debug or replacement signing certificate used for Google account access. A project in testing mode must include the intended Google account among its test users. Read access powers subscriptions and playlists. The app asks for additional write access when the user subscribes or saves to a playlist. [Google’s Android authorization guide](https://developer.android.com/identity/authorization)

## Device verification

Use a fresh emulator to check navigation, playback gestures, speed controls and offline playback. Verify hand tracking on physical XR hardware and Google consent with your own test account.

The optional `LiveBackendReadTest` skips unless the app’s cache directory on the test device contains `live-connection.json`. That file contains a backend origin and bearer token. Keep it outside the repository, use a test server you control and remove the file from the device after testing.
