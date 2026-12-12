import AppKit
import SwiftUI

struct CoverGeometrySnapshot {
    var rect: CGRect
    var topRadius: CGFloat
    var bottomRadius: CGFloat
}

final class HeroGeometryTracker: @unchecked Sendable {
    private struct TrackedCoverEntry {
        let token: UUID
        let snapshot: CoverGeometrySnapshot
    }

    private var entries: [String: TrackedCoverEntry] = [:]
    var libraryViewportRect: CGRect = .zero
    var studioVideoRect: CGRect = .zero
    var studioVideoCorners: (top: CGFloat, bottom: CGFloat) = (18, 0)
    var captureStudioVideoFrame: (() -> NSImage?)?

    func setCover(_ snapshot: CoverGeometrySnapshot, for projectId: String, token: UUID) {
        entries[projectId] = TrackedCoverEntry(token: token, snapshot: snapshot)
    }

    func clearCover(for projectId: String, token: UUID) {
        if entries[projectId]?.token == token {
            entries.removeValue(forKey: projectId)
        }
    }

    func coverSnapshot(for projectId: String) -> CoverGeometrySnapshot? {
        entries[projectId]?.snapshot
    }

    func visibleCoverSnapshot(for projectId: String, fallbackViewportSize: CGSize) -> CoverGeometrySnapshot? {
        guard let snap = entries[projectId]?.snapshot,
              snap.rect.width > 10,
              snap.rect.height > 10 else {
            return nil
        }
        let viewport = (libraryViewportRect.width > 10 && libraryViewportRect.height > 10)
            ? libraryViewportRect
            : CGRect(origin: .zero, size: fallbackViewportSize)
        let intersection = snap.rect.intersection(viewport)
        guard !intersection.isNull,
              intersection.width >= snap.rect.width * 0.90,
              intersection.height >= snap.rect.height * 0.85 else {
            return nil
        }
        return snap
    }
}

/// Enforces macOS native `.overlay` scroller style on the enclosing `NSScrollView`
/// so showing/hiding scrollbars never shifts centered layouts horizontally,
/// even when an external mouse forces system-wide `.legacy` scrollbars.
struct OverlayScrollerEnforcer: NSViewRepresentable {
    func makeNSView(context: Context) -> EnforcerView {
        EnforcerView()
    }

    func updateNSView(_ nsView: EnforcerView, context: Context) {
        nsView.enforceOverlayScroller()
    }

    final class EnforcerView: NSView {
        private weak var observedScrollView: NSScrollView?
        private var styleObserver: NSObjectProtocol?
        private var scrollerStyleKVO: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            enforceOverlayScroller()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            enforceOverlayScroller()
        }

        override func layout() {
            super.layout()
            enforceOverlayScroller()
        }

        func enforceOverlayScroller() {
            guard let scrollView = enclosingScrollView ?? locateScrollViewAncestor() else {
                DispatchQueue.main.async { [weak self] in
                    self?.applyOnceIfFound()
                }
                return
            }
            attachAndApply(to: scrollView)
        }

        private func applyOnceIfFound() {
            if let scrollView = enclosingScrollView ?? locateScrollViewAncestor() {
                attachAndApply(to: scrollView)
            }
        }

        private func locateScrollViewAncestor() -> NSScrollView? {
            var current: NSView? = superview
            while let v = current {
                if let sv = v as? NSScrollView { return sv }
                current = v.superview
            }
            return nil
        }

        private func attachAndApply(to scrollView: NSScrollView) {
            if observedScrollView !== scrollView {
                observedScrollView = scrollView
                scrollerStyleKVO?.invalidate()
                if let styleObserver {
                    NotificationCenter.default.removeObserver(styleObserver)
                    self.styleObserver = nil
                }
                scrollerStyleKVO = scrollView.observe(\.scrollerStyle, options: [.new]) { [weak scrollView] _, _ in
                    DispatchQueue.main.async {
                        guard let sv = scrollView, sv.scrollerStyle != .overlay else { return }
                        sv.scrollerStyle = .overlay
                    }
                }
                styleObserver = NotificationCenter.default.addObserver(
                    forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                    object: nil,
                    queue: .main
                ) { [weak scrollView] _ in
                    guard let sv = scrollView, sv.scrollerStyle != .overlay else { return }
                    sv.scrollerStyle = .overlay
                }
            }
            if scrollView.scrollerStyle != .overlay {
                scrollView.scrollerStyle = .overlay
            }
        }

        deinit {
            scrollerStyleKVO?.invalidate()
            if let styleObserver {
                NotificationCenter.default.removeObserver(styleObserver)
            }
        }
    }
}

private struct HeroGeometryTrackerKey: EnvironmentKey {
    static let defaultValue = HeroGeometryTracker()
}

extension EnvironmentValues {
    var heroGeometryTracker: HeroGeometryTracker {
        get { self[HeroGeometryTrackerKey.self] }
        set { self[HeroGeometryTrackerKey.self] = newValue }
    }
}

/// Keeps the unified NSToolbar clean by hiding the bottom hairline separator
/// and bridges Theater & Fullscreen state with the host NSWindow.
struct UnifiedWindowPolisher: NSViewRepresentable {
    var isTheaterMode: Bool = false
    var isPlayerFullscreen: Bool = false
    var onSystemExitFullScreen: (() -> Void)? = nil

    func makeNSView(context: Context) -> PolisherView {
        PolisherView()
    }

    func updateNSView(_ nsView: PolisherView, context: Context) {
        nsView.onSystemExitFullScreen = onSystemExitFullScreen
        if let window = nsView.window {
            window.titlebarSeparatorStyle = .none
            let immersive = isTheaterMode || isPlayerFullscreen
            window.titlebarAppearsTransparent = immersive
            // Never enable isMovableByWindowBackground in Theater Mode, otherwise
            // dragging the timeline scrubber gets hijacked as a window drag.
            window.isMovableByWindowBackground = false
            nsView.syncFullscreen(isPlayerFullscreen, window: window)
        }
    }

    final class PolisherView: NSView {
        var onSystemExitFullScreen: (() -> Void)?
        private var lastAppliedFullscreen: Bool = false
        private var wasWindowAlreadyFullScreen: Bool = false
        private var exitObserver: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let exitObserver {
                NotificationCenter.default.removeObserver(exitObserver)
                self.exitObserver = nil
            }
            guard let window else { return }
            window.titlebarSeparatorStyle = .none
            exitObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willExitFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.lastAppliedFullscreen else { return }
                    self.lastAppliedFullscreen = false
                    self.onSystemExitFullScreen?()
                }
            }
        }

        func syncFullscreen(_ requested: Bool, window: NSWindow) {
            guard requested != lastAppliedFullscreen else { return }
            lastAppliedFullscreen = requested
            guard ProcessInfo.processInfo.environment["SUBTITLE_FACTORY_DEBUG_SNAPSHOT_DIR"] == nil else {
                return
            }
            if requested {
                wasWindowAlreadyFullScreen = window.styleMask.contains(.fullScreen)
                if !wasWindowAlreadyFullScreen {
                    DispatchQueue.main.async {
                        window.toggleFullScreen(nil)
                    }
                }
            } else {
                if !wasWindowAlreadyFullScreen && window.styleMask.contains(.fullScreen) {
                    DispatchQueue.main.async {
                        window.toggleFullScreen(nil)
                    }
                }
            }
        }

        deinit {
            if let exitObserver {
                NotificationCenter.default.removeObserver(exitObserver)
            }
        }
    }
}

/// Configures the standalone Settings NSWindow with native macOS traffic lights,
/// hidden titlebar chrome, and background dragging.
struct SettingsWindowPolisher: NSViewRepresentable {
    func makeNSView(context: Context) -> PolisherView {
        PolisherView()
    }

    func updateNSView(_ nsView: PolisherView, context: Context) {
        if let window = nsView.window {
            Self.configure(window)
        }
    }

    static func configure(_ window: NSWindow) {
        window.identifier = NSUserInterfaceItemIdentifier("subtitle-factory-settings-window")
        window.title = "设置"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        window.standardWindowButton(.closeButton)?.isHidden = false
        window.standardWindowButton(.closeButton)?.isEnabled = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = false
        window.standardWindowButton(.zoomButton)?.isEnabled = false
    }

    final class PolisherView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                SettingsWindowPolisher.configure(window)
            }
        }
    }
}

/// Optional offscreen-safe AppKit snapshotter activated ONLY when
/// `SUBTITLE_FACTORY_DEBUG_SNAPSHOT_DIR` is set in the environment.
@MainActor
enum WindowDebugSnapshotter {
    private static var hasStarted = false

    static func startIfRequested(store: BackendStore) {
        guard !hasStarted else { return }
        guard let outputDirPath = ProcessInfo.processInfo.environment["SUBTITLE_FACTORY_DEBUG_SNAPSHOT_DIR"],
              !outputDirPath.isEmpty else {
            return
        }
        hasStarted = true
        let outputDir = URL(fileURLWithPath: outputDirPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        Task { @MainActor in
            let bootStart = CFAbsoluteTimeGetCurrent()
            for _ in 0..<240 {
                if store.connectionState == .connected && !store.projects.isEmpty { break }
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
            let readyMs = (CFAbsoluteTimeGetCurrent() - bootStart) * 1000.0
            try? await Task.sleep(nanoseconds: 450_000_000)

            guard let mainWindow = locateMainWindow() else {
                writeReport("NO_MAIN_WINDOW", to: outputDir.appendingPathComponent("layout_report.txt"))
                store.shutdown()
                NSApp.terminate(nil)
                return
            }

            mainWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            try? await Task.sleep(nanoseconds: 350_000_000)

            captureWindow(mainWindow, to: outputDir.appendingPathComponent("00_library_home.png"))
            writeReport(buildLayoutReport(for: mainWindow), to: outputDir.appendingPathComponent("layout_report.txt"))

            if ProcessInfo.processInfo.environment["SUBTITLE_FACTORY_DEBUG_SNAPSHOT_MODE"] == "polish" {
                await runPolishVerificationSuite(mainWindow: mainWindow, store: store, outputDir: outputDir)
                store.shutdown()
                NSApp.terminate(nil)
                return
            }

            var perfLines: [String] = [
                String(format: "startup_connected_plus_projects_ms = %.1f", readyMs),
                String(format: "store_initial_data_load_ms = %.1f", store.lastInitialLoadMs ?? -1),
                "projects_count = \(store.projects.count)",
                "playlists_count = \(store.playlistBatches.count)",
                "derived_sections_count = \(store.derivedGroupedSections.count)"
            ]

            // Micro-benchmark: O(log N) binary search vs O(N) linear filter on 1,000 segments × 5,000 ticks
            let benchSegments = (0..<1000).map { i in
                SubtitleSegment(
                    id: "b-\(i)",
                    projectId: "bench",
                    index: i + 1,
                    start: Double(i) * 2.5,
                    end: Double(i) * 2.5 + 2.1,
                    rawText: "Line \(i)",
                    cleanText: "Line \(i)",
                    translatedText: "行 \(i)"
                )
            }
            let tLinearStart = CFAbsoluteTimeGetCurrent()
            var linearSum = 0
            for k in 0..<5000 {
                let t = Double((k * 17) % 2499) + 0.5
                if let match = benchSegments.filter({ t >= $0.start && t <= $0.end }).last {
                    linearSum += match.index
                }
            }
            let linearMs = (CFAbsoluteTimeGetCurrent() - tLinearStart) * 1000.0

            let tBinStart = CFAbsoluteTimeGetCurrent()
            var binSum = 0
            for k in 0..<5000 {
                let t = Double((k * 17) % 2499) + 0.5
                var lo = 0
                var hi = benchSegments.count - 1
                var cand = -1
                while lo <= hi {
                    let mid = (lo + hi) / 2
                    if benchSegments[mid].start <= t {
                        cand = mid
                        lo = mid + 1
                    } else {
                        hi = mid - 1
                    }
                }
                if cand >= 0 && t <= benchSegments[cand].end {
                    binSum += benchSegments[cand].index
                }
            }
            let binMs = (CFAbsoluteTimeGetCurrent() - tBinStart) * 1000.0
            let speedup = binMs > 0 ? (linearMs / binMs) : 0
            perfLines.append(String(format: "linear_scan_5k_x_1k_ms = %.2f (checksum=%d)", linearMs, linearSum))
            perfLines.append(String(format: "binary_search_5k_x_1k_ms = %.2f (checksum=%d)", binMs, binSum))
            perfLines.append(String(format: "segment_lookup_speedup_x = %.1fx", speedup))

            let chosen = store.projects.first(where: { $0.videoAvailable && $0.segmentsCount > 0 })
                ?? store.projects.first(where: { $0.segmentsCount > 0 })
                ?? store.projects.first

            if let proj = chosen {
                store.closeActiveProject()
                try? await Task.sleep(nanoseconds: 450_000_000)

                // Cold open
                let tColdOpen = CFAbsoluteTimeGetCurrent()
                store.openProject(proj)
                for _ in 0..<60 where store.segments.isEmpty && proj.segmentsCount > 0 {
                    try? await Task.sleep(nanoseconds: 15_000_000)
                }
                let coldMs = (CFAbsoluteTimeGetCurrent() - tColdOpen) * 1000.0
                perfLines.append(String(format: "cold_open_project_segments_ms = %.2f (segs=%d)", coldMs, store.segments.count))

                store.closeActiveProject()
                try? await Task.sleep(nanoseconds: 450_000_000)

                // Warm cached open (0ms segments!)
                let tWarmOpen = CFAbsoluteTimeGetCurrent()
                store.openProject(proj)
                let warmCount = store.segments.count
                let warmMs = (CFAbsoluteTimeGetCurrent() - tWarmOpen) * 1000.0
                perfLines.append(String(format: "warm_open_project_instant_ms = %.3f (segs=%d)", warmMs, warmCount))

                let savedAppearance = store.appearanceMode
                let savedStyle = store.subtitleStyle

                store.studioMode = .subtitles
                store.isTheaterMode = false
                store.isPlayerFullscreen = false
                store.inspectorVisible = false
                try? await Task.sleep(nanoseconds: 900_000_000)
                store.jumpToSegment(index: min(2, max(store.segments.count, 1)))
                try? await Task.sleep(nanoseconds: 350_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("01_studio_edit.png"))

                // Transition Edit -> Export: rapid mid-flight frames to verify ZERO black bottom edge!
                withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
                    store.studioMode = .export
                }
                try? await Task.sleep(nanoseconds: 70_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("02_midflight_edit_to_export_70ms.png"))
                try? await Task.sleep(nanoseconds: 70_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("03_midflight_edit_to_export_140ms.png"))
                try? await Task.sleep(nanoseconds: 520_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("04_studio_export_settled.png"))

                // Style -> Export mid-flight
                withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
                    store.studioMode = .style
                }
                try? await Task.sleep(nanoseconds: 480_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("05_studio_style.png"))

                withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
                    store.studioMode = .export
                }
                try? await Task.sleep(nanoseconds: 80_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("06_midflight_style_to_export_80ms.png"))
                try? await Task.sleep(nanoseconds: 80_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("07_midflight_style_to_export_160ms.png"))
                try? await Task.sleep(nanoseconds: 360_000_000)

                // Dark mode Edit -> Export and Style -> Export mid-flight
                store.appearanceMode = .dark
                store.studioMode = .subtitles
                try? await Task.sleep(nanoseconds: 480_000_000)
                withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
                    store.studioMode = .export
                }
                try? await Task.sleep(nanoseconds: 90_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("09_dark_midflight_edit_to_export_90ms.png"))
                try? await Task.sleep(nanoseconds: 420_000_000)

                store.studioMode = .style
                try? await Task.sleep(nanoseconds: 480_000_000)
                withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
                    store.studioMode = .export
                }
                try? await Task.sleep(nanoseconds: 120_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("10_dark_midflight_style_to_export_120ms.png"))
                try? await Task.sleep(nanoseconds: 400_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("11_dark_export_settled.png"))

                // Large font & wide bottom offset verification in Style mode
                store.appearanceMode = .light
                store.studioMode = .style
                store.subtitleStyle = SubtitleStyleConfig(
                    overlayMode: .bilingual,
                    originalFontSize: 48,
                    translatedFontSize: 36,
                    bottomOffset: 120,
                    backgroundOpacity: 0.56,
                    enableShadow: true
                )
                try? await Task.sleep(nanoseconds: 480_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("12_style_large_font_high_offset.png"))

                // Restore style before normal Theater Mode check (capture 140ms mid-flight + settled)
                store.subtitleStyle = savedStyle
                store.studioMode = .subtitles
                try? await Task.sleep(nanoseconds: 420_000_000)
                withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
                    store.isTheaterMode = true
                }
                try? await Task.sleep(nanoseconds: 140_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("15_midflight_edit_to_theater_140ms.png"))
                try? await Task.sleep(nanoseconds: 380_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("08_theater_full_window.png"))

                // Active task HUD + quick workflow task controls (running & paused)
                withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
                    store.isTheaterMode = false
                    store.studioMode = .subtitles
                }
                try? await Task.sleep(nanoseconds: 420_000_000)
                let runningMockJSON = """
                [{
                    "id": "snap-task-1",
                    "project_id": "\(proj.id)",
                    "type": "workflow",
                    "status": "running",
                    "step": "transcribe",
                    "progress": 63.4,
                    "message": "CoreML Parakeet 转写中 · 已生成 84 条字幕",
                    "recoverable": false,
                    "details": {
                        "generated_segments": 84,
                        "pipeline_stages": [
                            {"key": "download", "label": "下载", "status": "success"},
                            {"key": "extract_audio", "label": "音频", "status": "success"},
                            {"key": "transcribe", "label": "转写", "status": "running"},
                            {"key": "clean", "label": "整理", "status": "pending"},
                            {"key": "translate", "label": "翻译", "status": "pending"}
                        ]
                    },
                    "created_at": "",
                    "updated_at": ""
                }]
                """
                store.applyDebugSnapshotTasksJSON(runningMockJSON)
                try? await Task.sleep(nanoseconds: 320_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("13_live_task_hud_running.png"))

                let pausedMockJSON = runningMockJSON
                    .replacingOccurrences(of: "\"status\": \"running\"", with: "\"status\": \"paused\"")
                    .replacingOccurrences(of: "CoreML Parakeet 转写中 · 已生成 84 条字幕", with: "任务已暂停：CoreML Parakeet 转写中")
                store.applyDebugSnapshotTasksJSON(pausedMockJSON)
                try? await Task.sleep(nanoseconds: 320_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("14_live_task_hud_paused.png"))

                store.applyDebugSnapshotTasksJSON("[]")
                store.appearanceMode = savedAppearance
            }

            writeReport(perfLines.joined(separator: "\n") + "\n", to: outputDir.appendingPathComponent("perf_metrics.txt"))
            store.closeActiveProject()
            try? await Task.sleep(nanoseconds: 140_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("16_midflight_studio_to_home_140ms.png"))
            try? await Task.sleep(nanoseconds: 420_000_000)
            store.shutdown()
            NSApp.terminate(nil)
        }
    }

    private static func locateMainWindow() -> NSWindow? {
        NSApp.windows.first(where: {
            $0.isVisible
                && !$0.className.contains("Popover")
                && $0.identifier?.rawValue != "subtitle-factory-settings-window"
                && $0.title != "设置"
        })
            ?? NSApp.keyWindow
            ?? NSApp.windows.first
    }

    private static func locateSettingsWindow(excluding mainWindow: NSWindow) -> NSWindow? {
        NSApp.windows.first(where: {
            $0 !== mainWindow
                && ($0.identifier?.rawValue == "subtitle-factory-settings-window" || $0.title == "设置")
        })
    }

    private static func captureWindow(_ window: NSWindow, to fileURL: URL) {
        window.displayIfNeeded()
        guard let targetView = window.contentView?.superview ?? window.contentView else { return }
        let bounds = targetView.bounds
        guard bounds.width > 0, bounds.height > 0,
              let rep = targetView.bitmapImageRepForCachingDisplay(in: bounds) else {
            return
        }
        targetView.cacheDisplay(in: bounds, to: rep)
        guard let pngData = rep.representation(using: .png, properties: [:]) else { return }
        try? pngData.write(to: fileURL)
    }

    private static func buildLayoutReport(for window: NSWindow) -> String {
        var lines: [String] = []
        lines.append("window.frame = \(NSStringFromRect(window.frame))")
        lines.append("window.contentLayoutRect = \(NSStringFromRect(window.contentLayoutRect))")
        lines.append("window.titlebarSeparatorStyle = \(window.titlebarSeparatorStyle.rawValue)")
        for (name, btnType) in [
            ("close", NSWindow.ButtonType.closeButton),
            ("miniaturize", NSWindow.ButtonType.miniaturizeButton),
            ("zoom", NSWindow.ButtonType.zoomButton)
        ] {
            if let btn = window.standardWindowButton(btnType) {
                let winRect = btn.convert(btn.bounds, to: nil)
                lines.append("button[\(name)] winRect = \(NSStringFromRect(winRect))")
            }
        }
        if let rootView = window.contentView {
            let scrollViews = collectScrollViews(in: rootView)
            lines.append("scrollViews.count = \(scrollViews.count)")
            for (idx, sv) in scrollViews.enumerated() {
                let styleName = sv.scrollerStyle == .overlay ? "overlay" : "legacy"
                lines.append("scrollView[\(idx)] scrollerStyle = \(styleName), frame = \(NSStringFromRect(sv.frame))")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func collectScrollViews(in view: NSView) -> [NSScrollView] {
        var result: [NSScrollView] = []
        if let sv = view as? NSScrollView {
            result.append(sv)
        }
        for sub in view.subviews {
            result.append(contentsOf: collectScrollViews(in: sub))
        }
        return result
    }

    private static func runPolishVerificationSuite(
        mainWindow: NSWindow,
        store: BackendStore,
        outputDir: URL
    ) async {
        // 1. Tab switch layout alignment check (All vs Playlists)
        store.libraryTab = .projects
        store.collapsedPlaylistIds = Set(store.playlistBatches.map(\.batch.id))
        store.expandedPlaylistIds = []
        try? await Task.sleep(nanoseconds: 350_000_000)
        captureWindow(mainWindow, to: outputDir.appendingPathComponent("40_tab_all.png"))
        writeReport(buildLayoutReport(for: mainWindow), to: outputDir.appendingPathComponent("layout_tab_all.txt"))

        store.libraryTab = .playlists
        try? await Task.sleep(nanoseconds: 350_000_000)
        captureWindow(mainWindow, to: outputDir.appendingPathComponent("41_tab_playlists.png"))
        writeReport(buildLayoutReport(for: mainWindow), to: outputDir.appendingPathComponent("layout_tab_playlists.txt"))

        store.libraryTab = .projects
        try? await Task.sleep(nanoseconds: 350_000_000)

        // 2. Playlist expand & collapse TRUE un-skewed mid-flight frames (one capture per cycle)
        if let firstBatch = store.playlistBatches.first {
            let bid = firstBatch.batch.id
            store.expandedPlaylistIds.remove(bid)
            store.collapsedPlaylistIds.insert(bid)
            try? await Task.sleep(nanoseconds: 480_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("30_playlist_collapsed.png"))

            // Expand @ 75ms -> settle -> Collapse @ 75ms
            store.collapsedPlaylistIds.remove(bid)
            store.expandedPlaylistIds.insert(bid)
            try? await Task.sleep(nanoseconds: 75_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("31_playlist_expand_075ms.png"))
            try? await Task.sleep(nanoseconds: 450_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("34_playlist_expand_settled.png"))

            store.expandedPlaylistIds.remove(bid)
            store.collapsedPlaylistIds.insert(bid)
            try? await Task.sleep(nanoseconds: 75_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("35_playlist_collapse_075ms.png"))
            try? await Task.sleep(nanoseconds: 450_000_000)

            // Expand @ 150ms -> settle -> Collapse @ 145ms
            store.collapsedPlaylistIds.remove(bid)
            store.expandedPlaylistIds.insert(bid)
            try? await Task.sleep(nanoseconds: 150_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("32_playlist_expand_150ms.png"))
            try? await Task.sleep(nanoseconds: 420_000_000)

            store.expandedPlaylistIds.remove(bid)
            store.collapsedPlaylistIds.insert(bid)
            try? await Task.sleep(nanoseconds: 145_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("36_playlist_collapse_145ms.png"))
            try? await Task.sleep(nanoseconds: 420_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("38_playlist_collapse_settled.png"))
        }

        // 2b. Group collapse mid-flight frame
        if let firstGroup = store.derivedGroupedSections.first {
            store.collapsedGroups.insert(firstGroup.key)
            try? await Task.sleep(nanoseconds: 100_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("38b_group_collapse_100ms.png"))
            try? await Task.sleep(nanoseconds: 420_000_000)
            store.collapsedGroups.remove(firstGroup.key)
            try? await Task.sleep(nanoseconds: 460_000_000)
        }

        // 3. Inline link bar expand & collapse mid-flight frames
        store.inlineLinkBarExpanded = true
        try? await Task.sleep(nanoseconds: 110_000_000)
        captureWindow(mainWindow, to: outputDir.appendingPathComponent("39a_linkbar_expand_110ms.png"))
        try? await Task.sleep(nanoseconds: 400_000_000)
        store.inlineLinkBarExpanded = false
        try? await Task.sleep(nanoseconds: 95_000_000)
        captureWindow(mainWindow, to: outputDir.appendingPathComponent("39b_linkbar_collapse_095ms.png"))
        try? await Task.sleep(nanoseconds: 420_000_000)

        // 4. Hero close (Studio -> Home) frame-by-frame with paused video frame crossfade
        let heroTarget = store.derivedGroupedSections.first?.projects.first(where: { $0.videoAvailable && $0.segmentsCount > 0 })
            ?? store.projects.first(where: { $0.videoAvailable && $0.segmentsCount > 0 })
            ?? store.projects.first
        if let proj = heroTarget {
            store.openProject(proj)
            try? await Task.sleep(nanoseconds: 900_000_000)
            if store.segments.count >= 5 {
                store.jumpToSegment(index: store.segments[min(4, store.segments.count - 1)].index)
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("20_hero_studio_before_close.png"))

            store.closeActiveProject()
            try? await Task.sleep(nanoseconds: 25_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("21_hero_close_025ms.png"))
            try? await Task.sleep(nanoseconds: 75_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("22_hero_close_100ms.png"))
            try? await Task.sleep(nanoseconds: 90_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("23_hero_close_190ms.png"))
            try? await Task.sleep(nanoseconds: 130_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("24_hero_close_320ms.png"))
            try? await Task.sleep(nanoseconds: 260_000_000)
            captureWindow(mainWindow, to: outputDir.appendingPathComponent("25_hero_close_settled.png"))
            let firstCloseReport = [
                "close1.heroHiddenProjectId = \(store.heroHiddenProjectId ?? "nil")",
                "close1.segmentsCount = \(store.segments.count)",
                "close1.activeProject = \(store.activeProject?.id ?? "nil")"
            ]

            // 4b. Auto-reveal hero close (collapse group while in studio, then close)
            var handoffLines = firstCloseReport
            if let sec = store.derivedGroupedSections.first(where: { $0.projects.contains { $0.id == proj.id } }) {
                store.openProject(proj)
                try? await Task.sleep(nanoseconds: 700_000_000)
                store.collapsedGroups.insert(sec.key)
                try? await Task.sleep(nanoseconds: 120_000_000)
                store.closeActiveProject()
                try? await Task.sleep(nanoseconds: 160_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("26_hero_close_autoreveal_160ms.png"))
                try? await Task.sleep(nanoseconds: 420_000_000)
                captureWindow(mainWindow, to: outputDir.appendingPathComponent("27_hero_close_autoreveal_settled.png"))
                handoffLines.append("close2.heroHiddenProjectId = \(store.heroHiddenProjectId ?? "nil")")
                handoffLines.append("close2.segmentsCount = \(store.segments.count)")
                handoffLines.append("close2.activeProject = \(store.activeProject?.id ?? "nil")")
            }
            writeReport(handoffLines.joined(separator: "\n") + "\n", to: outputDir.appendingPathComponent("hero_handoff_report.txt"))
        }

        // 5. Settings toast isolation (toast ONLY in Settings window, NOT in Main window!)
        store.openSettings(tab: .ai)
        try? await Task.sleep(nanoseconds: 550_000_000)
        store.showToast("DeepSeek 连接正常 (182 ms)", severity: .success, target: .settings)
        try? await Task.sleep(nanoseconds: 250_000_000)
        if let settingsWin = locateSettingsWindow(excluding: mainWindow) {
            captureWindow(settingsWin, to: outputDir.appendingPathComponent("50_settings_window_toast.png"))
        }
        captureWindow(mainWindow, to: outputDir.appendingPathComponent("51_main_window_no_settings_toast.png"))
    }

    private static func writeReport(_ content: String, to fileURL: URL) {
        try? content.write(to: fileURL, atomically: true, encoding: .utf8)
    }
}
