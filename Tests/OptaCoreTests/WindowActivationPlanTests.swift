import Testing

@testable import OptaCore

@Suite("Window activation plan")
struct WindowActivationPlanTests {
    @Test("fronts the selected window through the window server before raising it")
    func frontsThroughWindowServer() {
        let performer = RecordingWindowActivationPerformer(windowServerIsAvailable: true)

        WindowActivationPlan.activate(using: performer)

        #expect(performer.steps == [.bringWindowToFront, .raiseFrontedWindow])
    }

    @Test("asks nothing of the application before the window server fronts the window")
    func frontsBeforeLocatingTheWindow() {
        let performer = RecordingWindowActivationPerformer(
            windowServerIsAvailable: true,
            windowIsLocatable: false
        )

        WindowActivationPlan.activate(using: performer)

        #expect(performer.steps.first == .bringWindowToFront)
        #expect(!performer.steps.contains(.locateWindow))
    }

    @Test("activates only the application when neither path finds the window")
    func activatesApplicationWithoutAMatch() {
        let performer = RecordingWindowActivationPerformer(
            windowServerIsAvailable: false,
            windowIsLocatable: false
        )

        WindowActivationPlan.activate(using: performer)

        #expect(performer.steps == [.bringWindowToFront, .locateWindow, .activateApplication])
    }

    @Test("does not activate the application when the window server fronted the window")
    func skipsApplicationActivationAfterWindowServer() {
        let performer = RecordingWindowActivationPerformer(windowServerIsAvailable: true)

        WindowActivationPlan.activate(using: performer)

        #expect(!performer.steps.contains(.activateApplication))
    }

    @Test("raises the selected window before the application is activated")
    func raisesBeforeActivating() throws {
        let performer = RecordingWindowActivationPerformer(windowServerIsAvailable: false)

        WindowActivationPlan.activate(using: performer)

        let raiseIndex = try #require(performer.steps.firstIndex(of: .raiseWindow))
        let activateIndex = try #require(performer.steps.firstIndex(of: .activateApplication))

        #expect(raiseIndex < activateIndex)
    }

    @Test("activates the application exactly once without the window server")
    func activatesOnce() {
        let performer = RecordingWindowActivationPerformer(windowServerIsAvailable: false)

        WindowActivationPlan.activate(using: performer)

        #expect(performer.steps.filter { $0 == .activateApplication }.count == 1)
    }

    @Test("focuses the selected window after the application is activated")
    func focusesAfterActivating() throws {
        let performer = RecordingWindowActivationPerformer(windowServerIsAvailable: false)

        WindowActivationPlan.activate(using: performer)

        let activateIndex = try #require(performer.steps.firstIndex(of: .activateApplication))

        #expect(performer.steps.suffix(from: activateIndex).contains(.focusWindow))
    }
}

private final class RecordingWindowActivationPerformer: WindowActivationPerforming {
    enum Step {
        case bringWindowToFront
        case raiseFrontedWindow
        case locateWindow
        case raiseWindow
        case focusWindow
        case activateApplication
    }

    private let windowServerIsAvailable: Bool
    private let windowIsLocatable: Bool
    private(set) var steps: [Step] = []

    init(windowServerIsAvailable: Bool, windowIsLocatable: Bool = true) {
        self.windowServerIsAvailable = windowServerIsAvailable
        self.windowIsLocatable = windowIsLocatable
    }

    func bringWindowToFront() -> Bool {
        steps.append(.bringWindowToFront)
        return windowServerIsAvailable
    }

    func raiseFrontedWindow() {
        steps.append(.raiseFrontedWindow)
    }

    func locateWindow() -> Bool {
        steps.append(.locateWindow)
        return windowIsLocatable
    }

    func raiseWindow() {
        steps.append(.raiseWindow)
    }

    func focusWindow() {
        steps.append(.focusWindow)
    }

    func activateApplication() {
        steps.append(.activateApplication)
    }
}
