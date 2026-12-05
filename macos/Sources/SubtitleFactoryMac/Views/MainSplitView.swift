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

    private var isImmersivePlayer: Bool {
        store.isPlayerFullscreen || store.isTheaterMode
    }

    var body: some View {
        GeometryReader { rootGeo in
            ZStack(alignment: .topLeading) {
                (isImmersivePlayer ? Color.black : ThemePalette.canvas(for: colorScheme))
                    .ignoresSafeArea()

                LibraryHomeView()
                    .scaleEffect(isStudioPresented ? 0.972 : 1.0)
                    .opacity(isStudioPresented ? 0.0 : 1.0)
                    .allowsHitTesting(displayedProject == nil && !isStudioPresented && !isHeroFlightActive)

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
            if let toast = store.toastMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(ThemePalette.accent)
                    Text(toast)
                        .font(.system(size: 13, weight: .medium))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)
                .padding(.bottom, 22)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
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
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: store.toastMessage)
    }

    private func defaultCenterCardRect(in size: CGSize) -> CGRect {
        let w: CGFloat = 280
        let h: CGFloat = 158
        return CGRect(x: (size.width - w) * 0.5, y: (size.height - h) * 0.45, width: w, height: h)
    }

    private func fallbackStudioVideoRect(in size: CGSize) -> CGRect {
        let pad: CGFloat = 16
        let usableW = max(size.width - pad * 2, 680)
        let leftW = max((usableW - 16) * 0.54, 340)
        return CGRect(x: pad, y: pad + 58, width: leftW, height: leftW * (9.0 / 16.0))
    }

    private func startHeroOpen(for project: Project, in containerSize: CGSize) {
        heroTask?.cancel()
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
                        withAnimation(.spring(response: 0.36, dampingFraction: 0.96)) {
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
                appearanceToolbarButton
                settingsToolbarButton
            }
        }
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
        .help(store.appearanceMode == .light ? "切换到暗色外观" : "切换到亮色外观")
    }

    private var settingsToolbarButton: some View {
        Button {
            store.openSettings(tab: .general)
        } label: {
            Image(systemName: "gearshape")
        }
        .help("应用与引擎设置")
    }
}
