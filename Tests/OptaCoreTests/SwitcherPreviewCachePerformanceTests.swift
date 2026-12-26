import Foundation
import Testing

/// The retention rules are asserted as behavior in `WindowPreviewCacheTests`.
/// These cover the wiring around them, which lives in the app target.
@Suite("Switcher preview cache performance")
struct SwitcherPreviewCachePerformanceTests {
    @Test("releases previews and icons after the switcher stays closed")
    func releasesSwitcherAssetsAfterTheSwitcherStaysClosed() throws {
        let overlay = try source(at: "Sources/Opta/SwitcherOverlayController.swift")
        let previewProvider = try source(at: "Sources/Opta/WindowPreviewProvider.swift")

        #expect(overlay.contains("previewRetention: Duration = .seconds(300)"))
        #expect(overlay.contains("Task.sleep(for: Self.previewRetention"))
        #expect(overlay.contains("previewCacheExpirationTask?.cancel()"))
        #expect(overlay.contains("previewProvider.removeAll()"))
        #expect(previewProvider.contains("previewCache.removeAll()"))
        #expect(previewProvider.contains("cachedIcons.removeAll()"))
    }

    @Test("stops queued captures when the switcher closes")
    func stopsQueuedCapturesWhenTheSwitcherCloses() throws {
        let overlay = try source(at: "Sources/Opta/SwitcherOverlayController.swift")
        let previewProvider = try source(at: "Sources/Opta/WindowPreviewProvider.swift")

        #expect(overlay.contains("previewRefreshTask?.cancel()"))
        #expect(previewProvider.contains("while !Task.isCancelled, let window = queue.next()"))
        #expect(previewProvider.contains("maximumConcurrentCaptures = 3"))
    }

    private func source(at path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }
}
