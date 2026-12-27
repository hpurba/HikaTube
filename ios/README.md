# HikaTube for iOS

A native SwiftUI app for iOS 17 and later. The interface has four tabs: Home, Queue, Downloads, and You. All native video cards, comments, playlists, queue state, and overviews come from the configured backend; there is no sample catalog. Home offers For you, Subscriptions and Popular beneath one search bar, with feed details available through its info button.

## Build and install

Build 18 enables downward video swipes to minimize from native fullscreen as well as inline playback. The toolbar clipboard button adds its copied HTTPS URL to the Mac download queue in one tap. It shows progress/success/error feedback and keeps the current playback and screen in place; manual URL submission also queues without opening the watch page. An empty or invalid link can still be corrected in the add form.

Build 15 stabilizes menu actions during background updates, shows immediate save feedback, and rejects stale account/connection requests. Downloads recovers and caches thumbnails from local video files, including older saves. Build 16 removes the duplicate fullscreen header and its separate timer. AVKit owns fullscreen controls and their visibility; the same player returns inline after native Close. Closing while landscape suppresses immediate fullscreen reentry until portrait or an explicit Full screen action. Build 17 also keeps mini-player restoration from briefly opening fullscreen during its resize animation. It retains build 14’s For you, Subscriptions and Popular choices beneath Home’s search bar. The bottom tabs are Home, Queue, Downloads and You. Queue contains Mac videos; Downloads contains saved iPhone copies and sequential transfer progress. Settings remains under You. Immediate swipe deletion, paginated comments and topic-based suggestions are retained. HikaTube recommendations, channel pages, muted previews, Picture in Picture, the persistent mini-player, and the existing app identity and storage are retained. See [verification](../docs/VERIFICATION.md) for regression results and device checks.

1. Install full Xcode 16 or newer and open `HikaTube.xcodeproj`. Command Line Tools alone cannot build an iOS app or run XCTest.
2. Allow Xcode to resolve the official [Google Sign-In SDK](https://github.com/google/GoogleSignIn-iOS) and the local `HikaTubeCore` Swift package.
3. Select the **HikaTube** scheme and an iPhone simulator, then Run. A Google account is optional for private queue playback.
4. For a physical iPhone, select your Apple development team in Signing & Capabilities, choose a unique bundle ID if necessary, enable Developer Mode on the iPhone, connect it, and Run. Apple signing and provisioning must use your own account. This repository does not include a signed IPA.
5. Open **You → Settings** in HikaTube. Enter the backend origin and the `HIKATUBE_API_TOKEN` value from your private backend environment, then tap **Save and test connection**.

The checked-in Xcode project is generated from `project.yml`. After adding files or changing build settings, regenerate it with:

```sh
brew install xcodegen
xcodegen generate --spec ios/project.yml
```

Run that command from the repository root. `Config/Local.xcconfig` is optional and excluded from source control.

### Server addresses

- Simulator on the same Mac: `http://127.0.0.1:8765` (the fallback default), using the locally published backend port.
- For remote iPhone access, configure [your own HTTPS gateway](../docs/PUBLIC_HTTPS.md) and enter its origin in Settings. Replace the example `https://video.example.org` with your actual address. Keep the Mac awake and online with the backend and tunnel running. Bind Docker’s published port to Mac loopback.
- Local-network development: a deliberately reachable `.local` hostname or private LAN address can be used on a trusted network. The iPhone's `127.0.0.1` points to the iPhone itself; it cannot reach the Mac's default loopback-only backend through that address.

To prefill your HTTPS origin, set `HIKATUBE_DEFAULT_BACKEND_URL` in the ignored `Config/Local.xcconfig`. Replace the domain in `https:/$()/video.example.org` with yours. The `$()` keeps Xcode from treating `//` as a comment. Never put the access token in a build setting or the app bundle. On upgrade, an iPhone replaces a saved loopback address with this configured origin and preserves its Keychain token. Custom nonloopback addresses stay unchanged. Without a configured address, a new device installation starts with an empty address and rejects loopback before making requests.

The app permits local-network HTTP for development. HTTP does not encrypt either backend or Google access tokens. Prefer HTTPS for normal use. The app refuses HTTP backend origins outside private-network address ranges and never follows API redirects with bearer credentials. App Transport Security enables local networking, without a global arbitrary-load exception.

## Google / YouTube account

Use the [official iOS Google Sign-In setup guide](https://developers.google.com/identity/sign-in/ios/start-integrating) and [incremental authorization guide](https://developers.google.com/identity/sign-in/ios/api-access).

1. Enable YouTube Data API v3 in your Google Cloud project and configure its OAuth consent screen. For a testing consent screen, add the Google account you will use as a test user.
2. Create an **iOS** OAuth client for bundle ID `app.hikatube.ios` (or the exact bundle ID you chose).
3. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and set `GOOGLE_CLIENT_ID`, `GOOGLE_REVERSED_CLIENT_ID`, and your Apple development team. The reversed client ID is the redirect URL scheme supplied by Google, beginning with `com.googleusercontent.apps.`.
4. Rebuild, save your backend connection in Settings, and choose **Sign in with Google**. Do not paste Google passwords or access tokens into the app.

The Google button is enabled only after the backend health, readiness, and authenticated configuration checks succeed and this build has Google OAuth configured. Saving a URL or token invalidates the previous connection result until testing finishes.

The SDK handles authorization and refresh credentials. HikaTube asks for `youtube.readonly` when signing in. Saving to a playlist or changing a subscription requests `youtube.force-ssl` incrementally at the moment of the write action. Each YouTube API request refreshes the short-lived access token if needed, then sends it to your configured backend in `X-YouTube-Access-Token`. HikaTube’s own backend token remains a separate device Keychain item. Google **Sign out** clears the SDK account locally; **Disconnect Google account** revokes authorization.

The Home tab defaults to **For you**, a HikaTube-generated mix of recent playback in the connected Mac library and the current Google account’s subscription uploads. It does not call TV Home or require another Google grant. Public recommendations from existing library activity can work while signed out when the backend has a YouTube API key; sign-in adds subscription uploads. The info sheet identifies the source and explains that Mac library activity is shared, not YouTube account watch history. An empty feed offers Search and, when appropriate, Sign in. Provider failures preserve For you with Retry and an explicit Show Popular action; expired pagination offers Refresh feed. Account and backend changes discard in-flight responses.

All three Home feed choices and search results automatically request another page near the end. Subscriptions tries TVHTML5 `FEsubscriptions` when enabled, then the official recent-uploads feed on supported provider failures; its info sheet offers an official-source preference. The native For you feed does not use the TV Home endpoint. The backend collects no Google refresh credentials, TV device-code grants or cookies.

Subscriptions provides an experimental TV feed when enabled and a selectable official-API feed that aggregates recent public uploads from followed channels. The app enumerates the playlist library, then loads compact playlist rows near the end of the current page, with Show more/Retry available. Loaded results remain available when a later page fails. Save to playlist previews the video, lets you select a destination, and requests write permission only after you tap Save. Comments open in a sheet with Top/Newest sorting and explicit pagination. The watch page’s More like this section loads real search-based suggestions separately from playback; it excludes the current video, deduplicates pages and offers retry. These are not YouTube’s personalized watch-page recommendations. No ad, Shorts, upload or like/dislike interaction is added. Refresh generations prevent stale pending pages from appending to refreshed results. Comments are read-only. Google watch-history mutation, dedicated Watch Later/Shorts views, upload, live chat, account management and Chromecast are not implemented. Actual provider quotas and permissions govern these calls.

## Channels and feed previews

Tap a channel name or avatar to open its profile. Recent uses the uploads playlist, with date-sorted channel search for an unavailable uploads playlist. Popular uses the official channel view-count ranking; that API limits channel searches to 500 results. Continuations preserve their source, and Refresh/Retry retain valid results. Subscribe/Unsubscribe resolves the current account’s subscription at the server; stale consent/token responses cannot write against another account or backend. Unsubscribe asks for confirmation.

Only one muted feed preview plays at a time. A mostly visible thumbnail must settle before its preview is requested; scrolling away cancels resolution and clears its player item. Settings offers Wi-Fi only (default), Always on and Off. Backgrounding, active watch playback, sheets, Low Power Mode, Low Data Mode and Reduce Motion stop previews. Existing ready media can be reused without queue or retention changes. Otherwise the backend resolves a public video-only H.264 stream of at most 360p/30fps, retains its URL briefly in memory, and relays signed byte ranges without storing a full video. Unsupported videos retain their thumbnails. Resolution and bandwidth depend on the public connection; native YouTube preview latency, captions and exact behavior are not claimed.

## Playback and queue

Tap a supported video in a feed, playlist or queue to open its single watch page. The app reuses a matching queued item or sends `download_requested=true` automatically, shows real preparation progress on the Mac and starts inline native playback when ready. There is no ownership checkbox or automatic rights attestation. The clipboard button adds a copied HTTPS source directly to the download queue without opening playback. Direct-media hosts must be allowed by the backend. Experimental YouTube acquisition requires remote downloads and a separate experimental opt-in. Both settings default to off. The legacy written-approval flag is separate from this opt-in. Account-only, paywalled and protected downloads remain unsupported. Open in YouTube remains available.

In portrait, the native player stays pinned above scrollable title/channel metadata, relative publication age, description, spoiler overview and comments. Comments load independently and offer Load More and recoverable errors. Valid official timestamps supply ages such as “2 weeks ago”; experimental TV cards may provide bounded explicit publication text. Missing/invalid metadata is not converted into an invented date. The watch page exposes playback speed, skip, AirPlay, Full screen, Playlist, Save to iPhone, Spoilers and Delete from Mac actions. Queue rows have a More menu for downloads, details, movement and confirmed deletion. In All, drag the native reorder handle, or use Move up/Move down/Move to bottom in the menu; filtered views are not reorderable. Polling cannot overwrite an in-flight reorder. A full left swipe deletes immediately; deletion through the More menu asks for confirmation. Successful deletion removes associated managed media, transcript and overview.

The player uses a short-lived signed URL without the permanent backend bearer. Rotate to landscape or choose Full screen to expand the same session; returning restores the watch page without a separate player being created for that transition. Native AVKit fullscreen remains available. Swiping down over the inline or fullscreen video, or tapping its inline down chevron, minimizes the same player above the tabs. Tapping the mini-player restores it; play/pause and Close remain available. Opening a channel minimizes playback and routes within the current tab. Automatic Picture in Picture and background audio are enabled for supported native playback; actual activation depends on iOS and its Picture in Picture setting. Closing or replacing the player stops the old session. Retained playback continues its autoplay and watch reporting while minimized or in PiP. Playback failures show Retry playback, which obtains a fresh signed link, rather than requiring a separate queue-detail-to-player flow.

Autoplay next downloaded video follows the ready downloaded queue snapshot without wrapping. It uses a usable local copy first, otherwise requests a valid signed stream URL, and skips items removed or no longer ready. While disconnected it advances past unavailable remote-only candidates to later usable saved copies. Each next item resets actual-playback observation and reports its own start and natural finish; choosing Next does not finish the previous item or alter an existing retention deadline. Autoplay can be disabled, and pending advancement is cancelled on explicit Close or replacement, not simply on minimizing.

Experimental YouTube output targets H.264/AAC fast-start MP4 at up to 720 pixels high and 30 fps, with 1200 kbps video, 96 kbps audio and two Mac encoding threads. Newly prepared experimental downloads use closed GOPs with two-second keyframes. Streaming requires the Mac to stay awake and online. Sustained playback depends on the available upload and tunnel bandwidth.

The native player provides seeking and standard controls, plus 15-second skip actions, a visible speed selector, AirPlay and playback diagnostics on the watch page. The exact speed list is 0.5× through 5× in 0.25× steps. Rates above 2× are enabled only when AVPlayer reports fast-forward support; actual performance and audio at high rates depend on the media, network and device. Native fullscreen speed controls use the same available list. AirPlay is separate from Chromecast. When playing a Mac stream, the receiving device must reach its signed URL; offline-copy AirPlay behavior still needs testing on the actual receiver.

### Optional iPhone copies

Open the **Downloads** tab, immediately right of Queue, for all available iPhone copies and transfer progress. Saved copies are accessible even while signed out or disconnected from the Mac.

Choose **Save to iPhone** on a ready watch page or queue row. HikaTube downloads the prepared MP4 using a short-lived signed link; keep the app open until it appears under **On this iPhone** in the **Downloads** tab. Saving uses your current network, including cellular, and shows progress, Cancel and Retry. Additional taps queue videos in order, with one save running at a time. Waiting videos show Queued and can be cancelled separately; completion, failure or cancellation advances to the next video. Fresh links and retention checks are requested only when each video reaches the front. The 8 GB per-video limit and 512 MB storage reserve still apply. Keep the app open: these are foreground transfers, and pending requests or partial downloads are not restored after termination.

Completed copies and saved metadata/available overview survive relaunch in the app's private Application Support directory, protected until the first device unlock and marked for exclusion from device backup. Apple treats that flag as guidance, so it is not an absolute guarantee about every backup/restore.

The atomic manifest contains the clean original backend origin and queue identity, never bearer credentials or signed/source/thumbnail URLs. Open a saved entry while disconnected to use its local file immediately; it takes priority over streaming on the same watch page. Saved metadata and overviews remain available offline; fresh comments/transcripts/overviews need the original Mac connection.

The ready-stream path also starts before optional metadata requests, and a bounded memory-only cache warms private stream tickets for at most two ready videos. That cache warms URL metadata; it does not preload media or persist links. It holds at most four tickets, keys them by original backend and settings revision, requires more than 60 seconds of remaining validity and is bypassed by Retry playback. Network playback requests an eight-second forward-buffer preference (local files use AVPlayer’s default), and app skip/seek calls are coalesced with a 0.25-second tolerance. These are scheduling/buffering preferences, not a latency guarantee; the Mac, gateway, media and phone still determine performance.

**Remove from iPhone** removes only the local copy. A full left swipe in Downloads removes that copy immediately; the More menu retains its confirmation. Removing the currently playing local copy closes that player. Other videos and Mac streaming continue. **Delete from Mac** removes the server item and private data; it requires the original connection and leaves any separate iPhone copy governed by its existing removal deadline. Offline watch events enter the same durable, original-origin outbox for later sync, while the phone records and enforces its own first-play/finish clocks immediately. Saving or replaying cannot reset an already-known Mac deadline. Expired copies are blocked and removed while HikaTube is active or when it reopens; pending saves also cancel when their deadline is observed during cleanup or transfer progress. iOS may delay physical deletion while the app is suspended. The player has an independent local-access monitor through fullscreen, so a slow network metadata request does not extend local playback access.

### Automatic removal

The backend removes each started queue item at the earlier of **one hour after finishing** or **two days after its first playback**. Unplayed items remain in the queue. Replays do not extend a deadline. Queue details display the server's scheduled removal time. Cleanup deletes the prepared copy, transcript, overview, and queue entry; it does not delete an original source or existing backup.

The native player reports a start only after media time actually advances during playback. Opening or buffering a stream does not count. Completion uses AVPlayer's notification for the current item reaching its end, including native controls and AirPlay when the device receives that notification. Seeking, pausing, and dismissing the player do not mark a video finished. Playback that occurs entirely outside this app cannot be observed.

Watch events include their observation time and are stored in a durable outbox before delivery. Temporary failures get three bounded delivery attempts; further retries run while the app is open, on reconnect, and on the next foreground session. Permanent errors such as an invalid device clock need correction and a manual retry. The queue, player, and Settings show a warning while activity is waiting to sync. **Keep or reopen HikaTube until that warning clears.** iOS can suspend a closed/background app, so events cannot reach an offline Mac until the app runs and reconnects. Once delivered, the Mac enforces the original event deadlines without requiring the app to remain open; already-expired events can result in immediate cleanup.

The outbox stores only the clean backend origin, queue identifier, event, UUID, and observation time in app-local UserDefaults. It never stores a bearer token, Google credential, source URL, or signed stream URL. Changing the backend preserves events for their original origin and does not deliver them to the new backend.

Opening a video automatically requests its transcript and spoiler overview; reveal the collapsed Spoilers panel to read the result. The backend durably queues the intent even while the video downloads, waits for ready media, and reuses cached/in-flight work. Feed rendering and GET polling do not generate every queued item's overview. Waiting/download errors and provider failures are visible; Retry transcript and overview is explicit, and retrying a failed download reissues intent. No endless provider retry loop runs in the background. Provider configuration, audio/size limits and quotas still apply.

Depending on configuration, transcription sends captions/URLs or extracted audio to the chosen provider and OpenAI receives transcript text. **Transcript and overview tools** provides a pasted-transcript fallback; saving text requests generation automatically. The text remains labelled as spoiler-inclusive AI output. Provider errors do not prevent playback. Deleting the item removes its managed media, transcript, checkpoints and overview from the backend; provider-side retention remains separate.

## Verification

On a Mac with full Xcode:

```sh
swift test --package-path ios
xcodebuild -project ios/HikaTube.xcodeproj -scheme HikaTube \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

For the portable core checks on a Mac with only Command Line Tools:

```sh
ios/scripts/test-core.sh
```

The portable tests cover credential-safe origin validation, local HTTP boundaries, media URL rules, exact speed steps, seek bounds, duration formatting, backend queue/video decoding, playback lifecycle boundaries, durable event timestamp round trips, offline manifest/retention invariants and scoped stream-ticket expiry. Native transfer, local-file playback and watch-page lifecycle checks are separate; consult the verification report for the current result rather than inferring a pass from test source. The portable smoke runner passes without XCTest. Simulator/device execution requires full Xcode or macOS CI; syntax parsing alone does not validate Apple-framework type checking.

Before normal use, run the [end-to-end smoke test](../docs/VERIFICATION.md#end-to-end-checks) with the generated test clip. Verify playback, seek, high-rate availability, a full-screen transition, AirPlay on your actual receiving device, summary generation with your configured services, playlist saving after Google consent, and separate Mac/iPhone deletion. For build 5, also save a ready video, confirm completion, reopen it disconnected, test local seek/fullscreen/autoplay, reconnect to sync pending activity, and verify the displayed removal deadline survives relaunch. Accessibility uses system controls, Dynamic Type fonts, explicit playback action labels, and textual status alongside color.

## Distribution

The bundled privacy manifest declares the app’s use of UserDefaults for settings and disk-space checks before/during explicit offline saves. Google’s SDK includes its own manifest. These files do not replace App Store privacy disclosures, an actual privacy policy for the deployed backend/providers, Google OAuth consent verification, Apple account/signing, or App Review. The account and AI integrations need your credentials and deployment-specific review before distribution.
