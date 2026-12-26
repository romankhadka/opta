import AppKit
import OptaCore
import ScreenCaptureKit

@MainActor
final class WindowPreviewProvider {
    // The switcher shows previews in 138x86-point tiles (see SwitcherLayout),
    // so no capture needs more pixels than a Retina tile. Capturing beyond
    // that -- a full-screen window can be over 100x the pixel count -- only
    // slows the switcher down for identical on-screen quality.
    private static let previewFillPixelWidth: CGFloat = 276
    private static let previewFillPixelHeight: CGFloat = 172
    // Never capture above native Retina resolution; upscaling tiny windows
    // adds pixels without adding detail.
    private static let maximumCaptureScale: CGFloat = 2

    // ScreenCaptureKit gains nothing beyond three captures at a time: 20
    // windows take about 400 ms with 3 or with 20 in flight, against 680 ms
    // one by one. A short queue also leaves little to finish in vain when the
    // switcher closes.
    private static let maximumConcurrentCaptures = 3

    /// The name guards against a process id the system reused for another app.
    private struct IconKey: Hashable {
        let processIdentifier: Int32
        let applicationName: String

        init(_ window: WindowSnapshot) {
            processIdentifier = window.processIdentifier
            applicationName = window.applicationName
        }
    }

    // Icons of quit applications are dropped once the cache outgrows this.
    private static let maximumIconCount = 64

    private var previewCache = WindowPreviewCache<NSImage>()
    private var cachedIcons: [IconKey: NSImage] = [:]
    // Kept here because `SCWindow` cannot cross into the capture tasks.
    private var shareableWindowsByID: [CGWindowID: SCWindow] = [:]

    func preview(for window: WindowSnapshot) -> NSImage? {
        previewCache.preview(for: window)
    }

    func icon(for window: WindowSnapshot) -> NSImage? {
        let measurement = PerformanceMetrics.begin("IconLookup")
        defer { PerformanceMetrics.end(measurement) }

        let key = IconKey(window)
        if let cachedIcon = cachedIcons[key] {
            return cachedIcon
        }

        guard let icon = NSRunningApplication(processIdentifier: key.processIdentifier)?.icon else {
            return nil
        }

        cachedIcons[key] = icon
        return icon
    }

    func removeAll() {
        previewCache.removeAll()
        cachedIcons.removeAll()
        shareableWindowsByID.removeAll()
    }

    /// Captures the session's windows that have no current preview and calls
    /// `onPreview` after each tile changes, so none waits for the others. A
    /// window that cannot be captured goes back to its icon.
    ///
    /// Cancelling stops new captures. The few already running still finish and
    /// are kept: their content is current, and the next session needs it.
    func refreshPreviews(
        for session: WindowCycleSession,
        onPreview: @escaping @MainActor @Sendable () -> Void
    ) async {
        let measurement = PerformanceMetrics.begin("PreviewRefresh")
        defer { PerformanceMetrics.end(measurement) }

        pruneCaches(keeping: session)
        let windows = previewCache.windowsToCapture(in: session, now: .now)
        guard !windows.isEmpty else {
            return
        }

        let shareableContent = try? await SCShareableContent.excludingDesktopWindows(
            true,
            onScreenWindowsOnly: true
        )
        // A newer refresh may own the window map by now.
        guard !Task.isCancelled else {
            return
        }

        guard let shareableContent else {
            windows.forEach { previewCache.remove(for: $0) }
            onPreview()
            return
        }

        shareableWindowsByID = Dictionary(
            shareableContent.windows.map { ($0.windowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let queue = CaptureQueue(windows)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<Self.maximumConcurrentCaptures {
                group.addTask {
                    await self.captureWindows(from: queue, onPreview: onPreview)
                }
            }
        }
    }

    private func captureWindows(from queue: CaptureQueue, onPreview: @MainActor @Sendable () -> Void) async {
        while !Task.isCancelled, let window = queue.next() {
            await capture(window)
            if !Task.isCancelled {
                onPreview()
            }
        }
    }

    private func pruneCaches(keeping session: WindowCycleSession) {
        previewCache.prune(keeping: session)

        if cachedIcons.count > Self.maximumIconCount {
            let sessionKeys = Set(session.windows.map(IconKey.init))
            cachedIcons = cachedIcons.filter { sessionKeys.contains($0.key) }
        }
    }

    private func capture(_ window: WindowSnapshot) async {
        let capturedAt = ContinuousClock.now
        guard let shareableWindow = shareableWindowsByID[CGWindowID(window.id)],
              let preview = try? await capturePreview(for: shareableWindow) else {
            // After a cancellation the failure says nothing about the window.
            if !Task.isCancelled {
                previewCache.remove(for: window)
            }
            return
        }

        previewCache.store(preview, for: window, capturedAt: capturedAt)
    }

    private func capturePreview(for window: SCWindow) async throws -> NSImage? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()

        let frame = window.frame
        let fillScale = max(
            Self.previewFillPixelWidth / max(frame.width, 1),
            Self.previewFillPixelHeight / max(frame.height, 1)
        )
        let captureScale = min(fillScale, Self.maximumCaptureScale)
        configuration.width = max(1, Int((frame.width * captureScale).rounded(.up)))
        configuration.height = max(1, Int((frame.height * captureScale).rounded(.up)))
        configuration.showsCursor = false
        configuration.scalesToFit = true
        configuration.preservesAspectRatio = true
        configuration.ignoreShadowsSingleWindow = true
        configuration.shouldBeOpaque = false

        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: configuration
        )
        return NSImage(cgImage: image, size: .zero)
    }
}

/// The windows one refresh still has to capture, shared by its workers.
@MainActor
private final class CaptureQueue {
    private var windows: ArraySlice<WindowSnapshot>

    init(_ windows: [WindowSnapshot]) {
        self.windows = windows[...]
    }

    func next() -> WindowSnapshot? {
        windows.popFirst()
    }
}
