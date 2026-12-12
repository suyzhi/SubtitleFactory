import AppKit
import SwiftUI

private final class NonReactiveFloatBox {
    var value: CGFloat = 0
}

private struct VerticalDisclosureClipShape: Shape {
    var isClipping: Bool

    func path(in rect: CGRect) -> Path {
        if !isClipping {
            return Path(rect.insetBy(dx: -48, dy: -48))
        }
        return Path(CGRect(x: -36, y: 0, width: rect.width + 72, height: max(rect.height, 0)))
    }
}

private struct AnimatableDisclosureBox<Content: View>: View, Animatable {
    var progress: CGFloat
    let targetHeight: CGFloat
    let isSettledExpanded: Bool
    @ViewBuilder let content: () -> Content

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let p = min(max(progress, 0), 1)
        let scaleY: CGFloat = 0.96 + 0.04 * p
        let boxHeight: CGFloat? = isSettledExpanded ? nil : max(targetHeight * p, 0)

        content()
            .scaleEffect(x: 1.0, y: scaleY, anchor: .top)
            .opacity(Double(p))
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(height: boxHeight, alignment: .top)
            .clipShape(VerticalDisclosureClipShape(isClipping: !isSettledExpanded))
            .allowsHitTesting(isSettledExpanded || p > 0.85)
    }
}

/// Strictly clipped top-anchored subtle-scale (0.96 <-> 1.0) disclosure container.
/// Keeps expanded content unconstrained for native `LazyVGrid` virtualization when settled,
/// and caps animated reveal height to the remaining viewport height so tall lists respond immediately
/// without ever letting cards fly above the header or bleed onto subsequent sections.
private struct ClippedScaleDisclosure<Content: View>: View {
    @Environment(\.heroGeometryTracker) private var geometryTracker

    let isExpanded: Bool
    var topSpacing: CGFloat = 14
    var animateChanges: Bool = true
    var estimatedHeight: CGFloat = 240
    @ViewBuilder let content: () -> Content

    @State private var isMounted: Bool
    @State private var isSettledExpanded: Bool
    @State private var progress: CGFloat
    @State private var animHeight: CGFloat
    @State private var animationToken = UUID()
    @State private var fallbackTask: Task<Void, Never>?
    @State private var measuredHeightBox = NonReactiveFloatBox()
    @State private var anchorMinYBox = NonReactiveFloatBox()

    init(
        isExpanded: Bool,
        topSpacing: CGFloat = 14,
        animateChanges: Bool = true,
        estimatedHeight: CGFloat = 240,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isExpanded = isExpanded
        self.topSpacing = topSpacing
        self.animateChanges = animateChanges
        self.estimatedHeight = estimatedHeight
        self.content = content
        _isMounted = State(initialValue: isExpanded)
        _isSettledExpanded = State(initialValue: isExpanded)
        _progress = State(initialValue: isExpanded ? 1.0 : 0.0)
        _animHeight = State(initialValue: max(estimatedHeight, 1))
    }

    private func clampedRevealHeight(_ raw: CGFloat) -> CGFloat {
        let viewport = geometryTracker.libraryViewportRect
        let viewportH = viewport.height > 100 ? viewport.height : 760
        let viewportMaxY = viewport.height > 100 ? viewport.maxY : viewportH
        let remaining = max(viewportMaxY - anchorMinYBox.value, 260)
        let cap = min(remaining + 12, viewportH + 12)
        return min(max(raw, 1), cap)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .frame(height: 0)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.frame(in: .named("libraryHomeSpace")).minY
                } action: { minY in
                    anchorMinYBox.value = minY
                }

            if isMounted {
                AnimatableDisclosureBox(
                    progress: progress,
                    targetHeight: animHeight,
                    isSettledExpanded: isSettledExpanded
                ) {
                    content()
                        .padding(.top, topSpacing)
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.height
                        } action: { height in
                            if height > 1 {
                                measuredHeightBox.value = height
                            }
                        }
                }
            }
        }
        .onChange(of: isExpanded) { _, nextExpanded in
            handleExpansionChange(nextExpanded)
        }
        .onDisappear {
            fallbackTask?.cancel()
            fallbackTask = nil
        }
    }

    private func scheduleFallbackCompletion(token: UUID, expanded: Bool, delayNs: UInt64) {
        fallbackTask?.cancel()
        fallbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, animationToken == token else { return }
            if expanded && isExpanded {
                isSettledExpanded = true
            } else if !expanded && !isExpanded {
                isMounted = false
            }
        }
    }

    private func handleExpansionChange(_ nextExpanded: Bool) {
        fallbackTask?.cancel()
        fallbackTask = nil
        let token = UUID()
        animationToken = token

        guard animateChanges else {
            isMounted = nextExpanded
            isSettledExpanded = nextExpanded
            progress = nextExpanded ? 1.0 : 0.0
            return
        }

        if nextExpanded {
            if !isMounted {
                let initialRaw = measuredHeightBox.value > 1 ? measuredHeightBox.value : (estimatedHeight + topSpacing)
                animHeight = clampedRevealHeight(initialRaw)
                progress = 0.0
                isSettledExpanded = false
                isMounted = true

                DispatchQueue.main.async {
                    guard animationToken == token, isExpanded else { return }
                    let measuredRaw = measuredHeightBox.value > 1 ? measuredHeightBox.value : initialRaw
                    animHeight = clampedRevealHeight(measuredRaw)
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.88), completionCriteria: .logicallyComplete) {
                        progress = 1.0
                    } completion: {
                        guard animationToken == token, isExpanded else { return }
                        isSettledExpanded = true
                    }
                    scheduleFallbackCompletion(token: token, expanded: true, delayNs: 440_000_000)
                }
            } else {
                isSettledExpanded = false
                withAnimation(.spring(response: 0.36, dampingFraction: 0.88), completionCriteria: .logicallyComplete) {
                    progress = 1.0
                } completion: {
                    guard animationToken == token, isExpanded else { return }
                    isSettledExpanded = true
                }
                scheduleFallbackCompletion(token: token, expanded: true, delayNs: 440_000_000)
            }
        } else {
            guard isMounted else { return }
            if isSettledExpanded {
                let raw = measuredHeightBox.value > 1 ? measuredHeightBox.value : (estimatedHeight + topSpacing)
                animHeight = clampedRevealHeight(raw)
                progress = 1.0
                isSettledExpanded = false
            }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.90), completionCriteria: .logicallyComplete) {
                progress = 0.0
            } completion: {
                guard animationToken == token, !isExpanded else { return }
                isMounted = false
            }
            scheduleFallbackCompletion(token: token, expanded: false, delayNs: 420_000_000)
        }
    }
}

struct LibraryHomeView: View {
    @EnvironmentObject private var store: BackendStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.heroGeometryTracker) private var geometryTracker

    var isInteractive: Bool = true

    @FocusState private var linkFieldFocused: Bool
    @FocusState private var searchFieldFocused: Bool
    @State private var linkFocusTask: Task<Void, Never>?
    @State private var linkURLText = ""
    @State private var linkTitleText = ""
    @State private var linkAsPlaylist = true
    @State private var isSubmittingLink = false
    @State private var linkValidationError: String? = nil

    @State private var renamingProject: Project?
    @State private var renameText = ""
    @State private var activeAlert: LibraryAlertState?

    private struct PlaylistConfirmedAction: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let confirmLabel: String
        let batchId: String
        let stage: String
    }

    private enum LibraryAlertState: Identifiable {
        case emptyTrash
        case deleteProjectForever(Project)
        case trashRunningProject(Project)
        case deletePlaylist(PlaylistBatchSummary)
        case runPlaylistStage(PlaylistConfirmedAction)

        var id: String {
            switch self {
            case .emptyTrash: return "emptyTrash"
            case .deleteProjectForever(let p): return "deleteForever-\(p.id)"
            case .trashRunningProject(let p): return "trashRunning-\(p.id)"
            case .deletePlaylist(let s): return "deletePlaylist-\(s.id)"
            case .runPlaylistStage(let a): return "runStage-\(a.id.uuidString)"
            }
        }

        var title: String {
            switch self {
            case .emptyTrash:
                return "清空回收站"
            case .deleteProjectForever:
                return "永久删除项目？"
            case .trashRunningProject:
                return "终止任务并移入回收站？"
            case .deletePlaylist:
                return "永久删除播放列表？"
            case .runPlaylistStage(let pending):
                return pending.title
            }
        }
    }

    private struct LinkAnalysis {
        let trimmed: String
        let normalizedURL: String
        let listId: String?
        let videoId: String?
        let isExplicitPlaylist: Bool
        var hasBothVideoAndList: Bool { listId != nil && videoId != nil }
        var isPlaylistCandidate: Bool { listId != nil }
    }

    private var linkAnalysis: LinkAnalysis {
        let trimmed = linkURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return LinkAnalysis(trimmed: trimmed, normalizedURL: trimmed, listId: nil, videoId: nil, isExplicitPlaylist: false)
        }
        let lowerTrimmed = trimmed.lowercased()
        let parseCandidate: String
        if !trimmed.contains("://"),
           (lowerTrimmed.hasPrefix("youtube.com")
            || lowerTrimmed.hasPrefix("www.youtube.com")
            || lowerTrimmed.hasPrefix("m.youtube.com")
            || lowerTrimmed.hasPrefix("music.youtube.com")
            || lowerTrimmed.hasPrefix("youtu.be")
            || lowerTrimmed.hasPrefix("www.youtu.be")) {
            parseCandidate = "https://\(trimmed)"
        } else {
            parseCandidate = trimmed
        }
        guard let components = URLComponents(string: parseCandidate) else {
            return LinkAnalysis(trimmed: trimmed, normalizedURL: parseCandidate, listId: nil, videoId: nil, isExplicitPlaylist: false)
        }
        let host = (components.host ?? "").lowercased()
        let isYouTubeHost = host == "youtube.com" || host.hasSuffix(".youtube.com")
        let isYoutuBeHost = host == "youtu.be" || host.hasSuffix(".youtu.be")
        guard isYouTubeHost || isYoutuBeHost else {
            return LinkAnalysis(trimmed: trimmed, normalizedURL: parseCandidate, listId: nil, videoId: nil, isExplicitPlaylist: false)
        }
        let items = components.queryItems ?? []
        let listId = items.first(where: { $0.name.lowercased() == "list" })?.value.flatMap { $0.isEmpty ? nil : $0 }

        var videoId = items.first(where: { $0.name.lowercased() == "v" })?.value.flatMap { $0.isEmpty ? nil : $0 }
        let pathParts = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
        if videoId == nil {
            if isYoutuBeHost, let first = pathParts.first, first.lowercased() != "playlist" {
                videoId = first
            } else if isYouTubeHost, pathParts.count >= 2,
                      ["shorts", "live", "embed", "v"].contains(pathParts[0].lowercased()) {
                videoId = pathParts[1]
            }
        }

        let lowerPath = components.path.lowercased()
        let isExplicit = listId != nil && (lowerPath.contains("/playlist") || videoId == nil)
        return LinkAnalysis(
            trimmed: trimmed,
            normalizedURL: parseCandidate,
            listId: listId,
            videoId: videoId,
            isExplicitPlaylist: isExplicit
        )
    }

    private var effectiveImportAsPlaylist: Bool {
        let info = linkAnalysis
        if info.isExplicitPlaylist { return true }
        if info.hasBothVideoAndList { return linkAsPlaylist }
        return false
    }

    private var gridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 265, maximum: 340), spacing: 18)]
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 0) {
                        heroHeader
                            .zIndex(2)

                        ClippedScaleDisclosure(
                            isExpanded: store.inlineLinkBarExpanded,
                            topSpacing: 18,
                            animateChanges: isInteractive,
                            estimatedHeight: 84
                        ) {
                            inlineLinkInputCard
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .zIndex(1)
                    }

                    if case .error(let errMsg) = store.connectionState {
                        HStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("本地引擎异常")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Text(errMsg)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button("重试启动") {
                                store.restartBackend()
                            }
                            .buttonStyle(.glassProminent)
                            .tint(.red)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.red.opacity(colorScheme == .dark ? 0.16 : 0.08))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(Color.red.opacity(0.30), lineWidth: 1)
                                )
                        )
                    }

                    controlsRow

                    if store.libraryTab != .trash {
                        searchBar
                    }

                    contentArea
                }
                .padding(.horizontal, 28)
                .padding(.top, 22)
                .padding(.bottom, 48)
                .frame(maxWidth: 1240, alignment: .leading)
                .frame(maxWidth: .infinity)
                .background(
                    OverlayScrollerEnforcer()
                        .frame(width: 0, height: 0)
                )
            }
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named("libraryHomeSpace"))
            } action: { rect in
                if rect.width > 1 && rect.height > 1 {
                    geometryTracker.libraryViewportRect = rect
                }
            }
            .onChange(of: store.libraryScrollRevealRequest?.id) { _, _ in
                guard let req = store.libraryScrollRevealRequest else { return }
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    scrollProxy.scrollTo("hero-card-\(req.projectId)", anchor: .center)
                }
            }
        }
        .background(ThemePalette.canvas(for: colorScheme))
        .onChange(of: store.inlineLinkBarExpanded) { _, expanded in
            if expanded {
                scheduleLinkFieldFocus()
            } else {
                linkFocusTask?.cancel()
                linkFocusTask = nil
                linkValidationError = nil
            }
        }
        .onChange(of: store.linkFocusRequestID) { _, _ in
            scheduleLinkFieldFocus()
        }
        .onChange(of: isInteractive) { _, interactive in
            if interactive {
                if store.inlineLinkBarExpanded {
                    scheduleLinkFieldFocus()
                }
            } else {
                linkFocusTask?.cancel()
                linkFocusTask = nil
                linkFieldFocused = false
                searchFieldFocused = false
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
        }
        .onChange(of: linkURLText) { _, _ in
            linkValidationError = nil
            // Default to playlist mode whenever a new playlist-capable URL is entered or cleared.
            let info = linkAnalysis
            if info.trimmed.isEmpty || info.isExplicitPlaylist || info.hasBothVideoAndList {
                linkAsPlaylist = true
            }
        }
        // Keep both LibraryHomeView alerts on dedicated sibling anchors using modern SwiftUI `.alert`
        // so they never shadow each other or get swallowed by ancestor alerts on macOS 26.
        .background {
            ZStack {
                Color.clear
                    .allowsHitTesting(false)
                    .alert(
                        "重命名项目",
                        isPresented: Binding(
                            get: { renamingProject != nil },
                            set: { if !$0 { renamingProject = nil } }
                        ),
                        presenting: renamingProject
                    ) { project in
                        TextField("项目名称", text: $renameText)
                        Button("取消", role: .cancel) { renamingProject = nil }
                        Button("保存") {
                            let targetName = renameText
                            renamingProject = nil
                            Task { await store.renameProject(project, to: targetName) }
                        }
                    }

                Color.clear
                    .allowsHitTesting(false)
                    .alert(
                        activeAlert?.title ?? "",
                        isPresented: Binding(
                            get: { activeAlert != nil },
                            set: { if !$0 { activeAlert = nil } }
                        ),
                        presenting: activeAlert
                    ) { alertState in
                        switch alertState {
                        case .emptyTrash:
                            Button("清空全部", role: .destructive) {
                                Task { await store.emptyTrash() }
                            }
                            Button("取消", role: .cancel) {}
                        case .deleteProjectForever(let project):
                            Button("彻底删除", role: .destructive) {
                                Task { await store.deleteProjectForever(project) }
                            }
                            Button("取消", role: .cancel) {}
                        case .trashRunningProject(let project):
                            Button("终止并移入回收站", role: .destructive) {
                                Task { await store.trashProject(project, terminate: true) }
                            }
                            Button("取消", role: .cancel) {}
                        case .deletePlaylist(let summary):
                            Button("永久删除全部文件", role: .destructive) {
                                Task { await store.deletePlaylistBatch(summary.id) }
                            }
                            Button("取消", role: .cancel) {}
                        case .runPlaylistStage(let pending):
                            Button(pending.confirmLabel) {
                                Task {
                                    await store.runPlaylistStage(batchId: pending.batchId, stage: pending.stage, aiAuthorized: true)
                                }
                            }
                            Button("取消", role: .cancel) {}
                        }
                    } message: { alertState in
                        switch alertState {
                        case .emptyTrash:
                            Text("将永久删除回收站中的全部 \(store.trashedProjects.count) 个项目及本地媒体文件，此操作不可撤销。")
                        case .deleteProjectForever(let project):
                            Text("将永久删除「\(project.title)」及其本地视频、字幕和缓存文件，此操作不可撤销。")
                        case .trashRunningProject(let project):
                            Text("项目「\(project.title)」仍有后台任务运行中。确认将先终止运行中的任务，再把项目移入回收站。")
                        case .deletePlaylist(let summary):
                            Text("将永久删除「\(summary.title)」及其全部 \(summary.itemCount) 集本地视频、字幕和缓存记录，此操作不可恢复。")
                        case .runPlaylistStage(let pending):
                            Text(pending.message)
                        }
                    }
            }
        }
    }

    // MARK: - 1. Hero Header

    private var heroHeader: some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(ThemePalette.accent)
                        .frame(width: 14, height: 3)
                    Text("字幕工厂")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ThemePalette.accent)
                }

                Text("你的项目")
                    .font(.system(size: 30, weight: .bold))
                    .tracking(-0.5)

                Text("导入本地音视频或贴入链接，在原生工作台完成语音转写、AI 校对、双语精修与成片导出。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 16)

            HStack(spacing: 10) {
                Button {
                    store.inlineLinkBarExpanded.toggle()
                } label: {
                    Label(store.inlineLinkBarExpanded ? "收起链接" : "添加链接", systemImage: store.inlineLinkBarExpanded ? "chevron.up" : "link")
                        .font(.system(size: 13, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.glass)
                .tint(nil)
                .animation(.spring(response: 0.28, dampingFraction: 0.84), value: store.inlineLinkBarExpanded)

                Button {
                    store.pickAndImportLocalFile()
                } label: {
                    Label("导入音视频", systemImage: "plus")
                        .font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(.glassProminent)
                .tint(ThemePalette.accent)
                .help("导入本地视频或音频（MP4 / MKV / MOV / WebM / AVI / MP3 / WAV / M4A / AAC / FLAC）")
            }
        }
    }

    // MARK: - 2. Inline Link Input Card (No Modal Sheet)

    private var inlineLinkInputCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "link")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(ThemePalette.accent)

                TextField("粘贴视频或 YouTube 播放列表链接，回车直接导入…", text: $linkURLText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .focused($linkFieldFocused)
                    .onSubmit {
                        submitInlineLink()
                    }

                if effectiveImportAsPlaylist {
                    Text("播放列表")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(ThemePalette.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(ThemePalette.accent.opacity(0.11), in: Capsule())
                }

                if linkAnalysis.hasBothVideoAndList {
                    Picker("导入模式", selection: $linkAsPlaylist) {
                        Text("单集").tag(false)
                        Text("整套列表").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }

                if linkURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        if let clip = NSPasteboard.general.string(forType: .string) {
                            linkURLText = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    } label: {
                        Text("粘贴")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                } else {
                    Button {
                        linkURLText = ""
                        linkTitleText = ""
                        linkValidationError = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空链接")
                }

                Button {
                    submitInlineLink()
                } label: {
                    Text(isSubmittingLink ? "导入中…" : "开始导入")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .buttonStyle(.glassProminent)
                .tint(ThemePalette.accent)
                .disabled(linkAnalysis.trimmed.isEmpty || isSubmittingLink)
            }

            if let err = linkValidationError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11.5))
                    Text(err)
                        .font(.caption)
                }
                .foregroundStyle(.red)
                .padding(.leading, 23)
            }

            if !effectiveImportAsPlaylist {
                HStack(spacing: 12) {
                    if !linkAnalysis.trimmed.isEmpty {
                        HStack(spacing: 8) {
                            Text("自定义名称")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("可选，留空自动使用原视频标题", text: $linkTitleText)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12.5))
                                .onSubmit {
                                    submitInlineLink()
                                }
                        }
                    } else {
                        Text("粘贴单集视频链接回车即可快速导入")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    Toggle("导入后自动生成字幕", isOn: $store.autoTranscribeOnLinkImport)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .font(.caption)
                        .fixedSize()
                }
                .padding(.leading, 23)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .layeredCard(cornerRadius: 16)
        .task {
            scheduleLinkFieldFocus()
        }
    }

    private func scheduleLinkFieldFocus() {
        linkFocusTask?.cancel()
        guard isInteractive && store.inlineLinkBarExpanded else { return }
        linkFocusTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, isInteractive, store.inlineLinkBarExpanded else { return }
            linkFieldFocused = true
            // Second pass after spring/hero transition settles in case AppKit responder was still transferring.
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled,
                  isInteractive,
                  store.inlineLinkBarExpanded,
                  !linkFieldFocused,
                  !(NSApp.keyWindow?.firstResponder is NSTextView) else { return }
            linkFieldFocused = true
        }
    }

    private func submitInlineLink() {
        let info = linkAnalysis
        guard !info.trimmed.isEmpty, !isSubmittingLink else { return }

        guard BackendStore.isValidHTTPURL(info.normalizedURL) else {
            linkValidationError = "请输入有效的 http:// 或 https:// 视频链接（例如 https://www.youtube.com/watch?v=...）"
            return
        }
        linkValidationError = nil

        isSubmittingLink = true
        let importPlaylist = effectiveImportAsPlaylist
        let finalURL: String
        if importPlaylist, let listId = info.listId {
            finalURL = info.isExplicitPlaylist ? info.normalizedURL : "https://www.youtube.com/playlist?list=\(listId)"
        } else if !importPlaylist, info.hasBothVideoAndList, var components = URLComponents(string: info.normalizedURL) {
            components.queryItems = components.queryItems?.filter {
                let lower = $0.name.lowercased()
                return lower != "list" && lower != "index"
            }
            finalURL = components.string ?? info.normalizedURL
        } else {
            finalURL = info.normalizedURL
        }
        let title = linkTitleText

        Task {
            let ok: Bool
            if importPlaylist {
                ok = await store.createPlaylistFromLink(finalURL)
            } else {
                ok = await store.createFromLink(urlString: finalURL, title: title)
            }
            isSubmittingLink = false
            if ok {
                linkURLText = ""
                linkTitleText = ""
                linkValidationError = nil
                store.inlineLinkBarExpanded = false
            }
        }
    }

    // MARK: - 3. Controls Row

    private var controlsRow: some View {
        HStack(spacing: 12) {
            Picker("列表", selection: $store.libraryTab) {
                Text("全部 (\(store.totalActiveProjectsCount))")
                    .tag(LibraryTabMode.projects)
                Text("播放列表 (\(store.playlistBatches.count))")
                    .tag(LibraryTabMode.playlists)
                Text("回收站 (\(store.trashedProjects.count))")
                    .tag(LibraryTabMode.trash)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Spacer()

            if store.libraryTab == .trash {
                if !store.trashedProjects.isEmpty {
                    Button(role: .destructive) {
                        activeAlert = .emptyTrash
                    } label: {
                        Label("清空回收站", systemImage: "trash.slash")
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                }
            } else {
                HStack(spacing: 10) {
                    Picker("视图", selection: $store.compactListMode) {
                        Image(systemName: "square.grid.2x2")
                            .accessibilityLabel("卡片网格视图")
                            .help("卡片网格视图")
                            .tag(false)
                        Image(systemName: "list.bullet")
                            .accessibilityLabel("紧凑列表视图")
                            .help("紧凑列表视图")
                            .tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()

                    if store.libraryTab == .projects {
                        Picker("排序", selection: $store.librarySort) {
                            ForEach(LibrarySortOption.allCases) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
        }
    }

    // MARK: - 4. Full-Width Search Bar

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)

            TextField(
                store.libraryTab == .playlists ? "搜索播放列表或课程分集…" : "搜索项目标题、播放列表、语言或分组…",
                text: $store.searchQuery
            )
            .textFieldStyle(.plain)
            .font(.system(size: 13.5))
            .focused($searchFieldFocused)

            if !store.searchQuery.isEmpty {
                Button {
                    store.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .layeredCard(cornerRadius: 14)
    }

    // MARK: - 5. Content Area (Playlists + Grouped Projects / Trash)

    @ViewBuilder
    private var contentArea: some View {
        switch store.libraryTab {
        case .trash:
            trashArea
        case .playlists:
            if store.derivedFilteredPlaylists.isEmpty {
                emptyPlaylistsView
            } else {
                playlistBatchesSection(alwaysExpanded: true)
            }
        case .projects:
            let hasPlaylists = !store.derivedFilteredPlaylists.isEmpty
            let hasProjects = !store.derivedGroupedSections.isEmpty
            if !hasPlaylists && !hasProjects {
                emptyProjectsView
            } else {
                VStack(alignment: .leading, spacing: 22) {
                    if hasPlaylists {
                        playlistBatchesSection(
                            alwaysExpanded: !store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }

                    ForEach(store.derivedGroupedSections) { section in
                        let isCollapsed = store.collapsedGroups.contains(section.key)
                        let estimatedGroupH: CGFloat = store.compactListMode
                            ? CGFloat(max(section.projects.count, 1)) * 74
                            : CGFloat(max((section.projects.count + 3) / 4, 1)) * 238

                        VStack(alignment: .leading, spacing: 0) {
                            Button {
                                if isCollapsed {
                                    store.collapsedGroups.remove(section.key)
                                } else {
                                    store.collapsedGroups.insert(section.key)
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                                        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: isCollapsed)

                                    Text(section.title)
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(.primary)

                                    Text("\(section.projects.count)")
                                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                        .contentTransition(.numericText())
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(ThemePalette.surfaceInset(for: colorScheme), in: Capsule())

                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .zIndex(2)

                            ClippedScaleDisclosure(
                                isExpanded: !isCollapsed,
                                topSpacing: 12,
                                animateChanges: isInteractive,
                                estimatedHeight: estimatedGroupH
                            ) {
                                Group {
                                    if store.compactListMode {
                                        LazyVStack(spacing: 10) {
                                            ForEach(section.projects) { project in
                                                ProjectListRowView(
                                                    project: project,
                                                    activeTask: store.activeTask(for: project.id),
                                                    thumbnailURL: store.thumbnailURL(for: project),
                                                    onOpen: { store.openProject(project) },
                                                    onPauseResumeTask: { task in
                                                        Task {
                                                            if task.isPaused {
                                                                await store.resumeTask(task.id)
                                                            } else {
                                                                await store.pauseTask(task.id)
                                                            }
                                                        }
                                                    },
                                                    onCancelTask: { task in
                                                        Task { await store.cancelTask(task.id) }
                                                    },
                                                    onRename: {
                                                        renameText = project.title
                                                        renamingProject = project
                                                    },
                                                    onTrash: {
                                                        if store.activeTask(for: project.id) != nil {
                                                            activeAlert = .trashRunningProject(project)
                                                        } else {
                                                            Task { await store.trashProject(project) }
                                                        }
                                                    }
                                                )
                                                .id("hero-card-\(project.id)")
                                            }
                                        }
                                    } else {
                                        LazyVGrid(columns: gridColumns, spacing: 18) {
                                            ForEach(section.projects) { project in
                                                ProjectCardView(
                                                    project: project,
                                                    activeTask: store.activeTask(for: project.id),
                                                    thumbnailURL: store.thumbnailURL(for: project),
                                                    onOpen: { store.openProject(project) },
                                                    onPauseResumeTask: { task in
                                                        Task {
                                                            if task.isPaused {
                                                                await store.resumeTask(task.id)
                                                            } else {
                                                                await store.pauseTask(task.id)
                                                            }
                                                        }
                                                    },
                                                    onCancelTask: { task in
                                                        Task { await store.cancelTask(task.id) }
                                                    },
                                                    onRename: {
                                                        renameText = project.title
                                                        renamingProject = project
                                                    },
                                                    onTrash: {
                                                        if store.activeTask(for: project.id) != nil {
                                                            activeAlert = .trashRunningProject(project)
                                                        } else {
                                                            Task { await store.trashProject(project) }
                                                        }
                                                    }
                                                )
                                                .id("hero-card-\(project.id)")
                                            }
                                        }
                                    }
                                }
                            }
                            .zIndex(1)
                        }
                    }
                }
            }
        }
    }

    private func playlistBatchesSection(alwaysExpanded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.stack.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(ThemePalette.accent)
                Text("播放列表合集")
                    .font(.system(size: 13.5, weight: .semibold))
                Text("\(store.derivedFilteredPlaylists.count)")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(ThemePalette.surfaceInset(for: colorScheme), in: Capsule())
                Spacer()
            }

            ForEach(store.derivedFilteredPlaylists) { entry in
                let detail = entry.detail
                let items = entry.items
                let defaultExpanded = alwaysExpanded
                    || store.expandedPlaylistIds.contains(detail.batch.id)
                    || detail.batch.isActive
                let isExpanded = defaultExpanded && !store.collapsedPlaylistIds.contains(detail.batch.id)

                PlaylistBatchCardView(
                    detail: detail,
                    items: items,
                    isExpanded: isExpanded,
                    animateExpandChanges: isInteractive,
                    compactListMode: store.compactListMode,
                    gridColumns: gridColumns,
                    onToggleExpand: {
                        if isExpanded {
                            store.expandedPlaylistIds.remove(detail.batch.id)
                            store.collapsedPlaylistIds.insert(detail.batch.id)
                        } else {
                            store.collapsedPlaylistIds.remove(detail.batch.id)
                            store.expandedPlaylistIds.insert(detail.batch.id)
                        }
                    },
                    onOpenEpisode: { project in
                        store.openProject(project)
                    },
                    onPauseResume: {
                        Task {
                            if detail.batch.isPaused {
                                await store.resumePlaylistBatch(detail.batch.id)
                            } else {
                                await store.pausePlaylistBatch(detail.batch.id)
                            }
                        }
                    },
                    onRetryFailed: {
                        Task { await store.retryPlaylistBatch(detail.batch.id) }
                    },
                    onRetryItem: { item in
                        Task { await store.retryPlaylistItem(batchId: detail.batch.id, itemId: item.id) }
                    },
                    onSync: {
                        Task { await store.syncPlaylistBatch(detail.batch.id) }
                    },
                    onRunStage: { stage in
                        if stage == "transcribe" {
                            Task { await store.runPlaylistStage(batchId: detail.batch.id, stage: stage) }
                        } else {
                            let label = stage == "clean" ? "AI 整理" : "AI 翻译"
                            activeAlert = .runPlaylistStage(
                                PlaylistConfirmedAction(
                                    title: "确认批量\(label)",
                                    message: "将把该播放列表中符合条件的剧集字幕发送到当前 \(label) 服务，可能产生服务费用。",
                                    confirmLabel: "确认并开始",
                                    batchId: detail.batch.id,
                                    stage: stage
                                )
                            )
                        }
                    },
                    onDelete: {
                        activeAlert = .deletePlaylist(detail.batch)
                    }
                )
            }
        }
    }

    @ViewBuilder
    private var trashArea: some View {
        if store.derivedTrashProjects.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "trash")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.secondary)
                Text("回收站为空")
                    .font(.headline)
                Text("移入回收站的项目会暂存于此，可随时恢复或彻底清除。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 64)
            .layeredCard(cornerRadius: 18)
        } else {
            LazyVStack(spacing: 10) {
                ForEach(store.derivedTrashProjects) { project in
                    HStack(spacing: 14) {
                        ProjectThumbnailView(primaryURL: store.thumbnailURL(for: project))
                            .frame(width: 78, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                        VStack(alignment: .leading, spacing: 3) {
                            Text(project.title)
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(1)
                            Text("\(LanguageOption.label(for: project.language)) · \(project.readinessLabel)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Button {
                            Task { await store.restoreProject(project) }
                        } label: {
                            Label("恢复", systemImage: "arrow.uturn.backward")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .buttonStyle(.glass)
                        .tint(nil)

                        Button(role: .destructive) {
                            activeAlert = .deleteProjectForever(project)
                        } label: {
                            Label("彻底删除", systemImage: "trash")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .buttonStyle(.glass)
                        .tint(nil)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .layeredCard(cornerRadius: 14)
                }
            }
        }
    }

    private var emptyPlaylistsView: some View {
        VStack(spacing: 14) {
            Image(systemName: "rectangle.stack")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(.secondary)

            Text(store.searchQuery.isEmpty ? "暂无播放列表" : "没有找到匹配「\(store.searchQuery)」的播放列表")
                .font(.headline)

            Text("点击上方「添加链接」，贴入 YouTube 播放列表链接即可批量导入全部课程。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Button {
                store.inlineLinkBarExpanded = true
            } label: {
                Label("添加播放列表链接", systemImage: "link")
            }
            .buttonStyle(.glassProminent)
            .tint(ThemePalette.accent)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
        .layeredCard(cornerRadius: 18)
    }

    private var emptyProjectsView: some View {
        VStack(spacing: 14) {
            Image(systemName: "film.stack")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(.secondary)

            Text(store.searchQuery.isEmpty ? "还没有项目" : "没有找到匹配「\(store.searchQuery)」的项目")
                .font(.headline)

            Text("导入本地音视频或贴入在线视频链接，立即开始本地转写与精修。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button {
                    store.inlineLinkBarExpanded = true
                } label: {
                    Label("添加链接", systemImage: "link")
                }
                .buttonStyle(.glass)
                .tint(nil)

                Button {
                    store.pickAndImportLocalFile()
                } label: {
                    Label("导入音视频", systemImage: "plus")
                }
                .buttonStyle(.glassProminent)
                .tint(ThemePalette.accent)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 64)
        .layeredCard(cornerRadius: 18)
    }
}

// MARK: - Playlist Collection Card & Episode Views

private struct PlaylistBatchCardView: View {
    @EnvironmentObject private var store: BackendStore
    @Environment(\.colorScheme) private var colorScheme

    let detail: PlaylistBatchDetail
    let items: [PlaylistBatchItem]
    let isExpanded: Bool
    let animateExpandChanges: Bool
    let compactListMode: Bool
    let gridColumns: [GridItem]
    let onToggleExpand: () -> Void
    let onOpenEpisode: (Project) -> Void
    let onPauseResume: () -> Void
    let onRetryFailed: () -> Void
    let onRetryItem: (PlaylistBatchItem) -> Void
    let onSync: () -> Void
    let onRunStage: (String) -> Void
    let onDelete: () -> Void

    private var retryableCount: Int {
        detail.items.filter(\.isRetryable).count
    }

    var body: some View {
        let coverURLs = store.playlistCoverURLs(for: detail)
        let estimatedListH: CGFloat = compactListMode
            ? CGFloat(max(items.count, 1)) * 72
            : CGFloat(max((items.count + 3) / 4, 1)) * 246

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                HStack(spacing: 14) {
                    ZStack(alignment: .bottomTrailing) {
                        ProjectThumbnailView(primaryURL: coverURLs.primary, fallbackURL: coverURLs.fallback)
                            .frame(width: 128, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                        Text("\(detail.batch.itemCount) 集")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(.black.opacity(0.68), in: Capsule())
                            .padding(6)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(detail.batch.title)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Text("播放列表")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(ThemePalette.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2.5)
                                .background(ThemePalette.accent.opacity(0.11), in: Capsule())
                        }

                        HStack(spacing: 6) {
                            Text(detail.batch.channel ?? "YouTube")
                            Text("·")
                            Text("已完成 \(detail.batch.completedCount)/\(detail.batch.itemCount) 集")
                            if detail.batch.failedCount > 0 {
                                Text("· \(detail.batch.failedCount) 集需处理")
                                    .foregroundStyle(.orange)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                        let accuratePct = detail.batch.accurateProgressPercent
                        HStack(spacing: 8) {
                            ProgressView(value: Double(accuratePct), total: 100)
                                .progressViewStyle(.linear)
                                .frame(maxWidth: 260)
                            Text("\(accuratePct)%")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: onToggleExpand)

                Spacer(minLength: 12)

                HStack(spacing: 8) {
                    if detail.batch.isPaused || detail.batch.isActive {
                        Button(detail.batch.isPaused ? "继续" : "暂停", action: onPauseResume)
                            .buttonStyle(.glass)
                            .tint(nil)
                    }

                    if retryableCount > 0 {
                        Button("重试 \(retryableCount) 项", action: onRetryFailed)
                            .buttonStyle(.glass)
                            .tint(nil)
                    }

                    Menu {
                        Button("同步播放列表", action: onSync)
                        Divider()
                        Button("批量转写") { onRunStage("transcribe") }
                        Button("批量 AI 整理…") { onRunStage("clean") }
                        Button("批量 AI 翻译…") { onRunStage("translate") }
                        Divider()
                        Button("删除播放列表…", role: .destructive, action: onDelete)
                    } label: {
                        Image(systemName: "ellipsis")
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                    .accessibilityLabel("播放列表更多操作")
                    .help("播放列表操作")

                    Button(action: onToggleExpand) {
                        HStack(spacing: 5) {
                            Text(isExpanded ? "收起" : "展开 \(items.count) 集")
                                .font(.system(size: 12, weight: .medium))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10.5, weight: .semibold))
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(ThemePalette.surfaceInset(for: colorScheme), in: Capsule())
                        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: isExpanded)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
            .layeredCard(cornerRadius: 16)
            .zIndex(2)

            ClippedScaleDisclosure(
                isExpanded: isExpanded,
                topSpacing: 14,
                animateChanges: animateExpandChanges,
                estimatedHeight: estimatedListH
            ) {
                Group {
                    if compactListMode {
                        LazyVStack(spacing: 8) {
                            ForEach(items) { item in
                                PlaylistEpisodeRowView(
                                    item: item,
                                    urls: store.playlistItemThumbnailURLs(for: item),
                                    onOpen: {
                                        if let proj = item.project {
                                            onOpenEpisode(proj)
                                        }
                                    },
                                    onRetry: { onRetryItem(item) }
                                )
                                .id("hero-card-\(item.project?.id ?? item.id)")
                            }
                        }
                        .padding(.leading, 12)
                    } else {
                        LazyVGrid(columns: gridColumns, spacing: 14) {
                            ForEach(items) { item in
                                PlaylistEpisodeCardView(
                                    item: item,
                                    urls: store.playlistItemThumbnailURLs(for: item),
                                    onOpen: {
                                        if let proj = item.project {
                                            onOpenEpisode(proj)
                                        }
                                    },
                                    onRetry: { onRetryItem(item) }
                                )
                                .id("hero-card-\(item.project?.id ?? item.id)")
                            }
                        }
                        .padding(.leading, 12)
                    }
                }
            }
            .zIndex(1)
        }
    }
}

private struct PlaylistEpisodeCardView: View {
    @EnvironmentObject private var store: BackendStore
    @Environment(\.heroGeometryTracker) private var geometryTracker

    let item: PlaylistBatchItem
    let urls: (primary: URL?, fallback: URL?)
    let onOpen: () -> Void
    let onRetry: () -> Void

    @State private var isHovered = false
    @State private var trackerToken = UUID()

    private var isHiddenForHero: Bool {
        guard let pid = item.project?.id else { return false }
        return store.heroHiddenProjectId == pid
    }

    private var badgeText: String {
        if let proj = item.project, proj.segmentsCount > 0 {
            return "\(proj.segmentsCount) 条字幕"
        }
        return item.statusLabel
    }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 0) {
                    Color.clear
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .overlay {
                            ProjectThumbnailView(
                                primaryURL: urls.primary,
                                fallbackURL: urls.fallback,
                                trackingProjectId: item.project?.id
                            )
                            .scaleEffect(isHovered ? 1.028 : 1.0)
                            .animation(ThemePalette.Spring.smooth, value: isHovered)
                        }
                    .overlay(alignment: .topLeading) {
                        Text("#\(item.position)")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.64), in: Capsule())
                            .padding(10)
                            .opacity(isHiddenForHero ? 0 : 1)
                            .animation(.easeOut(duration: 0.14), value: isHiddenForHero)
                    }
                    .overlay(alignment: .topTrailing) {
                        Text(badgeText)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                item.isRetryable ? Color.orange.opacity(0.86) : Color.black.opacity(0.62),
                                in: Capsule()
                            )
                            .padding(10)
                            .opacity(isHiddenForHero ? 0 : 1)
                            .animation(.easeOut(duration: 0.14), value: isHiddenForHero)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if let duration = item.duration, duration > 0 {
                            Text(formatTimestamp(duration))
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(.black.opacity(0.70), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .padding(8)
                                .opacity(isHiddenForHero ? 0 : 1)
                                .animation(.easeOut(duration: 0.14), value: isHiddenForHero)
                        }
                    }
                    .overlay(alignment: .center) {
                        if isHovered && item.project != nil {
                            Image(systemName: "play.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(.black.opacity(0.48), in: Circle())
                                .overlay(
                                    Circle()
                                        .strokeBorder(.white.opacity(0.28), lineWidth: 0.5)
                                )
                                .transition(.scale(scale: 0.82).combined(with: .opacity))
                        }
                    }
                    .clipShape(
                        UnevenRoundedRectangle(
                            topLeadingRadius: 16,
                            bottomLeadingRadius: 0,
                            bottomTrailingRadius: 0,
                            topTrailingRadius: 16,
                            style: .continuous
                        )
                    )

                VStack(alignment: .leading, spacing: 6) {
                    Text(item.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 6) {
                        if let err = item.error, !err.isEmpty {
                            Text(err)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        } else if let proj = item.project {
                            Text("\(LanguageOption.label(for: proj.language)) · \(proj.videoAvailable ? "已缓存" : item.statusLabel)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(item.statusLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        if item.isRetryable {
                            Button("重试", action: onRetry)
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.small)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .interactiveLayeredCard(cornerRadius: 16, isHovered: isHovered)
        }
        .buttonStyle(TactilePressButtonStyle())
        .disabled(item.project == nil)
        .onHover { hovering in
            isHovered = hovering
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("libraryHomeSpace"))
        } action: { cardRect in
            if let pid = item.project?.id, cardRect.width > 1 && cardRect.height > 1 {
                let coverRect = CGRect(
                    x: cardRect.minX,
                    y: cardRect.minY,
                    width: cardRect.width,
                    height: cardRect.width * (9.0 / 16.0)
                )
                geometryTracker.setCover(
                    CoverGeometrySnapshot(rect: coverRect, topRadius: 16, bottomRadius: 0),
                    for: pid,
                    token: trackerToken
                )
            }
        }
        .onDisappear {
            if let pid = item.project?.id {
                geometryTracker.clearCover(for: pid, token: trackerToken)
            }
        }
    }
}

private struct PlaylistEpisodeRowView: View {
    let item: PlaylistBatchItem
    let urls: (primary: URL?, fallback: URL?)
    let onOpen: () -> Void
    let onRetry: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.heroGeometryTracker) private var geometryTracker
    @State private var isHovered = false
    @State private var trackerToken = UUID()

    private let stages: [(key: String, label: String)] = [
        ("download", "下载"),
        ("extract_audio", "音频"),
        ("transcribe", "转写"),
        ("clean", "整理"),
        ("translate", "翻译")
    ]

    var body: some View {
        HStack(spacing: 12) {
            Text("\(item.position)")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .trailing)

            ProjectThumbnailView(
                primaryURL: urls.primary,
                fallbackURL: urls.fallback,
                trackingProjectId: item.project?.id
            )
            .frame(width: 82, height: 46)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    if let segs = item.project?.segmentsCount, segs > 0 {
                        Text("\(segs) 条字幕")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(ThemePalette.accent)
                    } else {
                        Text(item.statusLabel)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    ForEach(stages, id: \.key) { stage in
                        let st = item.stageInfo(for: stage.key)?.status ?? "skipped"
                        if st != "skipped" {
                            Text(stage.label)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(stageForeground(for: st))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(stageBackground(for: st), in: Capsule())
                        }
                    }
                }
            }

            Spacer(minLength: 8)

            if item.isRetryable {
                Button("重试", action: onRetry)
                    .buttonStyle(.glass)
                    .tint(nil)
            }

            if item.project != nil {
                Button("打开", action: onOpen)
                    .buttonStyle(.glass)
                    .tint(nil)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .interactiveLayeredCard(cornerRadius: 14, isHovered: isHovered)
        .onTapGesture {
            if item.project != nil { onOpen() }
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("libraryHomeSpace"))
        } action: { rowRect in
            if let pid = item.project?.id, rowRect.width > 1 && rowRect.height > 1 {
                // Row layout: leading padding 12 + index width 24 + spacing 12 = 48pt, thumbnail 82x46 centered vertically.
                let coverRect = CGRect(
                    x: rowRect.minX + 48,
                    y: rowRect.midY - 23,
                    width: 82,
                    height: 46
                )
                geometryTracker.setCover(
                    CoverGeometrySnapshot(rect: coverRect, topRadius: 8, bottomRadius: 8),
                    for: pid,
                    token: trackerToken
                )
            }
        }
        .onDisappear {
            if let pid = item.project?.id {
                geometryTracker.clearCover(for: pid, token: trackerToken)
            }
        }
    }

    private func stageForeground(for status: String) -> Color {
        switch status {
        case "success": return ThemePalette.accent
        case "failed": return .orange
        case "running": return ThemePalette.accent
        default: return .secondary
        }
    }

    private func stageBackground(for status: String) -> Color {
        switch status {
        case "success", "running": return ThemePalette.accent.opacity(0.11)
        case "failed": return Color.orange.opacity(0.14)
        default: return ThemePalette.surfaceInset(for: colorScheme)
        }
    }
}

// MARK: - Standalone Project Card & Row Views

private func projectStatusBadge(for project: Project, activeTask: TaskStatus?) -> (label: String, isActive: Bool, isPaused: Bool, isFailed: Bool) {
    if let task = activeTask {
        let pct = Int(min(max(task.progress, 0), 100).rounded())
        if task.isPaused {
            return ("已暂停 \(pct)%", true, true, false)
        }
        let verb: String
        if task.type == "download" || task.type == "materialize_video" || task.type == "switch_media_mode" || task.step == "downloading" || task.step == "download" {
            verb = "下载中"
        } else if task.type == "transcode_video" {
            verb = "转码中"
        } else if task.type == "render" {
            verb = "导出中"
        } else if task.type == "clean" {
            verb = "整理中"
        } else if task.type == "translate" {
            verb = "翻译中"
        } else if task.step == "extracting_audio" || task.step == "extract_audio" {
            verb = "提取音频"
        } else {
            verb = "转写中"
        }
        return ("\(verb) \(pct)%", true, false, false)
    }
    if project.segmentsCount == 0 && project.latestTaskStatus == "failed" {
        return ("需处理", false, false, true)
    }
    return (project.readinessLabel, false, false, false)
}

private struct ProjectCardView: View {
    @EnvironmentObject private var store: BackendStore
    @Environment(\.heroGeometryTracker) private var geometryTracker

    let project: Project
    var activeTask: TaskStatus? = nil
    let thumbnailURL: URL?
    let onOpen: () -> Void
    var onPauseResumeTask: ((TaskStatus) -> Void)? = nil
    var onCancelTask: ((TaskStatus) -> Void)? = nil
    let onRename: () -> Void
    let onTrash: () -> Void

    @State private var isHovered = false
    @State private var trackerToken = UUID()

    private var isHiddenForHero: Bool {
        store.heroHiddenProjectId == project.id
    }

    var body: some View {
        let badge = projectStatusBadge(for: project, activeTask: activeTask)

        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay {
                        ProjectThumbnailView(primaryURL: thumbnailURL, trackingProjectId: project.id)
                            .scaleEffect(isHovered ? 1.028 : 1.0)
                            .animation(ThemePalette.Spring.smooth, value: isHovered)
                    }
                    .overlay(alignment: .topTrailing) {
                        Text(badge.label)
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(
                                badge.isPaused
                                    ? Color.orange.opacity(0.92)
                                    : (badge.isActive
                                        ? ThemePalette.accent.opacity(0.92)
                                        : (badge.isFailed ? Color.orange.opacity(0.88) : Color.black.opacity(0.62))),
                                in: Capsule()
                            )
                            .padding(10)
                            .opacity(isHiddenForHero ? 0 : 1)
                            .animation(.easeOut(duration: 0.14), value: isHiddenForHero)
                    }
                    .overlay(alignment: .bottomLeading) {
                        if let task = activeTask {
                            GeometryReader { barGeo in
                                ZStack(alignment: .leading) {
                                    Rectangle().fill(.black.opacity(0.42))
                                    Rectangle()
                                        .fill(task.isPaused ? Color.orange : ThemePalette.accent)
                                        .frame(width: barGeo.size.width * CGFloat(min(max(task.progress, 0), 100) / 100.0))
                                        .animation(.easeOut(duration: 0.2), value: task.progress)
                                }
                            }
                            .frame(height: 3.5)
                            .opacity(isHiddenForHero ? 0 : 1)
                            .animation(.easeOut(duration: 0.14), value: isHiddenForHero)
                        }
                    }
                    .overlay(alignment: .center) {
                        if isHovered {
                            Image(systemName: "play.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(.black.opacity(0.48), in: Circle())
                                .overlay(
                                    Circle()
                                        .strokeBorder(.white.opacity(0.28), lineWidth: 0.5)
                                )
                                .transition(.scale(scale: 0.82).combined(with: .opacity))
                        }
                    }
                    .clipShape(
                        UnevenRoundedRectangle(
                            topLeadingRadius: 16,
                            bottomLeadingRadius: 0,
                            bottomTrailingRadius: 0,
                            topTrailingRadius: 16,
                            style: .continuous
                        )
                    )

                VStack(alignment: .leading, spacing: 5) {
                    Text(project.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        if let task = activeTask {
                            Text(task.message.isEmpty ? task.typeTitle : task.message)
                                .font(.caption)
                                .foregroundStyle(task.isPaused ? .orange : ThemePalette.accent)
                                .lineLimit(1)
                            Spacer()
                            if let onPauseResumeTask {
                                Button {
                                    onPauseResumeTask(task)
                                } label: {
                                    Image(systemName: task.isPaused ? "play.fill" : "pause.fill")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .frame(width: 22, height: 22)
                                }
                                .buttonStyle(.glass)
                                .tint(nil)
                                .accessibilityLabel(task.isPaused ? "继续任务" : "暂停任务")
                                .help(task.isPaused ? "继续任务" : "暂停任务")
                            }
                            if let onCancelTask {
                                Button(role: .destructive) {
                                    onCancelTask(task)
                                } label: {
                                    Image(systemName: "stop.fill")
                                        .font(.system(size: 10, weight: .semibold))
                                        .frame(width: 22, height: 22)
                                }
                                .buttonStyle(.glass)
                                .tint(nil)
                                .accessibilityLabel("终止任务")
                                .help("终止任务")
                            }
                        } else {
                            Text(LanguageOption.label(for: project.language))
                            if project.targetLanguage != "none" && !project.targetLanguage.isEmpty {
                                Text("→ \(LanguageOption.label(for: project.targetLanguage))")
                            }
                            Spacer()
                            Text(project.sourceType == "youtube" ? "网络链接" : "本地文件")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .interactiveLayeredCard(cornerRadius: 16, isHovered: isHovered)
        }
        .buttonStyle(TactilePressButtonStyle())
        .onHover { hovering in
            isHovered = hovering
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("libraryHomeSpace"))
        } action: { cardRect in
            if cardRect.width > 1 && cardRect.height > 1 {
                let coverRect = CGRect(
                    x: cardRect.minX,
                    y: cardRect.minY,
                    width: cardRect.width,
                    height: cardRect.width * (9.0 / 16.0)
                )
                geometryTracker.setCover(
                    CoverGeometrySnapshot(rect: coverRect, topRadius: 16, bottomRadius: 0),
                    for: project.id,
                    token: trackerToken
                )
            }
        }
        .onDisappear {
            geometryTracker.clearCover(for: project.id, token: trackerToken)
        }
        .contextMenu {
            Button("打开工作台", action: onOpen)
            if let task = activeTask {
                if let onPauseResumeTask {
                    Button(task.isPaused ? "继续任务" : "暂停任务") { onPauseResumeTask(task) }
                }
                if let onCancelTask {
                    Button("终止任务", role: .destructive) { onCancelTask(task) }
                }
                Divider()
            }
            Button("重命名…", action: onRename)
            Divider()
            Button("移入回收站", role: .destructive, action: onTrash)
        }
    }
}

private struct ProjectListRowView: View {
    @Environment(\.heroGeometryTracker) private var geometryTracker

    let project: Project
    var activeTask: TaskStatus? = nil
    let thumbnailURL: URL?
    let onOpen: () -> Void
    var onPauseResumeTask: ((TaskStatus) -> Void)? = nil
    var onCancelTask: ((TaskStatus) -> Void)? = nil
    let onRename: () -> Void
    let onTrash: () -> Void

    @State private var isHovered = false
    @State private var trackerToken = UUID()

    var body: some View {
        let badge = projectStatusBadge(for: project, activeTask: activeTask)

        HStack(spacing: 14) {
            ProjectThumbnailView(primaryURL: thumbnailURL, trackingProjectId: project.id)
                .frame(width: 82, height: 46)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(project.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                HStack(spacing: 8) {
                    Text(LanguageOption.label(for: project.language))
                    if project.targetLanguage != "none" && !project.targetLanguage.isEmpty {
                        Text("→ \(LanguageOption.label(for: project.targetLanguage))")
                    }
                    Text("·")
                    Text(project.sourceType == "youtube" ? "网络链接" : "本地文件")
                    if let g = project.groupName, !g.isEmpty {
                        Text("· \(g)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 12)

            if let task = activeTask {
                HStack(spacing: 8) {
                    ProgressView(value: min(max(task.progress, 0), 100), total: 100)
                        .progressViewStyle(.linear)
                        .tint(task.isPaused ? .orange : ThemePalette.accent)
                        .frame(width: 72)

                    Text(badge.label)
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(task.isPaused ? .orange : ThemePalette.accent)

                    if let onPauseResumeTask {
                        Button(task.isPaused ? "继续" : "暂停") { onPauseResumeTask(task) }
                            .buttonStyle(.glass)
                            .tint(task.isPaused ? ThemePalette.accent : nil)
                            .controlSize(.small)
                    }
                    if let onCancelTask {
                        Button("终止", role: .destructive) { onCancelTask(task) }
                            .buttonStyle(.glass)
                            .tint(nil)
                            .controlSize(.small)
                    }
                }
            } else {
                Text(badge.label)
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(badge.isFailed ? Color.orange : (project.segmentsCount > 0 ? ThemePalette.accent : .secondary))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        (badge.isFailed ? Color.orange : (project.segmentsCount > 0 ? ThemePalette.accent : Color.gray)).opacity(0.11),
                        in: Capsule()
                    )
            }

            Button("打开", action: onOpen)
                .buttonStyle(.glass)
                .tint(nil)

            Menu {
                Button("重命名…", action: onRename)
                Divider()
                Button("移入回收站", role: .destructive, action: onTrash)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.glass)
            .tint(nil)
            .accessibilityLabel("项目更多操作")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .interactiveLayeredCard(cornerRadius: 14, isHovered: isHovered)
        .onTapGesture(perform: onOpen)
        .onHover { hovering in
            isHovered = hovering
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("libraryHomeSpace"))
        } action: { rowRect in
            if rowRect.width > 1 && rowRect.height > 1 {
                // Row layout: horizontal padding 14, leading thumbnail 82x46 centered vertically.
                let coverRect = CGRect(
                    x: rowRect.minX + 14,
                    y: rowRect.midY - 23,
                    width: 82,
                    height: 46
                )
                geometryTracker.setCover(
                    CoverGeometrySnapshot(rect: coverRect, topRadius: 9, bottomRadius: 9),
                    for: project.id,
                    token: trackerToken
                )
            }
        }
        .onDisappear {
            geometryTracker.clearCover(for: project.id, token: trackerToken)
        }
        .contextMenu {
            Button("打开工作台", action: onOpen)
            if let task = activeTask {
                if let onPauseResumeTask {
                    Button(task.isPaused ? "继续任务" : "暂停任务") { onPauseResumeTask(task) }
                }
                if let onCancelTask {
                    Button("终止任务", role: .destructive) { onCancelTask(task) }
                }
                Divider()
            }
            Button("重命名…", action: onRename)
            Divider()
            Button("移入回收站", role: .destructive, action: onTrash)
        }
    }
}

private struct ProjectThumbnailView: View {
    @EnvironmentObject private var store: BackendStore
    @Environment(\.colorScheme) private var colorScheme

    let primaryURL: URL?
    var fallbackURL: URL? = nil
    var trackingProjectId: String? = nil

    @State private var loadedImage: NSImage?

    private var taskKey: String {
        "\(primaryURL?.absoluteString ?? "")|\(fallbackURL?.absoluteString ?? "")"
    }

    private var isHiddenForHero: Bool {
        guard let pid = trackingProjectId else { return false }
        return store.heroHiddenProjectId == pid
    }

    var body: some View {
        let immediateImage = loadedImage ?? store.cachedThumbnail(primaryURL: primaryURL, fallbackURL: fallbackURL)
        ZStack {
            if let immediateImage {
                Image(nsImage: immediateImage)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholderCover
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .opacity(isHiddenForHero ? 0 : 1)
        .transaction { $0.animation = nil }
        .task(id: taskKey) {
            if let immediate = store.cachedThumbnail(primaryURL: primaryURL, fallbackURL: fallbackURL) {
                if loadedImage !== immediate {
                    loadedImage = immediate
                }
                return
            }
            loadedImage = await store.loadThumbnailImage(primaryURL: primaryURL, fallbackURL: fallbackURL)
        }
    }

    private var placeholderCover: some View {
        ZStack {
            LinearGradient(
                colors: colorScheme == .dark
                    ? [Color(red: 0.16, green: 0.20, blue: 0.28), Color(red: 0.10, green: 0.13, blue: 0.18)]
                    : [Color(red: 0.87, green: 0.91, blue: 0.96), Color(red: 0.93, green: 0.95, blue: 0.98)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "film")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(.secondary.opacity(0.6))
        }
    }
}
