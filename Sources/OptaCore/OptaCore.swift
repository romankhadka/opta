public struct WindowBounds: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct WindowSnapshot: Equatable, Identifiable, Sendable {
    public let id: UInt32
    public let processIdentifier: Int32
    public let applicationName: String
    public let title: String
    public let isOnscreen: Bool
    public let layer: Int
    public let bounds: WindowBounds
    public let recencyRank: Int
    public let hasAccessibilityWindow: Bool

    public init(
        id: UInt32,
        processIdentifier: Int32,
        applicationName: String,
        title: String,
        isOnscreen: Bool,
        layer: Int,
        bounds: WindowBounds,
        recencyRank: Int,
        hasAccessibilityWindow: Bool
    ) {
        self.id = id
        self.processIdentifier = processIdentifier
        self.applicationName = applicationName
        self.title = title
        self.isOnscreen = isOnscreen
        self.layer = layer
        self.bounds = bounds
        self.recencyRank = recencyRank
        self.hasAccessibilityWindow = hasAccessibilityWindow
    }

    public var displayTitle: String {
        title.isEmpty ? "Untitled Window" : title
    }
}

public enum FrontmostApplicationCorrection {
    /// Re-ranks `windows` so the frontmost application's window is treated as
    /// most recent (rank 0), preserving the relative order of everything else.
    ///
    /// CGWindowList's own front-to-back order can lag behind the true active
    /// application for certain activation paths -- notably when one app asks
    /// another to open a URL and the target app raises a window it already had
    /// open, rather than going through a standard user-initiated activation.
    /// NSWorkspace's notion of the frontmost application stays correct in that
    /// case, so callers pass it here to correct the window list's own ordering
    /// when the two disagree.
    ///
    /// Only cyclable windows count. The list also holds windows the switcher
    /// drops, such as menu bar items on macOS 14 and 15 and Chrome's untitled
    /// overlay strips, and they sit in front of their app's real window.
    /// Promoting one of those left the real window where it was.
    public static func correcting(
        _ windows: [WindowSnapshot],
        frontmostProcessIdentifier: Int32?
    ) -> [WindowSnapshot] {
        guard
            let frontmostProcessIdentifier,
            let frontmostIndex = windows.firstIndex(where: {
                $0.processIdentifier == frontmostProcessIdentifier && $0.isCyclable
            }),
            frontmostIndex != windows.firstIndex(where: \.isCyclable)
        else {
            return windows
        }

        var reordered = windows
        let frontmostWindow = reordered.remove(at: frontmostIndex)
        reordered.insert(frontmostWindow, at: 0)

        return reordered.enumerated().map { index, window in
            WindowSnapshot(
                id: window.id,
                processIdentifier: window.processIdentifier,
                applicationName: window.applicationName,
                title: window.title,
                isOnscreen: window.isOnscreen,
                layer: window.layer,
                bounds: window.bounds,
                recencyRank: index,
                hasAccessibilityWindow: window.hasAccessibilityWindow
            )
        }
    }
}

public protocol WindowProviding {
    func availableWindows() -> [WindowSnapshot]
}

public enum WindowCycleScope: Equatable, Sendable {
    case allApplications
    case currentApplication(processIdentifier: Int32)
}

public enum WindowCycleDirection: Equatable, Sendable {
    case forward
    case backward
}

public struct WindowCycleSession: Equatable, Sendable {
    public let windows: [WindowSnapshot]
    public private(set) var selectedIndex: Int
    /// The window that had focus when the session started. Opta's recency
    /// log can sort another window first in `windows`, so this comes from the
    /// window list's own front-to-back rank instead.
    public let activeWindow: WindowSnapshot?

    public init(windows: [WindowSnapshot], selectedIndex: Int = 0, activeWindow: WindowSnapshot? = nil) {
        self.windows = windows
        self.selectedIndex = windows.indices.contains(selectedIndex) ? selectedIndex : 0
        self.activeWindow = activeWindow
    }

    public var selectedWindow: WindowSnapshot? {
        guard windows.indices.contains(selectedIndex) else {
            return nil
        }

        return windows[selectedIndex]
    }

    public mutating func advance(_ direction: WindowCycleDirection = .forward) {
        guard !windows.isEmpty else {
            return
        }

        switch direction {
        case .forward:
            selectedIndex = (selectedIndex + 1) % windows.count
        case .backward:
            selectedIndex = (selectedIndex - 1 + windows.count) % windows.count
        }
    }

    @discardableResult
    public mutating func select(windowID: UInt32) -> Bool {
        guard let index = windows.firstIndex(where: { $0.id == windowID }) else {
            return false
        }

        selectedIndex = index
        return true
    }
}

public final class WindowCycler {
    private let provider: WindowProviding
    private let recencyHistory: WindowRecencyHistory?

    public init(provider: WindowProviding, recencyHistory: WindowRecencyHistory? = nil) {
        self.provider = provider
        self.recencyHistory = recencyHistory
    }

    public func start(scope: WindowCycleScope) -> WindowCycleSession {
        let cyclableWindows = provider.availableWindows().filter(\.isCyclable)
        recencyHistory?.observeWindowsFocusedOutsideOpta(cyclableWindows)
        let sortedWindows = recencyHistory?.sorted(cyclableWindows) ?? cyclableWindows.stableSortedByRecentUse()
        let windows = sortedWindows
            .filter { window in
                switch scope {
                case .allApplications:
                    true
                case .currentApplication(let processIdentifier):
                    window.processIdentifier == processIdentifier
                }
            }

        return WindowCycleSession(
            windows: windows,
            activeWindow: cyclableWindows.min { $0.recencyRank < $1.recencyRank }
        )
    }

    /// The most recently used switchable window outside the given process.
    ///
    /// Unlike `start(scope:)` this does not fold the current frontmost window
    /// into the recency log: it runs while the frontmost application is
    /// closing its last window, so the system's front window is no signal.
    public func mostRecentWindow(excludingProcessIdentifier processIdentifier: Int32) -> WindowSnapshot? {
        let candidates = provider.availableWindows().filter { window in
            window.isCyclable && window.processIdentifier != processIdentifier
        }

        return (recencyHistory?.sorted(candidates) ?? candidates.stableSortedByRecentUse()).first
    }
}

public final class SwitcherCoordinator {
    private let cycler: WindowCycler
    private var activeScope: WindowCycleScope?

    public private(set) var activeSession: WindowCycleSession?

    public init(cycler: WindowCycler) {
        self.cycler = cycler
    }

    @discardableResult
    public func press(
        scope: WindowCycleScope,
        direction: WindowCycleDirection = .forward
    ) -> WindowCycleSession {
        if activeScope == scope, var session = activeSession {
            session.advance(direction)
            activeSession = session
            return session
        }

        var session = cycler.start(scope: scope)
        if session.windows.count > 1 {
            session.advance(direction)
        }

        activeScope = scope
        activeSession = session
        return session
    }

    @discardableResult
    public func select(windowID: UInt32) -> WindowCycleSession? {
        guard var session = activeSession, session.select(windowID: windowID) else {
            return activeSession
        }

        activeSession = session
        return session
    }

    @discardableResult
    public func advanceActiveSession(_ direction: WindowCycleDirection) -> WindowCycleSession? {
        guard var session = activeSession else {
            return nil
        }

        session.advance(direction)
        activeSession = session
        return session
    }

    public func release() -> WindowSnapshot? {
        defer {
            activeScope = nil
            activeSession = nil
        }

        return activeSession?.selectedWindow
    }

    public func cancel() {
        activeScope = nil
        activeSession = nil
    }
}

private extension Array where Element == WindowSnapshot {
    func stableSortedByRecentUse() -> [WindowSnapshot] {
        enumerated()
            .sorted { firstWindow, secondWindow in
                if firstWindow.element.recencyRank == secondWindow.element.recencyRank {
                    firstWindow.offset < secondWindow.offset
                } else {
                    firstWindow.element.recencyRank < secondWindow.element.recencyRank
                }
            }
            .map(\.element)
    }
}

public extension WindowSnapshot {
    /// Whether the switcher offers the window.
    var isCyclable: Bool {
        isOnscreen &&
            layer == 0 &&
            bounds.width > 0 &&
            bounds.height > 0 &&
            (!title.isEmpty || hasAccessibilityWindow)
    }
}
