import AppKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class BackendStore: ObservableObject {
    enum ConnectionState: Equatable {
        case starting
        case connected
        case error(String)

        var label: String {
            switch self {
            case .starting: "引擎启动中"
            case .connected: "引擎就绪"
            case .error: "引擎异常"
            }
        }
    }

    @Published var connectionState: ConnectionState = .starting
    @Published var health: HealthStatus?
    @Published var projects: [Project] = []
    @Published var trashedProjects: [Project] = []
    @Published var playlistBatches: [PlaylistBatchDetail] = []
    @Published var expandedPlaylistIds: Set<String> = []
    @Published var collapsedPlaylistIds: Set<String> = []
    @Published var inlineLinkBarExpanded: Bool = false
    @Published var linkFocusRequestID: Int = 0
    @Published var activeProject: Project?
    @Published var segments: [SubtitleSegment] = []
    @Published var globalTasks: [TaskStatus] = []
    @Published private(set) var activeTaskByProjectId: [String: TaskStatus] = [:]
    @Published private(set) var currentPrimaryTask: TaskStatus?
    @Published var dismissedTaskBannerIds: Set<String> = []
    @Published var models: [TranscriptionModelInfo] = []
    @Published var recommendedModelId: String = "auto"

    @Published var studioMode: StudioWorkspaceMode = .subtitles
    @Published var libraryTab: LibraryTabMode = .projects {
        didSet { rebuildLibraryDerivedState() }
    }
    @Published var librarySort: LibrarySortOption = .updatedDesc {
        didSet { rebuildLibraryDerivedState() }
    }
    @Published var compactListMode: Bool = false
    @Published var subtitleStyle = SubtitleStyleConfig() {
        didSet { persistSubtitleStyle() }
    }
    @Published var collapsedGroups: Set<String> = []
    @Published var isTheaterMode: Bool = false
    @Published var isPlayerFullscreen: Bool = false
    @Published var heroHiddenProjectId: String? = nil
    @Published var libraryScrollRevealRequest: LibraryScrollRevealRequest? = nil
    @Published var searchQuery: String = "" {
        didSet { rebuildLibraryDerivedState() }
    }
    @Published var subtitleSearchQuery: String = ""
    @Published private(set) var derivedGroupedSections: [LibraryGroupSection] = []
    @Published private(set) var derivedFilteredPlaylists: [FilteredPlaylistEntry] = []
    @Published private(set) var derivedTrashProjects: [Project] = []
    @Published var inspectorVisible: Bool = false
    @Published var inspectorTab: InspectorTab = .workflow
    @Published var settingsWindowRequestID = UUID()
    @Published var settingsTab: NativeSettingsTab = .general
    @Published var appearanceMode: NativeAppearanceMode = .light {
        didSet {
            UserDefaults.standard.set(appearanceMode.rawValue, forKey: Self.appearanceModeDefaultsKey)
        }
    }

    @Published var aiProviders: [AIProviderCard] = []
    @Published var aiProvidersLoaded: Bool = false
    @Published var aiProvidersLoadError: String? = nil
    @Published var aiProviderTestErrors: [String: String] = [:]
    @Published var aiAssignments = AIAssignments(
        cleanProviderId: "deepseek",
        translateProviderId: "deepseek",
        contentProviderId: "deepseek"
    )
    @Published var qualityIssues: [QualityIssue] = []
    @Published var jumpSegmentRequest: (index: Int, id: UUID)?

    @Published var selectedModelId: String = "auto" {
        didSet {
            guard !suppressSettingsSync, oldValue != selectedModelId else { return }
            UserDefaults.standard.set(selectedModelId, forKey: Self.defaultModelDefaultsKey)
            scheduleAppSettingsSync()
        }
    }
    @Published var selectedRuntimeId: String = "" {
        didSet {
            guard !suppressSettingsSync, oldValue != selectedRuntimeId else { return }
            if let effModel = effectiveSelectedModel {
                if !selectedRuntimeId.isEmpty {
                    transcriptionRuntimeByModel[effModel.id] = selectedRuntimeId
                }
            } else if selectedModelId != "auto" && !selectedRuntimeId.isEmpty {
                transcriptionRuntimeByModel[selectedModelId] = selectedRuntimeId
            }
            UserDefaults.standard.set(selectedRuntimeId, forKey: Self.defaultRuntimeDefaultsKey)
            UserDefaults.standard.set(transcriptionRuntimeByModel, forKey: Self.runtimeByModelDefaultsKey)
            scheduleAppSettingsSync()
        }
    }
    @Published var defaultSourceLanguage: String = "auto" {
        didSet {
            guard !suppressSettingsSync, oldValue != defaultSourceLanguage else { return }
            UserDefaults.standard.set(defaultSourceLanguage, forKey: Self.defaultSourceLanguageDefaultsKey)
            if activeProject == nil {
                selectedSourceLanguage = defaultSourceLanguage
            }
            scheduleAppSettingsSync()
        }
    }
    @Published var selectedSourceLanguage: String = "auto"
    @Published var selectedTargetLanguage: String = "zh" {
        didSet {
            guard !suppressSettingsSync, oldValue != selectedTargetLanguage else { return }
            let normalized = LanguageOption.normalizedTargetCode(selectedTargetLanguage, fallback: "zh")
            UserDefaults.standard.set(normalized, forKey: Self.defaultTargetLanguageDefaultsKey)
            scheduleAppSettingsSync()
        }
    }
    @Published var enableCleanAfterTranscribe: Bool = false
    @Published var enableTranslateAfterTranscribe: Bool = false
    @Published var textProcessingConsentGranted: Bool = false
    @Published var pendingCloudConsent: CloudConsentRequest?

    @Published var toastBanner: ToastBanner?
    @Published var settingsToastBanner: ToastBanner?
    var toastMessage: String? { toastBanner?.message }
    @Published var isBusyOperation: Bool = false
    @Published var busyHint: String?
    @Published var autoTranscribeOnLinkImport: Bool = true {
        didSet {
            UserDefaults.standard.set(autoTranscribeOnLinkImport, forKey: Self.autoTranscribeLinkDefaultsKey)
        }
    }
    @Published var pendingCandidates: [TranscriptionCandidateRun] = []
    @Published private(set) var renderedExportSignatureByProjectId: [String: String] = [:]
    @Published private(set) var renderedExportBilingualByProjectId: [String: Bool] = [:]

    private(set) var lastInitialLoadMs: Double?

    private var port: UInt16 = 0
    private var token: String = ""
    private var backendPid: pid_t = 0
    private var processExitSource: DispatchSourceProcess?
    private var stdinWriteHandle: FileHandle?
    private var pollTask: Task<Void, Never>?
    private var pollWakeContinuation: CheckedContinuation<Void, Never>?
    private var pollSleepTask: Task<Void, Never>?
    private var lastTasksVersion: Int = 0
    private var lastActiveProjectsSyncAt: CFAbsoluteTime = 0
    private var lastActiveSegmentsSyncAt: CFAbsoluteTime = 0
    private var lastObservedDraftCount: Int = 0
    private var cancelledAutoTranscodeProjects: Set<String> = []
    private var toastTask: Task<Void, Never>?
    private var settingsToastTask: Task<Void, Never>?
    private let imageCache = NSCache<NSString, NSImage>()
    private var inFlightThumbnails: [String: Task<NSImage?, Never>] = [:]
    private var segmentsCache: [String: [SubtitleSegment]] = [:]
    private var qualityCache: [String: [QualityIssue]] = [:]
    private var projectStyleCache: [String: SubtitleStyleConfig] = [:]
    private var dismissedCandidateIds: Set<String> = []
    private var autoTranscodeRequestedProjects: Set<String> = []
    private var seenTerminalTaskIds: Set<String> = []
    private var didSeedInitialTasks: Bool = false
    private var inFlightModelPrepares: [String: String] = [:]
    private var transcriptionRuntimeByModel: [String: String] = [:]
    private var pendingRenderSignatures: [String: (signature: String, bilingual: Bool)] = [:]
    private var suppressSettingsSync: Bool = false
    private var suppressStylePersist: Bool = false
    private var appSettingsSyncTask: Task<Void, Never>?
    private var projectStyleSyncTask: Task<Void, Never>?

    private static let subtitleStyleDefaultsKey = "subtitle_factory_native_subtitle_style_v1"
    private static let autoTranscribeLinkDefaultsKey = "subtitle_factory_auto_transcribe_link_v1"
    private static let defaultTargetLanguageDefaultsKey = "subtitle_factory_default_target_language_v1"
    private static let defaultSourceLanguageDefaultsKey = "subtitle_factory_default_source_language_v1"
    private static let defaultModelDefaultsKey = "subtitle_factory_default_model_v1"
    private static let defaultRuntimeDefaultsKey = "subtitle_factory_default_runtime_v1"
    private static let runtimeByModelDefaultsKey = "subtitle_factory_runtime_by_model_v1"
    private static let appearanceModeDefaultsKey = "subtitle_factory_appearance_mode_v1"
    private static let textConsentDefaultsKey = "subtitle_factory_text_consent_v1"
    private static let renderedSigDefaultsKey = "subtitle_factory_rendered_signatures_v1"
    private static let renderedBilingualDefaultsKey = "subtitle_factory_rendered_bilingual_v1"

    init() {
        imageCache.countLimit = 300
        suppressSettingsSync = true
        suppressStylePersist = true
        defer {
            suppressSettingsSync = false
            suppressStylePersist = false
        }
        if let savedAppearance = UserDefaults.standard.string(forKey: Self.appearanceModeDefaultsKey),
           let mode = NativeAppearanceMode(rawValue: savedAppearance) {
            appearanceMode = mode
        }
        if UserDefaults.standard.object(forKey: Self.autoTranscribeLinkDefaultsKey) != nil {
            autoTranscribeOnLinkImport = UserDefaults.standard.bool(forKey: Self.autoTranscribeLinkDefaultsKey)
        }
        if let savedSource = UserDefaults.standard.string(forKey: Self.defaultSourceLanguageDefaultsKey),
           !savedSource.isEmpty {
            defaultSourceLanguage = savedSource
            selectedSourceLanguage = savedSource
        }
        if let savedTarget = UserDefaults.standard.string(forKey: Self.defaultTargetLanguageDefaultsKey) {
            selectedTargetLanguage = LanguageOption.normalizedTargetCode(savedTarget, fallback: "zh")
        }
        if let savedModel = UserDefaults.standard.string(forKey: Self.defaultModelDefaultsKey),
           !savedModel.isEmpty {
            selectedModelId = savedModel
        }
        if let savedRuntime = UserDefaults.standard.string(forKey: Self.defaultRuntimeDefaultsKey) {
            selectedRuntimeId = savedRuntime
        }
        if let savedMap = UserDefaults.standard.dictionary(forKey: Self.runtimeByModelDefaultsKey) as? [String: String] {
            transcriptionRuntimeByModel = savedMap
        }
        if UserDefaults.standard.object(forKey: Self.textConsentDefaultsKey) != nil {
            textProcessingConsentGranted = UserDefaults.standard.bool(forKey: Self.textConsentDefaultsKey)
        }
        if let savedSigs = UserDefaults.standard.dictionary(forKey: Self.renderedSigDefaultsKey) as? [String: String] {
            renderedExportSignatureByProjectId = savedSigs
        }
        if let savedBi = UserDefaults.standard.dictionary(forKey: Self.renderedBilingualDefaultsKey) as? [String: Bool] {
            renderedExportBilingualByProjectId = savedBi
        }
        if let data = UserDefaults.standard.data(forKey: Self.subtitleStyleDefaultsKey),
           let decoded = try? JSONDecoder().decode(SubtitleStyleConfig.self, from: data) {
            subtitleStyle = decoded
        }
    }

    private func persistSubtitleStyle() {
        let isDebugSnapshot = ProcessInfo.processInfo.environment["SUBTITLE_FACTORY_DEBUG_SNAPSHOT_DIR"] != nil
        if !isDebugSnapshot, let encoded = try? JSONEncoder().encode(subtitleStyle) {
            UserDefaults.standard.set(encoded, forKey: Self.subtitleStyleDefaultsKey)
        }
        guard !suppressStylePersist, !isDebugSnapshot, let pid = activeProject?.id else { return }
        projectStyleCache[pid] = subtitleStyle
        let snapshot = subtitleStyle.toBackendStyleDictionary()
        projectStyleSyncTask?.cancel()
        projectStyleSyncTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self, self.connectionState == .connected else { return }
            try? await self.requestVoid(
                "/api/projects/\(pid)/style",
                method: "PUT",
                body: ["settings": snapshot]
            )
        }
    }

    private func scheduleAppSettingsSync() {
        guard connectionState == .connected,
              ProcessInfo.processInfo.environment["SUBTITLE_FACTORY_DEBUG_SNAPSHOT_DIR"] == nil else { return }
        appSettingsSyncTask?.cancel()
        appSettingsSyncTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.persistAppSettingsToBackend()
        }
    }

    func persistAppSettingsToBackend() async {
        guard connectionState == .connected else { return }
        let normalizedTarget = LanguageOption.normalizedTargetCode(selectedTargetLanguage, fallback: "zh")
        var payload: [String: Any] = [
            "default_model": selectedModelId,
            "source_language": defaultSourceLanguage,
            "translation_target_language": normalizedTarget
        ]
        if !transcriptionRuntimeByModel.isEmpty {
            payload["transcription_runtime_by_model"] = transcriptionRuntimeByModel
        }
        try? await requestVoid("/api/settings/app", method: "PUT", body: payload)
    }

    func refreshAppSettings() async {
        do {
            let resp: AppSettingsResponse = try await requestJSON("/api/settings/app")
            suppressSettingsSync = true
            defer { suppressSettingsSync = false }
            if let defModel = resp.settings.defaultModel, !defModel.isEmpty {
                selectedModelId = defModel
                UserDefaults.standard.set(defModel, forKey: Self.defaultModelDefaultsKey)
            }
            if let srcLang = resp.settings.sourceLanguage, !srcLang.isEmpty {
                defaultSourceLanguage = srcLang
                UserDefaults.standard.set(srcLang, forKey: Self.defaultSourceLanguageDefaultsKey)
                if activeProject == nil {
                    selectedSourceLanguage = srcLang
                }
            }
            if let tgtLang = resp.settings.translationTargetLanguage, !tgtLang.isEmpty {
                let normalized = LanguageOption.normalizedTargetCode(tgtLang, fallback: "zh")
                selectedTargetLanguage = normalized
                UserDefaults.standard.set(normalized, forKey: Self.defaultTargetLanguageDefaultsKey)
            }
            if let map = resp.settings.transcriptionRuntimeByModel {
                transcriptionRuntimeByModel = map
                UserDefaults.standard.set(map, forKey: Self.runtimeByModelDefaultsKey)
            }
        } catch {
            // Retain local UserDefaults preferences if backend settings aren't reachable yet.
        }
    }

    func refreshCloudAuthorizations() async {
        do {
            let resp: CloudAuthorizationsResponse = try await requestJSON("/api/cloud-authorizations")
            if let auth = resp.authorizations.first(where: { $0.capability == "text_processing" }) {
                textProcessingConsentGranted = auth.granted
                UserDefaults.standard.set(auth.granted, forKey: Self.textConsentDefaultsKey)
            }
        } catch {
            // Optional during startup.
        }
    }

    func grantTextProcessingConsent(providerId: String) async {
        textProcessingConsentGranted = true
        UserDefaults.standard.set(true, forKey: Self.textConsentDefaultsKey)
        try? await requestVoid(
            "/api/cloud-authorizations/text_processing",
            method: "PUT",
            body: [
                "provider_id": providerId,
                "granted": true,
                "disclosure_version": "1"
            ]
        )
    }

    func confirmPendingCloudConsent(_ request: CloudConsentRequest? = nil) async {
        guard let req = request ?? pendingCloudConsent else { return }
        if pendingCloudConsent?.id == req.id {
            pendingCloudConsent = nil
        }
        await grantTextProcessingConsent(providerId: req.providerId)
        switch req.action {
        case .clean(let project):
            await runAIClean(for: project, skipConsentCheck: true)
        case .translate(let project):
            await runAITranslate(for: project, skipConsentCheck: true)
        case .workflow(let project):
            await startTranscriptionWorkflow(for: project, skipConsentCheck: true)
        }
    }

    func cancelPendingCloudConsent() {
        pendingCloudConsent = nil
    }

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    private lazy var urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 600
        return URLSession(configuration: cfg)
    }()

    var baseURL: String {
        port > 0 ? "http://127.0.0.1:\(port)" : ""
    }

    var activeTasksCount: Int {
        globalTasks.filter(\.isActive).count
    }

    var activeProjectTasks: [TaskStatus] {
        guard let pid = activeProject?.id else { return [] }
        return globalTasks.filter { $0.projectId == pid }
    }

    var currentRunningTask: TaskStatus? {
        globalTasks.first(where: \.isActive)
    }

    var prominentBannerTask: TaskStatus? {
        if let pid = activeProject?.id {
            if let projActive = activeTaskByProjectId[pid] {
                return projActive
            }
            if let active = currentPrimaryTask, active.isActive {
                return active
            }
            // Scope error banners strictly to the currently open project.
            return globalTasks.first { task in
                task.projectId == pid && task.status == "failed" && !dismissedTaskBannerIds.contains(task.id)
            }
        }
        if let active = currentPrimaryTask {
            return active
        }
        return globalTasks.first { task in
            task.status == "failed" && !dismissedTaskBannerIds.contains(task.id)
        }
    }

    func activeTask(for projectId: String) -> TaskStatus? {
        activeTaskByProjectId[projectId]
    }

    func findProject(byId projectId: String) -> Project? {
        guard !projectId.isEmpty else { return nil }
        if let active = activeProject, active.id == projectId {
            return active
        }
        if let proj = projects.first(where: { $0.id == projectId }) {
            return proj
        }
        for detail in playlistBatches {
            if let match = detail.items.compactMap(\.project).first(where: { $0.id == projectId }) {
                return match
            }
        }
        return nil
    }

    func findPlaylistItem(forProjectId projectId: String) -> (batchId: String, item: PlaylistBatchItem)? {
        guard !projectId.isEmpty else { return nil }
        for detail in playlistBatches {
            if let match = detail.items.first(where: { $0.projectId == projectId || $0.project?.id == projectId }) {
                return (detail.batch.id, match)
            }
        }
        return nil
    }

    func projectTitle(for projectId: String) -> String {
        if let proj = findProject(byId: projectId) {
            return proj.title
        }
        if let pair = findPlaylistItem(forProjectId: projectId) {
            return pair.item.title
        }
        return "后台任务"
    }

    func dismissTaskBanner(_ taskId: String) {
        dismissedTaskBannerIds.insert(taskId)
    }

    func openTaskProject(_ task: TaskStatus) {
        if let target = findProject(byId: task.projectId) {
            openProject(target)
        }
    }

    func retryGlobalTask(_ task: TaskStatus) async {
        dismissedTaskBannerIds.insert(task.id)
        if let proj = findProject(byId: task.projectId) {
            await retryTask(task, for: proj)
            return
        }
        if let pair = findPlaylistItem(forProjectId: task.projectId) {
            await retryPlaylistItem(batchId: pair.batchId, itemId: pair.item.id)
            return
        }
        if task.type == "prepare_model",
           let mid = task.details?.modelId,
           let model = models.first(where: { $0.id == mid }) {
            await prepareTranscriptionModel(model)
            return
        }
        showToast("未找到对应的项目或批次，无法重试", severity: .error)
    }

    func applyDebugSnapshotTasksJSON(_ json: String) {
        guard ProcessInfo.processInfo.environment["SUBTITLE_FACTORY_DEBUG_SNAPSHOT_DIR"] != nil,
              let data = json.data(using: .utf8),
              let decoded = try? decoder.decode([TaskStatus].self, from: data) else {
            return
        }
        globalTasks = decoded
        rebuildTaskDerivedState()
    }

    private func rebuildTaskDerivedState() {
        var map: [String: TaskStatus] = [:]
        for task in globalTasks where task.isActive && !task.projectId.isEmpty {
            if let existing = map[task.projectId] {
                if task.status == "running" && existing.status != "running" {
                    map[task.projectId] = task
                }
            } else {
                map[task.projectId] = task
            }
        }
        activeTaskByProjectId = map

        if let pid = activeProject?.id, let projActive = map[pid] {
            currentPrimaryTask = projActive
        } else if let running = globalTasks.first(where: { $0.status == "running" }) {
            currentPrimaryTask = running
        } else {
            currentPrimaryTask = globalTasks.first(where: \.isActive)
        }
    }

    var visiblePendingCandidates: [TranscriptionCandidateRun] {
        pendingCandidates.filter { $0.status == "candidate" && !dismissedCandidateIds.contains($0.id) }
    }

    var totalSubtitlesCount: Int {
        projects.reduce(0) { $0 + $1.segmentsCount }
    }

    var playlistEpisodesCount: Int {
        let standaloneIds = Set(projects.map(\.id))
        var seen = standaloneIds
        var count = 0
        for detail in playlistBatches {
            for item in detail.items {
                if let pid = item.project?.id ?? item.projectId {
                    if !seen.contains(pid) {
                        seen.insert(pid)
                        count += 1
                    }
                }
            }
        }
        return count
    }

    var totalActiveProjectsCount: Int {
        projects.count + playlistEpisodesCount
    }

    var dataDirectoryURL: URL {
        if let envDataDir = ProcessInfo.processInfo.environment["SUBTITLE_FACTORY_DATA_DIR"],
           !envDataDir.isEmpty {
            return URL(fileURLWithPath: envDataDir)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.subtitlefactory.desktop/data")
    }

    /// Resolves the concrete transcription model for the current selection & source language.
    func effectiveModel(for language: String? = nil) -> TranscriptionModelInfo? {
        let lang = language ?? selectedSourceLanguage
        if selectedModelId != "auto" {
            if let exact = models.first(where: { $0.id == selectedModelId }) {
                return exact
            }
        }
        if let rec = models.first(where: {
            $0.id == recommendedModelId && $0.hasAvailableRuntime && $0.supportsLanguage(lang)
        }) {
            return rec
        }
        // Prefer ready Apple Silicon models that support the requested language.
        let readyCompatible = models.filter { $0.effectiveReady && $0.hasAvailableRuntime && $0.supportsLanguage(lang) }
        for preferredRT in TranscriptionModelInfo.appleSiliconRuntimePriority {
            if let match = readyCompatible.first(where: { $0.preferredReadyRuntimeId == preferredRT }) {
                return match
            }
        }
        if let anyReady = readyCompatible.first {
            return anyReady
        }
        if let small = models.first(where: { $0.id == "small" && $0.hasAvailableRuntime }) {
            return small
        }
        return models.first(where: { $0.hasAvailableRuntime && $0.supportsLanguage(lang) }) ?? models.first
    }

    var effectiveSelectedModel: TranscriptionModelInfo? {
        effectiveModel(for: selectedSourceLanguage)
    }

    func resolvedModelAndRuntime(for language: String? = nil) -> (modelId: String, runtimeId: String) {
        let lang = language ?? selectedSourceLanguage
        guard let model = effectiveModel(for: lang) else {
            return (selectedModelId, selectedRuntimeId.isEmpty ? "auto" : selectedRuntimeId)
        }
        let availableRuntimes = (model.runtimes ?? []).filter(\.available)
        let runtimeId: String
        if !selectedRuntimeId.isEmpty, availableRuntimes.contains(where: { $0.id == selectedRuntimeId }) {
            runtimeId = selectedRuntimeId
        } else {
            let remembered = transcriptionRuntimeByModel[model.id]
            runtimeId = model.bestRuntimeId(remembered: remembered)
        }
        return (model.id, runtimeId.isEmpty ? "auto" : runtimeId)
    }

    func resetToAutoModel(toastTarget: ToastTarget = .main) {
        suppressSettingsSync = true
        selectedModelId = "auto"
        if let eff = effectiveModel(for: selectedSourceLanguage) {
            let bestRT = eff.bestRuntimeId(remembered: transcriptionRuntimeByModel[eff.id])
            selectedRuntimeId = bestRT
            transcriptionRuntimeByModel[eff.id] = bestRT
        } else {
            selectedRuntimeId = "auto"
        }
        suppressSettingsSync = false
        UserDefaults.standard.set(selectedModelId, forKey: Self.defaultModelDefaultsKey)
        UserDefaults.standard.set(selectedRuntimeId, forKey: Self.defaultRuntimeDefaultsKey)
        UserDefaults.standard.set(transcriptionRuntimeByModel, forKey: Self.runtimeByModelDefaultsKey)
        scheduleAppSettingsSync()
        showToast("已恢复自动推荐转写模型", severity: .success, target: toastTarget)
    }

    func selectTranscriptionModel(_ modelId: String, runtime: String? = nil) {
        suppressSettingsSync = true
        selectedModelId = modelId
        if let eff = effectiveModel(for: selectedSourceLanguage) {
            let chosenRT = runtime ?? eff.bestRuntimeId(remembered: transcriptionRuntimeByModel[eff.id])
            selectedRuntimeId = chosenRT
            if !chosenRT.isEmpty {
                transcriptionRuntimeByModel[eff.id] = chosenRT
            }
        } else if let runtime, !runtime.isEmpty {
            selectedRuntimeId = runtime
        }
        suppressSettingsSync = false
        UserDefaults.standard.set(selectedModelId, forKey: Self.defaultModelDefaultsKey)
        UserDefaults.standard.set(selectedRuntimeId, forKey: Self.defaultRuntimeDefaultsKey)
        UserDefaults.standard.set(transcriptionRuntimeByModel, forKey: Self.runtimeByModelDefaultsKey)
        scheduleAppSettingsSync()
    }

    var displaySelectedModelName: String {
        if selectedModelId == "auto" {
            if let eff = effectiveSelectedModel {
                return "自动（\(eff.name)）"
            }
            return "自动推荐"
        }
        return models.first(where: { $0.id == selectedModelId })?.name ?? selectedModelId
    }

    var activeCleanProviderSummary: String {
        providerSummary(for: aiAssignments.cleanProviderId)
    }

    var activeTranslateProviderSummary: String {
        providerSummary(for: aiAssignments.translateProviderId)
    }

    var activeAIServicesSummary: String {
        if aiAssignments.cleanProviderId == aiAssignments.translateProviderId {
            return providerSummary(for: aiAssignments.cleanProviderId)
        }
        return "整理：\(providerShortName(for: aiAssignments.cleanProviderId)) · 翻译：\(providerShortName(for: aiAssignments.translateProviderId))"
    }

    private func providerSummary(for pid: String) -> String {
        guard let card = aiProviders.first(where: { $0.providerId == pid }) else {
            return "未配置"
        }
        if !card.hasApiKey {
            return "\(card.name) · 未配置密钥"
        }
        return "\(card.name) · \(card.model)"
    }

    private func providerShortName(for pid: String) -> String {
        aiProviders.first(where: { $0.providerId == pid })?.name ?? pid
    }

    func sanitizeUserFacingMessage(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        let removedPhrases = [
            "请复制脱敏诊断信息并反馈",
            "请复制脱敏诊断信息后反馈",
            "请复制脱敏诊断信息",
            "可复制脱敏诊断信息",
            "复制脱敏诊断信息",
            "脱敏诊断信息",
            "加入术语表或"
        ]
        for phrase in removedPhrases {
            text = text.replacingOccurrences(of: phrase, with: "")
        }
        text = text.replacingOccurrences(of: "AI 与转写", with: "任务与工具")
        text = text.replacingOccurrences(of: "术语表", with: "字幕编辑")
        text = text.replacingOccurrences(of: "移入废纸篓", with: "移入回收站")
        text = text.replacingOccurrences(of: "；。", with: "。")
        text = text.replacingOccurrences(of: "，。", with: "。")
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " ；，。,."))
        return text
    }

    func sanitizedSuggestion(error: String?, suggestion: String?) -> String? {
        guard let rawSuggestion = suggestion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawSuggestion.isEmpty else {
            return nil
        }
        let cleanErr = (error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // Suppress contradictory fallback suggestion when error says model was not switched.
        if (cleanErr.contains("未改用") || cleanErr.contains("不支持"))
            && (rawSuggestion.contains("已切换到") || rawSuggestion.contains("已切换至")) {
            return "请在「任务与工具」面板切换支持该语言的转写模型，或将源语言设为「自动检测」。"
        }
        let cleaned = sanitizeUserFacingMessage(rawSuggestion)
        return cleaned.isEmpty ? nil : cleaned
    }

    func openSettings(tab: NativeSettingsTab = .general) {
        settingsTab = tab
        settingsWindowRequestID = UUID()
    }

    func jumpToSegment(index: Int) {
        jumpSegmentRequest = (index, UUID())
    }

    func startIfNeeded() {
        guard backendPid == 0 else { return }
        launchBackendProcess()
    }

    func restartBackend() {
        shutdown()
        launchBackendProcess()
    }

    func shutdown() {
        pollTask?.cancel()
        pollTask = nil
        pollSleepTask?.cancel()
        pollSleepTask = nil
        pollWakeContinuation?.resume()
        pollWakeContinuation = nil
        processExitSource?.cancel()
        processExitSource = nil
        if let handle = stdinWriteHandle {
            try? handle.close()
            stdinWriteHandle = nil
        }
        if backendPid > 1 {
            let target = backendPid
            backendPid = 0
            Darwin.kill(-target, SIGTERM)
            var status: Int32 = 0
            _ = waitpid(target, &status, WNOHANG)
        }
    }

    func showToast(
        _ message: String,
        severity: ToastSeverity = .success,
        durationSeconds: Double = 3.0,
        target: ToastTarget = .main
    ) {
        let cleanMessage = sanitizeUserFacingMessage(message)
        let banner = ToastBanner(message: cleanMessage.isEmpty ? message : cleanMessage, severity: severity)
        switch target {
        case .main:
            toastBanner = banner
            toastTask?.cancel()
            toastTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(durationSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.toastBanner = nil
            }
        case .settings:
            settingsToastBanner = banner
            settingsToastTask?.cancel()
            settingsToastTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(durationSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.settingsToastBanner = nil
            }
        }
    }

    // MARK: - Process Lifecycle

    private func locateRepoRoot() -> URL? {
        if let envRoot = ProcessInfo.processInfo.environment["SUBTITLE_FACTORY_REPO_ROOT"],
           !envRoot.isEmpty {
            let candidate = URL(fileURLWithPath: envRoot)
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("backend/sidecar_main.py").path) {
                return candidate
            }
        }

        let searchBases: [URL] = [
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
            Bundle.main.bundleURL,
            URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        ]
        for base in searchBases {
            var cursor = base
            for _ in 0..<8 {
                let sidecar = cursor.appendingPathComponent("backend/sidecar_main.py")
                if FileManager.default.fileExists(atPath: sidecar.path) {
                    return cursor
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }
        return nil
    }

    private func freeLocalPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "SubtitleFactoryMac", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建本地端口套接字"])
        }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw NSError(domain: "SubtitleFactoryMac", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法分配本地空闲端口"])
        }

        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameResult == 0 else {
            throw NSError(domain: "SubtitleFactoryMac", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法读取监听端口"])
        }
        return UInt16(bigEndian: addr.sin_port)
    }

    private func spawnBackendProcess(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String],
        stdinReadFD: Int32,
        stdinWriteFD: Int32,
        logFD: Int32?
    ) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_adddup2(&fileActions, stdinReadFD, STDIN_FILENO)
        if stdinReadFD != STDIN_FILENO {
            posix_spawn_file_actions_addclose(&fileActions, stdinReadFD)
        }
        posix_spawn_file_actions_addclose(&fileActions, stdinWriteFD)
        if let logFD {
            posix_spawn_file_actions_adddup2(&fileActions, logFD, STDOUT_FILENO)
            posix_spawn_file_actions_adddup2(&fileActions, logFD, STDERR_FILENO)
        }
        if let workingDirectory {
            posix_spawn_file_actions_addchdir(&fileActions, workingDirectory.path)
        }

        var attrs: posix_spawnattr_t?
        guard posix_spawnattr_init(&attrs) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { posix_spawnattr_destroy(&attrs) }

        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attrs, 0)

        var cArgs = arguments.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs {
                if let ptr { free(ptr) }
            }
        }

        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        var cEnv = envStrings.map { strdup($0) }
        cEnv.append(nil)
        defer {
            for ptr in cEnv {
                if let ptr { free(ptr) }
            }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executablePath, &fileActions, &attrs, cArgs, cEnv)
        if rc != 0 {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(rc),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(rc))]
            )
        }
        return pid
    }

    private func launchBackendProcess() {
        connectionState = .starting

        let forceDevBackend = ProcessInfo.processInfo.environment["SUBTITLE_FACTORY_FORCE_DEV_BACKEND"] == "1"
        let packagedRuntimeDir = Bundle.main.resourceURL?.appendingPathComponent("backend-runtime", isDirectory: true)
        let packagedBinary = packagedRuntimeDir?.appendingPathComponent("subtitle-backend")

        let executableURL: URL
        let launchArgs: [String]
        let workingDir: URL?

        var env = ProcessInfo.processInfo.environment
        let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.7.0"
        var pathPrefix = "/opt/homebrew/bin:/usr/local/bin"

        if !forceDevBackend,
           let runtimeDir = packagedRuntimeDir,
           let binURL = packagedBinary,
           FileManager.default.isExecutableFile(atPath: binURL.path) {
            executableURL = binURL
            launchArgs = [binURL.path]
            workingDir = runtimeDir
            let runtimeBinDir = runtimeDir.appendingPathComponent("bin", isDirectory: true)
            let ffmpeg = runtimeBinDir.appendingPathComponent("ffmpeg")
            let ffprobe = runtimeBinDir.appendingPathComponent("ffprobe")
            let deno = runtimeBinDir.appendingPathComponent("deno")
            env["SUBTITLE_FACTORY_RESOURCE_DIR"] = runtimeDir.path
            if FileManager.default.isExecutableFile(atPath: ffmpeg.path) {
                env["SUBTITLE_FACTORY_BUNDLED_FFMPEG"] = ffmpeg.path
            }
            if FileManager.default.isExecutableFile(atPath: ffprobe.path) {
                env["SUBTITLE_FACTORY_BUNDLED_FFPROBE"] = ffprobe.path
            }
            if FileManager.default.isExecutableFile(atPath: deno.path) {
                env["SUBTITLE_FACTORY_BUNDLED_DENO"] = deno.path
            }
            pathPrefix = runtimeBinDir.path + ":" + pathPrefix
        } else {
            guard let repoRoot = locateRepoRoot() else {
                connectionState = .error("未找到 backend/sidecar_main.py 或内嵌后端组件，请通过 run-native.sh 启动或设置 SUBTITLE_FACTORY_REPO_ROOT")
                return
            }
            let backendDir = repoRoot.appendingPathComponent("backend")
            let venvPython = backendDir.appendingPathComponent(".venv/bin/python")
            guard FileManager.default.isExecutableFile(atPath: venvPython.path) else {
                connectionState = .error("未找到 Python 虚拟环境：\(venvPython.path)")
                return
            }
            executableURL = venvPython
            launchArgs = [venvPython.path, backendDir.appendingPathComponent("sidecar_main.py").path]
            workingDir = backendDir
        }

        do {
            port = try freeLocalPort()
        } catch {
            connectionState = .error(error.localizedDescription)
            return
        }

        token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()

        let appSupportRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.subtitlefactory.desktop")
        try? FileManager.default.createDirectory(at: appSupportRoot, withIntermediateDirectories: true)
        let dataDir = dataDirectoryURL
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

        let logURL = appSupportRoot.appendingPathComponent("native-backend.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        let logHandle = try? FileHandle(forWritingTo: logURL)
        _ = try? logHandle?.seekToEnd()

        let stdinPipe = Pipe()
        stdinWriteHandle = stdinPipe.fileHandleForWriting

        env["SUBTITLE_FACTORY_DATA_DIR"] = dataDir.path
        env["SUBTITLE_FACTORY_APP_VERSION"] = appVersion
        env["SUBTITLE_FACTORY_DISTRIBUTION_CHANNEL"] = "direct"
        env["SUBTITLE_FACTORY_PORT"] = String(port)
        env["SUBTITLE_FACTORY_API_TOKEN"] = token
        env["SUBTITLE_FACTORY_PARENT_WATCHDOG"] = "stdin"
        env["SUBTITLE_FACTORY_ALLOWED_ORIGINS"] = "tauri://localhost,http://tauri.localhost,http://localhost:5173,http://127.0.0.1:5173"
        env["PYTHONUNBUFFERED"] = "1"
        env["PATH"] = pathPrefix + ":" + (env["PATH"] ?? "/usr/bin:/bin")

        do {
            let pid = try spawnBackendProcess(
                executablePath: executableURL.path,
                arguments: launchArgs,
                workingDirectory: workingDir,
                environment: env,
                stdinReadFD: stdinPipe.fileHandleForReading.fileDescriptor,
                stdinWriteFD: stdinPipe.fileHandleForWriting.fileDescriptor,
                logFD: logHandle?.fileDescriptor
            )
            backendPid = pid
            try? stdinPipe.fileHandleForReading.close()
            try? logHandle?.close()

            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
            source.setEventHandler { [weak self] in
                var exitStatus: Int32 = 0
                _ = waitpid(pid, &exitStatus, WNOHANG)
                source.cancel()
                guard let self, self.backendPid == pid else { return }
                self.backendPid = 0
                self.processExitSource = nil
                let exitCode = (exitStatus >> 8) & 0xff
                self.connectionState = .error("后端引擎已退出 (code \(exitCode))")
            }
            source.resume()
            processExitSource = source

            startBootstrapAndPolling()
        } catch {
            try? stdinPipe.fileHandleForReading.close()
            try? stdinPipe.fileHandleForWriting.close()
            stdinWriteHandle = nil
            try? logHandle?.close()
            connectionState = .error("启动本地引擎失败：\(error.localizedDescription)")
        }
    }

    private func wakePolling() {
        lastTasksVersion = 0
        pollSleepTask?.cancel()
        pollSleepTask = nil
        if let continuation = pollWakeContinuation {
            pollWakeContinuation = nil
            continuation.resume()
        }
    }

    private func waitForNextPoll(nanoseconds: UInt64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            pollWakeContinuation = continuation
            pollSleepTask?.cancel()
            pollSleepTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard let self else { return }
                if let pending = self.pollWakeContinuation {
                    self.pollWakeContinuation = nil
                    pending.resume()
                }
            }
        }
    }

    private func startBootstrapAndPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            var ready = false
            for attempt in 0..<180 {
                if Task.isCancelled { return }
                if let h: HealthStatus = try? await self.requestJSON("/api/health") {
                    self.health = h
                    self.connectionState = .connected
                    ready = true
                    break
                }
                let delayNs: UInt64 = attempt < 25 ? 35_000_000 : 100_000_000
                try? await Task.sleep(nanoseconds: delayNs)
            }
            if !ready {
                self.connectionState = .error("后端引擎启动超时，请点击重试或检查本地服务状态")
                return
            }

            await self.refreshAllInitialData()

            while !Task.isCancelled {
                let hasWork = self.activeTasksCount > 0 || self.playlistBatches.contains(where: \.batch.isActive)
                let sleepNs: UInt64 = hasWork ? 250_000_000 : 2_500_000_000
                await self.waitForNextPoll(nanoseconds: sleepNs)
                if Task.isCancelled { break }
                await self.pollTick()
            }
        }
    }

    func refreshAllInitialData() async {
        let startTime = CFAbsoluteTimeGetCurrent()
        async let p: Void = refreshProjects()
        async let b: Void = refreshPlaylistBatches()
        async let t: Void = refreshGlobalTasks(forceFull: true)
        async let s: Void = refreshAppSettings()
        _ = await (p, b, t, s)
        lastInitialLoadMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0

        Task { [weak self] in
            guard let self else { return }
            async let m: Void = self.refreshModels()
            async let a: Void = self.refreshAIProviders()
            async let c: Void = self.refreshCloudAuthorizations()
            async let w: Void = self.prewarmRecentSegments()
            _ = await (m, a, c, w)
        }
    }

    private func prewarmRecentSegments() async {
        let candidates = Array(projects.filter { $0.segmentsCount > 0 }.prefix(4))
        guard !candidates.isEmpty else { return }
        await withTaskGroup(of: (String, [SubtitleSegment])?.self) { group in
            for proj in candidates {
                group.addTask { [weak self] in
                    guard let self else { return nil }
                    guard let resp: SegmentsListResponse = try? await self.requestJSON("/api/projects/\(proj.id)/segments") else {
                        return nil
                    }
                    return (proj.id, resp.segments)
                }
            }
            for await pair in group {
                if let (pid, segs) = pair {
                    self.segmentsCache[pid] = segs
                }
            }
        }
    }

    private func rebuildLibraryDerivedState() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // 1. Trash list (sorted)
        derivedTrashProjects = sortProjects(trashedProjects)

        // 2. Filtered projects & groups
        let filteredProjects: [Project]
        if q.isEmpty {
            filteredProjects = projects
        } else {
            filteredProjects = projects.filter {
                $0.title.lowercased().contains(q)
                    || ($0.groupName?.lowercased().contains(q) ?? false)
                    || LanguageOption.label(for: $0.language).lowercased().contains(q)
            }
        }
        let sortedItems = sortProjects(filteredProjects)
        if sortedItems.isEmpty {
            derivedGroupedSections = []
        } else {
            let customGroups = Set(sortedItems.compactMap {
                let trimmed = ($0.groupName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            })

            if !customGroups.isEmpty {
                var map: [String: [Project]] = [:]
                for p in sortedItems {
                    let g = (p.groupName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = g.isEmpty ? "未分组" : g
                    map[key, default: []].append(p)
                }
                let sortedKeys = map.keys.sorted { a, b in
                    if a == "未分组" { return false }
                    if b == "未分组" { return true }
                    return a.localizedStandardCompare(b) == .orderedAscending
                }
                derivedGroupedSections = sortedKeys.map { LibraryGroupSection(key: $0, title: $0, projects: map[$0] ?? []) }
            } else {
                let subtitled = sortedItems.filter { $0.segmentsCount > 0 }
                let mediaOnly = sortedItems.filter { $0.segmentsCount == 0 }
                if !subtitled.isEmpty && !mediaOnly.isEmpty {
                    derivedGroupedSections = [
                        LibraryGroupSection(key: "subtitled", title: "已有字幕", projects: subtitled),
                        LibraryGroupSection(key: "pending", title: "待转写与素材", projects: mediaOnly)
                    ]
                } else {
                    derivedGroupedSections = [
                        LibraryGroupSection(key: "all", title: "全部项目", projects: sortedItems)
                    ]
                }
            }
        }

        // 3. Filtered playlists
        derivedFilteredPlaylists = playlistBatches.compactMap { detail in
            if q.isEmpty
                || detail.batch.title.lowercased().contains(q)
                || (detail.batch.channel?.lowercased().contains(q) ?? false) {
                return FilteredPlaylistEntry(detail: detail, items: detail.items)
            }
            let matchingItems = detail.items.filter {
                $0.title.lowercased().contains(q)
            }
            guard !matchingItems.isEmpty else { return nil }
            return FilteredPlaylistEntry(detail: detail, items: matchingItems)
        }
    }

    private func sortProjects(_ list: [Project]) -> [Project] {
        switch librarySort {
        case .updatedDesc:
            return list.sorted { $0.updatedAt > $1.updatedAt }
        case .createdDesc:
            return list.sorted { $0.createdAt > $1.createdAt }
        case .nameAsc:
            return list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .nameDesc:
            return list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedDescending }
        }
    }

    private func pollTick() async {
        let prevMap = Dictionary(uniqueKeysWithValues: globalTasks.map { ($0.id, $0) })
        let hadActive = activeTasksCount > 0 || playlistBatches.contains(where: \.batch.isActive)
        await refreshGlobalTasks()
        let hasActive = activeTasksCount > 0 || playlistBatches.contains(where: \.batch.isActive)
        guard hadActive || hasActive else { return }

        let now = CFAbsoluteTimeGetCurrent()
        var structuralChange = false
        for task in globalTasks {
            guard let prev = prevMap[task.id] else {
                structuralChange = true
                break
            }
            if prev.status != task.status || prev.step != task.step {
                structuralChange = true
                break
            }
        }

        if structuralChange || (now - lastActiveProjectsSyncAt) >= 3.0 {
            lastActiveProjectsSyncAt = now
            await refreshProjects()
            if !playlistBatches.isEmpty || playlistBatches.contains(where: \.batch.isActive) {
                await refreshPlaylistBatches()
            }
        }

        if let pid = activeProject?.id {
            let activeDrafts = activeTaskByProjectId[pid]?.details?.generatedSegments ?? 0
            let draftsAdvanced = activeDrafts > lastObservedDraftCount
            if draftsAdvanced {
                lastObservedDraftCount = activeDrafts
            }
            if structuralChange || (draftsAdvanced && (now - lastActiveSegmentsSyncAt) >= 1.5) {
                lastActiveSegmentsSyncAt = now
                await refreshProjectDetail(projectId: pid)
            }
        }
    }

    // MARK: - HTTP Core

    private func makeRequest(path: String, method: String = "GET", contentType: String? = "application/json") throws -> URLRequest {
        guard !baseURL.isEmpty, let url = URL(string: baseURL + path) else {
            throw NSError(domain: "SubtitleFactoryMac", code: 10, userInfo: [NSLocalizedDescriptionKey: "后端服务未连接"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let contentType {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func performData(_ req: URLRequest) async throws -> Data {
        let (data, response) = try await urlSession.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let msg = parseBackendErrorMessage(from: data, status: http.statusCode)
            throw NSError(domain: "BackendAPI", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return data
    }

    private func parseBackendErrorMessage(from data: Data, status: Int) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let err = json["error"] as? [String: Any], let msg = err["message"] as? String {
                let clean = sanitizeUserFacingMessage(msg)
                return clean.isEmpty ? msg : clean
            }
            if let detail = json["detail"] as? [String: Any], let msg = detail["message"] as? String {
                let clean = sanitizeUserFacingMessage(msg)
                return clean.isEmpty ? msg : clean
            }
            if let detail = json["detail"] as? String {
                let clean = sanitizeUserFacingMessage(detail)
                return clean.isEmpty ? detail : clean
            }
        }
        return "请求失败 (HTTP \(status))"
    }

    func requestJSON<T: Decodable>(_ path: String, method: String = "GET", body: Any? = nil) async throws -> T {
        var req = try makeRequest(path: path, method: method)
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data = try await performData(req)
        return try decoder.decode(T.self, from: data)
    }

    func requestVoid(_ path: String, method: String = "POST", body: Any? = nil) async throws {
        var req = try makeRequest(path: path, method: method)
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        _ = try await performData(req)
    }

    // MARK: - Media URLs & Cached Thumbnails

    nonisolated private static func decodeDownsampledImage(from data: Data, maxPixelSize: CGFloat = 640) -> NSImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return NSImage(data: data)
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return NSImage(data: data)
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    nonisolated private static func thumbnailCacheKey(for url: URL) -> NSString {
        if (url.host == "127.0.0.1" || url.host == "localhost"),
           var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            comps.query = nil
            comps.fragment = nil
            if let canonical = comps.string {
                return canonical as NSString
            }
        }
        return url.absoluteString as NSString
    }

    func cachedThumbnail(primaryURL: URL?, fallbackURL: URL? = nil) -> NSImage? {
        for candidate in [primaryURL, fallbackURL].compactMap({ $0 }) {
            if let cached = imageCache.object(forKey: Self.thumbnailCacheKey(for: candidate)) {
                return cached
            }
        }
        return nil
    }

    func cachedThumbnailImage(for project: Project) -> NSImage? {
        if let url = thumbnailURL(for: project),
           let cached = imageCache.object(forKey: Self.thumbnailCacheKey(for: url)) {
            return cached
        }
        for detail in playlistBatches {
            if let item = detail.items.first(where: { $0.project?.id == project.id }),
               let raw = item.thumbnailUrl,
               let url = URL(string: raw),
               let cached = imageCache.object(forKey: Self.thumbnailCacheKey(for: url)) {
                return cached
            }
        }
        return nil
    }

    func loadThumbnailImage(primaryURL: URL?, fallbackURL: URL? = nil) async -> NSImage? {
        if let immediate = cachedThumbnail(primaryURL: primaryURL, fallbackURL: fallbackURL) {
            return immediate
        }
        let candidates = [primaryURL, fallbackURL].compactMap { $0 }
        guard !candidates.isEmpty else { return nil }
        let dedupKey = candidates.map { Self.thumbnailCacheKey(for: $0) as String }.joined(separator: "|")
        if let existing = inFlightThumbnails[dedupKey] {
            return await existing.value
        }

        let session = self.urlSession
        let authToken = self.token
        let cache = self.imageCache

        let task = Task<NSImage?, Never> {
            for candidate in candidates {
                let cacheKey = Self.thumbnailCacheKey(for: candidate)
                if let cached = cache.object(forKey: cacheKey) {
                    return cached
                }
                var req = URLRequest(url: candidate)
                req.cachePolicy = .returnCacheDataElseLoad
                req.timeoutInterval = 12
                if candidate.host == "127.0.0.1", !authToken.isEmpty {
                    req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
                }
                if let (data, resp) = try? await session.data(for: req),
                   let http = resp as? HTTPURLResponse,
                   (200...299).contains(http.statusCode) {
                    let decoded = await Task.detached(priority: .userInitiated) {
                        Self.decodeDownsampledImage(from: data, maxPixelSize: 640)
                    }.value
                    if let decoded {
                        cache.setObject(decoded, forKey: cacheKey)
                        return decoded
                    }
                }
            }
            return nil
        }

        inFlightThumbnails[dedupKey] = task
        let result = await task.value
        inFlightThumbnails.removeValue(forKey: dedupKey)
        return result
    }

    func playlistCoverURLs(for detail: PlaylistBatchDetail) -> (primary: URL?, fallback: URL?) {
        let primary = detail.items.compactMap(\.project).compactMap { thumbnailURL(for: $0) }.first
        let fallback = detail.batch.thumbnailUrl.flatMap(URL.init(string:))
        return (primary, fallback)
    }

    func playlistItemThumbnailURLs(for item: PlaylistBatchItem) -> (primary: URL?, fallback: URL?) {
        let primary = item.project.flatMap { thumbnailURL(for: $0) }
        let fallback = item.thumbnailUrl.flatMap(URL.init(string:))
        return (primary, fallback)
    }

    func thumbnailURL(for project: Project) -> URL? {
        guard let raw = project.thumbnailAccessUrl ?? project.thumbnailUrl, !raw.isEmpty else { return nil }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            return URL(string: raw)
        }
        guard !baseURL.isEmpty else { return nil }
        let normalized = raw.hasPrefix("/") ? raw : "/\(raw)"
        return URL(string: baseURL + normalized)
    }

    func videoPlaybackURL(for project: Project) -> URL? {
        if let path = project.videoPath, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let raw = project.videoUrl, !raw.isEmpty {
            if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
                return URL(string: raw)
            }
            guard !baseURL.isEmpty else { return nil }
            let normalized = raw.hasPrefix("/") ? raw : "/\(raw)"
            return URL(string: baseURL + normalized)
        }
        return nil
    }

    // MARK: - Projects & Segments

    func refreshProjects() async {
        do {
            async let activeResp: ProjectsListResponse = requestJSON("/api/projects?page=1&page_size=200")
            async let trashResp: ProjectsListResponse = requestJSON("/api/projects?deleted=true&page=1&page_size=200")
            let (a, t) = try await (activeResp, trashResp)
            var changed = false
            if projects != a.projects {
                projects = a.projects
                changed = true
            }
            if trashedProjects != t.projects {
                trashedProjects = t.projects
                changed = true
            }
            if changed {
                rebuildLibraryDerivedState()
            }
            if let currentId = activeProject?.id,
               let updated = a.projects.first(where: { $0.id == currentId }),
               activeProject != updated {
                activeProject = updated
            }
        } catch {
            // Transient poll errors are tolerated while engine starts.
        }
    }

    func refreshPlaylistBatches() async {
        do {
            let resp: PlaylistBatchesListResponse = try await requestJSON("/api/batches?kind=youtube_playlist")
            if playlistBatches != resp.batches {
                playlistBatches = resp.batches
                rebuildLibraryDerivedState()
            }
            if let currentId = activeProject?.id {
                for detail in resp.batches {
                    if let updated = detail.items.compactMap(\.project).first(where: { $0.id == currentId }),
                       activeProject != updated {
                        activeProject = updated
                        break
                    }
                }
            }
        } catch {
            if case .connected = connectionState {
                NSLog("[SubtitleFactoryMac] refreshPlaylistBatches error: %@", error.localizedDescription)
            }
        }
    }

    func refreshGlobalTasks(forceFull: Bool = false) async {
        do {
            let since = forceFull ? 0 : lastTasksVersion
            let resp: TasksListResponse = try await requestJSON(
                "/api/tasks?limit=80&include_logs=false&since_version=\(since)"
            )
            if resp.unchanged == true {
                return
            }
            if let ver = resp.version, ver > 0 {
                lastTasksVersion = ver
            }
            if !didSeedInitialTasks {
                didSeedInitialTasks = true
                for t in resp.tasks where !t.isActive {
                    seenTerminalTaskIds.insert(t.id)
                    if t.isFailed {
                        dismissedTaskBannerIds.insert(t.id)
                    }
                }
            } else {
                let newlyFinished = resp.tasks.filter { !$0.isActive && !seenTerminalTaskIds.contains($0.id) }
                for t in newlyFinished {
                    seenTerminalTaskIds.insert(t.id)
                }
                if !newlyFinished.isEmpty {
                    await handleNewlyFinishedTasks(newlyFinished)
                }
            }
            if globalTasks != resp.tasks {
                globalTasks = resp.tasks
                rebuildTaskDerivedState()
            }
        } catch {
            // Keep existing task snapshot on transient error.
        }
    }

    private func handleNewlyFinishedTasks(_ finished: [TaskStatus]) async {
        let finishedIds = Set(finished.map(\.id))
        inFlightModelPrepares = inFlightModelPrepares.filter { !finishedIds.contains($0.value) }

        if finished.contains(where: { $0.type == "prepare_model" && $0.status == "success" }) {
            await refreshModels()
            let target: ToastTarget = (NSApp.keyWindow?.identifier?.rawValue == "subtitle-factory-settings-window")
                ? .settings
                : .main
            showToast("模型下载完成，现已就绪", severity: .success, target: target)
        }

        let succeededRenders = finished.filter { $0.type == "render" && $0.status == "success" }
        if !succeededRenders.isEmpty {
            for renderTask in succeededRenders {
                if let pending = pendingRenderSignatures.removeValue(forKey: renderTask.projectId) {
                    renderedExportSignatureByProjectId[renderTask.projectId] = pending.signature
                    renderedExportBilingualByProjectId[renderTask.projectId] = pending.bilingual
                }
            }
            UserDefaults.standard.set(renderedExportSignatureByProjectId, forKey: Self.renderedSigDefaultsKey)
            UserDefaults.standard.set(renderedExportBilingualByProjectId, forKey: Self.renderedBilingualDefaultsKey)
            showToast("MP4 烧录成片已生成，可在「导出」页另存或定位文件", severity: .success, durationSeconds: 4.0)
        }

        if let transcodeDone = finished.first(where: { $0.type == "transcode_video" && $0.status == "success" }) {
            await refreshProjects()
            if activeProject?.id == transcodeDone.projectId {
                await refreshProjectDetail(projectId: transcodeDone.projectId)
            }
            showToast("视频已转换为原生可播放格式", severity: .success)
        }

        if let activeId = activeProject?.id,
           finished.contains(where: { $0.projectId == activeId && ($0.type == "workflow" || $0.type == "transcribe") && $0.status == "success" }) {
            await refreshTranscriptionCandidates(projectId: activeId)
            await refreshQualityIssues(projectId: activeId)
        }

        if let failedTask = finished.first(where: {
            $0.status == "failed" && ($0.projectId == activeProject?.id || $0.type == "prepare_model")
        }) {
            let reason = sanitizeUserFacingMessage((failedTask.error?.isEmpty == false ? failedTask.error : nil) ?? failedTask.message)
            showToast(reason.isEmpty ? "\(failedTask.typeTitle)失败" : "\(failedTask.typeTitle)失败：\(reason)", severity: .error, durationSeconds: 4.5)
        }
    }

    func refreshModels(for language: String? = nil) async {
        let lang = language ?? selectedSourceLanguage
        do {
            let resp: TranscriptionModelsResponse = try await requestJSON("/api/transcription/models?language=\(lang)")
            if models != resp.models {
                models = resp.models
            }
            if let rec = resp.recommendedModel, !rec.isEmpty, recommendedModelId != rec {
                recommendedModelId = rec
            }
            // Keep selectedRuntimeId always valid for the effective model (including when selectedModelId == "auto")
            // without overwriting "auto" with an arbitrary first-ready model.
            if let eff = effectiveModel(for: lang) {
                let validRuntimes = (eff.runtimes ?? []).filter(\.available)
                let currentValid = !selectedRuntimeId.isEmpty && validRuntimes.contains(where: { $0.id == selectedRuntimeId })
                if !currentValid {
                    let best = eff.bestRuntimeId(remembered: transcriptionRuntimeByModel[eff.id])
                    suppressSettingsSync = true
                    selectedRuntimeId = best
                    if !best.isEmpty {
                        transcriptionRuntimeByModel[eff.id] = best
                    }
                    suppressSettingsSync = false
                }
            }
        } catch {
            // Optional during early startup.
        }
    }

    private var defaultTargetLanguageCode: String {
        LanguageOption.normalizedTargetCode(
            UserDefaults.standard.string(forKey: Self.defaultTargetLanguageDefaultsKey),
            fallback: "zh"
        )
    }

    func loadProjectStyle(projectId: String) async {
        if let cached = projectStyleCache[projectId] {
            suppressStylePersist = true
            subtitleStyle = cached
            suppressStylePersist = false
        }
        do {
            let req = try makeRequest(path: "/api/projects/\(projectId)/style", method: "GET")
            let data = try await performData(req)
            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let settings = json["settings"] as? [String: Any] {
                let loaded = SubtitleStyleConfig.fromBackendStyleDictionary(settings, fallback: subtitleStyle)
                projectStyleCache[projectId] = loaded
                if activeProject?.id == projectId {
                    suppressStylePersist = true
                    subtitleStyle = loaded
                    suppressStylePersist = false
                }
            }
        } catch {
            // Fall back to default/local UserDefaults style if project has no saved style yet.
        }
    }

    func openProject(_ project: Project) {
        activeProject = project
        studioMode = .subtitles
        selectedSourceLanguage = project.language
        suppressSettingsSync = true
        selectedTargetLanguage = LanguageOption.normalizedTargetCode(
            project.targetLanguage,
            fallback: defaultTargetLanguageCode
        )
        suppressSettingsSync = false
        segments = segmentsCache[project.id] ?? []
        qualityIssues = qualityCache[project.id] ?? []
        pendingCandidates = []
        lastObservedDraftCount = activeTaskByProjectId[project.id]?.details?.generatedSegments ?? 0
        rebuildTaskDerivedState()
        Task {
            await refreshProjectDetail(projectId: project.id)
            await loadProjectStyle(projectId: project.id)
            await refreshQualityIssues(projectId: project.id)
            await refreshTranscriptionCandidates(projectId: project.id)
            await refreshModels(for: project.language)
        }
    }

    func closeActiveProject() {
        activeProject = nil
        // Keep `segments` and `inspectorVisible` frozen during hero-close transition to prevent
        // empty-state flash or studio horizontal layout jump; `finishClosingProject()` clears them once done.
        isPlayerFullscreen = false
        isTheaterMode = false
        selectedSourceLanguage = defaultSourceLanguage
        suppressSettingsSync = true
        selectedTargetLanguage = defaultTargetLanguageCode
        suppressSettingsSync = false
        lastObservedDraftCount = 0
        rebuildTaskDerivedState()
    }

    func finishClosingProject() {
        guard activeProject == nil else { return }
        inspectorVisible = false
        segments = []
        qualityIssues = []
        pendingCandidates = []
        jumpSegmentRequest = nil
    }

    /// Ensures the given project's card is mounted and scrolled into view in `LibraryHomeView`
    /// while the library is still invisible behind the studio hero portal.
    @discardableResult
    func ensureProjectVisibleInLibrary(_ project: Project) -> Bool {
        if let pair = findPlaylistItem(forProjectId: project.id) {
            if libraryTab == .trash {
                libraryTab = .projects
            }
            let inFiltered = derivedFilteredPlaylists.contains { entry in
                entry.detail.batch.id == pair.batchId && entry.items.contains { $0.project?.id == project.id }
            }
            guard inFiltered else { return false }
            collapsedPlaylistIds.remove(pair.batchId)
            expandedPlaylistIds.insert(pair.batchId)
            libraryScrollRevealRequest = LibraryScrollRevealRequest(projectId: project.id)
            return true
        }

        if projects.contains(where: { $0.id == project.id }) {
            if libraryTab != .projects {
                libraryTab = .projects
            }
            guard let section = derivedGroupedSections.first(where: { sec in
                sec.projects.contains { $0.id == project.id }
            }) else {
                return false
            }
            collapsedGroups.remove(section.key)
            libraryScrollRevealRequest = LibraryScrollRevealRequest(projectId: project.id)
            return true
        }

        return false
    }

    func setTargetLanguage(_ code: String, for project: Project? = nil) async {
        let normalized = LanguageOption.normalizedTargetCode(code, fallback: defaultTargetLanguageCode)
        selectedTargetLanguage = normalized
        UserDefaults.standard.set(normalized, forKey: Self.defaultTargetLanguageDefaultsKey)
        guard let project else { return }
        if var active = activeProject, active.id == project.id {
            active.targetLanguage = normalized
            activeProject = active
        }
        if let idx = projects.firstIndex(where: { $0.id == project.id }) {
            projects[idx].targetLanguage = normalized
        }
        do {
            let updated: Project = try await requestJSON(
                "/api/projects/\(project.id)",
                method: "PATCH",
                body: ["target_language": normalized]
            )
            if activeProject?.id == project.id {
                activeProject = updated
            }
            if let idx = projects.firstIndex(where: { $0.id == project.id }) {
                projects[idx] = updated
            }
        } catch {
            showToast("保存目标语言失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func refreshProjectDetail(projectId: String) async {
        do {
            async let projReq: Project = requestJSON("/api/projects/\(projectId)")
            async let segsReq: SegmentsListResponse = requestJSON("/api/projects/\(projectId)/segments")
            let (proj, segResp) = try await (projReq, segsReq)
            segmentsCache[projectId] = segResp.segments
            if activeProject?.id == projectId {
                if activeProject != proj {
                    activeProject = proj
                }
                if segments != segResp.segments {
                    segments = segResp.segments
                }
            }
        } catch {
            showToast("加载项目详情失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func refreshTranscriptionCandidates(projectId: String) async {
        do {
            let resp: TranscriptionCandidatesResponse = try await requestJSON("/api/projects/\(projectId)/transcription-candidates")
            if activeProject?.id == projectId {
                pendingCandidates = resp.candidates
            }
        } catch {
            // Optional when opening projects without prior candidates.
        }
    }

    func acceptTranscriptionCandidate(projectId: String, runId: String) async {
        isBusyOperation = true
        busyHint = "正在应用新转写字幕…"
        defer {
            isBusyOperation = false
            busyHint = nil
        }
        do {
            let rev = activeProject?.id == projectId ? (activeProject?.editRevision ?? 0) : 0
            let resp: EditorOperationResponse
            do {
                resp = try await requestJSON(
                    "/api/projects/\(projectId)/transcription-candidates/\(runId)/accept?expected_revision=\(rev)",
                    method: "POST",
                    body: [:]
                )
            } catch let nsError as NSError where nsError.code == 409 {
                await refreshProjectDetail(projectId: projectId)
                let latestRev = activeProject?.id == projectId ? (activeProject?.editRevision ?? 0) : 0
                resp = try await requestJSON(
                    "/api/projects/\(projectId)/transcription-candidates/\(runId)/accept?expected_revision=\(latestRev)",
                    method: "POST",
                    body: [:]
                )
            }
            applyEditorResult(resp, projectId: projectId)
            pendingCandidates.removeAll { $0.id == runId }
            await refreshTranscriptionCandidates(projectId: projectId)
            await refreshQualityIssues(projectId: projectId)
            showToast("已采用新转写的 \(resp.segments.count) 条字幕", severity: .success)
        } catch {
            showToast("应用候选字幕失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func dismissTranscriptionCandidate(runId: String) {
        dismissedCandidateIds.insert(runId)
        pendingCandidates.removeAll { $0.id == runId }
    }

    private func applyEditorResult(_ resp: EditorOperationResponse, projectId: String) {
        segmentsCache[projectId] = resp.segments
        if activeProject?.id == projectId {
            activeProject?.editRevision = resp.revision
            activeProject?.segmentsCount = resp.segments.count
            segments = resp.segments
        }
    }

    private func performSegmentOperation(
        projectId: String,
        payload: [String: Any],
        retryOnConflict: Bool = true
    ) async throws -> EditorOperationResponse {
        var body = payload
        body["expected_revision"] = activeProject?.id == projectId ? (activeProject?.editRevision ?? 0) : 0
        do {
            let resp: EditorOperationResponse = try await requestJSON(
                "/api/projects/\(projectId)/segment-operations",
                method: "POST",
                body: body
            )
            applyEditorResult(resp, projectId: projectId)
            return resp
        } catch let nsError as NSError where nsError.code == 409 && retryOnConflict {
            await refreshProjectDetail(projectId: projectId)
            var retryBody = payload
            retryBody["expected_revision"] = activeProject?.id == projectId ? (activeProject?.editRevision ?? 0) : 0
            let resp: EditorOperationResponse = try await requestJSON(
                "/api/projects/\(projectId)/segment-operations",
                method: "POST",
                body: retryBody
            )
            applyEditorResult(resp, projectId: projectId)
            return resp
        }
    }

    func updateSegment(
        projectId: String,
        index: Int,
        cleanText: String,
        translatedText: String,
        locked: Bool? = nil
    ) async {
        var item: [String: Any] = [
            "index": index,
            "clean_text": cleanText,
            "translated_text": translatedText
        ]
        if let locked {
            item["locked"] = locked
        }
        do {
            let resp = try await performSegmentOperation(
                projectId: projectId,
                payload: [
                    "operation": "update_many",
                    "items": [item],
                    "include_locked": locked != nil
                ]
            )
            if let locked {
                showToast(locked ? "已锁定第 \(index) 条字幕" : "已解锁第 \(index) 条字幕", severity: .success, durationSeconds: 1.6)
            } else if resp.affectedCount == 0 {
                showToast("第 \(index) 条字幕已锁定，请先解锁再编辑", severity: .info, durationSeconds: 2.2)
            } else {
                showToast("已保存第 \(index) 条字幕", severity: .success, durationSeconds: 1.8)
            }
        } catch {
            showToast("保存失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func splitSegment(projectId: String, index: Int, splitAt: Double) async {
        do {
            _ = try await performSegmentOperation(
                projectId: projectId,
                payload: [
                    "operation": "split",
                    "split_index": index,
                    "split_at": splitAt,
                    "include_locked": false
                ]
            )
            showToast("已拆分第 \(index) 条字幕", severity: .success, durationSeconds: 1.8)
        } catch {
            showToast("拆分失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func mergeSegments(projectId: String, indices: [Int]) async {
        do {
            _ = try await performSegmentOperation(
                projectId: projectId,
                payload: [
                    "operation": "merge",
                    "indices": indices,
                    "include_locked": false
                ]
            )
            showToast("已合并字幕", severity: .success, durationSeconds: 1.8)
        } catch {
            showToast("合并失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func deleteSegments(projectId: String, indices: [Int]) async {
        do {
            _ = try await performSegmentOperation(
                projectId: projectId,
                payload: [
                    "operation": "delete",
                    "indices": indices,
                    "include_locked": false
                ]
            )
            showToast("已删除字幕", severity: .success, durationSeconds: 1.8)
        } catch {
            showToast("删除失败：\(error.localizedDescription)", severity: .error)
        }
    }

    @discardableResult
    func replaceInSegments(
        projectId: String,
        search: String,
        replacement: String,
        matchCase: Bool
    ) async -> Int {
        let trimmedSearch = search.trimmingCharacters(in: .newlines)
        guard !trimmedSearch.isEmpty else { return 0 }
        do {
            let resp = try await performSegmentOperation(
                projectId: projectId,
                payload: [
                    "operation": "replace",
                    "search": trimmedSearch,
                    "replacement": replacement,
                    "match_case": matchCase,
                    "fields": ["clean_text", "translated_text"],
                    "include_locked": false
                ]
            )
            showToast(
                resp.affectedCount > 0 ? "已替换 \(resp.affectedCount) 条字幕" : "未找到匹配文本",
                severity: resp.affectedCount > 0 ? .success : .info
            )
            return resp.affectedCount
        } catch {
            showToast("批量替换失败：\(error.localizedDescription)", severity: .error)
            return 0
        }
    }

    func undoEditor(projectId: String) async {
        await performEditorHistory(projectId: projectId, pathSuffix: "undo", label: "已撤销上一步操作")
    }

    func redoEditor(projectId: String) async {
        await performEditorHistory(projectId: projectId, pathSuffix: "redo", label: "已重做操作")
    }

    private func performEditorHistory(projectId: String, pathSuffix: String, label: String) async {
        do {
            let rev = activeProject?.id == projectId ? (activeProject?.editRevision ?? 0) : 0
            let resp: EditorOperationResponse
            do {
                resp = try await requestJSON(
                    "/api/projects/\(projectId)/editor/\(pathSuffix)",
                    method: "POST",
                    body: ["expected_revision": rev]
                )
            } catch let nsError as NSError where nsError.code == 409 {
                await refreshProjectDetail(projectId: projectId)
                let latestRev = activeProject?.id == projectId ? (activeProject?.editRevision ?? 0) : 0
                resp = try await requestJSON(
                    "/api/projects/\(projectId)/editor/\(pathSuffix)",
                    method: "POST",
                    body: ["expected_revision": latestRev]
                )
            }
            applyEditorResult(resp, projectId: projectId)
            showToast(label, severity: .success, durationSeconds: 1.6)
        } catch {
            showToast("\(error.localizedDescription)", severity: .error)
        }
    }

    func pickAndImportSubtitleFile(for project: Project) {
        let panel = NSOpenPanel()
        panel.title = "选择要导入的字幕文件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = ["srt", "vtt", "ass"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let fileURL = panel.url else { return }
        Task {
            await importSubtitleFile(fileURL, for: project)
        }
    }

    private func importSubtitleFile(_ fileURL: URL, for project: Project) async {
        isBusyOperation = true
        busyHint = "正在导入 \(fileURL.lastPathComponent)…"
        defer {
            isBusyOperation = false
            busyHint = nil
        }
        do {
            let boundary = "Boundary-\(UUID().uuidString)"
            var req = try makeRequest(
                path: "/api/projects/\(project.id)/subtitles/import",
                method: "POST",
                contentType: "multipart/form-data; boundary=\(boundary)"
            )
            let rev = activeProject?.id == project.id ? (activeProject?.editRevision ?? 0) : (project.editRevision ?? 0)
            let fileName = fileURL.lastPathComponent
            let body = try await Task.detached(priority: .userInitiated) {
                let fileData = try Data(contentsOf: fileURL)
                var data = Data()
                data.append(Data("--\(boundary)\r\n".utf8))
                data.append(Data("Content-Disposition: form-data; name=\"expected_revision\"\r\n\r\n".utf8))
                data.append(Data("\(rev)\r\n".utf8))
                data.append(Data("--\(boundary)\r\n".utf8))
                data.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".utf8))
                data.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
                data.append(fileData)
                data.append(Data("\r\n--\(boundary)--\r\n".utf8))
                return data
            }.value
            req.httpBody = body

            let data = try await performData(req)
            let resp = try decoder.decode(EditorOperationResponse.self, from: data)
            applyEditorResult(resp, projectId: project.id)
            await refreshQualityIssues(projectId: project.id)
            showToast("已导入 \(resp.segments.count) 条字幕", severity: .success)
        } catch {
            showToast("字幕导入失败：\(error.localizedDescription)", severity: .error)
        }
    }

    // MARK: - Quality, Tasks & AI Settings

    func refreshQualityIssues(projectId: String) async {
        do {
            let resp: QualityIssuesResponse = try await requestJSON("/api/projects/\(projectId)/quality/issues?status=open")
            let openOnly = resp.issues.filter { $0.status == "open" }
            qualityCache[projectId] = openOnly
            if activeProject?.id == projectId && qualityIssues != openOnly {
                qualityIssues = openOnly
            }
        } catch {
            // Optional when opening projects without segments.
        }
    }

    func scanQualityIssues(projectId: String) async {
        do {
            let resp: QualityIssuesResponse = try await requestJSON(
                "/api/projects/\(projectId)/quality/scan",
                method: "POST",
                body: ["rules": [String: Any]()]
            )
            let openOnly = resp.issues.filter { $0.status == "open" }
            qualityCache[projectId] = openOnly
            if activeProject?.id == projectId {
                qualityIssues = openOnly
            }
            showToast(
                openOnly.isEmpty ? "质检通过，未发现明显问题" : "发现 \(openOnly.count) 个字幕问题",
                severity: openOnly.isEmpty ? .success : .info
            )
        } catch {
            showToast("质检扫描失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func previewQualityIssueFix(projectId: String, issueId: String) async -> QualityFixPreview? {
        do {
            let rev = activeProject?.id == projectId ? (activeProject?.editRevision ?? 0) : 0
            let resp: QualityFixResponse = try await requestJSON(
                "/api/projects/\(projectId)/quality/issues/\(issueId)/fix",
                method: "POST",
                body: [
                    "expected_revision": rev,
                    "apply": false
                ]
            )
            return resp.preview
        } catch {
            showToast("无法生成修复预览：\(error.localizedDescription)", severity: .error)
            return nil
        }
    }

    func fixQualityIssue(projectId: String, issueId: String) async {
        do {
            let rev = activeProject?.id == projectId ? (activeProject?.editRevision ?? 0) : 0
            let resp: QualityFixResponse
            do {
                resp = try await requestJSON(
                    "/api/projects/\(projectId)/quality/issues/\(issueId)/fix",
                    method: "POST",
                    body: [
                        "expected_revision": rev,
                        "apply": true
                    ]
                )
            } catch let nsError as NSError where nsError.code == 409 {
                await refreshProjectDetail(projectId: projectId)
                let latestRev = activeProject?.id == projectId ? (activeProject?.editRevision ?? 0) : 0
                resp = try await requestJSON(
                    "/api/projects/\(projectId)/quality/issues/\(issueId)/fix",
                    method: "POST",
                    body: [
                        "expected_revision": latestRev,
                        "apply": true
                    ]
                )
            }
            if let editor = resp.editor {
                applyEditorResult(editor, projectId: projectId)
            }
            await refreshQualityIssues(projectId: projectId)
            showToast("已自动修复该字幕问题", severity: .success, durationSeconds: 1.8)
        } catch {
            showToast("自动修复失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func ignoreQualityIssue(projectId: String, issueId: String) async {
        do {
            try await requestVoid(
                "/api/projects/\(projectId)/quality/issues/\(issueId)",
                method: "PATCH",
                body: ["status": "ignored"]
            )
            await refreshQualityIssues(projectId: projectId)
        } catch {
            showToast("忽略失败：\(error.localizedDescription)", severity: .error)
        }
    }

    private func applySingleTaskSnapshot(_ updated: TaskStatus) {
        if !updated.isActive {
            seenTerminalTaskIds.insert(updated.id)
        }
        if let idx = globalTasks.firstIndex(where: { $0.id == updated.id }) {
            globalTasks[idx] = updated
        } else {
            globalTasks.insert(updated, at: 0)
        }
        rebuildTaskDerivedState()
    }

    func pauseTask(_ taskId: String, toastTarget: ToastTarget = .main) async {
        let previousSnapshot = globalTasks
        if let idx = globalTasks.firstIndex(where: { $0.id == taskId }) {
            globalTasks[idx].status = "paused"
            let oldMsg = globalTasks[idx].message
            if !oldMsg.hasPrefix("已暂停") {
                globalTasks[idx].message = oldMsg.isEmpty ? "正在暂停…" : "已暂停 · \(oldMsg)"
            }
            rebuildTaskDerivedState()
        }
        do {
            let updated: TaskStatus = try await requestJSON("/api/tasks/\(taskId)/pause", method: "POST", body: [:])
            applySingleTaskSnapshot(updated)
            wakePolling()
            showToast("任务已暂停", severity: .info, durationSeconds: 1.6, target: toastTarget)
        } catch {
            globalTasks = previousSnapshot
            rebuildTaskDerivedState()
            await refreshGlobalTasks(forceFull: true)
            showToast("暂停失败：\(error.localizedDescription)", severity: .error, target: toastTarget)
        }
    }

    func resumeTask(_ taskId: String, toastTarget: ToastTarget = .main) async {
        let previousSnapshot = globalTasks
        if let idx = globalTasks.firstIndex(where: { $0.id == taskId }) {
            globalTasks[idx].status = "running"
            if globalTasks[idx].message.hasPrefix("已暂停") {
                globalTasks[idx].message = "正在继续处理…"
            }
            rebuildTaskDerivedState()
        }
        do {
            let updated: TaskStatus = try await requestJSON("/api/tasks/\(taskId)/resume", method: "POST", body: [:])
            applySingleTaskSnapshot(updated)
            wakePolling()
            showToast("任务已继续", severity: .success, durationSeconds: 1.6, target: toastTarget)
        } catch {
            globalTasks = previousSnapshot
            rebuildTaskDerivedState()
            await refreshGlobalTasks(forceFull: true)
            showToast("继续失败：\(error.localizedDescription)", severity: .error, target: toastTarget)
        }
    }

    func cancelTask(_ taskId: String, toastTarget: ToastTarget = .main) async {
        let previousSnapshot = globalTasks
        if let target = globalTasks.first(where: { $0.id == taskId }), target.type == "transcode_video" {
            cancelledAutoTranscodeProjects.insert(target.projectId)
            autoTranscodeRequestedProjects.insert(target.projectId)
        }
        if let idx = globalTasks.firstIndex(where: { $0.id == taskId }) {
            globalTasks[idx].status = "cancelled"
            globalTasks[idx].message = "任务已终止"
            rebuildTaskDerivedState()
        }
        do {
            let updated: TaskStatus = try await requestJSON("/api/tasks/\(taskId)/cancel", method: "POST", body: [:])
            applySingleTaskSnapshot(updated)
            wakePolling()
            showToast("任务已终止", severity: .info, durationSeconds: 1.6, target: toastTarget)
        } catch {
            globalTasks = previousSnapshot
            rebuildTaskDerivedState()
            await refreshGlobalTasks(forceFull: true)
            showToast("终止失败：\(error.localizedDescription)", severity: .error, target: toastTarget)
        }
    }

    private func mergeAIProvider(incoming: AIProviderCard, existing: AIProviderCard) -> AIProviderCard {
        var merged = incoming
        if merged.name.isEmpty || merged.name.lowercased() == merged.providerId.lowercased() {
            merged.name = existing.name
        }
        if merged.models.isEmpty {
            merged.models = existing.models
        }
        if !merged.supportsThinking && existing.supportsThinking {
            merged.supportsThinking = existing.supportsThinking
        }
        return merged
    }

    func refreshAIProviders() async {
        aiProvidersLoadError = nil
        do {
            let resp: AIProvidersResponse = try await requestJSON("/api/settings/ai/providers")
            aiProviders = resp.providers
            aiAssignments = resp.assignments
            aiProvidersLoaded = true
            aiProvidersLoadError = nil
        } catch {
            aiProvidersLoaded = true
            if aiProviders.isEmpty {
                aiProvidersLoadError = error.localizedDescription
            }
        }
    }

    @discardableResult
    func saveAIProvider(
        providerId: String,
        baseUrl: String,
        model: String,
        apiKey: String,
        thinkingEnabled: Bool,
        silent: Bool = false,
        toastTarget: ToastTarget = .settings
    ) async -> Bool {
        var payload: [String: Any] = [
            "base_url": baseUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            "model": model.trimmingCharacters(in: .whitespacesAndNewlines),
            "enabled": true,
            "thinking_enabled": thinkingEnabled
        ]
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            payload["api_key"] = trimmedKey
        }
        do {
            let resp: AIProviderSaveResponse = try await requestJSON(
                "/api/settings/ai/providers/\(providerId)",
                method: "PUT",
                body: payload
            )
            var displayName = resp.provider.name
            if let idx = aiProviders.firstIndex(where: { $0.providerId == providerId }) {
                let merged = mergeAIProvider(incoming: resp.provider, existing: aiProviders[idx])
                aiProviders[idx] = merged
                displayName = merged.name
            }
            if !silent {
                showToast("已保存 \(displayName) 配置", severity: .success, target: toastTarget)
            }
            return true
        } catch {
            showToast("保存失败：\(error.localizedDescription)", severity: .error, target: toastTarget)
            return false
        }
    }

    func testAIProvider(providerId: String, toastTarget: ToastTarget = .settings) async {
        aiProviderTestErrors.removeValue(forKey: providerId)
        do {
            let resp: AIProviderTestResponse = try await requestJSON(
                "/api/settings/ai/providers/\(providerId)/test",
                method: "POST",
                body: [:]
            )
            var displayName = resp.provider.name
            if let idx = aiProviders.firstIndex(where: { $0.providerId == providerId }) {
                let merged = mergeAIProvider(incoming: resp.provider, existing: aiProviders[idx])
                aiProviders[idx] = merged
                displayName = merged.name
            }
            showToast("\(displayName) 连接正常 (\(resp.latencyMs) ms)", severity: .success, target: toastTarget)
        } catch {
            let msg = sanitizeUserFacingMessage(error.localizedDescription)
            aiProviderTestErrors[providerId] = msg
            await refreshAIProviders()
            showToast("连接测试失败：\(msg)", severity: .error, durationSeconds: 4.5, target: toastTarget)
        }
    }

    func saveAIAssignments(
        cleanId: String,
        translateId: String,
        contentId: String,
        toastTarget: ToastTarget = .settings
    ) async {
        do {
            try await requestVoid(
                "/api/settings/ai/assignments",
                method: "PUT",
                body: [
                    "clean_provider_id": cleanId,
                    "translate_provider_id": translateId,
                    "content_provider_id": contentId
                ]
            )
            aiAssignments = AIAssignments(
                cleanProviderId: cleanId,
                translateProviderId: translateId,
                contentProviderId: contentId
            )
            showToast("已更新 AI 任务分配", severity: .success, durationSeconds: 1.8, target: toastTarget)
        } catch {
            showToast("更新分配失败：\(error.localizedDescription)", severity: .error, target: toastTarget)
        }
    }

    func renameProject(_ project: Project, to newTitle: String) async {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let updated: Project = try await requestJSON(
                "/api/projects/\(project.id)",
                method: "PATCH",
                body: ["title": trimmed]
            )
            if activeProject?.id == updated.id { activeProject = updated }
            await refreshProjects()
            showToast("已重命名为「\(trimmed)」", severity: .success)
        } catch {
            showToast("重命名失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func trashProject(_ project: Project, terminate: Bool = false) async {
        do {
            if terminate, let running = activeTask(for: project.id) {
                try? await requestVoid("/api/tasks/\(running.id)/cancel", method: "POST")
            }
            let suffix = terminate ? "?terminate=true" : ""
            try await requestVoid("/api/projects/\(project.id)/trash\(suffix)", method: "POST")
            if activeProject?.id == project.id {
                closeActiveProject()
                finishClosingProject()
            }
            await refreshProjects()
            await refreshGlobalTasks(forceFull: true)
            showToast("已将「\(project.title)」移入回收站", severity: .success)
        } catch {
            showToast("移入回收站失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func restoreProject(_ project: Project) async {
        do {
            try await requestVoid("/api/projects/\(project.id)/restore", method: "POST")
            await refreshProjects()
            showToast("已恢复「\(project.title)」", severity: .success)
        } catch {
            showToast("恢复失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func deleteProjectForever(_ project: Project) async {
        do {
            try await requestVoid("/api/projects/\(project.id)?permanent=true", method: "DELETE")
            await refreshProjects()
            showToast("已彻底删除「\(project.title)」", severity: .success)
        } catch {
            showToast("删除失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func emptyTrash() async {
        do {
            try await requestVoid("/api/projects/trash?confirm=true", method: "DELETE")
            await refreshProjects()
            showToast("已清空回收站", severity: .success)
        } catch {
            showToast("清空回收站失败：\(error.localizedDescription)", severity: .error)
        }
    }

    // MARK: - Import & Workflows

    private static let supportedMediaExtensions: [String] = [
        "mp4", "mkv", "mov", "webm", "avi",
        "mp3", "wav", "m4a", "aac", "flac"
    ]

    func pickAndImportLocalFile() {
        let panel = NSOpenPanel()
        panel.title = "选择本地音视频文件"
        panel.message = "支持 MP4、MKV、MOV、WebM、AVI 视频及 MP3、WAV、M4A、AAC、FLAC 音频"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types = Self.supportedMediaExtensions.compactMap { UTType(filenameExtension: $0) }
        if types.isEmpty {
            types = [.mpeg4Movie, .quickTimeMovie, .mp3, .wav]
        }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK, let fileURL = panel.url else { return }
        Task {
            await importLocalMediaFile(fileURL)
        }
    }

    nonisolated private static func buildMultipartUploadTempFile(
        fileURL: URL,
        boundary: String,
        fields: [(String, String)]
    ) throws -> URL {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("sf-upload-\(UUID().uuidString).multipart")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: tempURL)
        defer { try? outHandle.close() }

        for (name, value) in fields {
            let chunk = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
            try outHandle.write(contentsOf: Data(chunk.utf8))
        }
        let header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\nContent-Type: application/octet-stream\r\n\r\n"
        try outHandle.write(contentsOf: Data(header.utf8))

        let inHandle = try FileHandle(forReadingFrom: fileURL)
        defer { try? inHandle.close() }
        let chunkSize = 1024 * 1024
        while true {
            let data = try inHandle.read(upToCount: chunkSize) ?? Data()
            if data.isEmpty { break }
            try outHandle.write(contentsOf: data)
        }

        try outHandle.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        return tempURL
    }

    func importLocalMediaFile(_ fileURL: URL) async {
        let ext = fileURL.pathExtension.lowercased()
        guard Self.supportedMediaExtensions.contains(ext) else {
            showToast("不支持的文件格式（.\(ext)）；请选择 MP4、MKV、MOV、WebM、AVI、MP3、WAV、M4A、AAC 或 FLAC", severity: .error, durationSeconds: 4.5)
            return
        }

        isBusyOperation = true
        busyHint = "正在导入 \(fileURL.lastPathComponent)…"
        defer {
            isBusyOperation = false
            busyHint = nil
        }

        let title = fileURL.deletingPathExtension().lastPathComponent
        var createdProjectId: String?
        do {
            let created: ProjectCreateResponse = try await requestJSON(
                "/api/projects",
                method: "POST",
                body: [
                    "source_type": "local",
                    "title": title,
                    "language": defaultSourceLanguage,
                    "target_language": LanguageOption.normalizedTargetCode(selectedTargetLanguage, fallback: defaultTargetLanguageCode)
                ]
            )
            createdProjectId = created.projectId

            let boundary = "Boundary-\(UUID().uuidString)"
            let req = try makeRequest(
                path: "/api/projects/\(created.projectId)/import-local",
                method: "POST",
                contentType: "multipart/form-data; boundary=\(boundary)"
            )
            let resolved = resolvedModelAndRuntime(for: defaultSourceLanguage)
            let fields: [(String, String)] = [
                ("autostart", "false"),
                ("model", resolved.modelId),
                ("language", defaultSourceLanguage),
                ("runtime", resolved.runtimeId)
            ]

            let tempFileURL = try await Task.detached(priority: .userInitiated) {
                try Self.buildMultipartUploadTempFile(
                    fileURL: fileURL,
                    boundary: boundary,
                    fields: fields
                )
            }.value
            defer {
                try? FileManager.default.removeItem(at: tempFileURL)
            }

            let session = self.urlSession
            let (data, response) = try await Task.detached(priority: .userInitiated) {
                try await session.upload(for: req, fromFile: tempFileURL)
            }.value
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let msg = parseBackendErrorMessage(from: data, status: http.statusCode)
                throw NSError(domain: "BackendAPI", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
            }

            createdProjectId = nil
            await refreshProjects()
            if let proj = projects.first(where: { $0.id == created.projectId }) {
                openProject(proj)
            }
            showToast("已导入「\(title)」", severity: .success)
        } catch {
            if let orphanId = createdProjectId {
                try? await requestVoid("/api/projects/\(orphanId)?permanent=true", method: "DELETE")
                await refreshProjects()
            }
            showToast("导入失败：\(error.localizedDescription)", severity: .error, durationSeconds: 4.5)
        }
    }

    static func isValidHTTPURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(" "),
              !trimmed.contains("\n"),
              let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            return false
        }
        return host == "localhost" || host.contains(".")
    }

    @discardableResult
    func createFromLink(urlString: String, title: String) async -> Bool {
        let cleanURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidHTTPURL(cleanURL) else {
            showToast("请输入有效的 http:// 或 https:// 视频链接", severity: .error)
            return false
        }
        isBusyOperation = true
        busyHint = autoTranscribeOnLinkImport
            ? "正在创建项目并启动下载与自动转写…"
            : "正在创建链接项目并开始下载…"
        defer {
            isBusyOperation = false
            busyHint = nil
        }

        if models.isEmpty {
            await refreshModels(for: defaultSourceLanguage)
        }
        if !aiProvidersLoaded {
            await refreshAIProviders()
        }

        var createdProjectId: String?
        do {
            let normalizedTarget = LanguageOption.normalizedTargetCode(selectedTargetLanguage, fallback: defaultTargetLanguageCode)
            var payload: [String: Any] = [
                "source_type": "youtube",
                "source_url": cleanURL,
                "language": defaultSourceLanguage,
                "target_language": normalizedTarget,
                "media_mode": "local"
            ]
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTitle.isEmpty { payload["title"] = cleanTitle }

            let created: ProjectCreateResponse = try await requestJSON("/api/projects", method: "POST", body: payload)
            createdProjectId = created.projectId

            if autoTranscribeOnLinkImport {
                let canClean = enableCleanAfterTranscribe
                    && textProcessingConsentGranted
                    && isAIProviderReady(aiAssignments.cleanProviderId)
                let canTranslate = enableTranslateAfterTranscribe
                    && textProcessingConsentGranted
                    && isAIProviderReady(aiAssignments.translateProviderId)
                let resolved = resolvedModelAndRuntime(for: defaultSourceLanguage)
                let workflowPayload: [String: Any] = [
                    "model": resolved.modelId,
                    "runtime": resolved.runtimeId,
                    "language": defaultSourceLanguage,
                    "source_url": cleanURL,
                    "enable_clean": canClean,
                    "enable_translate": canTranslate,
                    "target_language": normalizedTarget,
                    "text_processing_consent": canClean || canTranslate
                ]
                let _: TaskTriggerResponse = try await requestJSON(
                    "/api/projects/\(created.projectId)/workflow",
                    method: "POST",
                    body: workflowPayload
                )
            } else {
                let boundary = "Boundary-\(UUID().uuidString)"
                var req = try makeRequest(
                    path: "/api/projects/\(created.projectId)/download",
                    method: "POST",
                    contentType: "multipart/form-data; boundary=\(boundary)"
                )
                var formBody = Data()
                formBody.append(Data("--\(boundary)\r\n".utf8))
                formBody.append(Data("Content-Disposition: form-data; name=\"url\"\r\n\r\n".utf8))
                formBody.append(Data("\(cleanURL)\r\n--\(boundary)--\r\n".utf8))
                req.httpBody = formBody
                _ = try await performData(req)
            }

            createdProjectId = nil
            await refreshProjects()
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            if let proj = projects.first(where: { $0.id == created.projectId }) {
                openProject(proj)
            }
            showToast(autoTranscribeOnLinkImport ? "已开始下载并自动生成字幕" : "已开始下载并创建项目", severity: .success)
            return true
        } catch {
            if let orphanId = createdProjectId {
                try? await requestVoid("/api/projects/\(orphanId)?permanent=true", method: "DELETE")
                await refreshProjects()
            }
            showToast("链接创建失败：\(error.localizedDescription)", severity: .error, durationSeconds: 4.5)
            return false
        }
    }

    private func playlistWorkflowConfiguration(transcribe: Bool? = nil, aiAuthorized: Bool = false) -> [String: Any] {
        let resolved = resolvedModelAndRuntime(for: defaultSourceLanguage)
        let hasReadyModel = models.contains(where: \.effectiveReady)
        let enableTranscribe = transcribe ?? hasReadyModel
        return [
            "model": resolved.modelId,
            "runtime": resolved.runtimeId,
            "language": defaultSourceLanguage,
            "target_language": LanguageOption.normalizedTargetCode(selectedTargetLanguage, fallback: defaultTargetLanguageCode),
            "ai_authorized": aiAuthorized,
            "stages": [
                "transcribe": enableTranscribe,
                "clean": false,
                "translate": false
            ]
        ]
    }

    @discardableResult
    func createPlaylistFromLink(_ urlString: String) async -> Bool {
        let cleanURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidHTTPURL(cleanURL) else {
            showToast("请输入有效的播放列表链接", severity: .error)
            return false
        }
        isBusyOperation = true
        busyHint = "正在解析并导入播放列表…"
        defer {
            isBusyOperation = false
            busyHint = nil
        }
        if models.isEmpty {
            await refreshModels(for: defaultSourceLanguage)
        }
        do {
            let detail: PlaylistBatchDetail = try await requestJSON(
                "/api/batches/playlist",
                method: "POST",
                body: [
                    "url": cleanURL,
                    "configuration": playlistWorkflowConfiguration()
                ]
            )
            collapsedPlaylistIds.remove(detail.batch.id)
            expandedPlaylistIds.insert(detail.batch.id)
            await refreshPlaylistBatches()
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            showToast("已加入播放列表「\(detail.batch.title)」(\(detail.batch.itemCount) 集)", severity: .success)
            return true
        } catch {
            showToast("播放列表导入失败：\(error.localizedDescription)", severity: .error, durationSeconds: 4.5)
            return false
        }
    }

    func pausePlaylistBatch(_ batchId: String) async {
        do {
            let _: PlaylistBatchDetail = try await requestJSON("/api/batches/\(batchId)/pause", method: "POST", body: [:])
            await refreshPlaylistBatches()
            await refreshGlobalTasks()
            showToast("播放列表任务已暂停", severity: .info)
        } catch {
            showToast("暂停失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func resumePlaylistBatch(_ batchId: String) async {
        do {
            let _: PlaylistBatchDetail = try await requestJSON("/api/batches/\(batchId)/resume", method: "POST", body: [:])
            await refreshPlaylistBatches()
            await refreshGlobalTasks()
            showToast("播放列表任务已继续", severity: .success)
        } catch {
            showToast("恢复失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func syncPlaylistBatch(_ batchId: String) async {
        do {
            let _: PlaylistBatchDetail = try await requestJSON("/api/batches/\(batchId)/sync", method: "POST", body: [:])
            await refreshPlaylistBatches()
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            showToast("播放列表已同步", severity: .success)
        } catch {
            showToast("同步失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func retryPlaylistBatch(_ batchId: String) async {
        do {
            let _: PlaylistBatchDetail = try await requestJSON("/api/batches/\(batchId)/retry-failed", method: "POST", body: [:])
            await refreshPlaylistBatches()
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            showToast("已重新提交失败剧集", severity: .success)
        } catch {
            showToast("重试失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func retryPlaylistItem(batchId: String, itemId: String) async {
        do {
            let _: PlaylistBatchDetail = try await requestJSON("/api/batches/\(batchId)/items/\(itemId)/retry", method: "POST", body: [:])
            await refreshPlaylistBatches()
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            showToast("已重试该集任务", severity: .success)
        } catch {
            showToast("重试失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func runPlaylistStage(batchId: String, stage: String, aiAuthorized: Bool = false) async {
        if models.isEmpty {
            await refreshModels(for: defaultSourceLanguage)
        }
        if aiAuthorized && !textProcessingConsentGranted {
            let pid = stage == "translate" ? aiAssignments.translateProviderId : aiAssignments.cleanProviderId
            await grantTextProcessingConsent(providerId: pid)
        }
        do {
            let config = playlistWorkflowConfiguration(transcribe: true, aiAuthorized: aiAuthorized)
            let _: PlaylistBatchDetail = try await requestJSON(
                "/api/batches/\(batchId)/stages/\(stage)/run",
                method: "POST",
                body: ["configuration": config]
            )
            await refreshPlaylistBatches()
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            showToast("已启动播放列表批量\(stage == "transcribe" ? "转写" : stage == "clean" ? "整理" : "翻译")", severity: .success)
        } catch {
            showToast("批量执行失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func deletePlaylistBatch(_ batchId: String) async {
        do {
            try await requestVoid("/api/batches/\(batchId)?confirm=true&terminate=true", method: "DELETE")
            expandedPlaylistIds.remove(batchId)
            collapsedPlaylistIds.remove(batchId)
            await refreshPlaylistBatches()
            await refreshProjects()
            showToast("已永久删除播放列表及本地文件", severity: .success)
        } catch {
            showToast("删除播放列表失败：\(error.localizedDescription)", severity: .error)
        }
    }

    private func isAIProviderReady(_ providerId: String) -> Bool {
        guard !aiProviders.isEmpty else { return false }
        return aiProviders.first(where: { $0.providerId == providerId })?.hasApiKey ?? false
    }

    private func ensureAIProvidersLoaded() async {
        if !aiProvidersLoaded || aiProviders.isEmpty {
            await refreshAIProviders()
        }
    }

    func activeModelPrepareTask(for modelId: String) -> TaskStatus? {
        if let tid = inFlightModelPrepares[modelId],
           let tracked = globalTasks.first(where: { $0.id == tid && $0.isActive }) {
            return tracked
        }
        return globalTasks.first {
            $0.type == "prepare_model" && $0.isActive && $0.details?.modelId == modelId
        }
    }

    func prepareTranscriptionModel(
        _ model: TranscriptionModelInfo,
        runtime: String? = nil,
        toastTarget: ToastTarget = .main
    ) async {
        if activeModelPrepareTask(for: model.id) != nil {
            showToast("模型「\(model.name)」正在下载中", severity: .info, target: toastTarget)
            return
        }
        let targetRuntime = runtime ?? model.preferredDownloadRuntimeId
        do {
            let resp: ModelPrepareResponse = try await requestJSON(
                "/api/transcription/models/\(model.id)/prepare",
                method: "POST",
                body: [
                    "runtime": targetRuntime,
                    "repair": false
                ]
            )
            inFlightModelPrepares[model.id] = resp.taskId
            transcriptionRuntimeByModel[model.id] = targetRuntime
            UserDefaults.standard.set(transcriptionRuntimeByModel, forKey: Self.runtimeByModelDefaultsKey)
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            let rtName = model.runtimes?.first(where: { $0.id == targetRuntime })?.name ?? targetRuntime
            showToast("已开始下载模型：\(model.name)（\(rtName)）", severity: .info, target: toastTarget)
        } catch {
            showToast("模型下载启动失败：\(error.localizedDescription)", severity: .error, target: toastTarget)
        }
    }

    func ensurePlayableVideo(for project: Project, manual: Bool = false) async {
        if !manual && ProcessInfo.processInfo.environment["SUBTITLE_FACTORY_DEBUG_SNAPSHOT_DIR"] != nil {
            return
        }
        if !project.videoAvailable && project.audioAvailable {
            if manual {
                showToast("纯音频项目可直接原生播放", severity: .info)
            }
            return
        }
        if manual {
            cancelledAutoTranscodeProjects.remove(project.id)
        } else if autoTranscodeRequestedProjects.contains(project.id)
            || cancelledAutoTranscodeProjects.contains(project.id) {
            return
        }
        if globalTasks.contains(where: { $0.projectId == project.id && $0.type == "transcode_video" && $0.isActive }) {
            return
        }
        autoTranscodeRequestedProjects.insert(project.id)
        do {
            let resp: EnsurePlayableVideoResponse = try await requestJSON(
                "/api/projects/\(project.id)/ensure-playable-video",
                method: "POST",
                body: [:]
            )
            if let taskId = resp.taskId, !taskId.isEmpty {
                await refreshGlobalTasks(forceFull: true)
                wakePolling()
                showToast("检测到非原生视频编码，正在硬件加速转换为可播放格式…", severity: .info, durationSeconds: 4.0)
            } else if resp.alreadyPlayable == true && manual {
                showToast("当前视频已支持原生播放", severity: .info)
            }
        } catch {
            if manual {
                showToast("视频格式转换失败：\(error.localizedDescription)", severity: .error)
            }
        }
    }

    func downloadProjectMedia(_ project: Project) async {
        guard let sourceUrl = project.sourceUrl, !sourceUrl.isEmpty else {
            showToast("该项目没有可重新下载的链接", severity: .error)
            return
        }
        do {
            let boundary = "Boundary-\(UUID().uuidString)"
            var req = try makeRequest(
                path: "/api/projects/\(project.id)/download",
                method: "POST",
                contentType: "multipart/form-data; boundary=\(boundary)"
            )
            var formBody = Data()
            formBody.append(Data("--\(boundary)\r\n".utf8))
            formBody.append(Data("Content-Disposition: form-data; name=\"url\"\r\n\r\n".utf8))
            formBody.append(Data("\(sourceUrl)\r\n--\(boundary)--\r\n".utf8))
            req.httpBody = formBody
            _ = try await performData(req)
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            showToast("已重新开始下载视频", severity: .success)
        } catch {
            showToast("重新下载失败：\(error.localizedDescription)", severity: .error)
        }
    }

    private func dismissFailedBanners(for projectId: String) {
        for task in globalTasks where task.projectId == projectId && task.isFailed {
            dismissedTaskBannerIds.insert(task.id)
        }
    }

    func retryTask(_ task: TaskStatus, for project: Project) async {
        dismissedTaskBannerIds.insert(task.id)
        dismissFailedBanners(for: project.id)
        switch task.type {
        case "download", "materialize_video", "switch_media_mode":
            await downloadProjectMedia(project)
        case "transcode_video":
            await ensurePlayableVideo(for: project, manual: true)
        case "clean":
            await runAIClean(for: project)
        case "translate":
            await runAITranslate(for: project)
        case "render":
            let wasBilingual = renderedExportBilingualByProjectId[project.id] ?? (subtitleStyle.overlayMode == .bilingual)
            await exportProject(project, format: "mp4", bilingual: wasBilingual)
        default:
            await startTranscriptionWorkflow(for: project)
        }
    }

    func currentExportSignature(for project: Project, bilingual: Bool) -> String {
        let rev = project.editRevision ?? 0
        let segCount = activeProject?.id == project.id ? segments.count : project.segmentsCount
        return "\(rev)|\(segCount)|\(subtitleStyle.signatureKey)|\(bilingual ? 1 : 0)"
    }

    func isHardsubExportFresh(for project: Project, bilingual: Bool) -> Bool {
        guard hardsubExportURL(for: project) != nil else { return false }
        guard let savedSig = renderedExportSignatureByProjectId[project.id] else {
            return false
        }
        return savedSig == currentExportSignature(for: project, bilingual: bilingual)
    }

    func hardsubExportURL(for project: Project) -> URL? {
        let url = dataDirectoryURL.appendingPathComponent("exports/\(project.id)_hardsub.mp4")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return fileSize > 0 ? url : nil
    }

    func saveHardsubVideo(for project: Project, bilingual: Bool? = nil) {
        guard let sourceURL = hardsubExportURL(for: project) else {
            showToast("未找到已生成的 MP4 成片，请先导出", severity: .error)
            return
        }
        let isBilingual = bilingual
            ?? renderedExportBilingualByProjectId[project.id]
            ?? (subtitleStyle.overlayMode == .bilingual)
        let safeBase = project.title.replacingOccurrences(of: "/", with: "-")
        let suffix = isBilingual ? "_双语字幕成片.mp4" : "_字幕成片.mp4"
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(safeBase)\(suffix)"
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dest = panel.url else { return }

        isBusyOperation = true
        busyHint = "正在保存成片至 \(dest.lastPathComponent)…"
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    if FileManager.default.fileExists(atPath: dest.path) {
                        try FileManager.default.removeItem(at: dest)
                    }
                    try FileManager.default.copyItem(at: sourceURL, to: dest)
                }.value
                isBusyOperation = false
                busyHint = nil
                showToast("已保存成片至 \(dest.lastPathComponent)", severity: .success)
            } catch {
                isBusyOperation = false
                busyHint = nil
                showToast("保存成片失败：\(error.localizedDescription)", severity: .error)
            }
        }
    }

    func revealHardsubVideoInFinder(for project: Project) {
        guard let sourceURL = hardsubExportURL(for: project) else {
            showToast("未找到已生成的 MP4 成片", severity: .error)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([sourceURL])
    }

    private func requestCloudConsentIfNeeded(
        action: CloudConsentRequest.ActionKind,
        providerId: String,
        actionLabel: String
    ) async -> Bool {
        if textProcessingConsentGranted {
            return true
        }
        await refreshCloudAuthorizations()
        if textProcessingConsentGranted {
            return true
        }
        let summary = providerSummary(for: providerId)
        pendingCloudConsent = CloudConsentRequest(
            title: "云端 AI 字幕处理授权",
            message: "即将把字幕文本发送至当前配置的 AI 服务（\(summary)）执行「\(actionLabel)」。后续将记住此授权，是否继续？",
            providerId: providerId,
            action: action
        )
        return false
    }

    func startTranscriptionWorkflow(for project: Project, skipConsentCheck: Bool = false) async {
        dismissFailedBanners(for: project.id)
        if models.isEmpty {
            await refreshModels(for: selectedSourceLanguage)
        }
        if enableCleanAfterTranscribe || enableTranslateAfterTranscribe {
            await ensureAIProvidersLoaded()
        }
        let normalizedTarget = LanguageOption.normalizedTargetCode(
            selectedTargetLanguage,
            fallback: defaultTargetLanguageCode
        )
        if enableCleanAfterTranscribe && !isAIProviderReady(aiAssignments.cleanProviderId) {
            showToast("请先为所选 AI 服务配置 API 密钥后再开启自动整理/翻译", severity: .error)
            openSettings(tab: .ai)
            return
        }
        if enableTranslateAfterTranscribe
            && !isAIProviderReady(aiAssignments.translateProviderId) {
            showToast("请先为所选 AI 服务配置 API 密钥后再开启自动整理/翻译", severity: .error)
            openSettings(tab: .ai)
            return
        }
        if !skipConsentCheck && (enableCleanAfterTranscribe || enableTranslateAfterTranscribe) {
            let pid = enableTranslateAfterTranscribe ? aiAssignments.translateProviderId : aiAssignments.cleanProviderId
            let label = (enableCleanAfterTranscribe && enableTranslateAfterTranscribe)
                ? "转写后自动整理与翻译"
                : (enableCleanAfterTranscribe ? "转写后自动整理" : "转写后自动翻译")
            let allowed = await requestCloudConsentIfNeeded(
                action: .workflow(project),
                providerId: pid,
                actionLabel: label
            )
            if !allowed { return }
        }

        // Pre-flight explicit model language check to give one honest, clear message.
        if selectedModelId != "auto",
           let chosenModel = models.first(where: { $0.id == selectedModelId }),
           !chosenModel.supportsLanguage(selectedSourceLanguage) {
            let langLabel = LanguageOption.label(for: selectedSourceLanguage)
            showToast(
                "\(chosenModel.name) 不支持「\(langLabel)」，请在右侧「流程」面板切换为自动推荐或支持多语言的模型",
                severity: .error,
                durationSeconds: 4.5
            )
            return
        }

        do {
            let willTranslate = enableTranslateAfterTranscribe
            let resolved = resolvedModelAndRuntime(for: selectedSourceLanguage)
            var payload: [String: Any] = [
                "model": resolved.modelId,
                "runtime": resolved.runtimeId,
                "language": selectedSourceLanguage,
                "enable_clean": enableCleanAfterTranscribe,
                "enable_translate": willTranslate,
                "target_language": normalizedTarget,
                "text_processing_consent": enableCleanAfterTranscribe || willTranslate
            ]
            if !project.videoAvailable && !project.audioAvailable,
               let sourceUrl = project.sourceUrl, !sourceUrl.isEmpty {
                payload["source_url"] = sourceUrl
            }
            let _: TaskTriggerResponse = try await requestJSON(
                "/api/projects/\(project.id)/workflow",
                method: "POST",
                body: payload
            )
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            showToast("已开始语音转写任务", severity: .success)
        } catch {
            showToast("启动转写失败：\(error.localizedDescription)", severity: .error, durationSeconds: 4.5)
        }
    }

    func runAIClean(for project: Project, skipConsentCheck: Bool = false) async {
        dismissFailedBanners(for: project.id)
        await ensureAIProvidersLoaded()
        guard isAIProviderReady(aiAssignments.cleanProviderId) else {
            showToast("请先为所选 AI 服务配置 API 密钥后再进行校对整理", severity: .error)
            openSettings(tab: .ai)
            return
        }
        if !skipConsentCheck {
            let allowed = await requestCloudConsentIfNeeded(
                action: .clean(project),
                providerId: aiAssignments.cleanProviderId,
                actionLabel: "AI 整理"
            )
            if !allowed { return }
        }
        do {
            let _: TaskTriggerResponse = try await requestJSON(
                "/api/projects/\(project.id)/clean",
                method: "POST",
                body: [:]
            )
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            showToast("已开始 AI 校对整理", severity: .success)
        } catch {
            showToast("AI 整理失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func runAITranslate(for project: Project, skipConsentCheck: Bool = false) async {
        dismissFailedBanners(for: project.id)
        await ensureAIProvidersLoaded()
        guard isAIProviderReady(aiAssignments.translateProviderId) else {
            showToast("请先为所选 AI 服务配置 API 密钥后再进行字幕翻译", severity: .error)
            openSettings(tab: .ai)
            return
        }
        if !skipConsentCheck {
            let allowed = await requestCloudConsentIfNeeded(
                action: .translate(project),
                providerId: aiAssignments.translateProviderId,
                actionLabel: "AI 翻译"
            )
            if !allowed { return }
        }
        let targetLang = LanguageOption.normalizedTargetCode(
            selectedTargetLanguage,
            fallback: defaultTargetLanguageCode
        )
        selectedTargetLanguage = targetLang
        UserDefaults.standard.set(targetLang, forKey: Self.defaultTargetLanguageDefaultsKey)
        if var active = activeProject, active.id == project.id {
            active.targetLanguage = targetLang
            activeProject = active
        }
        if let idx = projects.firstIndex(where: { $0.id == project.id }) {
            projects[idx].targetLanguage = targetLang
        }
        do {
            let _: TaskTriggerResponse = try await requestJSON(
                "/api/projects/\(project.id)/translate",
                method: "POST",
                body: ["target_language": targetLang]
            )
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            showToast("已开始 AI 翻译为 \(LanguageOption.label(for: targetLang))", severity: .success)
        } catch {
            showToast("AI 翻译失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func exportProject(_ project: Project, format: String, bilingual: Bool) async {
        if format == "mp4" && !project.videoAvailable {
            showToast("当前项目无本地视频画面，无法压制 MP4 成片", severity: .error)
            return
        }
        isBusyOperation = true
        busyHint = "正在准备导出 \(format.uppercased())…"
        var didClearBusy = false
        defer {
            if !didClearBusy {
                isBusyOperation = false
                busyHint = nil
            }
        }
        do {
            let stylePayload = subtitleStyle.toBackendStyleDictionary()
            let primaryLanguage = subtitleStyle.overlayMode == .translated ? "translated" : "original"
            let effectiveBilingual = bilingual
            if format == "mp4" {
                pendingRenderSignatures[project.id] = (
                    signature: currentExportSignature(for: project, bilingual: effectiveBilingual),
                    bilingual: effectiveBilingual
                )
            }
            let resp: ExportResponse = try await requestJSON(
                "/api/projects/\(project.id)/export",
                method: "POST",
                body: [
                    "format": format,
                    "bilingual": effectiveBilingual,
                    "primary_language": primaryLanguage,
                    "style": stylePayload
                ]
            )
            if let taskId = resp.taskId, !taskId.isEmpty {
                await refreshGlobalTasks(forceFull: true)
                wakePolling()
                showToast(resp.message ?? "正在后台合成成片，可在任务栏查看进度", severity: .info)
                return
            }

            // Dismiss busy spinner BEFORE presenting the modal NSSavePanel.
            isBusyOperation = false
            busyHint = nil
            didClearBusy = true

            let safeBase = project.title.replacingOccurrences(of: "/", with: "-")
            let ext = format == "srt-bilingual" ? "srt" : format
            let suggestedName = "\(safeBase).\(ext)"

            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedName
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let dest = panel.url else { return }

            if let sourcePath = resp.path, FileManager.default.fileExists(atPath: sourcePath) {
                try await Task.detached(priority: .userInitiated) {
                    if FileManager.default.fileExists(atPath: dest.path) {
                        try FileManager.default.removeItem(at: dest)
                    }
                    try FileManager.default.copyItem(at: URL(fileURLWithPath: sourcePath), to: dest)
                }.value
                showToast("已保存到 \(dest.lastPathComponent)", severity: .success)
                return
            }

            let encodedFmt = format.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? format
            let req = try makeRequest(path: "/api/projects/\(project.id)/export/download?fmt=\(encodedFmt)", method: "GET", contentType: nil)
            let data = try await performData(req)
            try await Task.detached(priority: .userInitiated) {
                try data.write(to: dest)
            }.value
            showToast("已导出到 \(dest.lastPathComponent)", severity: .success)
        } catch {
            if format == "mp4" {
                pendingRenderSignatures.removeValue(forKey: project.id)
            }
            showToast("导出失败：\(error.localizedDescription)", severity: .error)
        }
    }

    func controlTask(_ taskId: String, action: String) async {
        do {
            try await requestVoid("/api/tasks/\(taskId)/\(action)", method: "POST")
            await refreshGlobalTasks()
        } catch {
            showToast("任务控制失败：\(error.localizedDescription)", severity: .error)
        }
    }
}
