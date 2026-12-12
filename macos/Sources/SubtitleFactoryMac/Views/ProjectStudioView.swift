import AppKit
import SwiftUI

@MainActor
final class StudioShortcutMonitor: ObservableObject {
    private var monitor: Any?
    var onKeyDown: ((NSEvent) -> Bool)?

    func start(handler: @escaping (NSEvent) -> Bool) {
        stop()
        onKeyDown = handler
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let onKeyDown = self.onKeyDown else { return event }
                return onKeyDown(event) ? nil : event
            }
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        onKeyDown = nil
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

fileprivate enum InlineEditField: Hashable {
    case original(Int)
    case translated(Int)
}

private struct StudioLayoutState: Equatable {
    let mode: StudioWorkspaceMode
    let isTheater: Bool
    let isFullscreen: Bool
    let isInspectorOpen: Bool
}

private struct StudioPlayerGeometry {
    let x: CGFloat
    let y: CGFloat
    let width: CGFloat
    let videoHeight: CGFloat
    let chromeHeight: CGFloat
    let cornerRadius: CGFloat
}

private struct AnimatablePlayerContainer<Content: View>: View, Animatable {
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var videoHeight: CGFloat
    var chromeHeight: CGFloat
    var cornerRadius: CGFloat
    @ViewBuilder let content: (
        _ stageWidth: CGFloat,
        _ videoHeight: CGFloat,
        _ chromeHeight: CGFloat,
        _ cornerRadius: CGFloat
    ) -> Content

    var animatableData: AnimatablePair<
        AnimatablePair<CGFloat, CGFloat>,
        AnimatablePair<
            AnimatablePair<CGFloat, CGFloat>,
            AnimatablePair<CGFloat, CGFloat>
        >
    > {
        get {
            .init(
                .init(x, y),
                .init(.init(width, videoHeight), .init(chromeHeight, cornerRadius))
            )
        }
        set {
            x = newValue.first.first
            y = newValue.first.second
            width = newValue.second.first.first
            videoHeight = newValue.second.first.second
            chromeHeight = newValue.second.second.first
            cornerRadius = newValue.second.second.second
        }
    }

    var body: some View {
        let w = max(width, 1)
        let vh = max(videoHeight, 1)
        let ch = max(chromeHeight, 0)
        let cr = max(cornerRadius, 0)
        content(w, vh, ch, cr)
            .frame(width: w, height: vh + ch)
            .offset(x: x, y: y)
    }
}

struct ProjectStudioView: View {
    @EnvironmentObject private var store: BackendStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.heroGeometryTracker) private var geometryTracker

    let project: Project
    var hidePlayerForHeroTransition: Bool = false

    @StateObject private var playerController = PlayerController()
    @StateObject private var shortcutMonitor = StudioShortcutMonitor()
    @FocusState private var inlineFocusedField: InlineEditField?
    @State private var editingIndex: Int?
    @State private var selectedIndex: Int?
    @State private var cachedFilteredSegments: [SubtitleSegment] = []
    @State private var segmentMap: [Int: SubtitleSegment] = [:]
    @State private var scrollToSegmentRequest: (index: Int, id: UUID)?
    @State private var draftCleanText: String = ""
    @State private var draftTranslatedText: String = ""
    @State private var quickOriginalText: String = ""
    @State private var quickTranslatedText: String = ""
    @State private var quickEditLoadedSegmentKey: String? = nil
    @State private var quickEditBaselineOriginal: String = ""
    @State private var quickEditBaselineTranslated: String = ""
    @State private var autoFollowPlayback: Bool = true
    @State private var showReplaceBar: Bool = false
    @State private var replaceSearchText: String = ""
    @State private var replaceTargetText: String = ""
    @State private var replaceMatchCase: Bool = false
    @State private var exportBilingual: Bool = true
    @State private var lastRowTapIndex: Int?
    @State private var lastRowTapTime: CFAbsoluteTime = 0

    private var activeSegment: SubtitleSegment? {
        if let idx = playerController.activeSegmentIndex, let seg = segmentMap[idx] {
            return seg
        }
        return nil
    }

    private var focusedSegment: SubtitleSegment? {
        if let idx = selectedIndex, let match = segmentMap[idx] {
            return match
        }
        return activeSegment ?? store.segments.first
    }

    private func quickEditKey(for seg: SubtitleSegment) -> String {
        "\(seg.projectId):\(seg.id):\(seg.index)"
    }

    private var isQuickEditDirty: Bool {
        guard let seg = focusedSegment,
              quickEditLoadedSegmentKey == quickEditKey(for: seg) else {
            return false
        }
        return quickOriginalText != quickEditBaselineOriginal
            || quickTranslatedText != quickEditBaselineTranslated
    }

    private var filteredSegments: [SubtitleSegment] {
        cachedFilteredSegments
    }

    private var activeProjectTask: TaskStatus? {
        store.activeProjectTasks.first(where: \.isActive)
    }

    private var activeMediaTask: TaskStatus? {
        store.activeProjectTasks.first { task in
            guard task.isActive else { return false }
            if ["download", "transcode_video", "materialize_video", "switch_media_mode"].contains(task.type) {
                return true
            }
            if task.type == "workflow"
                && (task.step == "download" || task.step == "downloading" || task.step == "remuxing" || task.step.isEmpty)
                && store.videoPlaybackURL(for: project) == nil {
                return true
            }
            return false
        }
    }

    private var latestFailedProjectTask: TaskStatus? {
        guard activeProjectTask == nil else { return nil }
        guard let latest = store.activeProjectTasks.first else { return nil }
        return latest.status == "failed" ? latest : nil
    }

    private var latestFailedMediaTask: TaskStatus? {
        guard let failed = latestFailedProjectTask else { return nil }
        if ["download", "transcode_video", "materialize_video", "switch_media_mode", "workflow"].contains(failed.type) {
            return failed
        }
        return nil
    }

    private var activeRenderTask: TaskStatus? {
        store.activeProjectTasks.first { $0.type == "render" && $0.isActive }
    }

    private var isImmersivePlayer: Bool {
        store.isPlayerFullscreen || store.isTheaterMode
    }

    private var layoutStateSignature: StudioLayoutState {
        StudioLayoutState(
            mode: store.studioMode,
            isTheater: store.isTheaterMode,
            isFullscreen: store.isPlayerFullscreen,
            isInspectorOpen: store.inspectorVisible
        )
    }

    var body: some View {
        GeometryReader { canvasGeo in
            let playerGeo = computePlayerGeometry(in: canvasGeo.size)
            let isCompact = store.studioMode == .export && !isImmersivePlayer

            ZStack(alignment: .topLeading) {
                HStack(alignment: .top, spacing: 16) {
                    Group {
                        switch store.studioMode {
                        case .subtitles:
                            standardEditorWorkspace(canvasSize: canvasGeo.size)
                        case .style:
                            styleWorkspace(canvasSize: canvasGeo.size)
                        case .export:
                            exportWorkspace(canvasSize: canvasGeo.size)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)

                    if store.inspectorVisible && !isImmersivePlayer {
                        StudioInspectorView(project: project)
                            .frame(width: 316)
                            .frame(maxHeight: .infinity)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .padding(isImmersivePlayer ? 0 : 16)
                .frame(width: canvasGeo.size.width, height: canvasGeo.size.height)
                .opacity(isImmersivePlayer ? 0 : 1)
                .allowsHitTesting(!isImmersivePlayer)
                .animation(.spring(response: 0.34, dampingFraction: 1.0), value: layoutStateSignature)

                if playerGeo.width > 1 && playerGeo.videoHeight > 1 {
                    AnimatablePlayerContainer(
                        x: playerGeo.x,
                        y: playerGeo.y,
                        width: playerGeo.width,
                        videoHeight: playerGeo.videoHeight,
                        chromeHeight: playerGeo.chromeHeight,
                        cornerRadius: playerGeo.cornerRadius
                    ) { animatedStageW, animatedVideoH, animatedChromeH, animatedCornerRadius in
                        NativePlayerView(
                            controller: playerController,
                            videoURL: store.videoPlaybackURL(for: project),
                            isAudioOnly: !project.videoAvailable && project.audioAvailable,
                            activeSegment: (store.studioMode == .style || store.studioMode == .export) ? previewStyleSegment : activeSegment,
                            styleConfig: $store.subtitleStyle,
                            isTheaterMode: store.isTheaterMode,
                            isFullscreen: store.isPlayerFullscreen,
                            isCompactPreview: isCompact,
                            cornerRadius: animatedCornerRadius,
                            stageWidth: animatedStageW,
                            videoHeight: animatedVideoH,
                            chromeHeight: animatedChromeH,
                            hideVideoCanvas: hidePlayerForHeroTransition,
                            activeMediaTask: activeMediaTask,
                            latestFailedMediaTask: latestFailedMediaTask,
                            sanitizedFailedError: latestFailedMediaTask.flatMap { task in
                                let raw = task.error ?? task.message
                                return raw.isEmpty ? nil : store.sanitizeUserFacingMessage(raw)
                            },
                            sanitizedFailedSuggestion: latestFailedMediaTask.flatMap { task in
                                store.sanitizedSuggestion(error: task.error, suggestion: task.suggestion)
                            },
                            fallbackCoverImage: store.cachedThumbnailImage(for: project),
                            onRetryMediaTask: {
                                if let failed = latestFailedMediaTask {
                                    Task { await store.retryTask(failed, for: project) }
                                } else {
                                    Task { await store.downloadProjectMedia(project) }
                                }
                            },
                            onRepairIncompatibleVideo: {
                                Task { await store.ensurePlayableVideo(for: project, manual: true) }
                            },
                            onPauseResumeMediaTask: { task in
                                Task {
                                    if task.isPaused {
                                        await store.resumeTask(task.id)
                                    } else {
                                        await store.pauseTask(task.id)
                                    }
                                }
                            },
                            onCancelMediaTask: { task in
                                Task { await store.cancelTask(task.id) }
                            },
                            onToggleTheater: toggleTheaterMode,
                            onToggleFullscreen: togglePlayerFullscreen
                        )
                        .transaction { $0.animation = nil }
                    }
                    .animation(.spring(response: 0.34, dampingFraction: 1.0), value: layoutStateSignature)
                }
            }
            .coordinateSpace(name: "studioCanvasSpace")
            .background(isImmersivePlayer ? Color.black : ThemePalette.canvas(for: colorScheme))
        }
        .onAppear {
            // Clear any hidden Library Home field editor (e.g. cold-launch auto-focused search bar)
            // so Space plays video and Cmd+W returns to Home instead of targeting hidden views.
            NSApp.keyWindow?.makeFirstResponder(nil)
            DispatchQueue.main.async {
                if editingIndex == nil {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                }
            }
            playerController.onIncompatibleVideoDetected = { _ in
                Task { @MainActor in
                    let target = store.activeProject ?? project
                    await store.ensurePlayableVideo(for: target)
                }
            }
            playerController.load(url: store.videoPlaybackURL(for: project))
            let capturedController = playerController
            let capturedStore = store
            geometryTracker.captureStudioVideoFrame = { [weak capturedController, weak capturedStore] in
                let latest = capturedStore?.activeProject ?? project
                let audioOnly = !latest.videoAvailable && latest.audioAvailable
                return capturedController?.captureCurrentFrame(isAudioOnly: audioOnly)
            }
            rebuildSegmentCaches()
            playerController.updateSegments(store.segments)
            syncQuickEditToCurrentFocus(force: true)
            shortcutMonitor.start { event in
                handleStudioKeyDown(event)
            }
        }
        .onDisappear {
            geometryTracker.captureStudioVideoFrame = nil
            shortcutMonitor.stop()
            playerController.pause()
        }
        .onChange(of: store.activeProject) { _, nextActive in
            // Stop playback immediately on project close rather than waiting for hero-close completion.
            if nextActive == nil || nextActive?.id != project.id {
                playerController.pause()
            }
        }
        .onChange(of: store.studioMode) { _, nextMode in
            if nextMode == .export {
                exportBilingual = (store.subtitleStyle.overlayMode == .bilingual)
            }
        }
        .onChange(of: project.id) { _, _ in
            editingIndex = nil
            selectedIndex = nil
            inlineFocusedField = nil
            quickEditLoadedSegmentKey = nil
            quickEditBaselineOriginal = ""
            quickEditBaselineTranslated = ""
            playerController.onIncompatibleVideoDetected = { _ in
                Task { @MainActor in
                    let target = store.activeProject ?? project
                    await store.ensurePlayableVideo(for: target)
                }
            }
            playerController.load(url: store.videoPlaybackURL(for: project))
            let capturedController = playerController
            let capturedStore = store
            geometryTracker.captureStudioVideoFrame = { [weak capturedController, weak capturedStore] in
                let latest = capturedStore?.activeProject ?? project
                let audioOnly = !latest.videoAvailable && latest.audioAvailable
                return capturedController?.captureCurrentFrame(isAudioOnly: audioOnly)
            }
            rebuildSegmentCaches()
            playerController.updateSegments(store.segments)
            syncQuickEditToCurrentFocus(force: true)
        }
        .onChange(of: project.videoPath) { _, _ in
            playerController.load(url: store.videoPlaybackURL(for: project))
        }
        .onChange(of: store.videoPlaybackURL(for: project)) { _, nextURL in
            playerController.load(url: nextURL)
        }
        .onChange(of: store.segments) { _, _ in
            rebuildSegmentCaches()
            playerController.updateSegments(store.segments)
            // Always sync on initial load, newly populated transcription, or when focus changes;
            // only skip overwriting if the user has genuinely modified the currently loaded segment.
            let targetKey = focusedSegment.map { quickEditKey(for: $0) }
            let needsSync = targetKey == nil || quickEditLoadedSegmentKey != targetKey || !isQuickEditDirty
            if needsSync {
                syncQuickEditToCurrentFocus(force: true)
            }
        }
        .onChange(of: store.subtitleSearchQuery) { _, _ in
            rebuildSegmentCaches()
        }
        .onChange(of: store.jumpSegmentRequest?.id) { _, _ in
            guard let req = store.jumpSegmentRequest,
                  let target = segmentMap[req.index] else { return }
            selectSegmentByIndex(target.index)
            playerController.seek(to: target.start)
            scrollToSegmentRequest = (target.index, UUID())
            playerController.showHUD(
                icon: "text.line.first.and.arrowtriangle.forward",
                text: "#\(target.index)"
            )
        }
        .onChange(of: activeSegment?.index) { _, newIdx in
            guard autoFollowPlayback, let newIdx, !isQuickEditDirty else { return }
            selectSegmentByIndex(newIdx)
        }
    }

    private func rebuildSegmentCaches() {
        var map: [Int: SubtitleSegment] = Dictionary(minimumCapacity: store.segments.count)
        for seg in store.segments {
            map[seg.index] = seg
        }
        segmentMap = map

        let q = store.subtitleSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            cachedFilteredSegments = store.segments
        } else {
            cachedFilteredSegments = store.segments.filter {
                $0.primaryDisplayText.lowercased().contains(q)
                    || $0.translatedText.lowercased().contains(q)
            }
        }
    }

    private func studioContentWidth(in canvasSize: CGSize) -> CGFloat {
        let pad: CGFloat = 16
        let inspectorW: CGFloat = store.inspectorVisible ? (316 + 16) : 0
        return max(canvasSize.width - pad * 2 - inspectorW, 640)
    }

    private func subtitlesLeftColumnWidth(in canvasSize: CGSize) -> CGFloat {
        let pad: CGFloat = 16
        let contentW = studioContentWidth(in: canvasSize)
        let defaultLeftW = floor((contentW - 16) * 0.55)
        // Reserve enough vertical space below the player so quickEditCard never clips at 680pt min window height.
        let minQuickEditH: CGFloat = 196
        let maxVideoH = max(canvasSize.height - pad * 2 - 44 - 14 - 50.5 - 14 - minQuickEditH, 180)
        let heightConstrainedW = floor(maxVideoH * 16.0 / 9.0)
        return max(min(defaultLeftW, heightConstrainedW), 360)
    }

    private func computePlayerGeometry(in canvasSize: CGSize) -> StudioPlayerGeometry {
        if store.isPlayerFullscreen || store.isTheaterMode {
            return StudioPlayerGeometry(
                x: 0,
                y: 0,
                width: canvasSize.width,
                videoHeight: canvasSize.height,
                chromeHeight: 0,
                cornerRadius: 0
            )
        }

        let pad: CGFloat = 16
        let contentW = studioContentWidth(in: canvasSize)

        switch store.studioMode {
        case .subtitles:
            let leftColW = subtitlesLeftColumnWidth(in: canvasSize)
            let videoH = leftColW * 9.0 / 16.0
            return StudioPlayerGeometry(
                x: pad,
                y: pad + 44 + 14,
                width: leftColW,
                videoHeight: videoH,
                chromeHeight: 50.5,
                cornerRadius: 18
            )

        case .style:
            let styleCardW: CGFloat = 340
            let availW = max(contentW - styleCardW - 18, 360)
            let maxVideoH = max(canvasSize.height - pad * 2 - 50.5 - 26, 220)
            let playerW = min(availW, maxVideoH * 16.0 / 9.0)
            let videoH = playerW * 9.0 / 16.0
            let groupW = playerW + 18 + styleCardW
            let startX = pad + floor(max(contentW - groupW, 0) * 0.5)
            return StudioPlayerGeometry(
                x: startX,
                y: pad,
                width: playerW,
                videoHeight: videoH,
                chromeHeight: 50.5,
                cornerRadius: 18
            )

        case .export:
            let exportW = min(contentW, 900)
            let exportX = pad + floor(max(contentW - exportW, 0) * 0.5)
            let summaryTopPad: CGFloat = 6
            let cardInset: CGFloat = 14
            return StudioPlayerGeometry(
                x: exportX + cardInset,
                y: pad + summaryTopPad + cardInset,
                width: 232,
                videoHeight: 130.5,
                chromeHeight: 0,
                cornerRadius: 12
            )
        }
    }

    private func toggleTheaterMode() {
        withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
            if store.isPlayerFullscreen {
                store.isPlayerFullscreen = false
            }
            store.isTheaterMode.toggle()
        }
        playerController.showHUD(
            icon: store.isTheaterMode ? "rectangle.topthird.inset.filled" : "rectangle.compress.vertical",
            text: store.isTheaterMode ? "剧场模式" : "标准视图"
        )
    }

    private func togglePlayerFullscreen() {
        withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
            store.isPlayerFullscreen.toggle()
        }
        playerController.showHUD(
            icon: store.isPlayerFullscreen ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
            text: store.isPlayerFullscreen ? "全屏播放" : "退出全屏"
        )
    }

    private func standardEditorWorkspace(canvasSize: CGSize) -> some View {
        let leftColW = subtitlesLeftColumnWidth(in: canvasSize)
        let playerH = leftColW * 9.0 / 16.0 + 50.5

        return HStack(alignment: .top, spacing: 16) {
            VStack(spacing: 14) {
                quickWorkflowBar
                    .frame(height: 44)

                Color.clear
                    .frame(width: leftColW, height: playerH)

                quickEditCard
                    .frame(maxHeight: .infinity, alignment: .top)
            }
            .frame(width: leftColW)
            .frame(maxHeight: .infinity, alignment: .top)

            transcriptCard
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var quickWorkflowBar: some View {
        let hasActiveTask = activeProjectTask != nil
        let targetLangCode = LanguageOption.normalizedTargetCode(store.selectedTargetLanguage)
        let targetLangLabel = LanguageOption.label(for: targetLangCode)

        return HStack(spacing: 8) {
            Button {
                Task { await store.startTranscriptionWorkflow(for: project) }
            } label: {
                Label(store.segments.isEmpty ? "生成字幕" : "重新转写", systemImage: "sparkles")
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .buttonStyle(.glassProminent)
            .tint(ThemePalette.accent)
            .disabled(store.connectionState != .connected || hasActiveTask)

            Button {
                Task { await store.runAIClean(for: project) }
            } label: {
                Label("整理", systemImage: "wand.and.stars")
                    .font(.system(size: 12.5, weight: .medium))
            }
            .buttonStyle(.glass)
            .tint(nil)
            .disabled(store.segments.isEmpty || hasActiveTask)
            .help("使用 AI 智能断句与校对字幕")

            HStack(spacing: 3) {
                Button {
                    Task { await store.runAITranslate(for: project) }
                } label: {
                    Text("翻译 · \(targetLangLabel)")
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                }
                .buttonStyle(.glass)
                .tint(nil)
                .disabled(store.segments.isEmpty || hasActiveTask)
                .help("使用 AI 将字幕翻译为 \(targetLangLabel)")

                Menu {
                    ForEach(LanguageOption.targetOptions) { opt in
                        Button {
                            Task { await store.setTargetLanguage(opt.code, for: project) }
                        } label: {
                            if opt.code == targetLangCode {
                                Label(opt.label, systemImage: "checkmark")
                            } else {
                                Text(opt.label)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(hasActiveTask)
                .accessibilityLabel("切换翻译目标语言")
                .help("切换翻译目标语言")
            }

            Button {
                store.pickAndImportSubtitleFile(for: project)
            } label: {
                Image(systemName: "doc.badge.plus")
                    .font(.system(size: 12.5, weight: .medium))
            }
            .buttonStyle(.glass)
            .tint(nil)
            .disabled(hasActiveTask)
            .accessibilityLabel("导入外挂字幕")
            .help("导入外挂字幕 (.srt / .vtt / .ass)")

            Spacer(minLength: 8)

            if let task = activeProjectTask {
                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                        store.inspectorTab = .tasks
                        store.inspectorVisible = true
                    }
                } label: {
                    HStack(spacing: 6) {
                        if task.isPaused {
                            Image(systemName: "pause.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                        } else {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(ThemePalette.accent)
                        }
                        Text("\(task.typeTitle) \(Int(task.progress.rounded()))%")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(task.isPaused ? .orange : ThemePalette.accent)
                            .contentTransition(.numericText())
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(ThemePalette.surfaceInset(for: colorScheme), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("查看后台任务详情")
            } else if let failed = latestFailedProjectTask {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    let shortErr = store.sanitizeUserFacingMessage(
                        failed.error ?? (failed.message.isEmpty ? "\(failed.typeTitle)失败" : failed.message)
                    )
                    Text(shortErr.isEmpty ? "\(failed.typeTitle)失败" : shortErr)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 150, alignment: .leading)
                    Button("重试") {
                        Task { await store.retryTask(failed, for: project) }
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.11), in: Capsule())
            } else {
                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                        store.inspectorTab = .workflow
                        store.inspectorVisible = true
                    }
                } label: {
                    Label(store.displaySelectedModelName, systemImage: "slider.horizontal.3")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .help("配置转写模型与推理引擎")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .layeredCard(cornerRadius: 14)
    }

    private var quickEditCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let seg = focusedSegment {
                let nextSeg = segmentMap[seg.index + 1]
                HStack(spacing: 8) {
                    Text("#\(seg.index)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .contentTransition(.numericText())
                        .foregroundStyle(ThemePalette.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(ThemePalette.accent.opacity(0.11), in: Capsule())

                    Text("\(formatPreciseTimestamp(seg.start)) → \(formatPreciseTimestamp(seg.end))")
                        .font(.system(size: 11.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)

                    Button {
                        replayFocusedSegment()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(store.videoPlaybackURL(for: project) == nil)
                    .accessibilityLabel("从头重播当前字幕")
                    .help("从头重播此句 (R)")

                    Button {
                        Task {
                            await store.updateSegment(
                                projectId: project.id,
                                index: seg.index,
                                cleanText: seg.cleanText,
                                translatedText: seg.translatedText,
                                locked: !seg.locked
                            )
                        }
                    } label: {
                        Image(systemName: seg.locked ? "lock.fill" : "lock.open")
                            .font(.system(size: 11.5))
                            .foregroundStyle(seg.locked ? ThemePalette.accent : .secondary)
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(seg.locked ? "解锁当前字幕" : "锁定当前字幕")
                    .help(seg.locked ? "已锁定（点击解锁）" : "锁定此字幕防止批量改写")

                    Spacer(minLength: 6)

                    Button {
                        let current = playerController.currentTime
                        let splitAt = (current > seg.start + 0.15 && current < seg.end - 0.15)
                            ? current
                            : (seg.start + seg.end) / 2.0
                        Task {
                            await store.splitSegment(projectId: project.id, index: seg.index, splitAt: splitAt)
                        }
                    } label: {
                        Image(systemName: "scissors")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                    .controlSize(.small)
                    .disabled(seg.locked || (seg.end - seg.start) < 0.35)
                    .accessibilityLabel("拆分当前句")
                    .help("拆分当前句")

                    Button {
                        Task {
                            await store.mergeSegments(projectId: project.id, indices: [seg.index, seg.index + 1])
                        }
                    } label: {
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                    .controlSize(.small)
                    .disabled(seg.locked || nextSeg == nil || (nextSeg?.locked ?? false))
                    .accessibilityLabel("与下一条合并")
                    .help("与下一条合并")

                    Button {
                        Task {
                            await store.deleteSegments(projectId: project.id, indices: [seg.index])
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                    .controlSize(.small)
                    .disabled(seg.locked)
                    .accessibilityLabel("删除此字幕")
                    .help("删除此字幕")

                    if seg.locked {
                        Label("已锁定", systemImage: "lock.fill")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(ThemePalette.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(ThemePalette.accent.opacity(0.11), in: Capsule())
                    } else if isQuickEditDirty {
                        Text("未保存")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }

                    Button("保存") {
                        commitQuickEdit(seg)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(ThemePalette.accent)
                    .controlSize(.small)
                    .disabled(!isQuickEditDirty || seg.locked)
                }

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text("原文")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if seg.locked {
                                Text("（点击上方锁图标解锁后可编辑）")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        TextField("输入或修改原文字幕…", text: $quickOriginalText, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(1...3)
                            .disabled(seg.locked)

                        Text("译文")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("输入或添加双语译文…", text: $quickTranslatedText, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(1...3)
                            .disabled(seg.locked)
                    }
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "text.cursor")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("当前项目暂无字幕，点击上方「生成字幕」或在右侧列表选择字幕精修")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .layeredCard(cornerRadius: 16)
    }

    private var transcriptCard: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        TextField("搜索字幕原文或译文…", text: $store.subtitleSearchQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        ThemePalette.surfaceInset(for: colorScheme),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )

                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            showReplaceBar.toggle()
                            if showReplaceBar && replaceSearchText.isEmpty {
                                replaceSearchText = store.subtitleSearchQuery
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(showReplaceBar ? ThemePalette.accent : .secondary)
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                    .controlSize(.small)
                    .accessibilityLabel("查找与批量替换")
                    .help("查找与批量替换")

                    Button {
                        Task { await store.undoEditor(projectId: project.id) }
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                    .controlSize(.small)
                    .disabled(store.segments.isEmpty)
                    .accessibilityLabel("撤销字幕修改")
                    .help("撤销上一步字幕修改 (⌘Z)")

                    Button {
                        Task { await store.redoEditor(projectId: project.id) }
                    } label: {
                        Image(systemName: "arrow.uturn.forward")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                    .controlSize(.small)
                    .disabled(store.segments.isEmpty)
                    .accessibilityLabel("重做字幕修改")
                    .help("重做字幕修改 (⇧⌘Z)")

                    Button {
                        autoFollowPlayback.toggle()
                    } label: {
                        Image(systemName: "dot.scope")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(autoFollowPlayback ? ThemePalette.accent : .secondary)
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                    .controlSize(.small)
                    .accessibilityLabel(autoFollowPlayback ? "关闭播放自动跟随" : "开启播放自动跟随")
                    .help(autoFollowPlayback ? "播放自动跟随：开启" : "播放自动跟随：关闭")

                    Text("\(filteredSegments.count) 条")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)

                if showReplaceBar {
                    HStack(spacing: 8) {
                        TextField("查找文本…", text: $replaceSearchText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5))

                        TextField("替换为…", text: $replaceTargetText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5))
                            .onSubmit {
                                runBatchReplace()
                            }

                        Button {
                            replaceMatchCase.toggle()
                        } label: {
                            Text("Aa")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(replaceMatchCase ? ThemePalette.accent : .secondary)
                        }
                        .buttonStyle(.glass)
                        .tint(nil)
                        .controlSize(.small)
                        .help("区分大小写")

                        Button("全部替换") {
                            runBatchReplace()
                        }
                        .buttonStyle(.glassProminent)
                        .tint(ThemePalette.accent)
                        .controlSize(.small)
                        .disabled(replaceSearchText.trimmingCharacters(in: .newlines).isEmpty || store.segments.isEmpty)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }

            Divider().opacity(0.45)

            if let candidate = store.visiblePendingCandidates.first {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles.rectangle.stack")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(ThemePalette.accent)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("新转写候选已就绪（共 \(candidate.segmentsCount) 条字幕）")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("原字幕已安全保留；采用后支持撤销恢复")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 6)

                    Button("忽略") {
                        store.dismissTranscriptionCandidate(runId: candidate.id)
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                    .controlSize(.small)

                    Button("采用新字幕") {
                        Task {
                            await store.acceptTranscriptionCandidate(projectId: project.id, runId: candidate.id)
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .tint(ThemePalette.accent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    ThemePalette.accent.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(ThemePalette.accent.opacity(0.24), lineWidth: 1)
                )
                .padding(.horizontal, 10)
                .padding(.top, 10)
            }

            if store.segments.isEmpty {
                if let task = activeProjectTask {
                    VStack(spacing: 12) {
                        Image(systemName: task.isPaused ? "pause.circle" : "text.badge.checkmark")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(task.isPaused ? .orange : ThemePalette.accent)

                        Text(task.isPaused ? "任务已暂停，继续后将恢复生成字幕" : "字幕生成中，完成后将自动显示于此")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)

                        Text(task.message.isEmpty ? "可在下方悬浮任务栏查看详细进度或控制任务" : task.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)

                        if let count = task.details?.generatedSegments, count > 0 {
                            Text("已识别 \(count) 条草稿台词")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ThemePalette.accent)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(ThemePalette.accent.opacity(0.11), in: Capsule())
                        }

                        if let latest = task.details?.latestSegment,
                           let text = latest.text, !text.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(formatTimestamp(latest.start ?? 0)) · 最新识别")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(text)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.primary)
                                    .lineLimit(3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(12)
                            .frame(maxWidth: 360, alignment: .leading)
                            .background(
                                ThemePalette.surfaceInset(for: colorScheme),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(24)
                } else if let failed = latestFailedProjectTask {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(.orange)
                        let cleanErr = store.sanitizeUserFacingMessage(
                            failed.error ?? (failed.message.isEmpty ? "\(failed.typeTitle)未能完成" : failed.message)
                        )
                        Text(cleanErr.isEmpty ? "\(failed.typeTitle)未能完成" : cleanErr)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        if let cleanSuggestion = store.sanitizedSuggestion(error: failed.error, suggestion: failed.suggestion) {
                            Text(cleanSuggestion)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 340)
                        }
                        Button {
                            Task { await store.retryTask(failed, for: project) }
                        } label: {
                            Label("重试\(failed.typeTitle)", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.glassProminent)
                        .tint(ThemePalette.accent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(24)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("暂无字幕内容")
                            .font(.headline)
                        Text("可在右上角打开「任务与工具」面板，选择本地模型一键生成字幕")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button {
                            withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                                store.inspectorTab = .workflow
                                store.inspectorVisible = true
                            }
                        } label: {
                            Label("打开转写与 AI 工具", systemImage: "sparkles")
                        }
                        .buttonStyle(.glassProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(24)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            let currentActiveIdx = activeSegment?.index
                            let currentFocusedIdx = focusedSegment?.index
                            ForEach(filteredSegments) { segment in
                                let isRowEditing = editingIndex == segment.index
                                TranscriptSegmentRowView(
                                    colorScheme: colorScheme,
                                    segment: segment,
                                    isActive: currentActiveIdx == segment.index,
                                    isFocused: currentFocusedIdx == segment.index,
                                    isEditing: isRowEditing,
                                    draftCleanText: $draftCleanText,
                                    draftTranslatedText: $draftTranslatedText,
                                    inlineFocusedField: $inlineFocusedField,
                                    onSeek: { playerController.seek(to: segment.start) },
                                    onBeginEdit: { beginEdit(segment) },
                                    onCommitEdit: { commitEdit(segment) },
                                    onCancelEdit: {
                                        editingIndex = nil
                                        inlineFocusedField = nil
                                        NSApp.keyWindow?.makeFirstResponder(nil)
                                    },
                                    onTapRow: {
                                        let now = CFAbsoluteTimeGetCurrent()
                                        let isDoubleTap = (NSApp.currentEvent?.clickCount ?? 1) >= 2
                                            || (lastRowTapIndex == segment.index && (now - lastRowTapTime) < 0.42)
                                        if isDoubleTap {
                                            lastRowTapIndex = nil
                                            lastRowTapTime = 0
                                            beginEdit(segment)
                                        } else {
                                            lastRowTapIndex = segment.index
                                            lastRowTapTime = now
                                            if let edIdx = editingIndex, edIdx != segment.index,
                                               let prev = segmentMap[edIdx] {
                                                commitEdit(prev)
                                            }
                                            NSApp.keyWindow?.makeFirstResponder(nil)
                                            selectSegmentByIndex(segment.index)
                                            playerController.seek(to: segment.start)
                                        }
                                    }
                                )
                                .equatable()
                                .id(segment.index)
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: activeSegment?.index) { _, newIndex in
                        guard autoFollowPlayback, let idx = newIndex, editingIndex == nil else { return }
                        withAnimation(.easeInOut(duration: 0.22)) {
                            proxy.scrollTo(idx, anchor: .center)
                        }
                    }
                    .onChange(of: scrollToSegmentRequest?.id) { _, _ in
                        guard let req = scrollToSegmentRequest else { return }
                        withAnimation(.easeInOut(duration: 0.22)) {
                            proxy.scrollTo(req.index, anchor: .center)
                        }
                    }
                }
            }
        }
        .layeredCard(cornerRadius: 18)
    }

    private func runBatchReplace() {
        let search = replaceSearchText
        let target = replaceTargetText
        let matchCase = replaceMatchCase
        Task {
            _ = await store.replaceInSegments(
                projectId: project.id,
                search: search,
                replacement: target,
                matchCase: matchCase
            )
        }
    }

    private func selectSegmentByIndex(_ idx: Int) {
        selectedIndex = idx
        if let seg = segmentMap[idx] {
            quickOriginalText = seg.primaryDisplayText
            quickTranslatedText = seg.translatedText
            quickEditLoadedSegmentKey = quickEditKey(for: seg)
            quickEditBaselineOriginal = seg.primaryDisplayText
            quickEditBaselineTranslated = seg.translatedText
        }
    }

    private func syncQuickEditToCurrentFocus(force: Bool = false) {
        if let seg = focusedSegment {
            let key = quickEditKey(for: seg)
            guard force || quickEditLoadedSegmentKey != key || !isQuickEditDirty else { return }
            selectedIndex = seg.index
            quickOriginalText = seg.primaryDisplayText
            quickTranslatedText = seg.translatedText
            quickEditLoadedSegmentKey = key
            quickEditBaselineOriginal = seg.primaryDisplayText
            quickEditBaselineTranslated = seg.translatedText
        } else {
            selectedIndex = nil
            quickOriginalText = ""
            quickTranslatedText = ""
            quickEditLoadedSegmentKey = nil
            quickEditBaselineOriginal = ""
            quickEditBaselineTranslated = ""
        }
    }

    private func commitQuickEdit(_ segment: SubtitleSegment) {
        guard !segment.locked else {
            store.showToast("第 #\(segment.index) 条字幕已锁定，请先解锁再编辑", severity: .info)
            return
        }
        let clean = quickOriginalText
        let trans = quickTranslatedText
        Task {
            await store.updateSegment(
                projectId: project.id,
                index: segment.index,
                cleanText: clean,
                translatedText: trans
            )
            syncQuickEditToCurrentFocus(force: true)
        }
    }

    private func beginEdit(_ segment: SubtitleSegment) {
        guard !segment.locked else {
            selectSegmentByIndex(segment.index)
            store.showToast("第 #\(segment.index) 条字幕已锁定，请先解锁再编辑", severity: .info)
            return
        }
        selectSegmentByIndex(segment.index)
        editingIndex = segment.index
        draftCleanText = segment.primaryDisplayText
        draftTranslatedText = segment.translatedText
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            inlineFocusedField = .original(segment.index)
        }
    }

    private func commitEdit(_ segment: SubtitleSegment) {
        let clean = draftCleanText
        let trans = draftTranslatedText
        editingIndex = nil
        inlineFocusedField = nil
        NSApp.keyWindow?.makeFirstResponder(nil)
        if selectedIndex == segment.index {
            quickOriginalText = clean
            quickTranslatedText = trans
            quickEditLoadedSegmentKey = quickEditKey(for: segment)
            quickEditBaselineOriginal = clean
            quickEditBaselineTranslated = trans
        }
        Task {
            await store.updateSegment(
                projectId: project.id,
                index: segment.index,
                cleanText: clean,
                translatedText: trans
            )
        }
    }

    private func stepAdjacentSegment(by delta: Int) {
        let list = filteredSegments.isEmpty ? store.segments : filteredSegments
        guard !list.isEmpty else { return }
        let currentIdx = focusedSegment.flatMap { target in
            list.firstIndex(where: { $0.index == target.index })
        } ?? 0
        let nextPos = min(max(currentIdx + delta, 0), list.count - 1)
        let target = list[nextPos]
        selectSegmentByIndex(target.index)
        playerController.seek(to: target.start)
        scrollToSegmentRequest = (target.index, UUID())
        playerController.showHUD(
            icon: delta < 0 ? "arrow.up" : "arrow.down",
            text: "#\(target.index)"
        )
    }

    private func replayFocusedSegment() {
        guard let seg = focusedSegment else { return }
        playerController.seek(to: seg.start)
        if store.videoPlaybackURL(for: project) != nil {
            playerController.play()
        }
        playerController.showHUD(icon: "arrow.counterclockwise", text: "重播 #\(seg.index)")
    }

    private func handleStudioKeyDown(_ event: NSEvent) -> Bool {
        guard store.activeProject != nil,
              store.pendingCloudConsent == nil,
              !store.isBusyOperation,
              NSApp.modalWindow == nil,
              let win = NSApp.keyWindow,
              !(win is NSPanel),
              !win.isSheet,
              win.sheetParent == nil,
              win.attachedSheet == nil,
              win.identifier?.rawValue != "subtitle-factory-settings-window",
              win.title != "设置" else {
            return false
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let cmd = flags.contains(.command)
        let shift = flags.contains(.shift)
        let opt = flags.contains(.option)
        let ctrl = flags.contains(.control)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // Always intercept Cmd+W in Studio before NSTextView handling so closing a project
        // reliably returns to Library Home (even when quickEditCard or search has focus)
        // instead of falling through to macOS File -> Close and quitting the app window.
        if cmd && !shift && !opt && !ctrl && chars == "w" {
            editingIndex = nil
            inlineFocusedField = nil
            win.makeFirstResponder(nil)
            store.closeActiveProject()
            return true
        }

        if let textView = win.firstResponder as? NSTextView {
            if event.keyCode == 53 {
                if textView.hasMarkedText() {
                    return false
                }
                editingIndex = nil
                inlineFocusedField = nil
                win.makeFirstResponder(nil)
                return true
            }
            if cmd && !shift && !opt && !ctrl && chars == "s" {
                if let edIdx = editingIndex,
                   let seg = segmentMap[edIdx] {
                    commitEdit(seg)
                    return true
                }
                if let seg = focusedSegment, isQuickEditDirty, !seg.locked {
                    commitQuickEdit(seg)
                    return true
                }
            }
            return false
        }

        if cmd && !opt && !ctrl {
            if chars == "s" && !shift {
                if let seg = focusedSegment, isQuickEditDirty, !seg.locked {
                    commitQuickEdit(seg)
                    return true
                }
                return false
            }
            if chars == "z" && !shift && !store.segments.isEmpty {
                Task { await store.undoEditor(projectId: project.id) }
                return true
            }
            if chars == "z" && shift && !store.segments.isEmpty {
                Task { await store.redoEditor(projectId: project.id) }
                return true
            }
            return false
        }

        if cmd || opt || ctrl {
            return false
        }

        switch event.keyCode {
        case 49: // Space
            guard store.videoPlaybackURL(for: project) != nil || playerController.duration > 0 else {
                return false
            }
            playerController.togglePlayPause()
            playerController.showHUD(
                icon: playerController.isPlaying ? "play.fill" : "pause.fill",
                text: playerController.isPlaying ? "播放" : "暂停"
            )
            return true
        case 123: // Left arrow
            let delta = shift ? -1.0 : -5.0
            playerController.jump(by: delta)
            playerController.showHUD(icon: "gobackward", text: shift ? "-1s" : "-5s")
            return true
        case 124: // Right arrow
            let delta = shift ? 1.0 : 5.0
            playerController.jump(by: delta)
            playerController.showHUD(icon: "goforward", text: shift ? "+1s" : "+5s")
            return true
        case 126: // Up arrow
            guard store.studioMode == .subtitles && !store.isPlayerFullscreen else { return false }
            stepAdjacentSegment(by: -1)
            return true
        case 125: // Down arrow
            guard store.studioMode == .subtitles && !store.isPlayerFullscreen else { return false }
            stepAdjacentSegment(by: 1)
            return true
        default:
            break
        }

        if store.studioMode == .subtitles && !store.isPlayerFullscreen {
            if chars == "[" {
                stepAdjacentSegment(by: -1)
                return true
            }
            if chars == "]" {
                stepAdjacentSegment(by: 1)
                return true
            }
        }

        if chars == "r" {
            replayFocusedSegment()
            return true
        }
        if chars == "m" {
            playerController.toggleMute()
            playerController.showHUD(
                icon: playerController.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                text: playerController.isMuted ? "已静音" : "已取消静音"
            )
            return true
        }
        if chars == "t" && !store.isPlayerFullscreen {
            toggleTheaterMode()
            return true
        }
        if chars == "f" {
            togglePlayerFullscreen()
            return true
        }

        if (event.keyCode == 36 || event.keyCode == 76) && store.studioMode == .subtitles && !isImmersivePlayer {
            if let seg = focusedSegment, !seg.locked {
                beginEdit(seg)
                return true
            }
        }

        if event.keyCode == 53 {
            if store.isPlayerFullscreen {
                togglePlayerFullscreen()
                return true
            }
            if showReplaceBar {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                    showReplaceBar = false
                }
                return true
            }
            if store.isTheaterMode {
                toggleTheaterMode()
                return true
            }
        }

        return false
    }

    private var previewStyleSegment: SubtitleSegment {
        activeSegment ?? store.segments.first ?? .previewSample
    }

    private func styleWorkspace(canvasSize: CGSize) -> some View {
        let contentW = studioContentWidth(in: canvasSize)
        let styleCardW: CGFloat = 340
        let availW = max(contentW - styleCardW - 18, 360)
        let maxVideoH = max(canvasSize.height - 32 - 50.5 - 26, 220)
        let playerW = min(availW, maxVideoH * 16.0 / 9.0)
        let playerH = playerW * 9.0 / 16.0 + 50.5
        let groupW = playerW + 18 + styleCardW

        return HStack(alignment: .top, spacing: 18) {
            VStack(spacing: 10) {
                Color.clear
                    .frame(width: playerW, height: playerH)

                if activeSegment == nil {
                    Text(store.segments.first != nil ? "提示：当前时间轴无台词，已使用首条字幕进行样式预览" : "提示：当前无字幕内容，已显示示例字幕实时预览排版效果")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: playerW)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("字幕外观与排版")
                                .font(.headline)
                            Text("实时作用于播放器叠加预览")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("重置") {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                store.subtitleStyle = SubtitleStyleConfig()
                            }
                        }
                        .buttonStyle(.glass)
                        .tint(nil)
                        .controlSize(.small)
                    }

                    Divider().opacity(0.45)

                    HStack {
                        Text("显示轨道")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Picker("显示轨道", selection: $store.subtitleStyle.overlayMode) {
                            ForEach(PlayerSubtitleOverlayMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }

                    styleSliderRow(
                        title: "原文字号",
                        valueLabel: "\(Int(store.subtitleStyle.originalFontSize)) pt",
                        value: $store.subtitleStyle.originalFontSize,
                        range: SubtitleStyleConfig.originalFontSizeRange,
                        step: 1
                    )

                    styleSliderRow(
                        title: "译文字号",
                        valueLabel: "\(Int(store.subtitleStyle.translatedFontSize)) pt",
                        value: $store.subtitleStyle.translatedFontSize,
                        range: SubtitleStyleConfig.translatedFontSizeRange,
                        step: 1
                    )

                    styleSliderRow(
                        title: "底部边距",
                        valueLabel: "\(Int(store.subtitleStyle.bottomOffset)) pt",
                        value: $store.subtitleStyle.bottomOffset,
                        range: SubtitleStyleConfig.bottomOffsetRange,
                        step: 2
                    )

                    styleSliderRow(
                        title: "背景底色透明度",
                        valueLabel: "\(Int((store.subtitleStyle.backgroundOpacity * 100).rounded()))%",
                        value: $store.subtitleStyle.backgroundOpacity,
                        range: SubtitleStyleConfig.backgroundOpacityRange,
                        step: 0.04
                    )

                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("文字投影")
                                .font(.subheadline.weight(.medium))
                            Text("在浅色或高动态画面下保持清晰边界")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Toggle("文字投影", isOn: $store.subtitleStyle.enableShadow)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                    }
                }
                .padding(20)
            }
            .frame(width: styleCardW)
            .layeredCard(cornerRadius: 18)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
        .frame(width: groupW, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func styleSliderRow(
        title: String,
        valueLabel: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(valueLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(ThemePalette.accent)
                    .contentTransition(.numericText())
            }
            Slider(value: value, in: range, step: step)
        }
    }

    private func exportWorkspace(canvasSize: CGSize) -> some View {
        let contentW = studioContentWidth(in: canvasSize)
        let exportW = min(contentW, 900)

        return VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 18) {
                Color.clear
                    .frame(width: 232, height: 130.5)

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text("导出字幕与成片")
                            .font(.system(size: 19, weight: .bold))

                        Spacer()

                        Text("\(store.segments.count) 条字幕")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(ThemePalette.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(ThemePalette.accent.opacity(0.11), in: Capsule())

                        Text("\(LanguageOption.label(for: project.language)) → \(LanguageOption.label(for: project.targetLanguage))")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(ThemePalette.surfaceInset(for: colorScheme), in: Capsule())
                    }

                    Text("项目「\(project.title)」 · 已同步当前校对文本与双语排版参数")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Divider().opacity(0.45)

                    HStack(spacing: 10) {
                        Label("输出双语字幕（同时包含原文与译文轨道）", systemImage: "captions.bubble")
                            .font(.system(size: 13.5, weight: .medium))

                        Spacer()

                        Toggle("双语字幕", isOn: $exportBilingual)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                    }
                }
            }
            .padding(14)
            .layeredCard(cornerRadius: 18)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: 2), spacing: 16) {
                exportCard(
                    format: "srt",
                    title: "SRT 通用字幕",
                    detail: "剪映 / Premiere / DaVinci 最通用时间轴字幕格式，导入即用。",
                    workflowTag: "即时导出文本文件",
                    icon: "doc.text"
                )
                exportCard(
                    format: "vtt",
                    title: "WebVTT 网页字幕",
                    detail: "适配 HTML5 浏览器播放器、在线课程平台与广播流媒体。",
                    workflowTag: "即时导出文本文件",
                    icon: "globe"
                )
                exportCard(
                    format: "ass",
                    title: "ASS 特效字幕",
                    detail: "完整保留双语字号比例、底部安全边距与柔和文字投影。",
                    workflowTag: "保留排版样式导出",
                    icon: "sparkles.rectangle.stack"
                )
                exportCard(
                    format: "mp4",
                    title: "MP4 烧录成片",
                    detail: "将校对后的双语字幕直接压制进高清 MP4 视频成片，随传随看。",
                    workflowTag: "FFmpeg 硬件合成",
                    icon: "film"
                )
            }
        }
        .padding(.top, 6)
        .frame(width: exportW, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .transition(.opacity)
    }

    private func exportCard(format: String, title: String, detail: String, workflowTag: String, icon: String) -> some View {
        let isVideoCard = format == "mp4"
        let mp4Unavailable = isVideoCard && !project.videoAvailable
        let readyURL = isVideoCard ? store.hardsubExportURL(for: project) : nil
        let isFresh = isVideoCard ? store.isHardsubExportFresh(for: project, bilingual: exportBilingual) : false
        return ExportFormatCardView(
            format: format,
            title: title,
            detail: mp4Unavailable ? "当前项目为纯音频或未缓存本地视频，暂不支持压制 MP4 成片。" : detail,
            workflowTag: mp4Unavailable ? "需本地视频画面" : workflowTag,
            icon: icon,
            disabled: store.segments.isEmpty || mp4Unavailable,
            renderTask: isVideoCard ? activeRenderTask : nil,
            readyExportURL: readyURL,
            isExportFresh: isFresh,
            onCancelRender: {
                if let task = activeRenderTask {
                    Task { await store.cancelTask(task.id) }
                }
            },
            onPauseResumeRender: {
                if let task = activeRenderTask {
                    Task {
                        if task.isPaused {
                            await store.resumeTask(task.id)
                        } else {
                            await store.pauseTask(task.id)
                        }
                    }
                }
            },
            onSaveReadyExport: {
                store.saveHardsubVideo(for: project, bilingual: exportBilingual)
            },
            onRevealReadyExport: {
                store.revealHardsubVideoInFinder(for: project)
            }
        ) {
            Task {
                await store.exportProject(project, format: format, bilingual: exportBilingual)
            }
        }
    }
}

private struct ExportFormatCardView: View {
    @Environment(\.colorScheme) private var colorScheme

    let format: String
    let title: String
    let detail: String
    let workflowTag: String
    let icon: String
    let disabled: Bool
    var renderTask: TaskStatus? = nil
    var readyExportURL: URL? = nil
    var isExportFresh: Bool = false
    var onCancelRender: (() -> Void)? = nil
    var onPauseResumeRender: (() -> Void)? = nil
    var onSaveReadyExport: (() -> Void)? = nil
    var onRevealReadyExport: (() -> Void)? = nil
    let onExport: () -> Void

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ThemePalette.accent)
                    .frame(width: 38, height: 38)
                    .background(ThemePalette.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                Spacer()

                if format == "mp4" && readyExportURL != nil && renderTask == nil {
                    if isExportFresh {
                        Text("已生成成片")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 8.5)
                            .padding(.vertical, 3.5)
                            .background(Color.green.opacity(0.12), in: Capsule())
                    } else {
                        Text("内容已更新，建议重新压制")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 8.5)
                            .padding(.vertical, 3.5)
                            .background(Color.orange.opacity(0.12), in: Capsule())
                    }
                }

                Text(".\(format.uppercased())")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(ThemePalette.surfaceInset(for: colorScheme), in: Capsule())
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 16, weight: .bold))
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider().opacity(0.45)

            if let task = renderTask {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: min(max(task.progress, 0), 100), total: 100)
                        .progressViewStyle(.linear)
                        .tint(task.isPaused ? .orange : ThemePalette.accent)

                    HStack(spacing: 8) {
                        Text(task.message.isEmpty ? "正在压制烧录成片…" : task.message)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Text("\(Int(task.progress.rounded()))%")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(task.isPaused ? .orange : ThemePalette.accent)
                        if let onPauseResumeRender {
                            Button(task.isPaused ? "继续" : "暂停", action: onPauseResumeRender)
                                .buttonStyle(.glass)
                                .tint(task.isPaused ? ThemePalette.accent : nil)
                                .controlSize(.small)
                        }
                        if let onCancelRender {
                            Button("终止", role: .destructive, action: onCancelRender)
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.small)
                        }
                    }
                }
            } else if format == "mp4" && readyExportURL != nil {
                HStack(spacing: 8) {
                    if isExportFresh {
                        Button("重新压制", action: onExport)
                            .buttonStyle(.glass)
                            .tint(nil)
                            .controlSize(.small)
                            .disabled(disabled)

                        Spacer()

                        if let onRevealReadyExport {
                            Button("定位文件", action: onRevealReadyExport)
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.small)
                        }

                        if let onSaveReadyExport {
                            Button("另存成片…", action: onSaveReadyExport)
                                .buttonStyle(.glassProminent)
                                .tint(ThemePalette.accent)
                        }
                    } else {
                        if let onSaveReadyExport {
                            Button("另存旧成片…", action: onSaveReadyExport)
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.small)
                        }

                        Spacer()

                        Button("重新压制成片", action: onExport)
                            .buttonStyle(.glassProminent)
                            .tint(ThemePalette.accent)
                            .disabled(disabled)
                    }
                }
            } else {
                HStack {
                    Text(workflowTag)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)

                    Spacer()

                    Button(format == "mp4" ? "导出烧录成片" : "导出 \(format.uppercased())", action: onExport)
                        .buttonStyle(.glassProminent)
                        .tint(ThemePalette.accent)
                        .disabled(disabled)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .interactiveLayeredCard(cornerRadius: 18, isHovered: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct TranscriptSegmentRowView: View, Equatable {
    let colorScheme: ColorScheme
    let segment: SubtitleSegment
    let isActive: Bool
    let isFocused: Bool
    let isEditing: Bool
    @Binding var draftCleanText: String
    @Binding var draftTranslatedText: String
    var inlineFocusedField: FocusState<InlineEditField?>.Binding
    let onSeek: () -> Void
    let onBeginEdit: () -> Void
    let onCommitEdit: () -> Void
    let onCancelEdit: () -> Void
    let onTapRow: () -> Void

    @State private var isHovered = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.colorScheme == rhs.colorScheme
            && lhs.segment == rhs.segment
            && lhs.isActive == rhs.isActive
            && lhs.isFocused == rhs.isFocused
            && lhs.isEditing == rhs.isEditing
            && (!lhs.isEditing || (lhs.draftCleanText == rhs.draftCleanText && lhs.draftTranslatedText == rhs.draftTranslatedText))
    }

    var body: some View {
        let showTranslatedDisplay = !segment.translatedText.isEmpty

        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(isActive ? ThemePalette.accent : .clear)
                .frame(width: 3)
                .padding(.vertical, 4)
                .animation(ThemePalette.Spring.snappy, value: isActive)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Button(action: onSeek) {
                        Text("\(formatTimestamp(segment.start)) → \(formatTimestamp(segment.end))")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(isActive ? ThemePalette.accent : .secondary)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    if segment.locked {
                        Label("已锁定", systemImage: "lock.fill")
                            .labelStyle(.iconOnly)
                            .font(.system(size: 10))
                            .foregroundStyle(ThemePalette.accent)
                            .help("该字幕已锁定，请先解锁再编辑")
                    } else {
                        Button(action: onBeginEdit) {
                            Image(systemName: "pencil")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("编辑第 \(segment.index) 条字幕")
                        .help("行内编辑")
                    }

                    Text("#\(segment.index)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }

                if isEditing {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("原文内容", text: $draftCleanText, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .focused(inlineFocusedField, equals: .original(segment.index))
                            .onSubmit(onCommitEdit)

                        TextField("译文内容（留空或手动输入译文…）", text: $draftTranslatedText, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .focused(inlineFocusedField, equals: .translated(segment.index))
                            .onSubmit(onCommitEdit)

                        HStack(spacing: 8) {
                            Button("保存", action: onCommitEdit)
                                .buttonStyle(.glassProminent)
                                .controlSize(.small)
                            Button("取消", action: onCancelEdit)
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.small)
                        }
                    }
                } else {
                    Text(segment.primaryDisplayText.isEmpty ? "（空行）" : segment.primaryDisplayText)
                        .font(.system(size: 13.5, weight: isActive ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if showTranslatedDisplay {
                        Text(segment.translatedText)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    isActive
                        ? ThemePalette.accent.opacity(0.11)
                        : (isFocused
                            ? ThemePalette.surfaceInset(for: colorScheme).opacity(0.85)
                            : (isHovered ? ThemePalette.surfaceInset(for: colorScheme).opacity(0.50) : Color.clear))
                )
        )
        .animation(ThemePalette.Spring.snappy, value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture(perform: onTapRow)
        .contextMenu {
            if segment.locked {
                Text("已锁定（请先在左侧精修卡解锁）")
            } else {
                Button("编辑该句", action: onBeginEdit)
            }
            Button("跳转到此处播放", action: onSeek)
        }
    }
}
