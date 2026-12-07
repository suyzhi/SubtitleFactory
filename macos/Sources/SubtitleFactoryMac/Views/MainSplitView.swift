import AppKit
import SwiftUI

private struct HeroPortalState {
    var image: NSImage?
    var rect: CGRect
    var topRadius: CGFloat
    var bottomRadius: CGFloat
    var shadowRadius: CGFloat
    var opacity: Double
}

private struct HeroVideoPortalView: View {
    let state: HeroPortalState

    var body: some View {
        ZStack {
            Color.black

            if let nsImg = state.image {
                Image(nsImage: nsImg)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "film.stack")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .frame(width: state.rect.width, height: state.rect.height)
        .clipShape(
            UnevenRoundedRectangle(
                topLeadingRadius: state.topRadius,
                bottomLeadingRadius: state.bottomRadius,
                bottomTrailingRadius: state.bottomRadius,
                topTrailingRadius: state.topRadius,
                style: .continuous
            )
        )
        .shadow(color: .black.opacity(0.24), radius: state.shadowRadius, x: 0, y: 10)
        .opacity(state.opacity)
        .offset(x: state.rect.minX, y: state.rect.minY)
    }
}

struct MainSplitView: View {
    @EnvironmentObject private var store: BackendStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openWindow) private var openWindow

    @State private var displayedProject: Project?
    @State private var isStudioPresented: Bool = false
    @State private var isHeroFlightActive: Bool = false
    @State private var geometryTracker = HeroGeometryTracker()
    @State private var heroPortal: HeroPortalState?
    @State private var heroTask: Task<Void, Never>?
    @State private var isTaskHudCollapsed: Bool = false
    @State private var showHomeTasksPopover: Bool = false

    private var isImmersivePlayer: Bool {
        store.isPlayerFullscreen || store.isTheaterMode
    }

    var body: some View {
        GeometryReader { rootGeo in
            ZStack(alignment: .topLeading) {
                (isImmersivePlayer ? Color.black : ThemePalette.canvas(for: colorScheme))
                    .ignoresSafeArea()

                let isLibraryInteractive = displayedProject == nil && !isStudioPresented && !isHeroFlightActive
                LibraryHomeView(isInteractive: isLibraryInteractive)
                    .scaleEffect(isStudioPresented ? 0.972 : 1.0)
                    .opacity(isStudioPresented ? 0.0 : 1.0)
                    .allowsHitTesting(isLibraryInteractive)

                if let project = displayedProject {
                    ProjectStudioView(
                        project: project,
                        hidePlayerForHeroTransition: isHeroFlightActive
                    )
                    .opacity(isStudioPresented ? 1.0 : 0.0)
                    .allowsHitTesting(isStudioPresented && !isHeroFlightActive)
                    .ignoresSafeArea(isImmersivePlayer ? .all : [])
                }

                if let portal = heroPortal {
                    HeroVideoPortalView(state: portal)
                        .allowsHitTesting(false)
                }
            }
            .coordinateSpace(name: "rootWindowSpace")
            .environment(\.heroGeometryTracker, geometryTracker)
            .onChange(of: store.activeProject) { _, nextProject in
                if let nextProject {
                    if displayedProject?.id == nextProject.id {
                        displayedProject = nextProject
                    } else {
                        startHeroOpen(for: nextProject, in: rootGeo.size)
                    }
                } else if let closing = displayedProject {
                    startHeroClose(for: closing, in: rootGeo.size)
                }
            }
        }
        .toolbar {
            unifiedToolbarContent
        }
        .toolbarVisibility(isImmersivePlayer ? .hidden : .visible, for: .windowToolbar)
        .background(
            UnifiedWindowPolisher(
                isTheaterMode: store.isTheaterMode,
                isPlayerFullscreen: store.isPlayerFullscreen,
                onSystemExitFullScreen: {
                    if store.isPlayerFullscreen {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                            store.isPlayerFullscreen = false
                        }
                    }
                }
            )
            .frame(width: 0, height: 0)
        )
        .onAppear {
            WindowDebugSnapshotter.startIfRequested(store: store)
        }
        .onChange(of: store.settingsWindowRequestID) { _, _ in
            openWindow(id: "settings-window")
            DispatchQueue.main.async {
                if let win = NSApp.windows.first(where: {
                    $0.identifier?.rawValue == "subtitle-factory-settings-window" || $0.title == "设置"
                }) {
                    win.makeKeyAndOrderFront(nil)
                }
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 10) {
                if let toast = store.toastBanner {
                    ToastBannerView(banner: toast)
                }

                if !isImmersivePlayer, let hudTask = store.prominentBannerTask {
                    LiveTaskActivityHUD(
                        task: hudTask,
                        projectTitle: hudTask.projectId.isEmpty ? nil : store.projectTitle(for: hudTask.projectId),
                        activeCount: store.activeTasksCount,
                        isCollapsed: $isTaskHudCollapsed,
                        showTasksPopover: $showHomeTasksPopover,
                        isViewingTargetProject: !hudTask.projectId.isEmpty && store.activeProject?.id == hudTask.projectId,
                        sanitizedMessage: store.sanitizeUserFacingMessage(
                            hudTask.isFailed
                                ? (hudTask.error ?? (hudTask.message.isEmpty ? "任务执行失败" : hudTask.message))
                                : (hudTask.message.isEmpty ? "正在处理后台任务…" : hudTask.message)
                        ),
                        onOpenProject: { store.openTaskProject(hudTask) },
                        onOpenTaskDrawer: {
                            if store.activeProject != nil {
                                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                                    store.inspectorTab = .tasks
                                    store.inspectorVisible = true
                                }
                            } else {
                                showHomeTasksPopover.toggle()
                            }
                        },
                        onPause: { Task { await store.pauseTask(hudTask.id) } },
                        onResume: { Task { await store.resumeTask(hudTask.id) } },
                        onCancel: { Task { await store.cancelTask(hudTask.id) } },
                        onRetry: {
                            Task { await store.retryGlobalTask(hudTask) }
                        },
                        onDismiss: { store.dismissTaskBanner(hudTask.id) }
                    )
                    .id(hudTask.id)
                    .padding(.horizontal, 20)
                    .transition(.opacity)
                }
            }
            .padding(.bottom, 18)
        }
        .overlay {
            if store.isBusyOperation {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(store.busyHint ?? "正在处理…")
                        .font(.subheadline.weight(.medium))
                }
                .padding(24)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
        // Keep the root cloud-consent alert on a dedicated sibling background anchor using modern
        // SwiftUI `.alert(_:isPresented:presenting:)` so it never shadows descendant alerts in
        // `LibraryHomeView` or `InspectorPanelView` on macOS 26.
        .background(
            Color.clear
                .allowsHitTesting(false)
                .alert(
                    store.pendingCloudConsent?.title ?? "云端 AI 字幕处理授权",
                    isPresented: Binding(
                        get: { store.pendingCloudConsent != nil },
                        set: { if !$0 { store.cancelPendingCloudConsent() } }
                    ),
                    presenting: store.pendingCloudConsent
                ) { req in
                    Button("授权并继续") {
                        Task { await store.confirmPendingCloudConsent(req) }
                    }
                    Button("取消", role: .cancel) {
                        store.cancelPendingCloudConsent()
                    }
                } message: { req in
                    Text(req.message)
                }
        )
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: store.toastBanner?.id)
        .animation(.spring(response: 0.32, dampingFraction: 0.84), value: store.prominentBannerTask?.id)
    }

    private func defaultCenterCardRect(in size: CGSize) -> CGRect {
        let w: CGFloat = 280
        let h: CGFloat = 158
        return CGRect(x: (size.width - w) * 0.5, y: (size.height - h) * 0.45, width: w, height: h)
    }

    private func fallbackStudioVideoRect(in size: CGSize) -> CGRect {
        let pad: CGFloat = 16
        let inspectorW: CGFloat = store.inspectorVisible ? (316 + 16) : 0
        let usableW = max(size.width - pad * 2 - inspectorW, 640)
        let defaultLeftW = floor((usableW - 16) * 0.55)
        let maxVideoH = max(size.height - pad * 2 - 44 - 14 - 50.5 - 14 - 196, 180)
        let leftW = max(min(defaultLeftW, floor(maxVideoH * 16.0 / 9.0)), 360)
        return CGRect(x: pad, y: pad + 44 + 14, width: leftW, height: leftW * (9.0 / 16.0))
    }

    private func startHeroOpen(for project: Project, in containerSize: CGSize) {
        heroTask?.cancel()
        NSApp.keyWindow?.makeFirstResponder(nil)
        let startRect = geometryTracker.coverFrames[project.id] ?? defaultCenterCardRect(in: containerSize)
        let isList = store.compactListMode
        let cachedThumb = store.cachedThumbnailImage(for: project)

        displayedProject = project
        isHeroFlightActive = true
        store.heroHiddenProjectId = project.id
        heroPortal = HeroPortalState(
            image: cachedThumb,
            rect: startRect,
            topRadius: isList ? 9 : 16,
            bottomRadius: isList ? 9 : 0,
            shadowRadius: 12,
            opacity: 1.0
        )

        if cachedThumb == nil {
            let thumbURL = store.thumbnailURL(for: project)
            Task { @MainActor in
                if let loaded = await store.loadThumbnailImage(primaryURL: thumbURL),
                   displayedProject?.id == project.id {
                    heroPortal?.image = loaded
                }
            }
        }

        heroTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 22_000_000)
            guard !Task.isCancelled else { return }

            let targetRect = geometryTracker.studioVideoRect.width > 10
                ? geometryTracker.studioVideoRect
                : fallbackStudioVideoRect(in: containerSize)

            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                isStudioPresented = true
                heroPortal?.rect = targetRect
                heroPortal?.topRadius = 18
                heroPortal?.bottomRadius = 0
                heroPortal?.shadowRadius = 24
            }

            try? await Task.sleep(nanoseconds: 390_000_000)
            guard !Task.isCancelled else { return }
            isHeroFlightActive = false
            NSApp.keyWindow?.makeFirstResponder(nil)
            withAnimation(.easeOut(duration: 0.12)) {
                heroPortal?.opacity = 0
            }

            try? await Task.sleep(nanoseconds: 130_000_000)
            guard !Task.isCancelled else { return }
            heroPortal = nil
            store.heroHiddenProjectId = nil
        }
    }

    private func startHeroClose(for project: Project, in containerSize: CGSize) {
        heroTask?.cancel()
        NSApp.keyWindow?.makeFirstResponder(nil)
        let startRect = geometryTracker.studioVideoRect.width > 10
            ? geometryTracker.studioVideoRect
            : fallbackStudioVideoRect(in: containerSize)
        let isList = store.compactListMode
        let cachedThumb = store.cachedThumbnailImage(for: project)

        isHeroFlightActive = true
        store.heroHiddenProjectId = project.id
        heroPortal = HeroPortalState(
            image: cachedThumb,
            rect: startRect,
            topRadius: 18,
            bottomRadius: 0,
            shadowRadius: 24,
            opacity: 1.0
        )

        let destRect = geometryTracker.coverFrames[project.id]
        if let destRect, destRect.width > 10 {
            withAnimation(.spring(response: 0.40, dampingFraction: 0.86)) {
                isStudioPresented = false
                heroPortal?.rect = destRect
                heroPortal?.topRadius = isList ? 9 : 16
                heroPortal?.bottomRadius = isList ? 9 : 0
                heroPortal?.shadowRadius = 8
            }

            heroTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 380_000_000)
                guard !Task.isCancelled else { return }
                store.heroHiddenProjectId = nil
                withAnimation(.easeOut(duration: 0.10)) {
                    heroPortal?.opacity = 0
                }

                try? await Task.sleep(nanoseconds: 110_000_000)
                guard !Task.isCancelled else { return }
                heroPortal = nil
                isHeroFlightActive = false
                displayedProject = nil
                store.finishClosingProject()
            }
        } else {
            let fallbackDest = CGRect(
                x: startRect.midX - 140,
                y: startRect.midY - 79,
                width: 280,
                height: 158
            )
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                isStudioPresented = false
                heroPortal?.rect = fallbackDest
                heroPortal?.topRadius = 16
                heroPortal?.bottomRadius = 16
                heroPortal?.opacity = 0
            }

            heroTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 370_000_000)
                guard !Task.isCancelled else { return }
                heroPortal = nil
                store.heroHiddenProjectId = nil
                isHeroFlightActive = false
                displayedProject = nil
                store.finishClosingProject()
            }
        }
    }

    @ToolbarContentBuilder
    private var unifiedToolbarContent: some ToolbarContent {
        if let project = store.activeProject {
            ToolbarItem(placement: .navigation) {
                Button {
                    store.closeActiveProject()
                } label: {
                    Label("项目库", systemImage: "chevron.left")
                }
            }

            ToolbarItem(placement: .navigation) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(project.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text("\(LanguageOption.label(for: project.language)) · \(project.readinessLabel)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: 220, alignment: .leading)
                .padding(.leading, 4)
            }
            .sharedBackgroundVisibility(.hidden)

            ToolbarItem(placement: .principal) {
                Picker("工作区", selection: Binding(
                    get: { store.studioMode },
                    set: { newMode in
                        withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
                            store.studioMode = newMode
                        }
                    }
                )) {
                    ForEach(StudioWorkspaceMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }

            ToolbarItemGroup(placement: .primaryAction) {
                if let primaryTask = store.currentPrimaryTask {
                    toolbarTaskPill(for: primaryTask, isStudio: true)
                }
                appearanceToolbarButton
                settingsToolbarButton
            }

            ToolbarSpacer(.fixed, placement: .primaryAction)

            ToolbarItem(placement: .primaryAction) {
                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                        store.inspectorVisible.toggle()
                    }
                } label: {
                    Label("任务与工具", systemImage: "sidebar.right")
                        .foregroundStyle(store.inspectorVisible ? ThemePalette.accent : .primary)
                }
                .accessibilityLabel(store.inspectorVisible ? "收起任务与工具面板" : "展开任务与工具面板")
                .help("展开或收起转写与 AI 工具面板")
            }
        } else {
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 9) {
                    AppBrandIcon.image
                        .frame(width: 26, height: 26)
                        .clipShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)

                    Text("字幕工厂")
                        .font(.system(size: 14, weight: .semibold))

                    Text("·")
                        .foregroundStyle(.tertiary)

                    Text("项目库")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 4)
            }
            .sharedBackgroundVisibility(.hidden)

            ToolbarSpacer(.flexible)

            ToolbarItemGroup(placement: .primaryAction) {
                if let primaryTask = store.currentPrimaryTask {
                    toolbarTaskPill(for: primaryTask, isStudio: false)
                }
                appearanceToolbarButton
                settingsToolbarButton
            }
        }
    }

    @ViewBuilder
    private func toolbarTaskPill(for task: TaskStatus, isStudio: Bool) -> some View {
        Button {
            if isStudio {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                    store.inspectorTab = .tasks
                    store.inspectorVisible = true
                }
            } else {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                    isTaskHudCollapsed = false
                }
            }
        } label: {
            HStack(spacing: 6) {
                if task.isPaused {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                } else {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(ThemePalette.accent)
                }
                Text("\(task.typeTitle) \(Int(task.progress.rounded()))%")
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(task.isPaused ? .orange : ThemePalette.accent)
            }
            .padding(.horizontal, 6)
        }
        .help("查看或控制当前后台任务")
    }

    private var appearanceToolbarButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.22)) {
                store.appearanceMode = store.appearanceMode == .light ? .dark : .light
            }
        } label: {
            Image(systemName: store.appearanceMode == .light ? "moon" : "sun.max")
                .contentTransition(.symbolEffect(.replace))
        }
        .accessibilityLabel(store.appearanceMode == .light ? "切换暗色外观" : "切换亮色外观")
        .help(store.appearanceMode == .light ? "切换到暗色外观" : "切换到亮色外观")
    }

    private var settingsToolbarButton: some View {
        Button {
            store.openSettings(tab: .general)
        } label: {
            Image(systemName: "gearshape")
        }
        .accessibilityLabel("打开设置")
        .help("应用与引擎设置")
    }
}

private struct LiveTaskActivityHUD: View {
    @EnvironmentObject private var store: BackendStore
    @Environment(\.colorScheme) private var colorScheme

    let task: TaskStatus
    let projectTitle: String?
    let activeCount: Int
    @Binding var isCollapsed: Bool
    @Binding var showTasksPopover: Bool
    let isViewingTargetProject: Bool
    let sanitizedMessage: String
    let onOpenProject: () -> Void
    let onOpenTaskDrawer: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void

    private var accentColor: Color {
        if task.isFailed { return .red }
        if task.isPaused { return .orange }
        return ThemePalette.accent
    }

    var body: some View {
        let clampedProgress = min(max(task.progress, 0), 100)
        let pctInt = Int(clampedProgress.rounded())

        if isCollapsed && task.isActive {
            HStack(spacing: 10) {
                statusGlyph
                Text(task.typeTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                Text("\(pctInt)%")
                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(accentColor)
                    .contentTransition(.numericText())
                ProgressView(value: clampedProgress, total: 100)
                    .progressViewStyle(.linear)
                    .tint(accentColor)
                    .frame(width: 90)
                if task.isPaused {
                    Button(action: onResume) {
                        hudPillLabel("继续", systemImage: "play.fill", foreground: .white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(ThemePalette.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button(action: onPause) {
                        hudPillLabel("暂停", systemImage: "pause.fill", foreground: .primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(ThemePalette.surfaceInset(for: colorScheme), in: Capsule())
                            .overlay(Capsule().strokeBorder(ThemePalette.cardStroke(for: colorScheme), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
                Button(action: onCancel) {
                    hudPillLabel("终止", systemImage: "stop.fill", foreground: .red)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.red.opacity(colorScheme == .dark ? 0.20 : 0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                Button {
                    withAnimation(ThemePalette.Spring.snappy) { isCollapsed = false }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("展开任务详情")
                .help("展开任务详情")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(ThemePalette.surface(for: colorScheme), in: Capsule())
            .overlay(Capsule().strokeBorder(accentColor.opacity(0.32), lineWidth: 1))
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.14), radius: 14, y: 5)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    statusGlyph

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 7) {
                            Text(task.typeTitle)
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundStyle(.primary)

                            if let projectTitle, !projectTitle.isEmpty {
                                Text(projectTitle)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }

                            if task.isPaused {
                                Text("已暂停")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.14), in: Capsule())
                            } else if task.isFailed {
                                Text("失败")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.red)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.red.opacity(0.14), in: Capsule())
                            }

                            if activeCount > 1 {
                                Button("共 \(activeCount) 项", action: onOpenTaskDrawer)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(ThemePalette.accent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(ThemePalette.accent.opacity(0.12), in: Capsule())
                                    .buttonStyle(.plain)
                                    .popover(isPresented: $showTasksPopover, arrowEdge: .top) {
                                        homeTasksPopoverContent
                                    }
                            }
                        }

                        if let detailText = statusDescription, !detailText.isEmpty {
                            Text(detailText)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 10)

                    if task.isActive {
                        Text("\(pctInt)%")
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .foregroundStyle(accentColor)
                    }

                    HStack(spacing: 8) {
                        if task.isPaused {
                            Button(action: onResume) {
                                hudPillLabel("继续", systemImage: "play.fill", foreground: .white)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5.5)
                                    .background(ThemePalette.accent, in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Button(action: onCancel) {
                                hudPillLabel("终止", systemImage: "stop.fill", foreground: .red)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5.5)
                                    .background(Color.red.opacity(colorScheme == .dark ? 0.20 : 0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        } else if task.isActive {
                            Button(action: onPause) {
                                hudPillLabel("暂停", systemImage: "pause.fill", foreground: .primary)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5.5)
                                    .background(ThemePalette.surfaceInset(for: colorScheme), in: Capsule())
                                    .overlay(Capsule().strokeBorder(ThemePalette.cardStroke(for: colorScheme), lineWidth: 1))
                            }
                            .buttonStyle(.plain)

                            Button(action: onCancel) {
                                hudPillLabel("终止", systemImage: "stop.fill", foreground: .red)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5.5)
                                    .background(Color.red.opacity(colorScheme == .dark ? 0.20 : 0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        } else if task.isFailed {
                            Button(action: onRetry) {
                                hudPillLabel("重试", systemImage: "arrow.clockwise", foreground: .white)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5.5)
                                    .background(ThemePalette.accent, in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Button(action: onDismiss) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                                    .background(ThemePalette.surfaceInset(for: colorScheme), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("关闭错误提示")
                            .help("关闭错误提示")
                        }

                        if !isViewingTargetProject && !task.projectId.isEmpty {
                            Button(action: onOpenProject) {
                                Text("定位")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5.5)
                                    .background(ThemePalette.surfaceInset(for: colorScheme), in: Capsule())
                                    .overlay(Capsule().strokeBorder(ThemePalette.cardStroke(for: colorScheme), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .help("打开对应项目工作台")
                        }

                        if task.isActive {
                            Button {
                                withAnimation(ThemePalette.Spring.snappy) { isCollapsed = true }
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                                    .background(ThemePalette.surfaceInset(for: colorScheme), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("收起任务浮条")
                            .help("收起为紧凑浮条")
                        }
                    }
                }

                if task.isActive {
                    GeometryReader { trackGeo in
                        let w = max(trackGeo.size.width, 1)
                        let fillW = w * CGFloat(clampedProgress / 100.0)
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(ThemePalette.surfaceInset(for: colorScheme))
                            Capsule()
                                .fill(accentColor)
                                .frame(width: max(fillW, clampedProgress > 0 ? 6 : 0))
                                .animation(.easeOut(duration: 0.20), value: clampedProgress)
                        }
                    }
                    .frame(height: 6)
                }

                let stages = task.displayPipelineStages
                if !stages.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(Array(stages.enumerated()), id: \.element.id) { index, stage in
                            if index > 0 {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(.quaternary)
                            }
                            HStack(spacing: 4) {
                                Image(systemName: stageIcon(for: stage.status))
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text(stage.label)
                                    .font(.system(size: 11, weight: stage.status == "running" ? .semibold : .medium))
                            }
                            .foregroundStyle(stageColor(for: stage.status))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(stageBackground(for: stage.status), in: Capsule())
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: 720)
            .background(ThemePalette.surface(for: colorScheme), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(accentColor.opacity(0.32), lineWidth: 1.1)
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.48 : 0.14), radius: 20, x: 0, y: 8)
        }
    }

    private func hudPillLabel(_ title: String, systemImage: String, foreground: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 10.5, weight: .bold))
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
        }
        .foregroundStyle(foreground)
    }

    @ViewBuilder
    private var statusGlyph: some View {
        if task.isFailed {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16))
                .foregroundStyle(.red)
        } else if task.isPaused {
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 17))
                .foregroundStyle(.orange)
        } else {
            ProgressView()
                .controlSize(.small)
                .tint(ThemePalette.accent)
        }
    }

    private var statusDescription: String? {
        if !sanitizedMessage.isEmpty {
            return sanitizedMessage
        }
        if task.isFailed {
            return task.error ?? (task.message.isEmpty ? "任务执行失败" : task.message)
        }
        return task.message.isEmpty ? "正在处理后台任务…" : task.message
    }

    private var homeTasksPopoverContent: some View {
        let items = Array(store.globalTasks.filter { $0.isActive || $0.isFailed }.prefix(12))
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("后台任务列表")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Text("\(store.activeTasksCount) 运行中")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider().opacity(0.45)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(items) { item in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(item.typeTitle)
                                        .font(.caption.weight(.semibold))
                                    if !item.projectId.isEmpty {
                                        Text(store.projectTitle(for: item.projectId))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                if item.isActive {
                                    ProgressView(value: min(max(item.progress, 0), 100), total: 100)
                                        .progressViewStyle(.linear)
                                        .tint(item.isPaused ? .orange : ThemePalette.accent)
                                } else if let err = item.error ?? (item.message.isEmpty ? nil : item.message) {
                                    Text(store.sanitizeUserFacingMessage(err))
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 6)
                            if item.isActive {
                                Text("\(Int(item.progress.rounded()))%")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(item.isPaused ? .orange : ThemePalette.accent)
                                Button {
                                    Task {
                                        if item.isPaused {
                                            await store.resumeTask(item.id)
                                        } else {
                                            await store.pauseTask(item.id)
                                        }
                                    }
                                } label: {
                                    Image(systemName: item.isPaused ? "play.fill" : "pause.fill")
                                        .font(.system(size: 10))
                                }
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.mini)
                                .accessibilityLabel(item.isPaused ? "继续任务" : "暂停任务")

                                Button(role: .destructive) {
                                    Task { await store.cancelTask(item.id) }
                                } label: {
                                    Image(systemName: "stop.fill")
                                        .font(.system(size: 9.5))
                                }
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.mini)
                                .accessibilityLabel("终止任务")
                            } else if item.isFailed {
                                Button("重试") {
                                    showTasksPopover = false
                                    Task { await store.retryGlobalTask(item) }
                                }
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.mini)
                            }
                            if !item.projectId.isEmpty, store.findProject(byId: item.projectId) != nil {
                                Button("打开") {
                                    showTasksPopover = false
                                    store.openTaskProject(item)
                                }
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.mini)
                            }
                        }
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(ThemePalette.canvas(for: colorScheme))
                        )
                    }
                }
            }
            .frame(maxHeight: 280)
        }
        .padding(14)
        .frame(width: 380)
    }

    private func stageIcon(for status: String) -> String {
        switch status {
        case "success": "checkmark.circle.fill"
        case "running": "circle.inset.filled"
        case "paused": "pause.circle.fill"
        case "failed": "exclamationmark.circle.fill"
        case "cancelled": "xmark.circle.fill"
        default: "circle"
        }
    }

    private func stageColor(for status: String) -> Color {
        switch status {
        case "success": .green
        case "running": ThemePalette.accent
        case "paused": .orange
        case "failed", "cancelled": .red
        default: .secondary
        }
    }

    private func stageBackground(for status: String) -> Color {
        switch status {
        case "success": Color.green.opacity(0.12)
        case "running": ThemePalette.accent.opacity(0.12)
        case "paused": Color.orange.opacity(0.14)
        case "failed", "cancelled": Color.red.opacity(0.12)
        default: ThemePalette.surfaceInset(for: colorScheme)
        }
    }
}
