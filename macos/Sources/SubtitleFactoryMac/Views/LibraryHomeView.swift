import AppKit
import SwiftUI

struct LibraryHomeView: View {
    @EnvironmentObject private var store: BackendStore
    @Environment(\.colorScheme) private var colorScheme

    @FocusState private var linkFieldFocused: Bool
    @State private var linkURLText = ""
    @State private var linkTitleText = ""
    @State private var linkAsPlaylist = true
    @State private var isSubmittingLink = false

    @State private var renamingProject: Project?
    @State private var renameText = ""
    @State private var showEmptyTrashConfirm = false

    @State private var playlistPendingDelete: PlaylistBatchSummary?
    @State private var playlistPendingAction: PlaylistConfirmedAction?

    private struct PlaylistConfirmedAction: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let confirmLabel: String
        let batchId: String
        let stage: String
    }

    private struct LinkAnalysis {
        let trimmed: String
        let listId: String?
        let videoId: String?
        let isExplicitPlaylist: Bool
        var hasBothVideoAndList: Bool { listId != nil && videoId != nil }
        var isPlaylistCandidate: Bool { listId != nil }
    }

    private var linkAnalysis: LinkAnalysis {
        let trimmed = linkURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let components = URLComponents(string: trimmed) else {
            return LinkAnalysis(trimmed: trimmed, listId: nil, videoId: nil, isExplicitPlaylist: false)
        }
        let host = (components.host ?? "").lowercased()
        let isYouTube = host.contains("youtube.com") || host.contains("youtu.be")
        guard isYouTube else {
            return LinkAnalysis(trimmed: trimmed, listId: nil, videoId: nil, isExplicitPlaylist: false)
        }
        let items = components.queryItems ?? []
        let listId = items.first(where: { $0.name == "list" })?.value.flatMap { $0.isEmpty ? nil : $0 }
        let videoId = items.first(where: { $0.name == "v" })?.value.flatMap { $0.isEmpty ? nil : $0 }
        let isExplicit = components.path.lowercased().contains("/playlist") && listId != nil
        return LinkAnalysis(
            trimmed: trimmed,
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
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                heroHeader

                if store.inlineLinkBarExpanded {
                    inlineLinkInputCard
                        .transition(.move(edge: .top).combined(with: .opacity))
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
        }
        .background(ThemePalette.canvas(for: colorScheme))
        .animation(.spring(response: 0.30, dampingFraction: 0.84), value: store.inlineLinkBarExpanded)
        .onChange(of: linkURLText) { _, _ in
            let info = linkAnalysis
            if info.isExplicitPlaylist {
                linkAsPlaylist = true
            } else if info.hasBothVideoAndList {
                linkAsPlaylist = true
            } else {
                linkAsPlaylist = false
            }
        }
        .alert("重命名项目", isPresented: Binding(
            get: { renamingProject != nil },
            set: { if !$0 { renamingProject = nil } }
        )) {
            TextField("项目名称", text: $renameText)
            Button("取消", role: .cancel) { renamingProject = nil }
            Button("保存") {
                if let p = renamingProject {
                    Task { await store.renameProject(p, to: renameText) }
                }
                renamingProject = nil
            }
        }
        .alert("清空回收站", isPresented: $showEmptyTrashConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空全部", role: .destructive) {
                Task { await store.emptyTrash() }
            }
        } message: {
            Text("将永久删除回收站中的全部 \(store.trashedProjects.count) 个项目及本地媒体文件，此操作不可撤销。")
        }
        .alert(item: $playlistPendingDelete) { summary in
            Alert(
                title: Text("永久删除播放列表？"),
                message: Text("将永久删除「\(summary.title)」及其全部 \(summary.itemCount) 集本地视频、字幕和缓存记录，此操作不可恢复。"),
                primaryButton: .destructive(Text("永久删除全部文件")) {
                    Task { await store.deletePlaylistBatch(summary.id) }
                },
                secondaryButton: .cancel(Text("取消"))
            )
        }
        .alert(item: $playlistPendingAction) { pending in
            Alert(
                title: Text(pending.title),
                message: Text(pending.message),
                primaryButton: .default(Text(pending.confirmLabel)) {
                    Task {
                        await store.runPlaylistStage(batchId: pending.batchId, stage: pending.stage, aiAuthorized: true)
                    }
                },
                secondaryButton: .cancel(Text("取消"))
            )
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

                Text("导入视频或贴入链接，在原生工作台完成语音转写、AI 校对、双语精修与成片导出。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 16)

            HStack(spacing: 10) {
                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                        store.inlineLinkBarExpanded.toggle()
                        if store.inlineLinkBarExpanded {
                            linkFieldFocused = true
                        }
                    }
                } label: {
                    Label(store.inlineLinkBarExpanded ? "收起链接" : "添加链接", systemImage: store.inlineLinkBarExpanded ? "chevron.up" : "link")
                        .font(.system(size: 13, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.glass)
                .tint(nil)

                Button {
                    store.pickAndImportLocalFile()
                } label: {
                    Label("导入视频", systemImage: "plus")
                        .font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(.glassProminent)
                .tint(ThemePalette.accent)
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

                if linkAnalysis.isExplicitPlaylist {
                    Text("播放列表")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(ThemePalette.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(ThemePalette.accent.opacity(0.11), in: Capsule())
                } else if linkAnalysis.hasBothVideoAndList {
                    Picker("导入模式", selection: $linkAsPlaylist) {
                        Text("单集").tag(false)
                        Text("播放列表").tag(true)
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
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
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
    }

    private func submitInlineLink() {
        let info = linkAnalysis
        guard !info.trimmed.isEmpty, !isSubmittingLink else { return }

        isSubmittingLink = true
        let importPlaylist = effectiveImportAsPlaylist
        let finalURL: String
        if importPlaylist, let listId = info.listId {
            finalURL = info.isExplicitPlaylist ? info.trimmed : "https://www.youtube.com/playlist?list=\(listId)"
        } else if !importPlaylist, info.hasBothVideoAndList, var components = URLComponents(string: info.trimmed) {
            components.queryItems = components.queryItems?.filter { $0.name != "list" && $0.name != "index" }
            finalURL = components.string ?? info.trimmed
        } else {
            finalURL = info.trimmed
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
                withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                    store.inlineLinkBarExpanded = false
                }
            }
        }
    }

    // MARK: - 3. Controls Row

    private var controlsRow: some View {
        HStack(spacing: 12) {
            Picker("列表", selection: $store.libraryTab) {
                Text("全部 (\(store.projects.count + store.playlistBatches.count))")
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
                        showEmptyTrashConfirm = true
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
                            .help("卡片网格视图")
                            .tag(false)
                        Image(systemName: "list.bullet")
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

            if !store.searchQuery.isEmpty {
                Button {
                    store.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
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
                        VStack(alignment: .leading, spacing: 12) {
                            Button {
                                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                                    if isCollapsed {
                                        store.collapsedGroups.remove(section.key)
                                    } else {
                                        store.collapsedGroups.insert(section.key)
                                    }
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))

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

                            if !isCollapsed {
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
                                                    onTrash: { Task { await store.trashProject(project) } }
                                                )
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
                                                    onTrash: { Task { await store.trashProject(project) } }
                                                )
                                            }
                                        }
                                    }
                                }
                                .transition(.opacity.combined(with: .move(edge: .top)))
                            }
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
                let isExpanded = alwaysExpanded
                    || store.expandedPlaylistIds.contains(detail.batch.id)
                    || detail.batch.isActive

                PlaylistBatchCardView(
                    detail: detail,
                    items: items,
                    isExpanded: isExpanded,
                    compactListMode: store.compactListMode,
                    gridColumns: gridColumns,
                    onToggleExpand: {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                            if isExpanded {
                                store.expandedPlaylistIds.remove(detail.batch.id)
                            } else {
                                store.expandedPlaylistIds.insert(detail.batch.id)
                            }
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
                            playlistPendingAction = PlaylistConfirmedAction(
                                title: "确认批量\(label)",
                                message: "将把该播放列表中符合条件的剧集字幕发送到当前 \(label) 服务，可能产生服务费用。",
                                confirmLabel: "确认并开始",
                                batchId: detail.batch.id,
                                stage: stage
                            )
                        }
                    },
                    onDelete: {
                        playlistPendingDelete = detail.batch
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
                            Task { await store.deleteProjectForever(project) }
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
                withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                    store.inlineLinkBarExpanded = true
                    linkFieldFocused = true
                }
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
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                        store.inlineLinkBarExpanded = true
                        linkFieldFocused = true
                    }
                } label: {
                    Label("添加链接", systemImage: "link")
                }
                .buttonStyle(.glass)
                .tint(nil)

                Button {
                    store.pickAndImportLocalFile()
                } label: {
                    Label("导入视频", systemImage: "plus")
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

        VStack(alignment: .leading, spacing: 14) {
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

                        HStack(spacing: 8) {
                            ProgressView(value: min(max(detail.batch.progress, 0), 100), total: 100)
                                .progressViewStyle(.linear)
                                .frame(maxWidth: 260)
                            Text("\(Int(detail.batch.progress.rounded()))%")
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
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
            .layeredCard(cornerRadius: 16)

            if isExpanded {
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
                            }
                        }
                        .padding(.leading, 12)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

private struct PlaylistEpisodeCardView: View {
    let item: PlaylistBatchItem
    let urls: (primary: URL?, fallback: URL?)
    let onOpen: () -> Void
    let onRetry: () -> Void

    @State private var isHovered = false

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
    }
}

private struct PlaylistEpisodeRowView: View {
    let item: PlaylistBatchItem
    let urls: (primary: URL?, fallback: URL?)
    let onOpen: () -> Void
    let onRetry: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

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
    let project: Project
    var activeTask: TaskStatus? = nil
    let thumbnailURL: URL?
    let onOpen: () -> Void
    var onPauseResumeTask: ((TaskStatus) -> Void)? = nil
    var onCancelTask: ((TaskStatus) -> Void)? = nil
    let onRename: () -> Void
    let onTrash: () -> Void

    @State private var isHovered = false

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
    let project: Project
    var activeTask: TaskStatus? = nil
    let thumbnailURL: URL?
    let onOpen: () -> Void
    var onPauseResumeTask: ((TaskStatus) -> Void)? = nil
    var onCancelTask: ((TaskStatus) -> Void)? = nil
    let onRename: () -> Void
    let onTrash: () -> Void

    @State private var isHovered = false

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
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .interactiveLayeredCard(cornerRadius: 14, isHovered: isHovered)
        .onTapGesture(perform: onOpen)
        .onHover { hovering in
            isHovered = hovering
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
    @Environment(\.heroGeometryTracker) private var geometryTracker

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
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("rootWindowSpace"))
        } action: { rect in
            if let trackingProjectId, rect.width > 1 && rect.height > 1 {
                geometryTracker.coverFrames[trackingProjectId] = rect
            }
        }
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
