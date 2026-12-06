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
    @Published var inlineLinkBarExpanded: Bool = false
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
    @Published var appearanceMode: NativeAppearanceMode = .light

    @Published var aiProviders: [AIProviderCard] = []
    @Published var aiAssignments = AIAssignments(
        cleanProviderId: "deepseek",
        translateProviderId: "deepseek",
        contentProviderId: "deepseek"
    )
    @Published var qualityIssues: [QualityIssue] = []
    @Published var jumpSegmentRequest: (index: Int, id: UUID)?

    @Published var selectedModelId: String = "auto"
    @Published var selectedRuntimeId: String = ""
    @Published var selectedSourceLanguage: String = "auto"
    @Published var selectedTargetLanguage: String = "zh"
    @Published var enableCleanAfterTranscribe: Bool = false
    @Published var enableTranslateAfterTranscribe: Bool = false

    @Published var toastMessage: String?
    @Published var isBusyOperation: Bool = false
    @Published var busyHint: String?
    @Published var autoTranscribeOnLinkImport: Bool = true {
        didSet {
            UserDefaults.standard.set(autoTranscribeOnLinkImport, forKey: Self.autoTranscribeLinkDefaultsKey)
        }
    }
    @Published var pendingCandidates: [TranscriptionCandidateRun] = []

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
    private let imageCache = NSCache<NSString, NSImage>()
    private var inFlightThumbnails: [String: Task<NSImage?, Never>] = [:]
    private var segmentsCache: [String: [SubtitleSegment]] = [:]
    private var qualityCache: [String: [QualityIssue]] = [:]
    private var dismissedCandidateIds: Set<String> = []
    private var autoTranscodeRequestedProjects: Set<String> = []
    private var seenTerminalTaskIds: Set<String> = []
    private var didSeedInitialTasks: Bool = false
    private var inFlightModelPrepares: [String: String] = [:]

    private static let subtitleStyleDefaultsKey = "subtitle_factory_native_subtitle_style_v1"
    private static let autoTranscribeLinkDefaultsKey = "subtitle_factory_auto_transcribe_link_v1"
    private static let defaultTargetLanguageDefaultsKey = "subtitle_factory_default_target_language_v1"

    init() {
        imageCache.countLimit = 300
        if UserDefaults.standard.object(forKey: Self.autoTranscribeLinkDefaultsKey) != nil {
            autoTranscribeOnLinkImport = UserDefaults.standard.bool(forKey: Self.autoTranscribeLinkDefaultsKey)
        }
        if let savedTarget = UserDefaults.standard.string(forKey: Self.defaultTargetLanguageDefaultsKey) {
            selectedTargetLanguage = LanguageOption.normalizedTargetCode(savedTarget, fallback: "zh")
        }
        if let data = UserDefaults.standard.data(forKey: Self.subtitleStyleDefaultsKey),
           let decoded = try? JSONDecoder().decode(SubtitleStyleConfig.self, from: data) {
            subtitleStyle = decoded
        }
    }

    private func persistSubtitleStyle() {
        if let encoded = try? JSONEncoder().encode(subtitleStyle) {
            UserDefaults.standard.set(encoded, forKey: Self.subtitleStyleDefaultsKey)
        }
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

    func projectTitle(for projectId: String) -> String {
        if let active = activeProject, active.id == projectId {
            return active.title
        }
        if let proj = projects.first(where: { $0.id == projectId }) {
            return proj.title
        }
        for detail in playlistBatches {
            if let match = detail.items.compactMap(\.project).first(where: { $0.id == projectId }) {
                return match.title
            }
        }
        return "后台任务"
    }

    func dismissTaskBanner(_ taskId: String) {
        dismissedTaskBannerIds.insert(taskId)
    }

    func openTaskProject(_ task: TaskStatus) {
        if let target = projects.first(where: { $0.id == task.projectId }) {
            openProject(target)
            return
        }
        for detail in playlistBatches {
            if let match = detail.items.compactMap(\.project).first(where: { $0.id == task.projectId }) {
                openProject(match)
                return
            }
        }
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

    var dataDirectoryURL: URL {
        if let envDataDir = ProcessInfo.processInfo.environment["SUBTITLE_FACTORY_DATA_DIR"],
           !envDataDir.isEmpty {
            return URL(fileURLWithPath: envDataDir)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.subtitlefactory.desktop/data")
    }

    var displaySelectedModelName: String {
        if selectedModelId == "auto" { return "自动推荐" }
        return models.first(where: { $0.id == selectedModelId })?.name ?? selectedModelId
    }

    var activeCleanProviderSummary: String {
        let pid = aiAssignments.cleanProviderId
        guard let card = aiProviders.first(where: { $0.providerId == pid }) else {
            return "未配置"
        }
        if !card.hasApiKey {
            return "\(card.name) · 未配置密钥"
        }
        return "\(card.name) · \(card.model)"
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

    func showToast(_ message: String, durationSeconds: Double = 3.0) {
        toastMessage = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(durationSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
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
        let dataDir = appSupportRoot.appendingPathComponent("data")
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
            for attempt in 0..<90 {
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
                self.connectionState = .error("后端健康检查超时，请查看 native-backend.log")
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
        _ = await (p, b, t)
        lastInitialLoadMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0

        Task { [weak self] in
            guard let self else { return }
            async let m: Void = self.refreshModels()
            async let a: Void = self.refreshAIProviders()
            async let w: Void = self.prewarmRecentSegments()
            _ = await (m, a, w)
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
                return msg
            }
            if let detail = json["detail"] as? [String: Any], let msg = detail["message"] as? String {
                return msg
            }
            if let detail = json["detail"] as? String {
                return detail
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
            showToast("模型下载完成，现已就绪")
        }

        if finished.contains(where: { $0.type == "render" && $0.status == "success" }) {
            showToast("MP4 烧录成片已生成，可在「导出」页另存或打开所在文件夹", durationSeconds: 4.0)
        }

        if let transcodeDone = finished.first(where: { $0.type == "transcode_video" && $0.status == "success" }) {
            await refreshProjects()
            if activeProject?.id == transcodeDone.projectId {
                await refreshProjectDetail(projectId: transcodeDone.projectId)
            }
            showToast("视频已转换为原生可播放格式")
        }

        if let activeId = activeProject?.id,
           finished.contains(where: { $0.projectId == activeId && ($0.type == "workflow" || $0.type == "transcribe") && $0.status == "success" }) {
            await refreshTranscriptionCandidates(projectId: activeId)
            await refreshQualityIssues(projectId: activeId)
        }

        if let failedTask = finished.first(where: {
            $0.status == "failed" && ($0.projectId == activeProject?.id || $0.type == "prepare_model")
        }) {
            let reason = (failedTask.error?.isEmpty == false ? failedTask.error : nil) ?? failedTask.message
            showToast(reason.isEmpty ? "\(failedTask.typeTitle)失败" : "\(failedTask.typeTitle)失败：\(reason)", durationSeconds: 4.5)
        }
    }

    func refreshModels() async {
        do {
            let resp: TranscriptionModelsResponse = try await requestJSON("/api/transcription/models?language=\(selectedSourceLanguage)")
            if models != resp.models {
                models = resp.models
            }
            if let rec = resp.recommendedModel, !rec.isEmpty, recommendedModelId != rec {
                recommendedModelId = rec
            }
            if selectedModelId == "auto", let firstReady = resp.models.first(where: \.ready) {
                selectedModelId = firstReady.id
                selectedRuntimeId = firstReady.selectedRuntime ?? firstReady.runtimes?.first(where: \.available)?.id ?? ""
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

    func openProject(_ project: Project) {
        activeProject = project
        studioMode = .subtitles
        selectedSourceLanguage = project.language
        selectedTargetLanguage = LanguageOption.normalizedTargetCode(
            project.targetLanguage,
            fallback: defaultTargetLanguageCode
        )
        segments = segmentsCache[project.id] ?? []
        qualityIssues = qualityCache[project.id] ?? []
        pendingCandidates = []
        lastObservedDraftCount = activeTaskByProjectId[project.id]?.details?.generatedSegments ?? 0
        rebuildTaskDerivedState()
        Task {
            await refreshProjectDetail(projectId: project.id)
            await refreshQualityIssues(projectId: project.id)
            await refreshTranscriptionCandidates(projectId: project.id)
        }
    }

    func closeActiveProject() {
        activeProject = nil
        segments = []
        qualityIssues = []
        pendingCandidates = []
        jumpSegmentRequest = nil
        inspectorVisible = false
        isPlayerFullscreen = false
        isTheaterMode = false
        selectedTargetLanguage = defaultTargetLanguageCode
        lastObservedDraftCount = 0
        rebuildTaskDerivedState()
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
            showToast("保存目标语言失败：\(error.localizedDescription)")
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
            showToast("加载项目详情失败：\(error.localizedDescription)")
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
            showToast("已采用新转写的 \(resp.segments.count) 条字幕")
        } catch {
            showToast("应用候选字幕失败：\(error.localizedDescription)")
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
            _ = try await performSegmentOperation(
                projectId: projectId,
                payload: [
                    "operation": "update_many",
                    "items": [item],
                    "include_locked": locked != nil
                ]
            )
            if let locked {
                showToast(locked ? "已锁定第 \(index) 条字幕" : "已解锁第 \(index) 条字幕", durationSeconds: 1.6)
            } else {
                showToast("已保存第 \(index) 条字幕", durationSeconds: 1.8)
            }
        } catch {
            showToast("保存失败：\(error.localizedDescription)")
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
            showToast("已拆分第 \(index) 条字幕", durationSeconds: 1.8)
        } catch {
            showToast("拆分失败：\(error.localizedDescription)")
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
            showToast("已合并字幕", durationSeconds: 1.8)
        } catch {
            showToast("合并失败：\(error.localizedDescription)")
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
            showToast("已删除字幕", durationSeconds: 1.8)
        } catch {
            showToast("删除失败：\(error.localizedDescription)")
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
            showToast(resp.affectedCount > 0 ? "已替换 \(resp.affectedCount) 条字幕" : "未找到匹配文本")
            return resp.affectedCount
        } catch {
            showToast("批量替换失败：\(error.localizedDescription)")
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
            let resp: EditorOperationResponse = try await requestJSON(
                "/api/projects/\(projectId)/editor/\(pathSuffix)",
                method: "POST",
                body: ["expected_revision": rev]
            )
            applyEditorResult(resp, projectId: projectId)
            showToast(label, durationSeconds: 1.6)
        } catch {
            showToast("\(error.localizedDescription)")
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
            let fileData = try Data(contentsOf: fileURL)
            let rev = activeProject?.id == project.id ? (activeProject?.editRevision ?? 0) : (project.editRevision ?? 0)
            var body = Data()
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"expected_revision\"\r\n\r\n".utf8))
            body.append(Data("\(rev)\r\n".utf8))
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\n".utf8))
            body.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
            body.append(fileData)
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            req.httpBody = body

            let data = try await performData(req)
            let resp = try decoder.decode(EditorOperationResponse.self, from: data)
            applyEditorResult(resp, projectId: project.id)
            await refreshQualityIssues(projectId: project.id)
            showToast("已导入 \(resp.segments.count) 条字幕")
        } catch {
            showToast("字幕导入失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Quality, Tasks & AI Settings

    func refreshQualityIssues(projectId: String) async {
        do {
            let resp: QualityIssuesResponse = try await requestJSON("/api/projects/\(projectId)/quality/issues?status=open")
            qualityCache[projectId] = resp.issues
            if activeProject?.id == projectId && qualityIssues != resp.issues {
                qualityIssues = resp.issues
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
            if activeProject?.id == projectId {
                qualityIssues = resp.issues
            }
            showToast(resp.issues.isEmpty ? "质检通过，未发现明显问题" : "发现 \(resp.issues.count) 个字幕问题")
        } catch {
            showToast("质检扫描失败：\(error.localizedDescription)")
        }
    }

    func fixQualityIssue(projectId: String, issueId: String) async {
        do {
            let rev = activeProject?.id == projectId ? (activeProject?.editRevision ?? 0) : 0
            let resp: QualityFixResponse = try await requestJSON(
                "/api/projects/\(projectId)/quality/issues/\(issueId)/fix",
                method: "POST",
                body: [
                    "expected_revision": rev,
                    "apply": true
                ]
            )
            if let editor = resp.editor {
                applyEditorResult(editor, projectId: projectId)
            }
            await refreshQualityIssues(projectId: projectId)
            showToast("已自动修复该字幕问题", durationSeconds: 1.8)
        } catch {
            showToast("自动修复失败：\(error.localizedDescription)")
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
            showToast("忽略失败：\(error.localizedDescription)")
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

    func pauseTask(_ taskId: String) async {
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
            showToast("任务已暂停", durationSeconds: 1.6)
        } catch {
            globalTasks = previousSnapshot
            rebuildTaskDerivedState()
            await refreshGlobalTasks(forceFull: true)
            showToast("暂停失败：\(error.localizedDescription)")
        }
    }

    func resumeTask(_ taskId: String) async {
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
            showToast("任务已继续", durationSeconds: 1.6)
        } catch {
            globalTasks = previousSnapshot
            rebuildTaskDerivedState()
            await refreshGlobalTasks(forceFull: true)
            showToast("继续失败：\(error.localizedDescription)")
        }
    }

    func cancelTask(_ taskId: String) async {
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
            showToast("任务已终止", durationSeconds: 1.6)
        } catch {
            globalTasks = previousSnapshot
            rebuildTaskDerivedState()
            await refreshGlobalTasks(forceFull: true)
            showToast("终止失败：\(error.localizedDescription)")
        }
    }

    func refreshAIProviders() async {
        do {
            let resp: AIProvidersResponse = try await requestJSON("/api/settings/ai/providers")
            aiProviders = resp.providers
            aiAssignments = resp.assignments
        } catch {
            // Optional during startup.
        }
    }

    @discardableResult
    func saveAIProvider(
        providerId: String,
        baseUrl: String,
        model: String,
        apiKey: String,
        thinkingEnabled: Bool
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
            if let idx = aiProviders.firstIndex(where: { $0.providerId == providerId }) {
                aiProviders[idx] = resp.provider
            }
            showToast("已保存 \(resp.provider.name) 配置")
            return true
        } catch {
            showToast("保存失败：\(error.localizedDescription)")
            return false
        }
    }

    func testAIProvider(providerId: String) async {
        do {
            let resp: AIProviderTestResponse = try await requestJSON(
                "/api/settings/ai/providers/\(providerId)/test",
                method: "POST",
                body: [:]
            )
            if let idx = aiProviders.firstIndex(where: { $0.providerId == providerId }) {
                aiProviders[idx] = resp.provider
            }
            showToast("\(resp.provider.name) 连接正常 (\(resp.latencyMs) ms)")
        } catch {
            await refreshAIProviders()
            showToast("连接测试失败：\(error.localizedDescription)")
        }
    }

    func saveAIAssignments(cleanId: String, translateId: String, contentId: String) async {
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
            showToast("已更新 AI 任务分配", durationSeconds: 1.8)
        } catch {
            showToast("更新分配失败：\(error.localizedDescription)")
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
            showToast("已重命名为「\(trimmed)」")
        } catch {
            showToast("重命名失败：\(error.localizedDescription)")
        }
    }

    func trashProject(_ project: Project) async {
        do {
            try await requestVoid("/api/projects/\(project.id)/trash", method: "POST")
            if activeProject?.id == project.id {
                closeActiveProject()
            }
            await refreshProjects()
            showToast("已将「\(project.title)」移入废纸篓")
        } catch {
            showToast("移动失败：\(error.localizedDescription)")
        }
    }

    func restoreProject(_ project: Project) async {
        do {
            try await requestVoid("/api/projects/\(project.id)/restore", method: "POST")
            await refreshProjects()
            showToast("已恢复「\(project.title)」")
        } catch {
            showToast("恢复失败：\(error.localizedDescription)")
        }
    }

    func deleteProjectForever(_ project: Project) async {
        do {
            try await requestVoid("/api/projects/\(project.id)?permanent=true", method: "DELETE")
            await refreshProjects()
            showToast("已彻底删除「\(project.title)」")
        } catch {
            showToast("删除失败：\(error.localizedDescription)")
        }
    }

    func emptyTrash() async {
        do {
            try await requestVoid("/api/projects/trash?confirm=true", method: "DELETE")
            await refreshProjects()
            showToast("已清空回收站")
        } catch {
            showToast("清空回收站失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Import & Workflows

    func pickAndImportLocalFile() {
        let panel = NSOpenPanel()
        panel.title = "选择本地音视频文件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            .movie, .video, .mpeg4Movie, .quickTimeMovie, .audio, .mp3, .wav
        ]
        guard panel.runModal() == .OK, let fileURL = panel.url else { return }
        Task {
            await importLocalMediaFile(fileURL)
        }
    }

    func importLocalMediaFile(_ fileURL: URL) async {
        isBusyOperation = true
        busyHint = "正在导入 \(fileURL.lastPathComponent)…"
        defer {
            isBusyOperation = false
            busyHint = nil
        }

        let title = fileURL.deletingPathExtension().lastPathComponent
        do {
            let created: ProjectCreateResponse = try await requestJSON(
                "/api/projects",
                method: "POST",
                body: [
                    "source_type": "local",
                    "title": title,
                    "language": selectedSourceLanguage,
                    "target_language": LanguageOption.normalizedTargetCode(selectedTargetLanguage, fallback: defaultTargetLanguageCode)
                ]
            )

            let boundary = "Boundary-\(UUID().uuidString)"
            var req = try makeRequest(
                path: "/api/projects/\(created.projectId)/import-local",
                method: "POST",
                contentType: "multipart/form-data; boundary=\(boundary)"
            )

            let fileData = try Data(contentsOf: fileURL)
            var body = Data()
            func appendField(_ name: String, _ value: String) {
                body.append(Data("--\(boundary)\r\n".utf8))
                body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
                body.append(Data("\(value)\r\n".utf8))
            }
            appendField("autostart", "false")
            appendField("model", selectedModelId)
            appendField("language", selectedSourceLanguage)
            if !selectedRuntimeId.isEmpty {
                appendField("runtime", selectedRuntimeId)
            }
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\n".utf8))
            body.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
            body.append(fileData)
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            req.httpBody = body

            _ = try await performData(req)
            await refreshProjects()
            if let proj = projects.first(where: { $0.id == created.projectId }) {
                openProject(proj)
            }
            showToast("已导入「\(title)」")
        } catch {
            showToast("导入失败：\(error.localizedDescription)")
        }
    }

    @discardableResult
    func createFromLink(urlString: String, title: String) async -> Bool {
        let cleanURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanURL.isEmpty else { return false }
        isBusyOperation = true
        busyHint = autoTranscribeOnLinkImport
            ? "正在创建项目并启动下载与自动转写…"
            : "正在创建链接项目并开始下载…"
        defer {
            isBusyOperation = false
            busyHint = nil
        }
        do {
            let normalizedTarget = LanguageOption.normalizedTargetCode(selectedTargetLanguage, fallback: defaultTargetLanguageCode)
            var payload: [String: Any] = [
                "source_type": "youtube",
                "source_url": cleanURL,
                "language": selectedSourceLanguage,
                "target_language": normalizedTarget,
                "media_mode": "local"
            ]
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTitle.isEmpty { payload["title"] = cleanTitle }

            let created: ProjectCreateResponse = try await requestJSON("/api/projects", method: "POST", body: payload)
            if autoTranscribeOnLinkImport {
                let canClean = enableCleanAfterTranscribe && isAIProviderReady(aiAssignments.cleanProviderId)
                let canTranslate = enableTranslateAfterTranscribe
                    && isAIProviderReady(aiAssignments.translateProviderId)
                var workflowPayload: [String: Any] = [
                    "model": selectedModelId,
                    "language": selectedSourceLanguage,
                    "source_url": cleanURL,
                    "enable_clean": canClean,
                    "enable_translate": canTranslate,
                    "target_language": normalizedTarget,
                    "text_processing_consent": canClean || canTranslate
                ]
                let runtime = resolvedRuntimeForSelectedModel()
                if !runtime.isEmpty {
                    workflowPayload["runtime"] = runtime
                }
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

            await refreshProjects()
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            if let proj = projects.first(where: { $0.id == created.projectId }) {
                openProject(proj)
            }
            showToast(autoTranscribeOnLinkImport ? "已开始下载并自动生成字幕" : "已开始下载并创建项目")
            return true
        } catch {
            showToast("链接创建失败：\(error.localizedDescription)")
            return false
        }
    }

    private func resolvedReadyRuntimeId() -> String {
        if !selectedRuntimeId.isEmpty {
            return selectedRuntimeId
        }
        if let firstReady = models.first(where: \.ready) {
            return firstReady.selectedRuntime ?? firstReady.runtimes?.first(where: \.available)?.id ?? ""
        }
        return ""
    }

    private func playlistWorkflowConfiguration(transcribe: Bool? = nil, aiAuthorized: Bool = false) -> [String: Any] {
        let runtime = resolvedReadyRuntimeId()
        let enableTranscribe = transcribe ?? !runtime.isEmpty
        return [
            "model": selectedModelId,
            "runtime": runtime,
            "language": selectedSourceLanguage,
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
        guard !cleanURL.isEmpty else { return false }
        isBusyOperation = true
        busyHint = "正在解析并导入播放列表…"
        defer {
            isBusyOperation = false
            busyHint = nil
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
            await refreshPlaylistBatches()
            await refreshGlobalTasks()
            expandedPlaylistIds.insert(detail.batch.id)
            showToast("已加入播放列表「\(detail.batch.title)」(\(detail.batch.itemCount) 集)")
            return true
        } catch {
            showToast("播放列表导入失败：\(error.localizedDescription)")
            return false
        }
    }

    func pausePlaylistBatch(_ batchId: String) async {
        do {
            let _: PlaylistBatchDetail = try await requestJSON("/api/batches/\(batchId)/pause", method: "POST", body: [:])
            await refreshPlaylistBatches()
            await refreshGlobalTasks()
            showToast("播放列表任务已暂停")
        } catch {
            showToast("暂停失败：\(error.localizedDescription)")
        }
    }

    func resumePlaylistBatch(_ batchId: String) async {
        do {
            let _: PlaylistBatchDetail = try await requestJSON("/api/batches/\(batchId)/resume", method: "POST", body: [:])
            await refreshPlaylistBatches()
            await refreshGlobalTasks()
            showToast("播放列表任务已继续")
        } catch {
            showToast("恢复失败：\(error.localizedDescription)")
        }
    }

    func syncPlaylistBatch(_ batchId: String) async {
        do {
            let _: PlaylistBatchDetail = try await requestJSON("/api/batches/\(batchId)/sync", method: "POST", body: [:])
            await refreshPlaylistBatches()
            await refreshGlobalTasks()
            showToast("播放列表已同步")
        } catch {
            showToast("同步失败：\(error.localizedDescription)")
        }
    }

    func retryPlaylistBatch(_ batchId: String) async {
        do {
            let _: PlaylistBatchDetail = try await requestJSON("/api/batches/\(batchId)/retry-failed", method: "POST", body: [:])
            await refreshPlaylistBatches()
            await refreshGlobalTasks()
            showToast("已重新提交失败剧集")
        } catch {
            showToast("重试失败：\(error.localizedDescription)")
        }
    }

    func retryPlaylistItem(batchId: String, itemId: String) async {
        do {
            let _: PlaylistBatchDetail = try await requestJSON("/api/batches/\(batchId)/items/\(itemId)/retry", method: "POST", body: [:])
            await refreshPlaylistBatches()
            await refreshGlobalTasks()
            showToast("已重试该集任务")
        } catch {
            showToast("重试失败：\(error.localizedDescription)")
        }
    }

    func runPlaylistStage(batchId: String, stage: String, aiAuthorized: Bool = false) async {
        do {
            let config = playlistWorkflowConfiguration(transcribe: true, aiAuthorized: aiAuthorized)
            let _: PlaylistBatchDetail = try await requestJSON(
                "/api/batches/\(batchId)/stages/\(stage)",
                method: "POST",
                body: ["configuration": config]
            )
            await refreshPlaylistBatches()
            await refreshGlobalTasks()
            showToast("已启动播放列表批量\(stage == "transcribe" ? "转写" : stage == "clean" ? "整理" : "翻译")")
        } catch {
            showToast("批量执行失败：\(error.localizedDescription)")
        }
    }

    func deletePlaylistBatch(_ batchId: String) async {
        do {
            try await requestVoid("/api/batches/\(batchId)?confirm=true&terminate=true", method: "DELETE")
            await refreshPlaylistBatches()
            await refreshProjects()
            showToast("已永久删除播放列表及本地文件")
        } catch {
            showToast("删除播放列表失败：\(error.localizedDescription)")
        }
    }

    private func resolvedRuntimeForSelectedModel() -> String {
        if !selectedRuntimeId.isEmpty {
            return selectedRuntimeId
        }
        if selectedModelId == "auto" {
            return ""
        }
        if let m = models.first(where: { $0.id == selectedModelId }) {
            return m.selectedRuntime ?? m.runtimes?.first(where: \.available)?.id ?? ""
        }
        return ""
    }

    private func isAIProviderReady(_ providerId: String) -> Bool {
        if aiProviders.isEmpty { return true }
        return aiProviders.first(where: { $0.providerId == providerId })?.hasApiKey ?? false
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

    func prepareTranscriptionModel(_ model: TranscriptionModelInfo) async {
        if activeModelPrepareTask(for: model.id) != nil {
            showToast("模型「\(model.name)」正在下载中")
            return
        }
        let runtime = model.selectedRuntime
            ?? model.runtimes?.first(where: \.available)?.id
            ?? "cpu"
        do {
            let resp: ModelPrepareResponse = try await requestJSON(
                "/api/transcription/models/\(model.id)/prepare",
                method: "POST",
                body: [
                    "runtime": runtime,
                    "repair": false
                ]
            )
            inFlightModelPrepares[model.id] = resp.taskId
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            showToast("已开始下载模型：\(model.name)")
        } catch {
            showToast("模型下载启动失败：\(error.localizedDescription)")
        }
    }

    func ensurePlayableVideo(for project: Project, manual: Bool = false) async {
        if !manual && ProcessInfo.processInfo.environment["SUBTITLE_FACTORY_DEBUG_SNAPSHOT_DIR"] != nil {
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
                showToast("检测到非原生视频编码，正在硬件加速转换为可播放格式…", durationSeconds: 4.0)
            } else if resp.alreadyPlayable == true && manual {
                showToast("当前视频已支持原生播放")
            }
        } catch {
            if manual {
                showToast("视频格式转换失败：\(error.localizedDescription)")
            }
        }
    }

    func downloadProjectMedia(_ project: Project) async {
        guard let sourceUrl = project.sourceUrl, !sourceUrl.isEmpty else {
            showToast("该项目没有可重新下载的链接")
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
            showToast("已重新开始下载视频")
        } catch {
            showToast("重新下载失败：\(error.localizedDescription)")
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
            await exportProject(project, format: "mp4", bilingual: true)
        default:
            await startTranscriptionWorkflow(for: project)
        }
    }

    func hardsubExportURL(for project: Project) -> URL? {
        let url = dataDirectoryURL.appendingPathComponent("exports/\(project.id)_hardsub.mp4")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return fileSize > 0 ? url : nil
    }

    func saveHardsubVideo(for project: Project) {
        guard let sourceURL = hardsubExportURL(for: project) else {
            showToast("未找到已生成的 MP4 成片，请先导出")
            return
        }
        let safeBase = project.title.replacingOccurrences(of: "/", with: "-")
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(safeBase)_双语字幕成片.mp4"
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: sourceURL, to: dest)
            showToast("已保存成片至 \(dest.lastPathComponent)")
        } catch {
            showToast("保存成片失败：\(error.localizedDescription)")
        }
    }

    func revealHardsubVideoInFinder(for project: Project) {
        guard let sourceURL = hardsubExportURL(for: project) else {
            showToast("未找到已生成的 MP4 成片")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([sourceURL])
    }

    func startTranscriptionWorkflow(for project: Project) async {
        dismissFailedBanners(for: project.id)
        let normalizedTarget = LanguageOption.normalizedTargetCode(
            selectedTargetLanguage,
            fallback: defaultTargetLanguageCode
        )
        if enableCleanAfterTranscribe && !isAIProviderReady(aiAssignments.cleanProviderId) {
            showToast("请先为所选 AI 服务配置 API 密钥后再开启自动整理/翻译")
            openSettings(tab: .ai)
            return
        }
        if enableTranslateAfterTranscribe
            && !isAIProviderReady(aiAssignments.translateProviderId) {
            showToast("请先为所选 AI 服务配置 API 密钥后再开启自动整理/翻译")
            openSettings(tab: .ai)
            return
        }
        do {
            let willTranslate = enableTranslateAfterTranscribe
            var payload: [String: Any] = [
                "model": selectedModelId,
                "language": selectedSourceLanguage,
                "enable_clean": enableCleanAfterTranscribe,
                "enable_translate": willTranslate,
                "target_language": normalizedTarget,
                "text_processing_consent": enableCleanAfterTranscribe || willTranslate
            ]
            if !project.videoAvailable, let sourceUrl = project.sourceUrl, !sourceUrl.isEmpty {
                payload["source_url"] = sourceUrl
            }
            let runtime = resolvedRuntimeForSelectedModel()
            if !runtime.isEmpty {
                payload["runtime"] = runtime
            }
            let _: TaskTriggerResponse = try await requestJSON(
                "/api/projects/\(project.id)/workflow",
                method: "POST",
                body: payload
            )
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            showToast("已开始语音转写任务")
        } catch {
            showToast("启动转写失败：\(error.localizedDescription)")
        }
    }

    func runAIClean(for project: Project) async {
        dismissFailedBanners(for: project.id)
        guard isAIProviderReady(aiAssignments.cleanProviderId) else {
            showToast("请先为所选 AI 服务配置 API 密钥后再进行校对整理")
            openSettings(tab: .ai)
            return
        }
        do {
            let _: TaskTriggerResponse = try await requestJSON(
                "/api/projects/\(project.id)/clean",
                method: "POST",
                body: [:]
            )
            await refreshGlobalTasks(forceFull: true)
            wakePolling()
            showToast("已开始 AI 校对整理")
        } catch {
            showToast("AI 整理失败：\(error.localizedDescription)")
        }
    }

    func runAITranslate(for project: Project) async {
        dismissFailedBanners(for: project.id)
        guard isAIProviderReady(aiAssignments.translateProviderId) else {
            showToast("请先为所选 AI 服务配置 API 密钥后再进行字幕翻译")
            openSettings(tab: .ai)
            return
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
            showToast("已开始 AI 翻译为 \(LanguageOption.label(for: targetLang))")
        } catch {
            showToast("AI 翻译失败：\(error.localizedDescription)")
        }
    }

    func exportProject(_ project: Project, format: String, bilingual: Bool) async {
        isBusyOperation = true
        busyHint = "正在准备导出 \(format.uppercased())…"
        defer {
            isBusyOperation = false
            busyHint = nil
        }
        do {
            let origExportPx = Int((subtitleStyle.originalFontSize * 1.2).rounded())
            let transExportPx = max(8, Int((subtitleStyle.translatedFontSize * 1.2).rounded()))
            let stylePayload: [String: Any] = [
                "originalFontSize": origExportPx,
                "translatedFontSize": transExportPx,
                "fontSize": origExportPx,
                "marginV": max(0, Int((subtitleStyle.bottomOffset * (360.0 / 420.0)).rounded())),
                "verticalPosition": max(0.0, min(100.0, 100.0 - (subtitleStyle.bottomOffset / 420.0 * 100.0))),
                "backgroundMode": subtitleStyle.backgroundOpacity >= 0.12 ? "black" : "none",
                "shadow": subtitleStyle.enableShadow
            ]
            let resp: ExportResponse = try await requestJSON(
                "/api/projects/\(project.id)/export",
                method: "POST",
                body: [
                    "format": format,
                    "bilingual": bilingual,
                    "primary_language": "original",
                    "style": stylePayload
                ]
            )
            if let taskId = resp.taskId, !taskId.isEmpty {
                await refreshGlobalTasks(forceFull: true)
                wakePolling()
                showToast(resp.message ?? "正在后台合成成片，可在任务中心查看进度")
                return
            }

            let safeBase = project.title.replacingOccurrences(of: "/", with: "-")
            let ext = format == "srt-bilingual" ? "srt" : format
            let suggestedName = "\(safeBase).\(ext)"

            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedName
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let dest = panel.url else { return }

            if let sourcePath = resp.path, FileManager.default.fileExists(atPath: sourcePath) {
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.copyItem(at: URL(fileURLWithPath: sourcePath), to: dest)
                showToast("已保存到 \(dest.lastPathComponent)")
                return
            }

            let encodedFmt = format.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? format
            let req = try makeRequest(path: "/api/projects/\(project.id)/export/download?fmt=\(encodedFmt)", method: "GET", contentType: nil)
            let data = try await performData(req)
            try data.write(to: dest)
            showToast("已导出到 \(dest.lastPathComponent)")
        } catch {
            showToast("导出失败：\(error.localizedDescription)")
        }
    }

    func controlTask(_ taskId: String, action: String) async {
        do {
            try await requestVoid("/api/tasks/\(taskId)/\(action)", method: "POST")
            await refreshGlobalTasks()
        } catch {
            showToast("任务控制失败：\(error.localizedDescription)")
        }
    }
}
