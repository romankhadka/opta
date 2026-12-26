import Testing

@testable import OptaCore

@Suite("Window preview cache")
struct WindowPreviewCacheTests {
    private let start = ContinuousClock.now

    @Test("captures every window from the selected one onward")
    func capturesFromTheSelectedWindowOnward() {
        let cache = WindowPreviewCache<String>()
        let session = WindowCycleSession(windows: [1, 2, 3, 4].map { window(id: $0) }, selectedIndex: 2)

        #expect(cache.windowsToCapture(in: session, now: start).map(\.id) == [3, 4, 1, 2])
    }

    @Test("has nothing to capture without windows")
    func handlesAnEmptySession() {
        let cache = WindowPreviewCache<String>()

        #expect(cache.windowsToCapture(in: WindowCycleSession(windows: []), now: start).isEmpty)
    }

    @Test("reuses a fresh preview and captures a stale one again")
    func recapturesOnlyStalePreviews() {
        var cache = WindowPreviewCache<String>(freshness: .seconds(2))
        let session = WindowCycleSession(windows: [window(id: 1), window(id: 2)])
        cache.store("one", for: window(id: 1), capturedAt: start)
        cache.store("two", for: window(id: 2), capturedAt: start + .seconds(1))

        #expect(cache.windowsToCapture(in: session, now: start + .milliseconds(1_999)).isEmpty)
        #expect(cache.windowsToCapture(in: session, now: start + .seconds(2)).map(\.id) == [1])
    }

    @Test("keeps showing a stale preview until its replacement lands")
    func showsStalePreview() {
        var cache = WindowPreviewCache<String>(freshness: .seconds(2))
        cache.store("old", for: window(id: 1), capturedAt: start)
        let session = WindowCycleSession(windows: [window(id: 1)])

        #expect(cache.windowsToCapture(in: session, now: start + .seconds(60)).map(\.id) == [1])
        #expect(cache.preview(for: window(id: 1)) == "old")

        cache.store("new", for: window(id: 1), capturedAt: start + .seconds(60))
        #expect(cache.preview(for: window(id: 1)) == "new")
    }

    @Test("a slow old capture does not replace a newer one")
    func ignoresOlderCapture() {
        var cache = WindowPreviewCache<String>()
        cache.store("new", for: window(id: 1), capturedAt: start + .seconds(1))

        cache.store("old", for: window(id: 1), capturedAt: start)

        #expect(cache.preview(for: window(id: 1)) == "new")
    }

    @Test("forgets a window that can no longer be captured")
    func removesOneWindow() {
        var cache = WindowPreviewCache<String>()
        cache.store("one", for: window(id: 1), capturedAt: start)
        cache.store("two", for: window(id: 2), capturedAt: start)

        cache.remove(for: window(id: 1))

        #expect(cache.preview(for: window(id: 1)) == nil)
        #expect(cache.preview(for: window(id: 2)) == "two")
    }

    @Test("never shows one application's preview for another that got the same window id")
    func ignoresPreviewOfRecycledWindowID() {
        var cache = WindowPreviewCache<String>()
        cache.store("first app", for: window(id: 1, processIdentifier: 100), capturedAt: start)
        let recycled = window(id: 1, processIdentifier: 200)

        #expect(cache.preview(for: recycled) == nil)
        #expect(
            cache.windowsToCapture(in: WindowCycleSession(windows: [recycled]), now: start).map(\.id) == [1]
        )
    }

    @Test("prunes the oldest previews outside the session")
    func prunesOldestPreviewsOutsideTheSession() {
        var cache = WindowPreviewCache<String>(capacity: 1)
        for id in 1...4 {
            cache.store("\(id)", for: window(id: UInt32(id)), capturedAt: start + .seconds(id))
        }

        // Window 1 is the oldest, but it is on screen.
        cache.prune(keeping: WindowCycleSession(windows: [window(id: 1)]))

        #expect(cache.count == 2)
        #expect(cache.preview(for: window(id: 1)) == "1")
        #expect(cache.preview(for: window(id: 4)) == "4")
    }

    @Test("releases everything on demand")
    func removesAll() {
        var cache = WindowPreviewCache<String>()
        cache.store("one", for: window(id: 1), capturedAt: start)

        cache.removeAll()

        #expect(cache.count == 0)
    }
}

private func window(id: UInt32, processIdentifier: Int32 = 100) -> WindowSnapshot {
    WindowSnapshot(
        id: id,
        processIdentifier: processIdentifier,
        applicationName: "App",
        title: "Window \(id)",
        isOnscreen: true,
        layer: 0,
        bounds: WindowBounds(x: 0, y: 0, width: 800, height: 600),
        recencyRank: Int(id),
        hasAccessibilityWindow: true
    )
}
