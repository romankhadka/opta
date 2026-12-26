/// Holds window previews between switcher sessions and decides which ones to
/// capture again.
///
/// A capture takes tens of milliseconds and the system runs only a few at
/// once, so with many windows the last preview lands long after the switcher
/// opened. Showing the previous capture until its replacement arrives fills
/// every tile at once.
public struct WindowPreviewCache<Preview> {
    private struct Entry {
        let processIdentifier: Int32
        let preview: Preview
        let capturedAt: ContinuousClock.Instant
    }

    private let freshness: Duration
    private let capacity: Int
    private var entries: [UInt32: Entry] = [:]

    /// - Parameters:
    ///   - freshness: How long a preview counts as current. Repeated switches
    ///     within this time reuse it instead of capturing again.
    ///   - capacity: How many previews to keep for windows that are not in the
    ///     current session. Window ids of closed windows never come back, so
    ///     without a limit their previews would accumulate.
    public init(freshness: Duration = .seconds(2), capacity: Int = 32) {
        self.freshness = freshness
        self.capacity = capacity
    }

    public var count: Int {
        entries.count
    }

    /// The last capture of the window, however old. The system can recycle a
    /// window id, so the owning process has to match as well.
    public func preview(for window: WindowSnapshot) -> Preview? {
        guard let entry = entries[window.id], entry.processIdentifier == window.processIdentifier else {
            return nil
        }

        return entry.preview
    }

    public mutating func store(
        _ preview: Preview,
        for window: WindowSnapshot,
        capturedAt: ContinuousClock.Instant
    ) {
        // A slow capture from the last session can land after a newer one.
        if let entry = entries[window.id],
           entry.processIdentifier == window.processIdentifier,
           entry.capturedAt > capturedAt {
            return
        }

        entries[window.id] = Entry(
            processIdentifier: window.processIdentifier,
            preview: preview,
            capturedAt: capturedAt
        )
    }

    /// Drops the preview of a window that can no longer be captured, so an old
    /// one does not stay on screen for as long as the user keeps switching.
    public mutating func remove(for window: WindowSnapshot) {
        entries[window.id] = nil
    }

    /// The windows without a current preview, in the order to capture them:
    /// from the selected window onward in cycling order, so the tiles the user
    /// is about to look at fill first.
    public func windowsToCapture(
        in session: WindowCycleSession,
        now: ContinuousClock.Instant
    ) -> [WindowSnapshot] {
        let windows = session.windows
        let ordered = windows[session.selectedIndex...] + windows[..<session.selectedIndex]
        return ordered.filter { window in
            guard let entry = entries[window.id], entry.processIdentifier == window.processIdentifier else {
                return true
            }

            return entry.capturedAt.duration(to: now) >= freshness
        }
    }

    /// Drops the oldest previews beyond the capacity. Windows in the session
    /// are on screen, so theirs always stay.
    public mutating func prune(keeping session: WindowCycleSession) {
        let sessionWindowIDs = Set(session.windows.map(\.id))
        let expendable = entries
            .filter { !sessionWindowIDs.contains($0.key) }
            .sorted { $0.value.capturedAt > $1.value.capturedAt }

        for (windowID, _) in expendable.dropFirst(capacity) {
            entries[windowID] = nil
        }
    }

    public mutating func removeAll() {
        entries.removeAll()
    }
}
