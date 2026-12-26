/// The modifier keys the switcher shortcuts care about.
public struct KeyboardShortcutModifiers: OptionSet, Equatable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let option = KeyboardShortcutModifiers(rawValue: 1 << 0)
    public static let shift = KeyboardShortcutModifiers(rawValue: 1 << 1)
    public static let command = KeyboardShortcutModifiers(rawValue: 1 << 2)
    public static let control = KeyboardShortcutModifiers(rawValue: 1 << 3)
}

/// What the switcher must do in response to a keyboard event.
public enum KeyboardShortcutCommand: Equatable, Sendable {
    case cycleAllApplications(WindowCycleDirection)
    case cycleCurrentApplication(WindowCycleDirection)
    case cycleActiveSession(WindowCycleDirection)
    case commit
    case cancel
}

/// Turns raw keyboard events into switcher commands.
///
/// The event tap runs on its own thread so that a busy main thread cannot
/// delay the user's typing. The decision to swallow an event is therefore made
/// before the main thread has seen the previous one, and cannot wait for it to
/// report that the switcher opened. The interpreter tracks the session itself:
/// a cycle key opens one, releasing Option or pressing Escape closes it, and
/// the main thread reports only the endings the keyboard cannot see.
public struct KeyboardShortcutInterpreter: Sendable {
    public struct Response: Equatable, Sendable {
        public let command: KeyboardShortcutCommand?
        /// Whether the focused application must not receive the event.
        public let swallowsEvent: Bool
        /// The session the command belongs to; see `endSession(_:)`.
        public let sessionID: Int
    }

    private static let tabKeyCode: Int64 = 48
    private static let graveKeyCode: Int64 = 50
    private static let escapeKeyCode: Int64 = 53

    /// When false, Option+` passes through so the grave-accent dead key keeps
    /// working for typing à/è/ì/ò/ù.
    public var currentApplicationShortcutEnabled = true

    private var sessionID = 0
    private var sessionIsActive = false
    // Outlives `sessionIsActive`: a click can end the session on the main
    // thread while another cycle key is already on its way there and reopens
    // the switcher. Releasing Option must still close it.
    private var cycledDuringOptionHold = false
    private var shiftBackwardStepGate = ShiftBackwardStepGate()

    public init() {}

    public mutating func modifiersChanged(_ modifiers: KeyboardShortcutModifiers) -> Response {
        guard modifiers.contains(.option) else {
            return optionReleased()
        }

        let stepsBack = shiftBackwardStepGate.shiftChanged(
            isDown: modifiers.contains(.shift),
            sessionIsActive: sessionIsActive
        )
        return passing(stepsBack ? .cycleActiveSession(.backward) : nil)
    }

    public mutating func keyPressed(
        keyCode: Int64,
        modifiers: KeyboardShortcutModifiers
    ) -> Response {
        // Escape dismisses the switcher without activating anything. It is
        // intercepted only while a session is open, so normal Escape keeps
        // working everywhere else.
        if keyCode == Self.escapeKeyCode {
            guard sessionIsActive else {
                return passing(nil)
            }

            sessionIsActive = false
            cycledDuringOptionHold = false
            return swallowing(.cancel)
        }

        guard modifiers.contains(.option), modifiers.isDisjoint(with: [.command, .control]) else {
            return passing(nil)
        }

        let direction: WindowCycleDirection = modifiers.contains(.shift) ? .backward : .forward
        switch keyCode {
        case Self.tabKeyCode:
            return cycle(.cycleAllApplications(direction), modifiers: modifiers)
        case Self.graveKeyCode where currentApplicationShortcutEnabled:
            return cycle(.cycleCurrentApplication(direction), modifiers: modifiers)
        default:
            return passing(nil)
        }
    }

    /// Reconciles with the real modifier state after macOS disabled the tap.
    /// Option can be released while no events arrive, which would leave the
    /// switcher open until the next Option press.
    public mutating func eventsWereMissed(optionIsDown: Bool) -> Response {
        optionIsDown ? passing(nil) : optionReleased()
    }

    /// Reports that the switcher is on screen for a session. A cycle key can
    /// still be on its way to the main thread when a click or an empty window
    /// list ends its session there, and then opens the switcher again. Escape
    /// and Shift have to work in it, unless a key closed the session already.
    public mutating func sessionDidOpen(_ openedSessionID: Int) {
        guard openedSessionID == sessionID, cycledDuringOptionHold else {
            return
        }

        sessionIsActive = true
    }

    /// Reports that a session ended without a keyboard event: the user clicked
    /// a tile, or there was no window to show. A report for an older session
    /// arrives late and must not close the one opened since.
    public mutating func endSession(_ endedSessionID: Int) {
        guard endedSessionID == sessionID else {
            return
        }

        sessionIsActive = false
    }

    private mutating func cycle(
        _ command: KeyboardShortcutCommand,
        modifiers: KeyboardShortcutModifiers
    ) -> Response {
        guard shiftBackwardStepGate.cycleKeyPressed(shiftIsDown: modifiers.contains(.shift)) else {
            return swallowing(nil)
        }

        if !sessionIsActive {
            sessionID += 1
            sessionIsActive = true
        }

        cycledDuringOptionHold = true
        return swallowing(command)
    }

    private mutating func optionReleased() -> Response {
        let commits = cycledDuringOptionHold
        cycledDuringOptionHold = false
        sessionIsActive = false
        shiftBackwardStepGate.reset()
        return passing(commits ? .commit : nil)
    }

    private func passing(_ command: KeyboardShortcutCommand?) -> Response {
        Response(command: command, swallowsEvent: false, sessionID: sessionID)
    }

    private func swallowing(_ command: KeyboardShortcutCommand?) -> Response {
        Response(command: command, swallowsEvent: true, sessionID: sessionID)
    }
}
