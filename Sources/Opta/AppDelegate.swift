import AppKit
import OptaCore
import OSLog

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let logger = Logger.opta(category: "switcher")
    private let windowProvider = SystemWindowProvider()
    private let windowActivator = WindowActivator()
    private let overlayController = SwitcherOverlayController()
    private let recencyHistory = WindowRecencyHistory()
    private var keyboardEventTap: KeyboardEventTap?
    private var statusMenuController: StatusMenuController?
    private let keyboardCaptureStartupPolicy = KeyboardCaptureStartupPolicy()
    private var keyboardCapturePollTimer: Timer?
    private var keyboardCaptureHelpWasShown = false
    private var isEvaluatingKeyboardCapture = false
    private var inputMonitoringGranted = false
    private var pollsSinceInputMonitoringCheck = 0
    private var keyboardSessionID = 0
    private var focusTrackerIsRunning = false
    private let currentApplicationShortcut = CurrentApplicationShortcutController(
        store: UserDefaultsCurrentApplicationShortcutStore()
    )
    private lazy var cycler = WindowCycler(provider: windowProvider, recencyHistory: recencyHistory)
    private lazy var coordinator = SwitcherCoordinator(cycler: cycler)
    private let focusFollowsCloseSetting = UserDefaultsFocusFollowsCloseSetting()
    private lazy var focusFollowsClose = FocusFollowsCloseController(
        setting: focusFollowsCloseSetting,
        cycler: cycler,
        activator: windowActivator,
        onWindowActivated: { [weak self] windowID in
            self?.recencyHistory.record(windowID: windowID)
        }
    )
    private lazy var focusTracker = WindowFocusTracker(
        onWindowFocused: { [weak self] windowID in
            self?.recencyHistory.record(windowID: windowID)
        },
        onWindowClosed: { [weak self] windowID, processIdentifier in
            self?.focusFollowsClose.windowDidClose(windowID: windowID, processIdentifier: processIdentifier)
        }
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusMenuController = StatusMenuController(
            currentApplicationShortcutController: currentApplicationShortcut,
            focusFollowsCloseSetting: focusFollowsCloseSetting,
            onCurrentApplicationShortcutChanged: { [weak self] isEnabled in
                self?.keyboardEventTap?.setCurrentApplicationShortcutEnabled(isEnabled)
            }
        )
        _ = PermissionManager.requestKeyboardCapturePermissions()
        PermissionManager.requestScreenRecordingPermissionIfNeeded()

        evaluateKeyboardCapture()
        startKeyboardCapturePolling()
    }

    // macOS grants and revokes keyboard capture whenever the user edits Privacy
    // & Security, and `tccutil reset` can revoke it under a running Opta. A
    // single check during launch left the menu bar icon in place with a
    // shortcut that silently did nothing until the user relaunched, so the
    // permission state is polled and the tap follows it.
    private func startKeyboardCapturePolling() {
        let timer = Timer(
            timeInterval: KeyboardCaptureStartupPolicy.pollInterval,
            repeats: true
        ) { [weak self] _ in
            // The timer fires on the main run loop it is added to below.
            MainActor.assumeIsolated {
                self?.evaluateKeyboardCapture()
            }
        }

        // Lets macOS fold the wakeup into others it already has scheduled.
        timer.tolerance = KeyboardCaptureStartupPolicy.pollInterval / 4

        // Common modes keep the poll alive while a menu is tracking or the
        // permission alert is up.
        RunLoop.main.add(timer, forMode: .common)
        keyboardCapturePollTimer = timer
    }

    private func evaluateKeyboardCapture() {
        // The help alert runs modally and pumps the run loop, so the poll can
        // fire again while it is up.
        guard !isEvaluatingKeyboardCapture else {
            return
        }

        isEvaluatingKeyboardCapture = true
        defer { isEvaluatingKeyboardCapture = false }

        let permissionState = currentKeyboardCapturePermissionState()
        let step = keyboardCaptureStartupPolicy.step(
            permissionState: permissionState,
            tapIsRunning: keyboardEventTap?.isRunning ?? false,
            helpWasShown: keyboardCaptureHelpWasShown
        )

        switch step {
        case .startTap:
            startKeyboardCapture()
        case .stopTap:
            stopKeyboardCapture()
        case .showHelpAndWait:
            showKeyboardCaptureHelp(permissionState: permissionState)
        case .idle:
            keyboardEventTap?.enableIfNeeded()
        case .wait:
            break
        }
    }

    private func currentKeyboardCapturePermissionState() -> KeyboardCapturePermissionState {
        pollsSinceInputMonitoringCheck += 1
        if keyboardCaptureStartupPolicy.shouldCheckInputMonitoring(
            tapIsRunning: keyboardEventTap?.isRunning ?? false,
            pollsSinceLastCheck: pollsSinceInputMonitoringCheck
        ) {
            inputMonitoringGranted = PermissionManager.isInputMonitoringTrusted
            pollsSinceInputMonitoringCheck = 0
        }

        return KeyboardCapturePermissionState(
            accessibilityGranted: PermissionManager.isAccessibilityTrusted,
            inputMonitoringGranted: inputMonitoringGranted
        )
    }

    private func startKeyboardCapture() {
        if !focusTrackerIsRunning {
            focusTracker.start()
            focusTrackerIsRunning = true
        }

        let eventTap = keyboardEventTap ?? makeKeyboardEventTap()
        keyboardEventTap = eventTap
        eventTap.setCurrentApplicationShortcutEnabled(currentApplicationShortcut.isEnabled)

        guard eventTap.start() else {
            // macOS reports the permission as granted yet refuses the tap. Say
            // so once; the poll keeps trying so a settings change recovers.
            logger.error("keyboard event tap refused despite granted permissions")
            showKeyboardCaptureHelp(permissionState: PermissionManager.keyboardCapturePermissionState)
            return
        }

        // Arm the help again so a later revocation is reported.
        keyboardCaptureHelpWasShown = false
        logger.info("keyboard event tap running")
        prewarmOverlay()
    }

    private func stopKeyboardCapture() {
        logger.error("keyboard capture permission was revoked; tearing the tap down")
        keyboardEventTap?.stop()
        // No key can close an open switcher any more.
        endSession()
    }

    private func showKeyboardCaptureHelp(permissionState: KeyboardCapturePermissionState) {
        guard !keyboardCaptureHelpWasShown else {
            return
        }

        keyboardCaptureHelpWasShown = true
        PermissionManager.showKeyboardCaptureHelp(permissionState: permissionState)
    }

    private func makeKeyboardEventTap() -> KeyboardEventTap {
        KeyboardEventTap { [weak self] command, sessionID in
            self?.handle(command, sessionID: sessionID)
        }
    }

    private func handle(_ command: KeyboardShortcutCommand, sessionID: Int) {
        // A command can still be queued when the tap is torn down. No key
        // could close the switcher it would open.
        guard keyboardEventTap?.isRunning == true else {
            return
        }

        keyboardSessionID = sessionID

        switch command {
        case .cycleAllApplications(let direction):
            cycleAllApplications(direction: direction)
        case .cycleCurrentApplication(let direction):
            cycleCurrentApplication(direction: direction)
        case .cycleActiveSession(let direction):
            cycleActiveSession(direction: direction)
        case .commit:
            commitSelection()
        case .cancel:
            cancelSelection()
        }
    }

    /// Renders the switcher once off screen. The first window list, icon and
    /// SwiftUI layout in a process cost several times more than later ones,
    /// and this keeps that cost out of the user's first key press.
    private func prewarmOverlay() {
        overlayController.prewarm(
            session: WindowCycleSession(windows: windowProvider.availableWindows().filter(\.isCyclable))
        )
    }

    private func cycleAllApplications(direction: WindowCycleDirection) {
        let measurement = PerformanceMetrics.begin("CycleAllApplications")
        defer { PerformanceMetrics.end(measurement) }

        let session = coordinator.press(scope: .allApplications, direction: direction)
        logger.debug(
            "cycle all direction=\(String(describing: direction), privacy: .public) windows=\(session.windows.map(\.id).description, privacy: .public) selected=\(session.selectedWindow?.id ?? 0, privacy: .public)"
        )
        show(session: session)
    }

    private func cycleCurrentApplication(direction: WindowCycleDirection) {
        let measurement = PerformanceMetrics.begin("CycleCurrentApplication")
        defer { PerformanceMetrics.end(measurement) }

        guard let frontmostProcessIdentifier = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            endSession()
            return
        }

        let session = coordinator.press(
            scope: .currentApplication(processIdentifier: frontmostProcessIdentifier),
            direction: direction
        )
        logger.debug(
            "cycle current pid=\(frontmostProcessIdentifier, privacy: .public) direction=\(String(describing: direction), privacy: .public) windows=\(session.windows.map(\.id).description, privacy: .public) selected=\(session.selectedWindow?.id ?? 0, privacy: .public)"
        )
        show(session: session)
    }

    private func cycleActiveSession(direction: WindowCycleDirection) {
        let measurement = PerformanceMetrics.begin("CycleActiveSession")
        defer { PerformanceMetrics.end(measurement) }

        guard let session = coordinator.advanceActiveSession(direction) else {
            return
        }

        logger.debug(
            "cycle active direction=\(String(describing: direction), privacy: .public) selected=\(session.selectedWindow?.id ?? 0, privacy: .public)"
        )
        show(session: session)
    }

    private func show(session: WindowCycleSession) {
        guard !session.windows.isEmpty else {
            endSession()
            return
        }

        overlayController.show(
            session: session,
            onHoverWindow: { [weak self] windowID in
                self?.select(windowID: windowID)
            },
            onClickWindow: { [weak self] windowID in
                self?.select(windowID: windowID)
                self?.commitSelection()
            }
        )
        keyboardEventTap?.sessionDidOpen(keyboardSessionID)
    }

    private func select(windowID: UInt32) {
        guard let session = coordinator.select(windowID: windowID) else {
            return
        }

        overlayController.update(session: session)
    }

    private func commitSelection() {
        let selectedWindow = coordinator.release()
        endSession()

        guard let selectedWindow else {
            return
        }

        if windowActivator.activate(selectedWindow) {
            logger.debug(
                "record selected window=\(selectedWindow.id, privacy: .public) app=\(selectedWindow.applicationName, privacy: .public) title=\(selectedWindow.displayTitle, privacy: .public)"
            )
            recencyHistory.record(windowID: selectedWindow.id)
        }
    }

    private func cancelSelection() {
        endSession()
    }

    /// Closes the switcher everywhere. The keyboard event tap already knows
    /// about an ending that came from a key; telling it again is harmless.
    private func endSession() {
        coordinator.cancel()
        keyboardEventTap?.endSession(keyboardSessionID)
        overlayController.hide()
    }
}
