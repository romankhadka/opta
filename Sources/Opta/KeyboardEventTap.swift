import ApplicationServices
import OptaCore
import os

/// Captures the switcher shortcuts system-wide.
///
/// macOS holds every keystroke, in every application, until an active event
/// tap has answered. The tap therefore runs on a thread of its own: on the
/// main thread, one slow window list, capture or unresponsive application
/// would delay the user's typing by the same amount, and after a second macOS
/// would switch the tap off. The callback only updates a small state machine
/// and hands the resulting command to the main thread.
@MainActor
final class KeyboardEventTap {
    private let context: KeyboardEventTapContext
    private var installation: Installation?

    private struct Installation {
        let port: CFMachPort
        let runLoop: CFRunLoop
    }

    /// `onCommand` receives each command with the id of the session it belongs
    /// to, on the main thread and in the order the keys were pressed.
    init(onCommand: @escaping @MainActor @Sendable (KeyboardShortcutCommand, Int) -> Void) {
        context = KeyboardEventTapContext(onCommand: onCommand)
    }

    /// Whether a tap is installed right now. `stop()` clears the installation,
    /// so this also reports false after a teardown.
    var isRunning: Bool {
        installation != nil
    }

    func setCurrentApplicationShortcutEnabled(_ enabled: Bool) {
        context.interpreter.withLock { $0.currentApplicationShortcutEnabled = enabled }
    }

    /// Reports that the switcher is on screen for a session.
    func sessionDidOpen(_ sessionID: Int) {
        context.interpreter.withLock { $0.sessionDidOpen(sessionID) }
    }

    /// Reports a session that ended without a keyboard event.
    func endSession(_ sessionID: Int) {
        context.interpreter.withLock { $0.endSession(sessionID) }
    }

    func start() -> Bool {
        guard installation == nil else {
            return true
        }

        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: KeyboardEventMask.keyboardCaptureEvents,
            callback: keyboardEventTapCallback,
            userInfo: Unmanaged.passUnretained(context).toOpaque()
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }

        context.port = port
        let runLoop = runEventThread(source: source)
        CGEvent.tapEnable(tap: port, enable: true)
        installation = Installation(port: port, runLoop: runLoop)

        return true
    }

    func stop() {
        guard let installation else {
            return
        }

        self.installation = nil
        CGEvent.tapEnable(tap: installation.port, enable: false)
        CFMachPortInvalidate(installation.port)
        CFRunLoopStop(installation.runLoop)
    }

    /// Switches the tap back on when macOS disabled it. The callback already
    /// does this when macOS tells it, so this only covers a missed notice.
    func enableIfNeeded() {
        guard let installation, !CGEvent.tapIsEnabled(tap: installation.port) else {
            return
        }

        CGEvent.tapEnable(tap: installation.port, enable: true)
        context.reconcileMissedEvents()
    }

    /// Starts the thread that services the tap and returns its run loop.
    private func runEventThread(source: CFRunLoopSource) -> CFRunLoop {
        // Written once before the semaphore is signalled and read only after.
        nonisolated(unsafe) var threadRunLoop: CFRunLoop?
        nonisolated(unsafe) let source = source
        let runLoopIsReady = DispatchSemaphore(value: 0)

        // The thread keeps the context alive for as long as the callback can
        // run, because the tap itself holds only an unretained pointer.
        let thread = Thread { [context] in
            withExtendedLifetime(context) {
                threadRunLoop = CFRunLoopGetCurrent()
                CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
                runLoopIsReady.signal()
                CFRunLoopRun()
            }
        }
        thread.name = "Opta keyboard event tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        runLoopIsReady.wait()

        return threadRunLoop!
    }
}

/// The part of the tap its callback uses, off the main thread.
private final class KeyboardEventTapContext: @unchecked Sendable {
    let interpreter = OSAllocatedUnfairLock(initialState: KeyboardShortcutInterpreter())
    // Written before the event thread starts, read only on that thread.
    var port: CFMachPort?
    private let onCommand: @MainActor @Sendable (KeyboardShortcutCommand, Int) -> Void

    init(onCommand: @escaping @MainActor @Sendable (KeyboardShortcutCommand, Int) -> Void) {
        self.onCommand = onCommand
    }

    /// Returns whether the event must be withheld from the focused application.
    func handle(type: CGEventType, event: CGEvent) -> Bool {
        let response: KeyboardShortcutInterpreter.Response
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let port {
                CGEvent.tapEnable(tap: port, enable: true)
            }

            reconcileMissedEvents()
            return false
        case .flagsChanged:
            let modifiers = KeyboardShortcutModifiers(event.flags)
            response = interpreter.withLock { $0.modifiersChanged(modifiers) }
        case .keyDown:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let modifiers = KeyboardShortcutModifiers(event.flags)
            response = interpreter.withLock { $0.keyPressed(keyCode: keyCode, modifiers: modifiers) }
        default:
            return false
        }

        deliver(response)
        return response.swallowsEvent
    }

    /// Catches up with an Option release that happened while the tap was off.
    func reconcileMissedEvents() {
        let optionIsDown = CGEventSource.flagsState(.combinedSessionState).contains(.maskAlternate)
        deliver(interpreter.withLock { $0.eventsWereMissed(optionIsDown: optionIsDown) })
    }

    private func deliver(_ response: KeyboardShortcutInterpreter.Response) {
        if let command = response.command {
            // The main queue is first in, first out, so a release can never
            // overtake the cycle key before it.
            DispatchQueue.main.async { [onCommand] in
                MainActor.assumeIsolated {
                    onCommand(command, response.sessionID)
                }
            }
        }
    }
}

private extension KeyboardShortcutModifiers {
    init(_ flags: CGEventFlags) {
        self = []
        if flags.contains(.maskAlternate) { insert(.option) }
        if flags.contains(.maskShift) { insert(.shift) }
        if flags.contains(.maskCommand) { insert(.command) }
        if flags.contains(.maskControl) { insert(.control) }
    }
}

private let keyboardEventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }

    let context = Unmanaged<KeyboardEventTapContext>.fromOpaque(userInfo).takeUnretainedValue()
    return context.handle(type: type, event: event) ? nil : Unmanaged.passUnretained(event)
}
