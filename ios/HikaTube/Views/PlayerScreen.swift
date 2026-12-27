import SwiftUI
import AVKit
import Combine
import HikaTubeCore

/// The same AVPlayer remains attached while AVKit presents its native fullscreen UI.
struct NativePlayer: UIViewControllerRepresentable {
    @ObservedObject var session: PlayerSession
    var onFullscreenChange: (Bool) -> Void = { _ in }
    var onRetry: (() -> Void)? = nil
    var allowsPictureInPicture = false
    var showsPlaybackControls = true
    var onPictureInPictureChange: (Bool) -> Void = { _ in }
    var onRestoreFromPictureInPicture: () -> Bool = { false }
    var onMinimize: (() -> Void)? = nil
    var fullscreenState: PlayerFullscreenState? = nil
    var onFullscreenExit: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(onFullscreenChange: onFullscreenChange, onRetry: onRetry, onPictureInPictureChange: onPictureInPictureChange, onRestoreFromPictureInPicture: onRestoreFromPictureInPicture, onMinimize: onMinimize, onFullscreenExit: onFullscreenExit) }

    func makeUIViewController(context: Context) -> NativePlayerHostController {
        let controller = AVPlayerViewController()
        controller.player = session.player
        controller.delegate = context.coordinator
        controller.showsPlaybackControls = showsPlaybackControls
        controller.allowsPictureInPicturePlayback = allowsPictureInPicture
        controller.canStartPictureInPictureAutomaticallyFromInline = allowsPictureInPicture
        // AVKit owns fullscreen presentation and every playback control.
        controller.entersFullScreenWhenPlaybackBegins = false
        controller.exitsFullScreenWhenPlaybackEnds = false
        controller.view.backgroundColor = .black
        context.coordinator.installMinimizeGesture(in: controller.view)
        controller.view.accessibilityIdentifier = "native-player-surface"
        controller.videoGravity = .resizeAspect
        configureSpeeds(controller)
        context.coordinator.updateFailureOverlay(controller, message: session.error)
        let host = NativePlayerHostController(playerController: controller, coordinator: context.coordinator)
        host.setFullscreenState(fullscreenState)
        return host
    }

    func updateUIViewController(_ host: NativePlayerHostController, context: Context) {
        let controller = host.playerController
        context.coordinator.onFullscreenChange = onFullscreenChange
        context.coordinator.onRetry = onRetry
        context.coordinator.onPictureInPictureChange = onPictureInPictureChange
        context.coordinator.onRestoreFromPictureInPicture = onRestoreFromPictureInPicture
        context.coordinator.onMinimize = onMinimize
        context.coordinator.onFullscreenExit = onFullscreenExit
        context.coordinator.updateMinimizeGesture()
        // Reapplying true on every clock sample can revive AVKit's controls and
        // prevent its own idle hiding. Only change presentation when requested.
        if controller.showsPlaybackControls != showsPlaybackControls {
            controller.showsPlaybackControls = showsPlaybackControls
        }
        if controller.allowsPictureInPicturePlayback != allowsPictureInPicture {
            controller.allowsPictureInPicturePlayback = allowsPictureInPicture
        }
        if controller.canStartPictureInPictureAutomaticallyFromInline != allowsPictureInPicture {
            controller.canStartPictureInPictureAutomaticallyFromInline = allowsPictureInPicture
        }
        if controller.player !== session.player { controller.player = session.player }
        configureSpeeds(controller)
        context.coordinator.updateFailureOverlay(controller, message: session.error)
        host.setFullscreenState(fullscreenState)
    }

    static func dismantleUIViewController(_ host: NativePlayerHostController, coordinator: Coordinator) {
        host.tearDown()
    }

    private func configureSpeeds(_ controller: AVPlayerViewController) {
        let desired = session.availableSpeeds.map { Float($0) }
        if controller.speeds.map(\.rate) != desired {
            controller.speeds = session.availableSpeeds.map { AVPlaybackSpeed(rate: Float($0), localizedName: "\(PlaybackOptions.label($0)) speed") }
        }
    }

    final class Coordinator: NSObject, AVPlayerViewControllerDelegate, UIGestureRecognizerDelegate {
        var onFullscreenChange: (Bool) -> Void
        var onRetry: (() -> Void)?
        var onPictureInPictureChange: (Bool) -> Void
        var onRestoreFromPictureInPicture: () -> Bool
        var onMinimize: (() -> Void)?
        var onFullscreenExit: () -> Void
        weak var host: NativePlayerHostController?
        var nativeFullscreen = false
        private var minimizeGesture: UIPanGestureRecognizer?
        private var failureOverlay: UIStackView?
        private var failureLabel: UILabel?
        private var retryButton: UIButton?

        init(onFullscreenChange: @escaping (Bool) -> Void, onRetry: (() -> Void)?,
             onPictureInPictureChange: @escaping (Bool) -> Void,
             onRestoreFromPictureInPicture: @escaping () -> Bool, onMinimize: (() -> Void)? = nil,
             onFullscreenExit: @escaping () -> Void = {}) {
            self.onFullscreenChange = onFullscreenChange
            self.onRetry = onRetry
            self.onPictureInPictureChange = onPictureInPictureChange
            self.onRestoreFromPictureInPicture = onRestoreFromPictureInPicture
            self.onMinimize = onMinimize
            self.onFullscreenExit = onFullscreenExit
        }

        func installMinimizeGesture(in view: UIView) {
            let gesture = UIPanGestureRecognizer(target: self, action: #selector(didPanPlayer(_:)))
            gesture.name = "HikaTubeMinimize"
            gesture.maximumNumberOfTouches = 1
            gesture.cancelsTouchesInView = false
            gesture.delaysTouchesBegan = false
            gesture.delegate = self
            view.addGestureRecognizer(gesture)
            minimizeGesture = gesture
            updateMinimizeGesture()
        }

        func updateMinimizeGesture() {
            let canMinimize = onMinimize != nil
            if minimizeGesture?.isEnabled != canMinimize { minimizeGesture?.isEnabled = canMinimize }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard onMinimize != nil,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return velocity.y > 0 && velocity.y > abs(velocity.x) * 1.5
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            Self.permitsMinimizeTouch(on: touch.view)
        }

        static func permitsMinimizeTouch(on touchedView: UIView?) -> Bool {
            var current = touchedView
            while let view = current {
                // AVKit's play, route, captions, and scrubber controls keep their
                // own gestures, including touches on labels nested inside them.
                if view is UIControl { return false }
                current = view.superview
            }
            return touchedView != nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }

        @objc func didPanPlayer(_ pan: UIPanGestureRecognizer) {
            guard pan.state == .ended, onMinimize != nil else { return }
            let translation = pan.translation(in: pan.view)
            let velocity = pan.velocity(in: pan.view)
            guard translation.y > abs(translation.x) * 1.5,
                  translation.y > 60 || (translation.y > 20 && velocity.y > 500) else { return }
            if let host { host.requestMinimize() } else { onMinimize?() }
        }

        func updateFailureOverlay(_ controller: AVPlayerViewController, message: String?) {
            if failureOverlay == nil {
                controller.loadViewIfNeeded()
                guard let host = controller.contentOverlayView else { return }
                let label = UILabel()
                label.textColor = .white
                label.numberOfLines = 0
                label.textAlignment = .center
                label.font = .preferredFont(forTextStyle: .caption1)
                label.adjustsFontForContentSizeCategory = true
                let retry = UIButton(type: .system)
                retry.setTitle("Retry playback", for: .normal)
                retry.tintColor = .white
                retry.addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .touchUpInside)
                let stack = UIStackView(arrangedSubviews: [label, retry])
                stack.axis = .vertical
                stack.spacing = 8
                stack.isLayoutMarginsRelativeArrangement = true
                stack.layoutMargins = UIEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
                stack.backgroundColor = UIColor.black.withAlphaComponent(0.88)
                stack.layer.cornerRadius = 12
                stack.translatesAutoresizingMaskIntoConstraints = false
                host.addSubview(stack)
                NSLayoutConstraint.activate([
                    stack.centerXAnchor.constraint(equalTo: host.centerXAnchor),
                    stack.centerYAnchor.constraint(equalTo: host.centerYAnchor),
                    stack.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
                    stack.leadingAnchor.constraint(greaterThanOrEqualTo: host.leadingAnchor, constant: 20),
                    stack.trailingAnchor.constraint(lessThanOrEqualTo: host.trailingAnchor, constant: -20)
                ])
                failureOverlay = stack
                failureLabel = label
                retryButton = retry
            }
            failureLabel?.text = message
            retryButton?.isHidden = onRetry == nil
            failureOverlay?.isHidden = message == nil
        }

        func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
            host?.setPictureInPictureActive(true)
            onPictureInPictureChange(true)
        }

        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
            host?.setPictureInPictureActive(false)
            onPictureInPictureChange(false)
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  failedToStartPictureInPictureWithError error: Error) {
            host?.setPictureInPictureActive(false)
            onPictureInPictureChange(false)
        }

        func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(_ playerViewController: AVPlayerViewController) -> Bool {
            false
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
            let restored = onRestoreFromPictureInPicture()
            // Let SwiftUI restore the expanded host before AVKit reattaches video.
            DispatchQueue.main.async { completionHandler(restored) }
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            host?.willBeginFullscreen(using: coordinator)
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            host?.willEndFullscreen(using: coordinator)
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  restoreUserInterfaceForFullScreenExitWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
            // The retained host remains mounted throughout native presentation.
            completionHandler(host != nil)
        }
    }
}

/// Keeps one player controller alive while UIKit moves it between inline
/// containment and a native fullscreen presentation. No playback object is
/// replaced, and no app controls are layered over AVKit's fullscreen controls.
@MainActor
final class NativePlayerHostController: UIViewController {
    enum FullscreenState: Equatable { case inline, presenting, presented, dismissing }

    let playerController: AVPlayerViewController
    private(set) var fullscreenState: FullscreenState = .inline
    private(set) var isFullscreen = false
    private let playbackCoordinator: NativePlayer.Coordinator
    private var fullscreenStateSource: PlayerFullscreenState?
    private var fullscreenRequestSubscription: AnyCancellable?
    private var windowSizeProbe: NativePlayerWindowSizeProbe?
    private var lastPresentedSize: CGSize?
    private var observedGeometryTransition: ObjectIdentifier?
    private let playbackContinuation = NativeFullscreenPlaybackContinuation()
    private var continuationCycle: UUID?
    private var injectedNativeIntent: (source: PlayerFullscreenState, cycle: UUID, revision: UInt64)?
    private var fullscreenRequested = false
    private var suppressUntilRequestClears = false
    private var appPresentation = false
    private var hostRequestedDismissal = false
    private var transitionInProgress = false
    private var transitionID = UUID()
    private var fullscreenCycle = UUID()
    private var fullscreenController: UIViewController?
    private var inlineConstraints: [NSLayoutConstraint] = []
    private var pictureInPictureActive = false
    private var pendingExitNotification = false
    private var pendingMinimize = false
    private var returningFromAppModal = false
    private var returnWasInteractive = false
    private var geometryTransitionInProgress = false
    private var geometryTransitionID = UUID()
    private var reconcileQueued = false
    private var tornDown = false
#if DEBUG && targetEnvironment(simulator)
    private var diagnosticRateObservation: NSKeyValueObservation?
    private var diagnosticControlObservation: NSKeyValueObservation?
    private(set) var debugFullscreenTrace: [String] = []
    private(set) var debugFullscreenPresentationCount = 0
#endif

    init(playerController: AVPlayerViewController, coordinator: NativePlayer.Coordinator) {
        self.playerController = playerController
        playbackCoordinator = coordinator
        super.init(nibName: nil, bundle: nil)
        coordinator.host = self
        playerController.delegate = coordinator
        installWindowSizeProbe()
        installDiagnosticObservations()
        recordDiagnosticEvent("host.init")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        attachInlineIfPossible()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        recordDiagnosticEvent("host.viewWillAppear")
        guard !tornDown, appPresentation, isFullscreen else { return }
        returningFromAppModal = true
        let cycle = fullscreenCycle
        guard let transition = transitionCoordinator else { return }
        returnWasInteractive = transition.isInteractive
        transition.animate(alongsideTransition: nil) { [weak self] context in
            guard let self, !self.tornDown, self.fullscreenCycle == cycle else { return }
            if context.isCancelled {
                self.returningFromAppModal = false
                self.returnWasInteractive = false
            } else {
                self.scheduleReconciliation()
            }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        recordDiagnosticEvent("host.viewDidAppear")
        if appPresentation && isFullscreen && fullscreenState != .presenting {
            returningFromAppModal = true
        }
        scheduleReconciliation()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // A SwiftUI update can request fullscreen before the host has a window.
        if fullscreenRequested && fullscreenState == .inline && !suppressUntilRequestClears {
            scheduleReconciliation()
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        let expected = UUID()
        geometryTransitionID = expected
        geometryTransitionInProgress = true
        recordDiagnosticEvent("geometry.begin \(size.width)x\(size.height)")
        coordinator.animate(alongsideTransition: nil) { [weak self] context in
            guard let self, !self.tornDown, self.geometryTransitionID == expected else { return }
            self.geometryTransitionInProgress = false
            self.recordDiagnosticEvent("geometry.completion cancelled=\(context.isCancelled)")
            self.reportPresentedSize(waitForTransition: false)
            self.scheduleReconciliation()
        }
    }

    func setFullscreenState(_ state: PlayerFullscreenState?) {
        guard !tornDown, fullscreenStateSource !== state else { return }
        fullscreenRequestSubscription?.cancel()
        fullscreenStateSource = state
        lastPresentedSize = nil
        guard let state else {
            fullscreenRequestSubscription = nil
            setFullscreenRequested(false)
            return
        }
        // Consume the published value; @Published emits before its backing
        // property changes, so reading `state.requested` here would be stale.
        fullscreenRequestSubscription = state.$requested.removeDuplicates().sink { [weak self] requested in
            self?.setFullscreenRequested(requested)
        }
        reportPresentedSize()
    }

    func setFullscreenRequested(_ requested: Bool) {
        guard !tornDown, requested != fullscreenRequested else { return }
        recordDiagnosticEvent("request \(fullscreenRequested)->\(requested)")
        fullscreenRequested = requested
        if !requested { suppressUntilRequestClears = false }
        scheduleReconciliation()
    }

    func setPictureInPictureActive(_ active: Bool) {
        guard !tornDown else { return }
        recordDiagnosticEvent("pictureInPicture \(active)")
        pictureInPictureActive = active
        scheduleReconciliation()
    }

    func requestMinimize() {
        guard !tornDown, playbackCoordinator.onMinimize != nil else { return }
        pendingMinimize = true
        scheduleReconciliation()
    }

    private func scheduleReconciliation() {
        guard !tornDown, !reconcileQueued else { return }
        reconcileQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reconcileQueued = false
            self.reconcilePresentation()
        }
    }

    private func reconcilePresentation() {
        guard !tornDown else { return }
        // AVKit's fullscreen delegates describe its own inline transitions;
        // ordinary UIKit modal dismissal need not call them. The presenter's
        // return lifecycle independently detects native Close, interactive
        // dismissal, and external dismiss(animated:) without polling.
        if returningFromAppModal && appPresentation && !transitionInProgress,
           playerController.presentingViewController == nil,
           !playerController.isBeingPresented, !playerController.isBeingDismissed {
            completeFullscreenExit(interactive: returnWasInteractive)
        }
        guard !transitionInProgress else { return }
        if fullscreenState == .inline {
            attachInlineIfPossible()
            guard playerController.parent === self else { return }
            if continuationCycle == fullscreenCycle {
                continuationCycle = nil
                if playbackContinuation.resumeIfNeeded(on: playerController.player) {
                    recordDiagnosticEvent("inline.playbackResumed")
                }
            }
            if pendingExitNotification {
                pendingExitNotification = false
                playbackCoordinator.onFullscreenExit()
            }
            if pendingMinimize {
                pendingMinimize = false
                playbackCoordinator.onMinimize?()
                return
            }
            guard fullscreenRequested, !suppressUntilRequestClears,
                  !geometryTransitionInProgress,
                  !pictureInPictureActive, viewIfLoaded?.window != nil,
                  !isBeingPresented, !isBeingDismissed else { return }
            // Defer while an ancestor presents another sheet. Its dismissal
            // triggers appearance/layout again without polling or a timer.
            var ancestor: UIViewController? = self
            while let controller = ancestor {
                guard controller.presentedViewController == nil else { return }
                ancestor = controller.parent
            }
            detachInline()
            invalidatePlaybackContinuation()
            fullscreenCycle = UUID()
            lastPresentedSize = nil
            appPresentation = true
            hostRequestedDismissal = false
            returningFromAppModal = false
            returnWasInteractive = false
            fullscreenState = .presenting
            fullscreenController = playerController
            playerController.modalPresentationStyle = .fullScreen
            notifyFullscreen(true)
            recordDiagnosticEvent("modal.present.begin")
            present(playerController, animated: true) { [weak self, weak controller = playerController] in
                guard let self, !self.tornDown else {
                    controller?.dismiss(animated: false)
                    return
                }
                self.recordDiagnosticEvent("modal.present.completion")
                guard self.fullscreenState == .presenting else { return }
                self.fullscreenState = .presented
                self.reportPresentedSize()
                self.scheduleReconciliation()
            }
        } else if fullscreenState == .presented && (pendingMinimize || ((appPresentation || fullscreenStateSource != nil) && !fullscreenRequested)) {
            dismissFullscreen()
        }
    }

    private func attachInlineIfPossible() {
        guard !tornDown, isViewLoaded, fullscreenState == .inline,
              playerController.parent == nil,
              playerController.presentingViewController == nil,
              !playerController.isBeingDismissed else { return }
        addChild(playerController)
        view.addSubview(playerController.view)
        playerController.view.translatesAutoresizingMaskIntoConstraints = false
        inlineConstraints = [
            playerController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            playerController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            playerController.view.topAnchor.constraint(equalTo: view.topAnchor),
            playerController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ]
        NSLayoutConstraint.activate(inlineConstraints)
        playerController.didMove(toParent: self)
        recordDiagnosticEvent("inline.attached")
    }

    private func detachInline() {
        guard playerController.parent === self else { return }
        playerController.willMove(toParent: nil)
        NSLayoutConstraint.deactivate(inlineConstraints)
        inlineConstraints.removeAll()
        playerController.view.removeFromSuperview()
        playerController.removeFromParent()
        playerController.view.translatesAutoresizingMaskIntoConstraints = true
        recordDiagnosticEvent("inline.detached")
    }

    private func dismissFullscreen() {
        guard !tornDown, !transitionInProgress,
              fullscreenState != .inline, fullscreenState != .dismissing else { return }
        fullscreenState = .dismissing
        hostRequestedDismissal = true
        capturePlaybackContinuation()
        recordDiagnosticEvent("modal.dismiss.begin")
        // For AVKit's inline fullscreen button, the transition coordinator
        // supplies the public destination controller, which may differ from
        // the retained inline player controller.
        let controller = fullscreenController ?? playerController
        let cycle = fullscreenCycle
        controller.dismiss(animated: true) { [weak self] in
            guard let self, self.fullscreenCycle == cycle else { return }
            self.recordDiagnosticEvent("modal.dismiss.completion")
            if !self.transitionInProgress { self.completeFullscreenExit(interactive: false) }
        }
    }

    func willBeginFullscreen(using transition: UIViewControllerTransitionCoordinator) {
        guard !tornDown else { return }
        recordDiagnosticEvent("avkit.willBegin interactive=\(transition.isInteractive)")
        let expected = UUID()
        if !isFullscreen {
            invalidatePlaybackContinuation()
            fullscreenCycle = UUID()
            lastPresentedSize = nil
            hostRequestedDismissal = false
            // AVKit's own inline fullscreen button is an explicit expansion
            // too. Synchronize its intent before callbacks can redraw SwiftUI,
            // so a later direct minimize/close command can dismiss this cycle.
            if !appPresentation, !fullscreenRequested,
               let state = fullscreenStateSource, !state.minimized {
                state.manualFullscreen = true
                injectedNativeIntent = (state, fullscreenCycle, state.intentRevision)
            }
        }
        transitionID = expected
        transitionInProgress = true
        fullscreenState = .presenting
        fullscreenController = transition.viewController(forKey: .to) ?? fullscreenController
        notifyFullscreen(true)
        transition.animate(alongsideTransition: nil) { [weak self] context in
            guard let self, !self.tornDown else {
                if !context.isCancelled { context.viewController(forKey: .to)?.dismiss(animated: false) }
                return
            }
            guard self.transitionID == expected else { return }
            self.recordDiagnosticEvent("avkit.begin.completion cancelled=\(context.isCancelled)")
            self.transitionInProgress = false
            if context.isCancelled {
                let hasNewerIntent = self.rollbackInjectedNativeIntent()
                self.invalidatePlaybackContinuation()
                self.appPresentation = false
                self.fullscreenState = .inline
                self.fullscreenController = nil
                self.notifyFullscreen(false)
                // Do not retry a cancelled presentation on every SwiftUI pass.
                self.suppressUntilRequestClears = self.fullscreenRequested && !hasNewerIntent
            } else {
                self.injectedNativeIntent = nil
                self.fullscreenState = .presented
                self.reportPresentedSize()
            }
            self.scheduleReconciliation()
        }
    }

    func willEndFullscreen(using transition: UIViewControllerTransitionCoordinator) {
        guard !tornDown else { return }
        recordDiagnosticEvent("avkit.willEnd interactive=\(transition.isInteractive)")
        capturePlaybackContinuation()
        let expected = UUID()
        transitionID = expected
        transitionInProgress = true
        fullscreenState = .dismissing
        let interactive = transition.isInteractive
        transition.animate(alongsideTransition: nil) { [weak self] context in
            guard let self, !self.tornDown, self.transitionID == expected else { return }
            self.recordDiagnosticEvent("avkit.end.completion cancelled=\(context.isCancelled)")
            self.transitionInProgress = false
            if context.isCancelled {
                self.invalidatePlaybackContinuation()
                self.fullscreenState = .presented
                self.scheduleReconciliation()
            } else {
                self.completeFullscreenExit(interactive: interactive)
            }
        }
    }

    private func completeFullscreenExit(interactive: Bool) {
        guard !tornDown, isFullscreen || fullscreenState != .inline else { return }
        recordDiagnosticEvent("exit.complete interactive=\(interactive)")
        transitionInProgress = false
        appPresentation = false
        returningFromAppModal = false
        returnWasInteractive = false
        fullscreenState = .inline
        fullscreenController = nil
        lastPresentedSize = nil
        observedGeometryTransition = nil
        let reportUserExit = !hostRequestedDismissal || pendingMinimize
        hostRequestedDismissal = false
        if reportUserExit {
            // Native Close and a completed swipe each report one exit. Keep a
            // local latch until SwiftUI consumes the callback and clears its
            // request, otherwise landscape layout can immediately reopen it.
            suppressUntilRequestClears = fullscreenRequested
            pendingExitNotification = true
            pendingMinimize = pendingMinimize || interactive
        }
        notifyFullscreen(false)
        scheduleReconciliation()
    }

    private func notifyFullscreen(_ active: Bool) {
        guard isFullscreen != active else { return }
#if DEBUG && targetEnvironment(simulator)
        if active && ProcessInfo.processInfo.environment["HIKATUBE_FULLSCREEN_UI_TEST"] == "1" {
            // Monotonic across trace trimming: UI acceptance can detect even
            // a brief unwanted presentation that has ended before its query.
            debugFullscreenPresentationCount += 1
        }
#endif
        isFullscreen = active
        playbackCoordinator.nativeFullscreen = active
        playbackCoordinator.updateMinimizeGesture()
        playbackCoordinator.onFullscreenChange(active)
    }

    func tearDown() {
        guard !tornDown else { return }
        recordDiagnosticEvent("host.tearDown")
        tornDown = true
        invalidatePlaybackContinuation()
        injectedNativeIntent = nil
        transitionID = UUID()
        pendingMinimize = false
        pendingExitNotification = false
        fullscreenRequestSubscription?.cancel()
        fullscreenRequestSubscription = nil
        fullscreenStateSource = nil
        windowSizeProbe?.onLayout = nil
        windowSizeProbe?.removeFromSuperview()
        windowSizeProbe = nil
        playbackCoordinator.host = nil
        playbackCoordinator.onMinimize = nil
        playbackCoordinator.updateMinimizeGesture()
        playerController.delegate = nil
        playerController.allowsPictureInPicturePlayback = false
        playerController.canStartPictureInPictureAutomaticallyFromInline = false
        playerController.player = nil
        if fullscreenState == .presented {
            (fullscreenController ?? playerController).dismiss(animated: false)
        }
        detachInline()
    }

    private func capturePlaybackContinuation() {
        guard continuationCycle != fullscreenCycle else { return }
        continuationCycle = fullscreenCycle
        if let player = playerController.player { playbackContinuation.capture(from: player) }
    }

    private func invalidatePlaybackContinuation() {
        continuationCycle = nil
        playbackContinuation.invalidate()
    }

    /// Returns true when a newer explicit command must survive cancellation.
    private func rollbackInjectedNativeIntent() -> Bool {
        guard let injected = injectedNativeIntent else { return false }
        injectedNativeIntent = nil
        guard injected.cycle == fullscreenCycle else { return false }
        guard injected.source === fullscreenStateSource,
              injected.source.intentRevision == injected.revision else { return true }
        injected.source.manualFullscreen = false
        return false
    }

    private func installWindowSizeProbe() {
        playerController.loadViewIfNeeded()
        guard let overlay = playerController.contentOverlayView else { return }
        let probe = NativePlayerWindowSizeProbe()
        probe.isUserInteractionEnabled = false
        probe.isAccessibilityElement = false
        probe.accessibilityElementsHidden = true
        probe.backgroundColor = .clear
        probe.translatesAutoresizingMaskIntoConstraints = false
        probe.onLayout = { [weak self] in self?.reportPresentedSize() }
        overlay.addSubview(probe)
        NSLayoutConstraint.activate([
            probe.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
            probe.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
            probe.topAnchor.constraint(equalTo: overlay.topAnchor),
            probe.bottomAnchor.constraint(equalTo: overlay.bottomAnchor)
        ])
        windowSizeProbe = probe
    }

    private func reportPresentedSize(waitForTransition: Bool = true) {
        guard !tornDown, isFullscreen, fullscreenState == .presented,
              !transitionInProgress, !geometryTransitionInProgress,
              let state = fullscreenStateSource else { return }
        let controller = fullscreenController ?? playerController
        if waitForTransition, let transition = controller.transitionCoordinator ?? playerController.transitionCoordinator,
           transition.isAnimated {
            let identity = ObjectIdentifier(transition as AnyObject)
            guard observedGeometryTransition != identity else { return }
            observedGeometryTransition = identity
            let cycle = fullscreenCycle
            let registered = transition.animate(alongsideTransition: nil) { [weak self] _ in
                guard let self, !self.tornDown, self.fullscreenCycle == cycle else { return }
                self.observedGeometryTransition = nil
                self.reportPresentedSize(waitForTransition: false)
            }
            if registered { return }
            observedGeometryTransition = nil
        }
        guard let window = controller.viewIfLoaded?.window ?? playerController.viewIfLoaded?.window else { return }
        let size = window.bounds.size
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              size != lastPresentedSize else { return }
        lastPresentedSize = size
        recordDiagnosticEvent("fullscreen.window \(size.width)x\(size.height)")
        state.updatePresentedSize(size)
    }

    /// Opt-in simulator diagnostics record public AVKit/AVPlayer ordering for
    /// the fullscreen interaction fixture, without changing playback behavior.
    private func installDiagnosticObservations() {
#if DEBUG && targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["HIKATUBE_FULLSCREEN_UI_TEST"] == "1",
              let player = playerController.player else { return }
        diagnosticRateObservation = player.observe(\.rate, options: [.old, .new, .prior]) { [weak self] _, change in
            let timestamp = ProcessInfo.processInfo.systemUptime
            let event = "rate prior=\(change.isPrior) old=\(change.oldValue.map(String.init(describing:)) ?? "nil") new=\(change.newValue.map(String.init(describing:)) ?? "nil")"
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.recordDiagnosticEvent(event, occurredAt: timestamp) }
            } else {
                Task { @MainActor [weak self] in
                    self?.recordDiagnosticEvent(event + " deliveredFromBackground", occurredAt: timestamp)
                }
            }
        }
        diagnosticControlObservation = player.observe(\.timeControlStatus, options: [.old, .new, .prior]) { [weak self] _, change in
            let timestamp = ProcessInfo.processInfo.systemUptime
            let event = "control prior=\(change.isPrior) old=\(change.oldValue.map { String($0.rawValue) } ?? "nil") new=\(change.newValue.map { String($0.rawValue) } ?? "nil")"
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.recordDiagnosticEvent(event, occurredAt: timestamp) }
            } else {
                Task { @MainActor [weak self] in
                    self?.recordDiagnosticEvent(event + " deliveredFromBackground", occurredAt: timestamp)
                }
            }
        }
#endif
    }

    private func recordDiagnosticEvent(_ event: String, occurredAt: TimeInterval = ProcessInfo.processInfo.systemUptime) {
#if DEBUG && targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["HIKATUBE_FULLSCREEN_UI_TEST"] == "1" else { return }
        let player = playerController.player
        let item = player?.currentItem
        let itemID = item.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        let currentTime = item?.currentTime().seconds ?? .nan
        let entry = String(format: "%.6f", occurredAt) + " \(event); state=\(fullscreenState) requested=\(fullscreenRequested) app=\(appPresentation) returning=\(returningFromAppModal) transition=\(transitionInProgress) geometryTransition=\(geometryTransitionInProgress) rate=\(player?.rate ?? 0) control=\(player?.timeControlStatus.rawValue ?? -1) time=\(currentTime) item=\(itemID) itemStatus=\(item?.status.rawValue ?? -1) error=\(player?.error != nil || item?.error != nil) presenting=\(playerController.presentingViewController != nil) beingPresented=\(playerController.isBeingPresented) beingDismissed=\(playerController.isBeingDismissed)"
        debugFullscreenTrace.append(entry)
        if debugFullscreenTrace.count > 100 { debugFullscreenTrace.removeFirst(debugFullscreenTrace.count - 100) }
#endif
    }
}

/// AVKit pauses a modal player after its public willEnd callback. Preserve only
/// the active playback captured at that callback, never a previously paused item.
@MainActor
final class NativeFullscreenPlaybackContinuation {
    private struct Snapshot {
        weak var player: AVPlayer?
        weak var item: AVPlayerItem?
        let rate: Float
        let id: UUID
    }

    private var snapshot: Snapshot?
    private var endObserver: NSObjectProtocol?

    func capture(from player: AVPlayer) {
        invalidate()
        guard player.timeControlStatus != .paused, player.rate > 0,
              let item = player.currentItem, Self.canContinue(player: player, item: item) else { return }
        let id = UUID()
        snapshot = Snapshot(player: player, item: item, rate: player.rate, id: id)
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                             object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard self?.snapshot?.id == id else { return }
                self?.invalidate()
            }
        }
    }

    @discardableResult func resumeIfNeeded(on player: AVPlayer?) -> Bool {
        let captured = snapshot
        invalidate()
        guard let captured, let player, captured.player === player,
              let item = player.currentItem, captured.item === item,
              player.timeControlStatus == .paused, player.rate == 0,
              Self.canContinue(player: player, item: item) else { return false }
        player.rate = captured.rate
        return true
    }

    func invalidate() {
        snapshot = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
    }

    private static func canContinue(player: AVPlayer, item: AVPlayerItem) -> Bool {
        guard player.error == nil, item.error == nil, item.status == .readyToPlay else { return false }
        let position = item.currentTime()
        let end = item.forwardPlaybackEndTime.isNumeric ? item.forwardPlaybackEndTime : item.duration
        return !position.isNumeric || !end.isNumeric || CMTimeCompare(position, end) < 0
    }

    deinit {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }
}

/// A passive child of AVKit's public overlay. Its layout stays active while the
/// presenting SwiftUI hierarchy is covered by the native fullscreen controller.
@MainActor
private final class NativePlayerWindowSizeProbe: UIView {
    var onLayout: (() -> Void)?
    private var reportQueued = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        scheduleReport()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scheduleReport()
    }

    private func scheduleReport() {
        guard !reportQueued else { return }
        reportQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reportQueued = false
            self.onLayout?()
        }
    }
}

struct AirPlayPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = true
        picker.tintColor = .white
        picker.activeTintColor = UIColor(Theme.accent)
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) { }
}
