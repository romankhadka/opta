import Testing

@testable import OptaCore

@Suite("Keyboard shortcut interpreter")
struct KeyboardShortcutInterpreterTests {
    private static let tab: Int64 = 48
    private static let grave: Int64 = 50
    private static let escape: Int64 = 53
    private static let letterA: Int64 = 0

    private var interpreter = KeyboardShortcutInterpreter()

    @Test("Option+Tab cycles forward and releasing Option commits")
    mutating func cyclesAndCommits() {
        #expect(interpreter.modifiersChanged(.option).command == nil)

        let press = interpreter.keyPressed(keyCode: Self.tab, modifiers: .option)
        #expect(press.command == .cycleAllApplications(.forward))
        #expect(press.swallowsEvent)

        let release = interpreter.modifiersChanged([])
        #expect(release.command == .commit)
        #expect(!release.swallowsEvent)
    }

    @Test("Option+` cycles the current application")
    mutating func cyclesCurrentApplication() {
        let press = interpreter.keyPressed(keyCode: Self.grave, modifiers: .option)

        #expect(press.command == .cycleCurrentApplication(.forward))
        #expect(press.swallowsEvent)
    }

    @Test("a disabled current-application shortcut leaves the dead key alone")
    mutating func passesDeadKeyWhenDisabled() {
        interpreter.currentApplicationShortcutEnabled = false

        let press = interpreter.keyPressed(keyCode: Self.grave, modifiers: .option)

        #expect(press.command == nil)
        #expect(!press.swallowsEvent)
        #expect(interpreter.modifiersChanged([]).command == nil)
    }

    @Test("ordinary typing passes through without waking the switcher")
    mutating func passesOrdinaryTyping() {
        for modifiers: KeyboardShortcutModifiers in [[], .shift, .option, .command, [.option, .shift]] {
            _ = interpreter.modifiersChanged(modifiers)
            let press = interpreter.keyPressed(keyCode: Self.letterA, modifiers: modifiers)
            #expect(press.command == nil)
            #expect(!press.swallowsEvent)
        }

        // Option was held above, but nothing cycled, so there is nothing to
        // commit.
        #expect(interpreter.modifiersChanged([]).command == nil)
    }

    @Test("Tab with Command or Control belongs to someone else", arguments: [
        [.option, .command], [.option, .control], .command, [],
    ] as [KeyboardShortcutModifiers])
    mutating func ignoresOtherTabChords(modifiers: KeyboardShortcutModifiers) {
        let press = interpreter.keyPressed(keyCode: Self.tab, modifiers: modifiers)

        #expect(press.command == nil)
        #expect(!press.swallowsEvent)
    }

    @Test("Escape is taken only while the switcher is open")
    mutating func escapeCancelsOnlyAnOpenSession() {
        #expect(!interpreter.keyPressed(keyCode: Self.escape, modifiers: []).swallowsEvent)

        _ = interpreter.keyPressed(keyCode: Self.tab, modifiers: .option)
        let cancel = interpreter.keyPressed(keyCode: Self.escape, modifiers: .option)
        #expect(cancel.command == .cancel)
        #expect(cancel.swallowsEvent)

        #expect(!interpreter.keyPressed(keyCode: Self.escape, modifiers: .option).swallowsEvent)
        #expect(interpreter.modifiersChanged([]).command == nil)
    }

    /// The main thread may still be opening the switcher when these keys
    /// arrive, so nothing it reports can be needed to handle them.
    @Test("Shift and Escape work before the main thread reported anything")
    mutating func handlesKeysImmediatelyAfterTheFirstPress() {
        _ = interpreter.keyPressed(keyCode: Self.tab, modifiers: .option)

        #expect(interpreter.modifiersChanged([.option, .shift]).command == .cycleActiveSession(.backward))
        #expect(interpreter.keyPressed(keyCode: Self.escape, modifiers: [.option, .shift]).command == .cancel)
    }

    @Test("Shift+Tab after a Shift step moves back once")
    mutating func absorbsTabAfterShiftStep() {
        _ = interpreter.keyPressed(keyCode: Self.tab, modifiers: .option)
        _ = interpreter.modifiersChanged([.option, .shift])

        let absorbed = interpreter.keyPressed(keyCode: Self.tab, modifiers: [.option, .shift])
        #expect(absorbed.command == nil)
        #expect(absorbed.swallowsEvent)

        #expect(
            interpreter.keyPressed(keyCode: Self.tab, modifiers: [.option, .shift]).command
                == .cycleAllApplications(.backward)
        )
    }

    @Test("Option+Shift+Tab opens the switcher backward")
    mutating func opensBackward() {
        #expect(interpreter.modifiersChanged([.option, .shift]).command == nil)
        #expect(
            interpreter.keyPressed(keyCode: Self.tab, modifiers: [.option, .shift]).command
                == .cycleAllApplications(.backward)
        )
    }

    @Test("a session ended by a click stops taking Escape")
    mutating func endedSessionReleasesEscape() {
        let press = interpreter.keyPressed(keyCode: Self.tab, modifiers: .option)

        interpreter.endSession(press.sessionID)

        #expect(!interpreter.keyPressed(keyCode: Self.escape, modifiers: .option).swallowsEvent)
    }

    @Test("a late ending of an older session leaves the new one open")
    mutating func ignoresLateEndingOfOlderSession() {
        let first = interpreter.keyPressed(keyCode: Self.tab, modifiers: .option)
        _ = interpreter.modifiersChanged([])
        let second = interpreter.keyPressed(keyCode: Self.tab, modifiers: .option)
        #expect(first.sessionID != second.sessionID)

        interpreter.endSession(first.sessionID)

        #expect(interpreter.keyPressed(keyCode: Self.escape, modifiers: .option).command == .cancel)
    }

    /// The click ends the session while a Tab is already queued behind it.
    /// That Tab reopens the switcher, so the release must still close it.
    @Test("releasing Option commits even when a click ended the session first")
    mutating func commitsAfterClickRace() {
        let press = interpreter.keyPressed(keyCode: Self.tab, modifiers: .option)

        interpreter.endSession(press.sessionID)

        #expect(interpreter.modifiersChanged([]).command == .commit)
    }

    @Test("Escape and Shift work in a switcher that reopened after a click")
    mutating func reopenedSessionTakesKeys() {
        let press = interpreter.keyPressed(keyCode: Self.tab, modifiers: .option)
        interpreter.endSession(press.sessionID)

        interpreter.sessionDidOpen(press.sessionID)

        #expect(
            interpreter.modifiersChanged([.option, .shift]).command == .cycleActiveSession(.backward)
        )
        #expect(interpreter.keyPressed(keyCode: Self.escape, modifiers: .option).command == .cancel)
    }

    @Test("a late opening does not revive a session a key already closed", arguments: [true, false])
    mutating func lateOpeningKeepsSessionClosed(closesWithEscape: Bool) {
        let press = interpreter.keyPressed(keyCode: Self.tab, modifiers: .option)
        if closesWithEscape {
            _ = interpreter.keyPressed(keyCode: Self.escape, modifiers: .option)
        } else {
            _ = interpreter.modifiersChanged([])
        }

        interpreter.sessionDidOpen(press.sessionID)

        #expect(!interpreter.keyPressed(keyCode: Self.escape, modifiers: []).swallowsEvent)
    }

    @Test("commits when Option was released while the tap was off")
    mutating func commitsReleaseMissedByTheTap() {
        _ = interpreter.keyPressed(keyCode: Self.tab, modifiers: .option)

        #expect(interpreter.eventsWereMissed(optionIsDown: true).command == nil)
        #expect(interpreter.eventsWereMissed(optionIsDown: false).command == .commit)
        #expect(interpreter.eventsWereMissed(optionIsDown: false).command == nil)
    }
}
