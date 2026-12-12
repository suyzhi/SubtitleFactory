import AppKit
import SwiftUI

struct StudioInspectorView: View {
    @EnvironmentObject private var store: BackendStore
    @Environment(\.colorScheme) private var colorScheme

    let project: Project?

    private struct PendingQualityDeleteFix: Identifiable {
        let id = UUID()
        let projectId: String
        let issueId: String
        let beforeText: String
        let afterText: String
    }

    @State private var pendingQualityDeleteFix: PendingQualityDeleteFix?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("任务与工具")
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)

                Spacer(minLength: 4)

                Picker("工具栏目", selection: $store.inspectorTab) {
                    ForEach(InspectorTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()

                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                        store.inspectorVisible = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(ThemePalette.surfaceInset(for: colorScheme), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起任务与工具面板")
                .help("收起面板")
            }
            .padding(.horizontal, 14)
            .frame(height: 48)

            Divider().opacity(0.45)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch store.inspectorTab {
                    case .workflow:
                        if let project {
                            workflowTab(project)
                        } else {
                            emptyProjectPrompt
                        }
                    case .quality:
                        if let project {
                            qualityTab(project)
                        } else {
                            emptyProjectPrompt
                        }
                    case .tasks:
                        tasksTab
                    }
                }
                .padding(14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .layeredCard(cornerRadius: 18)
        .background(
            Color.clear
                .allowsHitTesting(false)
                .alert(
                    "确认删除空字幕",
                    isPresented: Binding(
                        get: { pendingQualityDeleteFix != nil },
                        set: { if !$0 { pendingQualityDeleteFix = nil } }
                    ),
                    presenting: pendingQualityDeleteFix
                ) { pending in
                    Button("确认删除", role: .destructive) {
                        Task {
                            await store.fixQualityIssue(projectId: pending.projectId, issueId: pending.issueId)
                        }
                    }
                    Button("取消", role: .cancel) {}
                } message: { pending in
                    Text("\(pending.beforeText)\n\n操作后：\(pending.afterText)")
                }
        )
    }

    private var emptyProjectPrompt: some View {
        Text("请先打开一个项目再配置转写与质检工具。")
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(insetCardBackground)
    }

    private var insetCardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(ThemePalette.canvas(for: colorScheme))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ThemePalette.cardStroke(for: colorScheme), lineWidth: 1)
            )
    }

    // MARK: - 1. Workflow Tab

    @ViewBuilder
    private func workflowTab(_ project: Project) -> some View {
        let effectiveModel = store.effectiveSelectedModel
        let hasActiveTask = store.activeProjectTasks.contains(where: \.isActive)
        let isExplicitModelIncompatible: Bool = {
            guard store.selectedModelId != "auto", let m = effectiveModel else { return false }
            return !m.supportsLanguage(store.selectedSourceLanguage)
        }()

        VStack(alignment: .leading, spacing: 8) {
            Label("语音转写", systemImage: "waveform")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                HStack {
                    Text("转写模型")
                        .font(.subheadline)
                    Spacer()
                    Picker("转写模型", selection: Binding(
                        get: { store.selectedModelId },
                        set: { newId in
                            store.selectTranscriptionModel(newId)
                        }
                    )) {
                        Text("自动推荐").tag("auto")
                        ForEach(store.models) { model in
                            Text(model.effectiveReady ? model.name : "\(model.name) (未下载)")
                                .tag(model.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 176, alignment: .trailing)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)

                if store.selectedModelId == "auto", let eff = effectiveModel {
                    Divider().padding(.leading, 12).opacity(0.45)

                    HStack {
                        Text("当前匹配")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(eff.effectiveReady ? eff.name : "\(eff.name)（待下载）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(eff.effectiveReady ? ThemePalette.accent : .secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                }

                if let runtimes = effectiveModel?.runtimes, !runtimes.isEmpty {
                    Divider().padding(.leading, 12).opacity(0.45)

                    HStack {
                        Text("推理引擎")
                            .font(.subheadline)
                        Spacer()
                        Picker("推理引擎", selection: Binding(
                            get: {
                                if !store.selectedRuntimeId.isEmpty,
                                   runtimes.contains(where: { $0.id == store.selectedRuntimeId }) {
                                    return store.selectedRuntimeId
                                }
                                return effectiveModel?.bestRuntimeId() ?? runtimes.first?.id ?? ""
                            },
                            set: { newRT in
                                store.selectedRuntimeId = newRT
                            }
                        )) {
                            ForEach(runtimes) { rt in
                                let suffix: String = {
                                    if !rt.available { return " (不可用)" }
                                    if rt.modelReady == true { return " · 已就绪" }
                                    return ""
                                }()
                                Text("\(rt.name)\(suffix)").tag(rt.id)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 176, alignment: .trailing)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                }

                Divider().padding(.leading, 12).opacity(0.45)

                HStack {
                    Text("视频原语言")
                        .font(.subheadline)
                    Spacer()
                    Picker("原语言", selection: $store.selectedSourceLanguage) {
                        ForEach(LanguageOption.sourceOptions) { opt in
                            Text(opt.label).tag(opt.code)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .onChange(of: store.selectedSourceLanguage) { _, newLang in
                        Task { await store.refreshModels(for: newLang) }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)

                Divider().padding(.leading, 12).opacity(0.45)

                HStack {
                    Text("转写后自动整理")
                        .font(.subheadline)
                    Spacer()
                    Toggle("转写后自动整理", isOn: $store.enableCleanAfterTranscribe)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                Divider().padding(.leading, 12).opacity(0.45)

                HStack {
                    Text("转写后自动翻译")
                        .font(.subheadline)
                    Spacer()
                    Toggle("转写后自动翻译", isOn: $store.enableTranslateAfterTranscribe)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .background(insetCardBackground)

            if isExplicitModelIncompatible, let eff = effectiveModel {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                        Text("\(eff.name) 不支持「\(LanguageOption.label(for: store.selectedSourceLanguage))」，建议切回自动推荐或支持多语言的模型。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button("切换为自动推荐") {
                        store.resetToAutoModel()
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                    .controlSize(.mini)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.10))
                )
            }

            if store.enableCleanAfterTranscribe || store.enableTranslateAfterTranscribe {
                Text("启用自动整理或翻译后，转写完成时会将字幕文本发送至所选 AI 服务处理。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }

            Button {
                Task { await store.startTranscriptionWorkflow(for: project) }
            } label: {
                Label(hasActiveTask ? "任务进行中…" : "开始转写生成字幕", systemImage: "sparkles")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .tint(ThemePalette.accent)
            .disabled(store.connectionState != .connected || hasActiveTask || isExplicitModelIncompatible)
        }

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("AI 整理与翻译", systemImage: "wand.and.stars")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("配置…") {
                    store.openSettings(tab: .ai)
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(ThemePalette.accent)
            }

            VStack(spacing: 0) {
                HStack {
                    Text("当前服务")
                        .font(.subheadline)
                    Spacer(minLength: 8)
                    Text(store.activeAIServicesSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)

                Divider().padding(.leading, 12).opacity(0.45)

                HStack {
                    Text("目标语言")
                        .font(.subheadline)
                    Spacer()
                    Picker("目标语言", selection: Binding(
                        get: { LanguageOption.normalizedTargetCode(store.selectedTargetLanguage) },
                        set: { code in
                            Task { await store.setTargetLanguage(code, for: project) }
                        }
                    )) {
                        ForEach(LanguageOption.targetOptions) { opt in
                            Text(opt.label).tag(opt.code)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
            }
            .background(insetCardBackground)

            HStack(spacing: 8) {
                Button {
                    Task { await store.runAIClean(for: project) }
                } label: {
                    Text("AI 整理")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .tint(nil)
                .disabled(store.segments.isEmpty || hasActiveTask)

                Button {
                    Task { await store.runAITranslate(for: project) }
                } label: {
                    Text("AI 翻译")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .tint(nil)
                .disabled(store.segments.isEmpty || hasActiveTask)
            }
        }

        VStack(alignment: .leading, spacing: 8) {
            Label("外挂字幕", systemImage: "doc.badge.plus")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 10) {
                Text("导入 .srt / .vtt / .ass 字幕文件替换当前字幕轨，支持撤销恢复。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button {
                    store.pickAndImportSubtitleFile(for: project)
                } label: {
                    Label("导入字幕文件…", systemImage: "doc.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .tint(nil)
                .accessibilityLabel("导入外挂字幕")
            }
            .padding(12)
            .background(insetCardBackground)
        }
    }

    // MARK: - 2. Quality Tab

    private func qualityTab(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(store.qualityIssues.isEmpty ? "暂无待处理问题" : "发现 \(store.qualityIssues.count) 个问题")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("重新扫描") {
                    Task { await store.scanQualityIssues(projectId: project.id) }
                }
                .buttonStyle(.glass)
                .tint(nil)
                .controlSize(.small)
                .disabled(store.segments.isEmpty)
            }

            if store.qualityIssues.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(ThemePalette.accent)
                    Text(store.segments.isEmpty ? "请先生成或导入字幕" : "点击「重新扫描」检查时间重叠、超长行、空行与数字匹配")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .padding(.horizontal, 12)
                .background(insetCardBackground)
            } else {
                ForEach(store.qualityIssues) { issue in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top, spacing: 6) {
                            Circle()
                                .fill(issue.severity == "error" ? Color.red : (issue.severity == "warning" ? Color.orange : ThemePalette.accent))
                                .frame(width: 7, height: 7)
                                .padding(.top, 4)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    if let idx = issue.segmentIndex {
                                        Text("#\(idx)")
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(ThemePalette.accent)
                                    }
                                    Text(issue.message)
                                        .font(.caption.weight(.medium))
                                }
                                if let rawSuggestion = issue.suggestion, !rawSuggestion.isEmpty {
                                    let cleanSuggestion = store.sanitizeUserFacingMessage(rawSuggestion)
                                    if !cleanSuggestion.isEmpty {
                                        Text(cleanSuggestion)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if let idx = issue.segmentIndex {
                                store.jumpToSegment(index: idx)
                            }
                        }

                        HStack(spacing: 8) {
                            Spacer()
                            if issue.supportsDeterministicFix {
                                Button(issue.ruleId == "empty_text" ? "预览删除…" : "自动修复") {
                                    if issue.ruleId == "empty_text" {
                                        Task {
                                            if let preview = await store.previewQualityIssueFix(projectId: project.id, issueId: issue.id) {
                                                pendingQualityDeleteFix = PendingQualityDeleteFix(
                                                    projectId: project.id,
                                                    issueId: issue.id,
                                                    beforeText: preview.before ?? "将删除此条空字幕",
                                                    afterText: preview.after ?? "删除该条，后续字幕自动重新编号"
                                                )
                                            }
                                        }
                                    } else {
                                        Task { await store.fixQualityIssue(projectId: project.id, issueId: issue.id) }
                                    }
                                }
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.small)
                            }
                            Button("忽略") {
                                Task { await store.ignoreQualityIssue(projectId: project.id, issueId: issue.id) }
                            }
                            .buttonStyle(.glass)
                            .tint(nil)
                            .controlSize(.small)
                        }
                    }
                    .padding(11)
                    .background(insetCardBackground)
                }
            }
        }
    }

    // MARK: - 3. Tasks Tab

    private var tasksTab: some View {
        let displayTasks = store.activeProjectTasks.isEmpty ? Array(store.globalTasks.prefix(15)) : store.activeProjectTasks

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(store.activeProjectTasks.isEmpty ? "全局后台任务" : "当前项目任务")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(store.activeTasksCount) 运行中")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if displayTasks.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checklist")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("当前没有后台任务记录")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .background(insetCardBackground)
            } else {
                ForEach(displayTasks) { task in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(task.typeTitle)
                                .font(.caption.weight(.semibold))

                            Text(taskStatusLabel(for: task))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(taskStatusForeground(for: task))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(taskStatusBackground(for: task), in: Capsule())

                            Spacer()
                            Text("\(Int(task.progress))%")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(task.isActive ? ThemePalette.accent : .secondary)
                        }

                        if !task.message.isEmpty {
                            Text(task.message)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }

                        if task.status == "failed" || task.status == "partial" {
                            if let rawErr = task.error, !rawErr.isEmpty, rawErr != task.message {
                                Text(store.sanitizeUserFacingMessage(rawErr))
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let cleanSuggestion = store.sanitizedSuggestion(error: task.error, suggestion: task.suggestion) {
                                Text(cleanSuggestion)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if task.status == "failed",
                               (store.findProject(byId: task.projectId) != nil
                                || store.findPlaylistItem(forProjectId: task.projectId) != nil) {
                                HStack {
                                    Spacer()
                                    Button("重试") {
                                        Task { await store.retryGlobalTask(task) }
                                    }
                                    .buttonStyle(.glass)
                                    .tint(nil)
                                    .controlSize(.small)
                                }
                            }
                        }

                        if task.isActive {
                            ProgressView(value: min(max(task.progress, 0), 100), total: 100)
                                .progressViewStyle(.linear)

                            HStack(spacing: 8) {
                                Spacer()
                                if task.status == "running" {
                                    Button("暂停") {
                                        Task { await store.pauseTask(task.id) }
                                    }
                                    .buttonStyle(.glass)
                                    .tint(nil)
                                    .controlSize(.small)
                                } else if task.status == "paused" {
                                    Button("继续") {
                                        Task { await store.resumeTask(task.id) }
                                    }
                                    .buttonStyle(.glass)
                                    .tint(nil)
                                    .controlSize(.small)
                                }

                                Button("终止", role: .destructive) {
                                    Task { await store.cancelTask(task.id) }
                                }
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(11)
                    .background(insetCardBackground)
                }
            }
        }
    }

    private func taskStatusLabel(for task: TaskStatus) -> String {
        switch task.status {
        case "running": return "运行中"
        case "pending": return "等待中"
        case "paused": return "已暂停"
        case "success": return "已完成"
        case "partial": return "部分完成"
        case "failed": return "失败"
        case "cancelled": return "已取消"
        default: return task.status
        }
    }

    private func taskStatusForeground(for task: TaskStatus) -> Color {
        switch task.status {
        case "running", "pending": return ThemePalette.accent
        case "success": return .green
        case "failed", "partial": return .orange
        default: return .secondary
        }
    }

    private func taskStatusBackground(for task: TaskStatus) -> Color {
        switch task.status {
        case "running", "pending": return ThemePalette.accent.opacity(0.11)
        case "success": return Color.green.opacity(0.12)
        case "failed", "partial": return Color.orange.opacity(0.14)
        default: return ThemePalette.surfaceInset(for: colorScheme)
        }
    }
}

// MARK: - Apple System Settings Two-Column Window

private enum ModelFilterMode: String, CaseIterable, Identifiable {
    case curated = "精选推荐"
    case ready = "已就绪"
    case all = "全部"

    var id: String { rawValue }
}

private struct SettingsSidebarHeader: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool { true }

    var body: some View {
        HStack(spacing: 11) {
            AppBrandIcon.image
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.10), radius: 2, y: 1)

            VStack(alignment: .leading, spacing: 2) {
                Text("设置")
                    .font(.system(size: 17, weight: .bold))
                Text("偏好与本地引擎")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 32)
        .padding(.bottom, 14)
        .transaction { $0.animation = nil }
    }
}

private struct ModelCatalogRowView: View {
    @Environment(\.colorScheme) private var colorScheme

    let model: TranscriptionModelInfo
    let isDefault: Bool
    let subtitle: String
    var prepareTask: TaskStatus? = nil
    var onDownload: ((String) -> Void)? = nil
    var onPauseResumeTask: ((String, Bool) -> Void)? = nil
    var onCancelTask: ((String) -> Void)? = nil
    let onSelect: () -> Void

    @State private var isHovered = false

    private var iconName: String {
        let lower = (model.name + " " + model.id).lowercased()
        if lower.contains("parakeet") || lower.contains("coreml") {
            return "bolt.horizontal.fill"
        }
        if lower.contains("qwen") || lower.contains("mlx") {
            return "cpu"
        }
        return "waveform"
    }

    private var availableRuntimes: [TranscriptionRuntimeInfo] {
        (model.runtimes ?? []).filter(\.available)
    }

    private var downloadableRuntimes: [TranscriptionRuntimeInfo] {
        availableRuntimes.filter { $0.modelReady != true && ($0.downloadRequired ?? true) }
    }

    private var statusBadgeText: String {
        if !model.hasAvailableRuntime { return "不可用" }
        if model.effectiveReady { return "已就绪" }
        return model.downloadRequired ? "需下载" : "可用"
    }

    private var statusBadgeColor: Color {
        if !model.hasAvailableRuntime { return .orange }
        if model.effectiveReady { return .green }
        return .secondary
    }

    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: iconName)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(isDefault ? Color.white : ThemePalette.accent)
                .frame(width: 34, height: 34)
                .background(
                    isDefault ? ThemePalette.accent : ThemePalette.accent.opacity(0.11),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 3) {
                Text(model.name)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)

                Text(subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 9) {
                if let prep = prepareTask {
                    HStack(spacing: 6) {
                        ProgressView(value: min(max(prep.progress, 0), 100), total: 100)
                            .progressViewStyle(.linear)
                            .tint(prep.isPaused ? .orange : ThemePalette.accent)
                            .frame(width: 56)
                        Text(prep.isPaused ? "已暂停 \(Int(prep.progress))%" : "下载中 \(Int(prep.progress))%")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(prep.isPaused ? .orange : ThemePalette.accent)
                        if let onPauseResumeTask {
                            Button {
                                onPauseResumeTask(prep.id, prep.isPaused)
                            } label: {
                                Image(systemName: prep.isPaused ? "play.fill" : "pause.fill")
                                    .font(.system(size: 10.5, weight: .bold))
                            }
                            .buttonStyle(.glass)
                            .tint(nil)
                            .controlSize(.mini)
                            .accessibilityLabel(prep.isPaused ? "继续下载模型" : "暂停下载模型")
                            .help(prep.isPaused ? "继续下载" : "暂停下载")
                        }
                        if let onCancelTask {
                            Button {
                                onCancelTask(prep.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .bold))
                            }
                            .buttonStyle(.glass)
                            .tint(.red)
                            .controlSize(.mini)
                            .accessibilityLabel("终止模型下载")
                            .help("终止模型下载")
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background((prep.isPaused ? Color.orange : ThemePalette.accent).opacity(0.11), in: Capsule())
                } else {
                    Text(statusBadgeText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(statusBadgeColor)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(statusBadgeColor.opacity(0.12), in: Capsule())
                        .help(model.unavailableReason ?? "")

                    if !model.hasAvailableRuntime {
                        Text("需配置")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .help(model.unavailableReason ?? "当前环境不可用")
                    } else if !model.effectiveReady && model.downloadRequired, let onDownload {
                        if downloadableRuntimes.count > 1 {
                            Menu {
                                ForEach(downloadableRuntimes) { rt in
                                    Button("下载 \(rt.name)") {
                                        onDownload(rt.id)
                                    }
                                }
                            } label: {
                                Text("下载")
                                    .font(.system(size: 12.5, weight: .semibold))
                            } primaryAction: {
                                onDownload(model.preferredDownloadRuntimeId)
                            }
                            .buttonStyle(.glassProminent)
                            .tint(ThemePalette.accent)
                            .controlSize(.small)
                            .help("默认优先下载 Apple Silicon 加速版本（点击右侧箭头可选运行设备）")
                        } else {
                            Button("下载") {
                                onDownload(model.preferredDownloadRuntimeId)
                            }
                            .buttonStyle(.glassProminent)
                            .tint(ThemePalette.accent)
                            .controlSize(.small)
                        }
                    } else {
                        if let onDownload,
                           let accelRT = downloadableRuntimes.first(where: { $0.id == "mlx" || $0.id == "coreml" || $0.id == "external_coreml" }) {
                            Button("下载 \(accelRT.name)") {
                                onDownload(accelRT.id)
                            }
                            .buttonStyle(.glass)
                            .tint(nil)
                            .controlSize(.small)
                            .help("下载 Apple 芯片硬件加速权重")
                        }

                        if isDefault {
                            Text("当前默认")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(ThemePalette.accent)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 4.5)
                                .background(ThemePalette.accent.opacity(0.11), in: Capsule())
                        } else {
                            Button("设为默认", action: onSelect)
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.small)
                        }
                    }
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(isHovered && !isDefault ? ThemePalette.surfaceInset(for: colorScheme).opacity(0.42) : Color.clear)
        .animation(ThemePalette.Spring.snappy, value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

struct NativeSettingsSheet: View {
    @EnvironmentObject private var store: BackendStore
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var sidebarTabNamespace

    @State private var selectedProviderId: String = "deepseek"
    @State private var draftBaseUrl: String = ""
    @State private var draftModel: String = ""
    @State private var draftApiKey: String = ""
    @State private var draftThinking: Bool = false
    @State private var isTestingAI: Bool = false
    @State private var modelFilter: ModelFilterMode = .curated
    @State private var modelSearchText: String = ""

    private var selectedProviderCard: AIProviderCard? {
        store.aiProviders.first(where: { $0.providerId == selectedProviderId }) ?? store.aiProviders.first
    }

    private var readyModelsCount: Int {
        store.models.filter(\.effectiveReady).count
    }

    private var configuredProvidersCount: Int {
        store.aiProviders.filter(\.hasApiKey).count
    }

    private var activeModelInfo: TranscriptionModelInfo? {
        store.effectiveSelectedModel
    }

    private var filteredModels: [TranscriptionModelInfo] {
        let base: [TranscriptionModelInfo]
        switch modelFilter {
        case .curated:
            base = store.models.filter { model in
                model.effectiveReady
                    || model.id == store.selectedModelId
                    || model.id == store.recommendedModelId
                    || model.name.localizedCaseInsensitiveContains("Parakeet")
                    || model.name.localizedCaseInsensitiveContains("SenseVoice")
                    || model.name.localizedCaseInsensitiveContains("Small")
                    || model.name.localizedCaseInsensitiveContains("Turbo")
                    || model.name.localizedCaseInsensitiveContains("Qwen3")
            }
        case .ready:
            base = store.models.filter(\.effectiveReady)
        case .all:
            base = store.models
        }

        let result: [TranscriptionModelInfo]
        let query = modelSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            result = base
        } else {
            result = base.filter {
                $0.name.localizedCaseInsensitiveContains(query)
                    || ($0.purpose?.localizedCaseInsensitiveContains(query) ?? false)
                    || $0.id.localizedCaseInsensitiveContains(query)
            }
        }
        return result.sorted { lhs, rhs in
            let lScore = modelSortRank(lhs)
            let rScore = modelSortRank(rhs)
            return lScore < rScore
        }
    }

    private func modelSortRank(_ model: TranscriptionModelInfo) -> Int {
        if model.id == store.selectedModelId { return 0 }
        if model.effectiveReady && model.id == store.recommendedModelId { return 1 }
        if model.effectiveReady { return 2 }
        if model.id == store.recommendedModelId { return 3 }
        return 4
    }

    var body: some View {
        HStack(spacing: 0) {
            settingsSidebar
                .frame(width: 216)
                .frame(maxHeight: .infinity)
                .background(sidebarBackgroundColor)

            Rectangle()
                .fill(ThemePalette.cardStroke(for: colorScheme))
                .frame(width: 1)

            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.settingsTab.rawValue)
                            .font(.system(size: 21, weight: .bold))
                        Text(tabSubtitle(for: store.settingsTab))
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 26)
                .padding(.top, 24)
                .padding(.bottom, 16)

                Group {
                    switch store.settingsTab {
                    case .general:
                        generalTab
                    case .ai:
                        aiProvidersTab
                    case .models:
                        modelsTab
                    case .shortcuts:
                        shortcutsTab
                    }
                }
                .padding(.horizontal, 26)
                .padding(.bottom, 22)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .transaction { $0.animation = nil }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ThemePalette.canvas(for: colorScheme))
        }
        .frame(width: 860, height: 636)
        .overlay(alignment: .bottom) {
            if let toast = store.settingsToastBanner {
                ToastBannerView(banner: toast)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.84), value: store.settingsToastBanner?.id)
        .onAppear {
            if let firstReady = store.aiProviders.first(where: \.hasApiKey) ?? store.aiProviders.first {
                selectedProviderId = firstReady.providerId
            } else {
                selectedProviderId = store.aiAssignments.cleanProviderId
            }
            loadProviderDrafts()
            DispatchQueue.main.async {
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
            Task {
                await store.refreshAIProviders()
                loadProviderDrafts()
            }
        }
        .onChange(of: selectedProviderId) { _, _ in
            loadProviderDrafts()
        }
    }

    private var sidebarBackgroundColor: Color {
        colorScheme == .dark
            ? Color(red: 0.086, green: 0.102, blue: 0.137)
            : Color(red: 0.933, green: 0.941, blue: 0.953)
    }

    private var settingsSidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsSidebarHeader()
                .equatable()

            ForEach(NativeSettingsTab.allCases) { tab in
                let selected = store.settingsTab == tab
                Button {
                    withAnimation(ThemePalette.Spring.snappy) {
                        store.settingsTab = tab
                    }
                } label: {
                    HStack(spacing: 11) {
                        Image(systemName: sidebarIcon(for: tab))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(selected ? Color.white : ThemePalette.accent)
                            .frame(width: 26, height: 26)
                            .background(
                                selected ? ThemePalette.accent : ThemePalette.accent.opacity(0.11),
                                in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            )

                        Text(tab.rawValue)
                            .font(.system(size: 14, weight: selected ? .semibold : .medium))
                            .foregroundStyle(.primary)

                        Spacer()

                        sidebarAccessory(for: tab)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9.5)
                    .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(ThemePalette.surface(for: colorScheme))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .strokeBorder(ThemePalette.cardStroke(for: colorScheme), lineWidth: 1)
                                )
                                .shadow(color: ThemePalette.cardShadow(for: colorScheme), radius: 6, x: 0, y: 2)
                                .matchedGeometryEffect(id: "activeSettingsTabPill", in: sidebarTabNamespace)
                        }
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 11)
            }

            Spacer()

            HStack(spacing: 8) {
                Circle()
                    .fill(store.connectionState == .connected ? Color.green : Color.orange)
                    .frame(width: 7.5, height: 7.5)
                Text("本地引擎 · v\(store.health?.version ?? "0.7.0")")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
        }
    }

    @ViewBuilder
    private func sidebarAccessory(for tab: NativeSettingsTab) -> some View {
        switch tab {
        case .ai:
            Circle()
                .fill(configuredProvidersCount > 0 ? Color.green : Color.secondary.opacity(0.3))
                .frame(width: 6.5, height: 6.5)
        case .models:
            if readyModelsCount > 0 {
                Text("\(readyModelsCount)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(ThemePalette.surfaceInset(for: colorScheme), in: Capsule())
            }
        case .general, .shortcuts:
            EmptyView()
        }
    }

    private func sidebarIcon(for tab: NativeSettingsTab) -> String {
        switch tab {
        case .general: "slider.horizontal.3"
        case .ai: "sparkles"
        case .models: "waveform"
        case .shortcuts: "command"
        }
    }

    private func tabSubtitle(for tab: NativeSettingsTab) -> String {
        switch tab {
        case .general: "可视化主题切换、默认双语流向与本地引擎状态"
        case .ai: "配置整理与翻译工作流的大模型服务商及凭据"
        case .models: "管理本地离线语音识别模型与默认硬件加速首选项"
        case .shortcuts: "工作台审片、行内精修与窗口管理高频快捷键"
        }
    }

    private func loadProviderDrafts() {
        guard let card = selectedProviderCard else { return }
        draftBaseUrl = card.baseUrl
        draftModel = card.model
        draftThinking = card.thinkingEnabled
        draftApiKey = ""
    }

    private var insetCardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(ThemePalette.canvas(for: colorScheme))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ThemePalette.cardStroke(for: colorScheme), lineWidth: 1)
            )
    }

    private func insetTextFieldBox<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .textFieldStyle(.plain)
            .font(.system(size: 13.5))
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(ThemePalette.canvas(for: colorScheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(ThemePalette.cardStroke(for: colorScheme), lineWidth: 1)
                    )
            )
    }

    // MARK: - 1. General Tab (Visual Craft Bento)

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Text("界面外观")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)

                HStack(spacing: 16) {
                    appearancePreviewCard(
                        mode: .light,
                        title: "亮色外观",
                        subtitle: "清透纸感 · 默认推荐"
                    )
                    appearancePreviewCard(
                        mode: .dark,
                        title: "暗色外观",
                        subtitle: "深邃聚焦 · 沉浸审片"
                    )
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("默认双语流向")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 7) {
                            Image(systemName: "globe")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(ThemePalette.accent)
                            Text("视频源语言")
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(1)
                        }
                        HStack(spacing: 8) {
                            Text("语音识别输入")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Picker("源语言", selection: $store.defaultSourceLanguage) {
                                ForEach(LanguageOption.sourceOptions) { opt in
                                    Text(opt.label).tag(opt.code)
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(insetCardBackground)

                    Image(systemName: "arrow.right")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(ThemePalette.accent)
                        .frame(width: 30, height: 30)
                        .background(ThemePalette.accent.opacity(0.11), in: Circle())

                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 7) {
                            Image(systemName: "character.bubble")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(ThemePalette.accent)
                            Text("目标译文")
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(1)
                        }
                        HStack(spacing: 8) {
                            Text("AI 翻译输出")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Picker("目标翻译语言", selection: $store.selectedTargetLanguage) {
                                ForEach(LanguageOption.targetOptions) { opt in
                                    Text(opt.label).tag(opt.code)
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(insetCardBackground)
                }
                .padding(14)
                .layeredCard(cornerRadius: 15)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("本地引擎与存储")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)

                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Image(systemName: "cpu")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ThemePalette.accent)
                            .frame(width: 32, height: 32)
                            .background(ThemePalette.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))

                        Text("本地推理与媒体引擎")
                            .font(.system(size: 14, weight: .medium))

                        Spacer()

                        HStack(spacing: 7) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(store.connectionState == .connected ? Color.green : Color.orange)
                                    .frame(width: 6.5, height: 6.5)
                                Text(store.connectionState.label)
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .padding(.horizontal, 9.5)
                            .padding(.vertical, 4)
                            .background(
                                (store.connectionState == .connected ? Color.green : Color.orange).opacity(0.12),
                                in: Capsule()
                            )

                            Text((store.health?.ffmpegAvailable ?? false) ? "FFmpeg 就绪" : "FFmpeg 待检测")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 9.5)
                                .padding(.vertical, 4)
                                .background(ThemePalette.surfaceInset(for: colorScheme), in: Capsule())

                            let countLabel: String = store.playlistBatches.isEmpty
                                ? "\(store.projects.count) 个项目"
                                : "\(store.projects.count) 独立 · \(store.totalActiveProjectsCount) 活跃"
                            Text(countLabel)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 9.5)
                                .padding(.vertical, 4)
                                .background(ThemePalette.surfaceInset(for: colorScheme), in: Capsule())
                                .help("包含 \(store.projects.count) 个独立项目与 \(store.playlistEpisodesCount) 集播放列表项目")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    if case .error(let errMsg) = store.connectionState {
                        Divider().padding(.leading, 16).opacity(0.45)

                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.red)
                            Text(errMsg)
                                .font(.system(size: 12))
                                .foregroundStyle(.red)
                                .lineLimit(2)
                            Spacer()
                            Button("重启引擎") {
                                store.restartBackend()
                            }
                            .buttonStyle(.glass)
                            .tint(.red)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                    }

                    Divider().padding(.leading, 16).opacity(0.45)

                    HStack(spacing: 12) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ThemePalette.accent)
                            .frame(width: 32, height: 32)
                            .background(ThemePalette.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))

                        VStack(alignment: .leading, spacing: 3) {
                            Text("本地数据目录")
                                .font(.system(size: 14, weight: .medium))
                            Text(store.dataDirectoryURL.path)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer()

                        Button {
                            NSWorkspace.shared.open(store.dataDirectoryURL)
                        } label: {
                            Label("在 Finder 打开", systemImage: "arrow.up.forward.square")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .buttonStyle(.glass)
                        .tint(nil)
                        .controlSize(.small)
                        .fixedSize()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .layeredCard(cornerRadius: 15)
            }
        }
    }

    private func appearancePreviewCard(mode: NativeAppearanceMode, title: String, subtitle: String) -> some View {
        let isSelected = store.appearanceMode == mode
        let isLight = mode == .light
        let winCanvas = isLight ? Color(red: 0.961, green: 0.965, blue: 0.973) : Color(red: 0.085, green: 0.098, blue: 0.130)
        let winSide = isLight ? Color(red: 0.918, green: 0.925, blue: 0.941) : Color(red: 0.118, green: 0.137, blue: 0.180)
        let winCard = isLight ? Color.white : Color(red: 0.155, green: 0.180, blue: 0.235)
        let lineMuted = isLight ? Color.black.opacity(0.10) : Color.white.opacity(0.16)

        return Button {
            withAnimation(ThemePalette.Spring.snappy) {
                store.appearanceMode = mode
            }
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 3.5) {
                            Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 5.5, height: 5.5)
                            Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 5.5, height: 5.5)
                            Circle().fill(Color(red: 0.15, green: 0.78, blue: 0.25)).frame(width: 5.5, height: 5.5)
                        }
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(ThemePalette.accent.opacity(0.85))
                            .frame(height: 7)
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(lineMuted)
                            .frame(width: 34, height: 5.5)
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(lineMuted)
                            .frame(width: 26, height: 5.5)
                        Spacer(minLength: 0)
                    }
                    .padding(8)
                    .frame(width: 60)
                    .background(winSide)

                    VStack(alignment: .leading, spacing: 7) {
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .fill(winCard)
                            .frame(height: 24)
                            .overlay(alignment: .leading) {
                                HStack(spacing: 6) {
                                    RoundedRectangle(cornerRadius: 2).fill(lineMuted).frame(width: 52, height: 5.5)
                                    Spacer()
                                    Capsule().fill(ThemePalette.accent).frame(width: 24, height: 6.5)
                                }
                                .padding(.horizontal, 7)
                            }

                        HStack(spacing: 7) {
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .fill(winCard)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .fill(winCard)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(winCanvas)
                }
                .frame(height: 78)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(ThemePalette.cardStroke(for: colorScheme), lineWidth: 1)
                )

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text(subtitle)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18))
                        .foregroundStyle(isSelected ? ThemePalette.accent : Color.secondary.opacity(0.35))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(ThemePalette.surface(for: colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(
                        isSelected ? ThemePalette.accent : ThemePalette.cardStroke(for: colorScheme),
                        lineWidth: isSelected ? 2 : 1
                    )
            )
            .shadow(color: ThemePalette.cardShadow(for: colorScheme), radius: 8, x: 0, y: 2)
        }
        .buttonStyle(TactilePressButtonStyle())
    }

    // MARK: - 2. AI Providers Tab (2-Stage Pipeline + Brand Chip Grid)

    private var aiProvidersTab: some View {
        VStack(alignment: .leading, spacing: 15) {
            VStack(alignment: .leading, spacing: 8) {
                Text("任务分工流程")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)

                if store.aiProviders.isEmpty {
                    HStack(spacing: 10) {
                        if let err = store.aiProvidersLoadError {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            Text("读取 AI 服务商失败：\(err)")
                                .font(.system(size: 13))
                                .foregroundStyle(.red)
                            Spacer()
                            Button("重试") {
                                Task {
                                    await store.refreshAIProviders()
                                    loadProviderDrafts()
                                }
                            }
                            .buttonStyle(.glass)
                            .tint(nil)
                            .controlSize(.small)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在读取 AI 服务商列表…")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layeredCard(cornerRadius: 15)
                } else {
                    let cleanReady = store.aiProviders.first(where: { $0.providerId == store.aiAssignments.cleanProviderId })?.hasApiKey ?? false
                    let transReady = store.aiProviders.first(where: { $0.providerId == store.aiAssignments.translateProviderId })?.hasApiKey ?? false

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 9) {
                            HStack(spacing: 6) {
                                Text("① 字幕智能整理")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .lineLimit(1)
                                Spacer()
                                Circle()
                                    .fill(cleanReady ? Color.green : Color.orange)
                                    .frame(width: 6.5, height: 6.5)
                                Text(cleanReady ? "已就绪" : "待配密钥")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(cleanReady ? .green : .orange)
                            }
                            HStack {
                                Text("断句与校对")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Picker("字幕整理服务", selection: Binding(
                                    get: { store.aiAssignments.cleanProviderId },
                                    set: { newVal in
                                        Task {
                                            await store.saveAIAssignments(
                                                cleanId: newVal,
                                                translateId: store.aiAssignments.translateProviderId,
                                                contentId: store.aiAssignments.contentProviderId
                                            )
                                        }
                                    }
                                )) {
                                    ForEach(store.aiProviders) { card in
                                        Text(compactProviderLabel(card)).tag(card.providerId)
                                    }
                                }
                                .labelsHidden()
                                .fixedSize()
                            }
                        }
                        .padding(13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .layeredCard(cornerRadius: 14)

                        Image(systemName: "arrow.right")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(ThemePalette.accent)
                            .frame(width: 28, height: 28)
                            .background(ThemePalette.accent.opacity(0.11), in: Circle())

                        VStack(alignment: .leading, spacing: 9) {
                            HStack(spacing: 6) {
                                Text("② 语境双语精译")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .lineLimit(1)
                                Spacer()
                                Circle()
                                    .fill(transReady ? Color.green : Color.orange)
                                    .frame(width: 6.5, height: 6.5)
                                Text(transReady ? "已就绪" : "待配密钥")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(transReady ? .green : .orange)
                            }
                            HStack {
                                Text("上下文翻译")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Picker("字幕翻译服务", selection: Binding(
                                    get: { store.aiAssignments.translateProviderId },
                                    set: { newVal in
                                        Task {
                                            await store.saveAIAssignments(
                                                cleanId: store.aiAssignments.cleanProviderId,
                                                translateId: newVal,
                                                contentId: store.aiAssignments.contentProviderId
                                            )
                                        }
                                    }
                                )) {
                                    ForEach(store.aiProviders) { card in
                                        Text(compactProviderLabel(card)).tag(card.providerId)
                                    }
                                }
                                .labelsHidden()
                                .fixedSize()
                            }
                        }
                        .padding(13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .layeredCard(cornerRadius: 14)
                    }
                }
            }

            if let card = selectedProviderCard {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("服务商凭据与参数")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 4)
                        Spacer()
                        Text("已配 \(configuredProvidersCount) / \(store.aiProviders.count) 家")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }

                    VStack(spacing: 0) {
                        LazyVGrid(
                            columns: Array(repeating: GridItem(.flexible(), spacing: 9), count: 4),
                            spacing: 8
                        ) {
                            ForEach(store.aiProviders) { provider in
                                providerChip(provider)
                            }
                        }
                        .padding(13)

                        Divider().opacity(0.45)

                        HStack {
                            HStack(spacing: 8) {
                                Text(card.name)
                                    .font(.system(size: 14.5, weight: .semibold))
                                Text(card.hasApiKey ? "已配置密钥" : "未配置密钥")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(card.hasApiKey ? .green : .secondary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 3)
                                    .background((card.hasApiKey ? Color.green : Color.gray).opacity(0.12), in: Capsule())

                                let testStatus = card.lastTestStatus.lowercased()
                                if testStatus == "ok" || testStatus == "success" {
                                    Label("连接正常", systemImage: "checkmark.circle.fill")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(.green)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.green.opacity(0.12), in: Capsule())
                                } else if testStatus == "failed" || testStatus == "error" || store.aiProviderTestErrors[card.providerId] != nil {
                                    Label("测试失败", systemImage: "xmark.circle.fill")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(.red)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.red.opacity(0.12), in: Capsule())
                                }
                            }

                            Spacer()

                            if card.lastLatencyMs > 0 && card.lastTestStatus.lowercased() != "failed" {
                                Label("\(card.lastLatencyMs) ms", systemImage: "bolt.fill")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(ThemePalette.accent)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 3.5)
                                    .background(ThemePalette.accent.opacity(0.10), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)

                        if let testErr = store.aiProviderTestErrors[card.providerId], !testErr.isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 11))
                                Text(testErr)
                                    .font(.system(size: 12))
                                    .lineLimit(2)
                                Spacer(minLength: 0)
                            }
                            .foregroundStyle(.red)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                        }

                        Divider().padding(.leading, 16).opacity(0.45)

                        HStack(spacing: 12) {
                            Text("接口地址")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 74, alignment: .leading)
                            insetTextFieldBox {
                                TextField("https://api.deepseek.com/v1", text: $draftBaseUrl)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8.5)

                        Divider().padding(.leading, 16).opacity(0.45)

                        HStack(spacing: 12) {
                            Text("模型名称")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 74, alignment: .leading)
                            insetTextFieldBox {
                                TextField("model-id", text: $draftModel)
                            }
                            if !card.models.isEmpty {
                                Menu("预设") {
                                    ForEach(card.models, id: \.self) { m in
                                        Button(m) {
                                            draftModel = m
                                        }
                                    }
                                }
                                .fixedSize()
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8.5)

                        Divider().padding(.leading, 16).opacity(0.45)

                        HStack(spacing: 12) {
                            Text("API 密钥")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 74, alignment: .leading)
                            insetTextFieldBox {
                                SecureField(card.hasApiKey ? "已保存，留空则保持不变" : "填入 API Key", text: $draftApiKey)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8.5)

                        Divider().padding(.leading, 16).opacity(0.45)

                        HStack(spacing: 10) {
                            if card.supportsThinking {
                                Toggle("深度思考模式", isOn: $draftThinking)
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                    .font(.system(size: 13))
                            }

                            Spacer()

                            Button(isTestingAI ? "测试中…" : "测试连接") {
                                isTestingAI = true
                                let pid = card.providerId
                                let base = draftBaseUrl
                                let mdl = draftModel
                                let key = draftApiKey
                                let thinking = draftThinking
                                Task {
                                    let saved = await store.saveAIProvider(
                                        providerId: pid,
                                        baseUrl: base,
                                        model: mdl,
                                        apiKey: key,
                                        thinkingEnabled: thinking,
                                        silent: true,
                                        toastTarget: .settings
                                    )
                                    guard saved else {
                                        isTestingAI = false
                                        return
                                    }
                                    draftApiKey = ""
                                    await store.testAIProvider(providerId: pid, toastTarget: .settings)
                                    isTestingAI = false
                                }
                            }
                            .buttonStyle(.glass)
                            .tint(nil)
                            .disabled(isTestingAI || draftModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            Button("保存配置") {
                                let pid = card.providerId
                                let base = draftBaseUrl
                                let mdl = draftModel
                                let key = draftApiKey
                                let thinking = draftThinking
                                Task {
                                    let ok = await store.saveAIProvider(
                                        providerId: pid,
                                        baseUrl: base,
                                        model: mdl,
                                        apiKey: key,
                                        thinkingEnabled: thinking
                                    )
                                    if ok {
                                        draftApiKey = ""
                                    }
                                }
                            }
                            .buttonStyle(.glassProminent)
                            .tint(ThemePalette.accent)
                            .disabled(draftModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                    }
                    .layeredCard(cornerRadius: 15)
                }
            }
        }
    }

    private func compactProviderLabel(_ card: AIProviderCard) -> String {
        switch card.providerId {
        case "deepseek": return "DeepSeek"
        case "openai": return "OpenAI"
        case "openrouter": return "OpenRouter"
        case "siliconflow": return "SiliconFlow"
        case "moonshot": return "Moonshot"
        case "dashscope", "qwen": return "通义千问"
        case "gemini": return "Gemini"
        case "custom": return "自定义 API"
        default:
            let stripped = card.name
                .components(separatedBy: "（").first?
                .components(separatedBy: "(").first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? card.name
            return stripped.isEmpty ? card.name : stripped
        }
    }

    private func providerChip(_ provider: AIProviderCard) -> some View {
        let isSelected = provider.providerId == selectedProviderId

        return Button {
            selectedProviderId = provider.providerId
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(provider.hasApiKey ? Color.green : (isSelected ? ThemePalette.accent : Color.secondary.opacity(0.30)))
                    .frame(width: 6.5, height: 6.5)

                Text(compactProviderLabel(provider))
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? ThemePalette.accent : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8.5)
            .background(
                RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                    .fill(isSelected ? ThemePalette.accent.opacity(0.09) : ThemePalette.canvas(for: colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                    .strokeBorder(
                        isSelected ? ThemePalette.accent : ThemePalette.cardStroke(for: colorScheme),
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
        }
        .buttonStyle(TactilePressButtonStyle())
    }

    // MARK: - 3. Models Tab (Hero Banner + Filter Pills + Clean List)

    private var modelsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: "waveform.badge.magnifyingglass")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(ThemePalette.accent)
                    .frame(width: 42, height: 42)
                    .background(ThemePalette.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("当前默认：\(store.displaySelectedModelName)")
                            .font(.system(size: 14.5, weight: .semibold))
                            .lineLimit(1)
                        if let rec = store.models.first(where: { $0.id == store.recommendedModelId }),
                           store.selectedModelId == "auto" {
                            Text("推荐 \(rec.name)")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(ThemePalette.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2.5)
                                .background(ThemePalette.accent.opacity(0.10), in: Capsule())
                                .lineLimit(1)
                        }
                    }

                    Text(activeModelHeroSubtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if store.selectedModelId == "auto" {
                    Text("自动推荐中")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(ThemePalette.accent)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(ThemePalette.accent.opacity(0.11), in: Capsule())
                        .fixedSize()
                } else {
                    Button("恢复自动推荐") {
                        store.resetToAutoModel(toastTarget: .settings)
                    }
                    .buttonStyle(.glass)
                    .tint(nil)
                    .controlSize(.small)
                    .fixedSize()
                }
            }
            .padding(15)
            .layeredCard(cornerRadius: 15)

            HStack(spacing: 10) {
                Picker("筛选模型", selection: $modelFilter) {
                    Text("精选推荐").tag(ModelFilterMode.curated)
                    Text("已就绪 (\(readyModelsCount))").tag(ModelFilterMode.ready)
                    Text("全部 (\(store.models.count))").tag(ModelFilterMode.all)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Spacer()

                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    TextField("搜索模型或语种…", text: $modelSearchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                    if !modelSearchText.isEmpty {
                        Button {
                            modelSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除模型搜索")
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6.5)
                .frame(width: 210)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(ThemePalette.surface(for: colorScheme))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(ThemePalette.cardStroke(for: colorScheme), lineWidth: 1)
                        )
                )
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    if filteredModels.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "tray")
                                .font(.system(size: 24, weight: .light))
                                .foregroundStyle(.secondary)
                            Text(modelFilter == .ready ? "暂未缓存任何本地模型，可切换到「精选推荐」查看" : "没有找到匹配的语音识别模型")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                            if modelFilter != .all || !modelSearchText.isEmpty {
                                Button("查看全部 \(store.models.count) 项模型") {
                                    modelFilter = .all
                                    modelSearchText = ""
                                }
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.small)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                    } else {
                        ForEach(Array(filteredModels.enumerated()), id: \.element.id) { idx, model in
                            ModelCatalogRowView(
                                model: model,
                                isDefault: store.selectedModelId == model.id,
                                subtitle: formattedModelSubtitle(model),
                                prepareTask: store.activeModelPrepareTask(for: model.id),
                                onDownload: { runtimeId in
                                    Task {
                                        await store.prepareTranscriptionModel(
                                            model,
                                            runtime: runtimeId,
                                            toastTarget: .settings
                                        )
                                    }
                                },
                                onPauseResumeTask: { taskId, isPaused in
                                    Task {
                                        if isPaused {
                                            await store.resumeTask(taskId, toastTarget: .settings)
                                        } else {
                                            await store.pauseTask(taskId, toastTarget: .settings)
                                        }
                                    }
                                },
                                onCancelTask: { taskId in
                                    Task { await store.cancelTask(taskId, toastTarget: .settings) }
                                },
                                onSelect: {
                                    store.selectTranscriptionModel(model.id)
                                    store.showToast("已设默认转写模型：\(model.name)", severity: .success, target: .settings)
                                }
                            )

                            if idx < filteredModels.count - 1 {
                                Divider().padding(.leading, 62).opacity(0.45)
                            }
                        }
                    }
                }
                .layeredCard(cornerRadius: 15)
                .padding(.bottom, 4)
            }
            .frame(maxHeight: .infinity)
        }
    }

    private var activeModelHeroSubtitle: String {
        if store.selectedModelId == "auto" {
            return "根据 Apple Silicon 与视频语种自动选择高精度本地模型"
        }
        return formattedModelSubtitle(activeModelInfo)
    }

    private func formattedModelSubtitle(_ model: TranscriptionModelInfo?) -> String {
        guard let model else { return "已选择自定义离线转写模型" }
        var parts: [String] = []
        if let size = model.sizeLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !size.isEmpty {
            parts.append(size)
        }
        if let purpose = model.purpose?.trimmingCharacters(in: .whitespacesAndNewlines), !purpose.isEmpty {
            parts.append(purpose)
        }
        if parts.isEmpty {
            return "本地离线语音识别模型"
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 4. Shortcuts Tab (Symmetrical 5x5 3D Keycap Bento)

    private var shortcutsTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                shortcutCategoryCard(
                    title: "播放与审片",
                    icon: "play.circle.fill",
                    rows: [
                        ("播放 / 暂停视频", ["Space"]),
                        ("快退 / 快进 5 秒", ["←", "→"]),
                        ("微调快退 / 快进 1 秒", ["⇧", "← / →"]),
                        ("切换上一句 / 下一句", ["↑", "↓"]),
                        ("重播 / 剧场 / 全屏", ["R", "T", "F"])
                    ]
                )

                shortcutCategoryCard(
                    title: "字幕精修与全局",
                    icon: "keyboard.fill",
                    rows: [
                        ("进入或保存行内编辑", ["↩"]),
                        ("退出输入回审片态", ["Esc"]),
                        ("保存当前句精修", ["⌘", "S"]),
                        ("撤销 / 重做修改", ["⌘Z", "⇧⌘Z"]),
                        ("打开设置 / 关闭工作台", ["⌘,", "⌘W"])
                    ]
                )
            }

            HStack(spacing: 12) {
                Image(systemName: "keyboard.badge.eye")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(ThemePalette.accent)
                    .frame(width: 34, height: 34)
                    .background(ThemePalette.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                Text("审片流提示：未聚焦输入框时可直接按 ↑ / ↓ 逐句核对、按 R 重播当前句，双击任意台词或按 ↩ 进入编辑后按 Esc 即可退回键盘审片。")
                    .font(.system(size: 12.5))
                    .lineSpacing(2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .layeredCard(cornerRadius: 15)
        }
    }

    private func shortcutCategoryCard(title: String, icon: String, rows: [(desc: String, keys: [String])]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(ThemePalette.accent)
                Text(title)
                    .font(.system(size: 14.5, weight: .semibold))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider().opacity(0.45)

            ForEach(Array(rows.enumerated()), id: \.offset) { idx, row in
                HStack(spacing: 8) {
                    Text(row.desc)
                        .font(.system(size: 13))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    HStack(spacing: 4.5) {
                        ForEach(row.keys, id: \.self) { key in
                            keycapBadge(key)
                        }
                    }
                    .fixedSize()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10.5)

                if idx < rows.count - 1 {
                    Divider().padding(.leading, 16).opacity(0.45)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .layeredCard(cornerRadius: 15)
    }

    private func keycapBadge(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .foregroundStyle(.primary)
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(colorScheme == .dark ? Color(red: 0.165, green: 0.190, blue: 0.245) : Color.white)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .strokeBorder(ThemePalette.cardStroke(for: colorScheme), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.12), radius: 0, x: 0, y: 2)
    }
}
