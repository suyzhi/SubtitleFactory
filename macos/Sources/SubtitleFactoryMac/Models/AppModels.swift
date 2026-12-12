import Foundation

struct Project: Identifiable, Codable, Hashable {
    let id: String
    var title: String
    let sourceType: String
    var sourceUrl: String?
    var videoPath: String?
    var videoUrl: String?
    var thumbnailUrl: String?
    var thumbnailAccessUrl: String?
    var groupName: String?
    var audioPath: String?
    var language: String
    var targetLanguage: String
    let createdAt: String
    var updatedAt: String
    var deletedAt: String?
    var segmentsCount: Int
    var editRevision: Int?
    var mediaStatus: String?
    var mediaMode: String
    var youtubeVideoId: String?
    var videoAvailable: Bool
    var audioAvailable: Bool
    var status: String?
    var latestTaskStatus: String?
    var latestTaskMessage: String?

    enum CodingKeys: String, CodingKey {
        case id, title, sourceType, sourceUrl, videoPath, videoUrl
        case thumbnailUrl, thumbnailAccessUrl, groupName, audioPath
        case language, targetLanguage, createdAt, updatedAt, deletedAt
        case segmentsCount, editRevision, mediaStatus, mediaMode
        case youtubeVideoId, videoAvailable, audioAvailable, status
        case latestTaskStatus, latestTaskMessage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "未命名项目"
        sourceType = try c.decodeIfPresent(String.self, forKey: .sourceType) ?? "local"
        sourceUrl = try c.decodeIfPresent(String.self, forKey: .sourceUrl)
        videoPath = try c.decodeIfPresent(String.self, forKey: .videoPath)
        videoUrl = try c.decodeIfPresent(String.self, forKey: .videoUrl)
        thumbnailUrl = try c.decodeIfPresent(String.self, forKey: .thumbnailUrl)
        thumbnailAccessUrl = try c.decodeIfPresent(String.self, forKey: .thumbnailAccessUrl)
        groupName = try c.decodeIfPresent(String.self, forKey: .groupName)
        audioPath = try c.decodeIfPresent(String.self, forKey: .audioPath)
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? "auto"
        targetLanguage = try c.decodeIfPresent(String.self, forKey: .targetLanguage) ?? "zh"
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        deletedAt = try c.decodeIfPresent(String.self, forKey: .deletedAt)
        segmentsCount = try c.decodeIfPresent(Int.self, forKey: .segmentsCount) ?? 0
        editRevision = try c.decodeIfPresent(Int.self, forKey: .editRevision)
        mediaStatus = try c.decodeIfPresent(String.self, forKey: .mediaStatus)
        mediaMode = try c.decodeIfPresent(String.self, forKey: .mediaMode) ?? "local"
        youtubeVideoId = try c.decodeIfPresent(String.self, forKey: .youtubeVideoId)
        videoAvailable = try c.decodeIfPresent(Bool.self, forKey: .videoAvailable) ?? false
        audioAvailable = try c.decodeIfPresent(Bool.self, forKey: .audioAvailable) ?? false
        status = try c.decodeIfPresent(String.self, forKey: .status)
        latestTaskStatus = try c.decodeIfPresent(String.self, forKey: .latestTaskStatus)
        latestTaskMessage = try c.decodeIfPresent(String.self, forKey: .latestTaskMessage)
    }

    var isTrashed: Bool {
        guard let deletedAt else { return false }
        return !deletedAt.isEmpty
    }

    var readinessLabel: String {
        if segmentsCount > 0 { return "\(segmentsCount) 条字幕" }
        if videoAvailable { return "已就绪" }
        if audioAvailable { return "仅音频" }
        return "待导入"
    }
}

struct SubtitleSegment: Identifiable, Codable, Hashable {
    let id: String
    let projectId: String
    let index: Int
    var start: Double
    var end: Double
    var rawText: String
    var cleanText: String
    var translatedText: String
    var speaker: String
    var speakerId: String?
    var locked: Bool
    var isDraft: Bool
    var sourceStage: String

    enum CodingKeys: String, CodingKey {
        case id, projectId, index, start, end
        case rawText, cleanText, translatedText
        case speaker, speakerId, locked, isDraft, sourceStage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let s = try? c.decode(String.self, forKey: .id) {
            id = s
        } else if let n = try? c.decode(Int.self, forKey: .id) {
            id = String(n)
        } else {
            id = UUID().uuidString
        }
        projectId = try c.decodeIfPresent(String.self, forKey: .projectId) ?? ""
        index = try c.decodeIfPresent(Int.self, forKey: .index) ?? 0
        start = try c.decodeIfPresent(Double.self, forKey: .start) ?? 0
        end = try c.decodeIfPresent(Double.self, forKey: .end) ?? 0
        rawText = try c.decodeIfPresent(String.self, forKey: .rawText) ?? ""
        cleanText = try c.decodeIfPresent(String.self, forKey: .cleanText) ?? ""
        translatedText = try c.decodeIfPresent(String.self, forKey: .translatedText) ?? ""
        speaker = try c.decodeIfPresent(String.self, forKey: .speaker) ?? ""
        speakerId = try c.decodeIfPresent(String.self, forKey: .speakerId)
        locked = try c.decodeIfPresent(Bool.self, forKey: .locked) ?? false
        isDraft = try c.decodeIfPresent(Bool.self, forKey: .isDraft) ?? false
        sourceStage = try c.decodeIfPresent(String.self, forKey: .sourceStage) ?? "final"
    }

    var primaryDisplayText: String {
        cleanText.isEmpty ? rawText : cleanText
    }

    init(
        id: String,
        projectId: String,
        index: Int,
        start: Double,
        end: Double,
        rawText: String,
        cleanText: String,
        translatedText: String,
        speaker: String = "",
        speakerId: String? = nil,
        locked: Bool = false,
        isDraft: Bool = false,
        sourceStage: String = "final"
    ) {
        self.id = id
        self.projectId = projectId
        self.index = index
        self.start = start
        self.end = end
        self.rawText = rawText
        self.cleanText = cleanText
        self.translatedText = translatedText
        self.speaker = speaker
        self.speakerId = speakerId
        self.locked = locked
        self.isDraft = isDraft
        self.sourceStage = sourceStage
    }

    static let previewSample = SubtitleSegment(
        id: "preview-sample",
        projectId: "preview",
        index: 0,
        start: 0,
        end: 10,
        rawText: "这是一段字幕样式实时预览示例",
        cleanText: "这是一段字幕样式实时预览示例",
        translatedText: "Live preview of subtitle typography and layout"
    )
}

struct TaskLatestSegmentPreview: Codable, Hashable {
    let index: Int?
    let start: Double?
    let end: Double?
    let text: String?
}

struct TaskPipelineStage: Codable, Hashable, Identifiable {
    let key: String
    let label: String
    let status: String

    var id: String { key }
}

struct TaskDetailsInfo: Codable, Hashable {
    let generatedSegments: Int?
    let currentTime: Double?
    let audioDuration: Double?
    let latestSegment: TaskLatestSegmentPreview?
    let outputPath: String?
    let candidateReady: Bool?
    let modelId: String?
    let resolvedModel: String?
    let stages: [String: String]?
    let pipelineStages: [TaskPipelineStage]?
}

struct TaskStatus: Identifiable, Codable, Hashable {
    let id: String
    let projectId: String
    let type: String
    var status: String
    var step: String
    var stepName: String?
    var progress: Double
    var message: String
    var error: String?
    var errorCode: String?
    var recoverable: Bool
    var suggestion: String?
    var details: TaskDetailsInfo?
    var createdAt: String
    var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id, projectId, type, status, step, stepName
        case progress, message, error, errorCode, recoverable, suggestion, details, createdAt, updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        projectId = try c.decodeIfPresent(String.self, forKey: .projectId) ?? ""
        type = try c.decodeIfPresent(String.self, forKey: .type) ?? "task"
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "pending"
        step = try c.decodeIfPresent(String.self, forKey: .step) ?? ""
        stepName = try c.decodeIfPresent(String.self, forKey: .stepName)
        if let d = try? c.decode(Double.self, forKey: .progress) {
            progress = d
        } else if let i = try? c.decode(Int.self, forKey: .progress) {
            progress = Double(i)
        } else {
            progress = 0
        }
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error)
        errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode)
        if let b = try? c.decode(Bool.self, forKey: .recoverable) {
            recoverable = b
        } else if let i = try? c.decode(Int.self, forKey: .recoverable) {
            recoverable = i != 0
        } else {
            recoverable = false
        }
        suggestion = try c.decodeIfPresent(String.self, forKey: .suggestion)
        details = try? c.decodeIfPresent(TaskDetailsInfo.self, forKey: .details)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
    }

    var isActive: Bool {
        status == "pending" || status == "running" || status == "paused"
    }

    var isPaused: Bool {
        status == "paused"
    }

    var isRunningOrPending: Bool {
        status == "running" || status == "pending"
    }

    var isFailed: Bool {
        status == "failed" || status == "partial"
    }

    var displayPipelineStages: [TaskPipelineStage] {
        if let list = details?.pipelineStages, !list.isEmpty {
            return list
        }
        guard let stageDict = details?.stages, !stageDict.isEmpty else {
            return []
        }
        let ordered: [(String, String)] = [
            ("download", "下载素材"),
            ("download_video", "下载视频"),
            ("extract_audio", "提取音频"),
            ("transcribe", "语音转写"),
            ("clean", "AI 整理"),
            ("translate", "AI 翻译"),
            ("render_video", "压制合成")
        ]
        return ordered.compactMap { key, label in
            guard let st = stageDict[key] else { return nil }
            return TaskPipelineStage(key: key, label: label, status: st)
        }
    }

    var typeTitle: String {
        switch type {
        case "download": "下载素材"
        case "prepare_audio": "准备网页音频"
        case "extract_audio": "提取音频"
        case "transcribe": "语音转写"
        case "workflow": "自动字幕流程"
        case "clean": "AI 整理"
        case "translate": "AI 翻译"
        case "render": "导出成片"
        case "prepare_model": "准备转写模型"
        case "transcode_video": "转换兼容视频"
        case "materialize_video": "缓存本地视频"
        case "switch_media_mode": "切换本地视频"
        default: type
        }
    }
}

struct TranscriptionRuntimeInfo: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let engine: String?
    let available: Bool
    let reason: String?
    let modelReady: Bool?
    let downloadRequired: Bool?
}

struct TranscriptionModelInfo: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let ready: Bool
    let downloadRequired: Bool
    let sizeLabel: String?
    let purpose: String?
    let selectedRuntime: String?
    let runtimes: [TranscriptionRuntimeInfo]?
    let languages: [String]?
    let languageDescription: String?
    let state: String?
    let runtimeError: String?

    enum CodingKeys: String, CodingKey {
        case id, name, ready, downloadRequired, sizeLabel, purpose, selectedRuntime, runtimes
        case languages, languageDescription, state, runtimeError
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        ready = try c.decodeIfPresent(Bool.self, forKey: .ready) ?? false
        downloadRequired = try c.decodeIfPresent(Bool.self, forKey: .downloadRequired) ?? false
        sizeLabel = try c.decodeIfPresent(String.self, forKey: .sizeLabel)
        purpose = try c.decodeIfPresent(String.self, forKey: .purpose)
        selectedRuntime = try c.decodeIfPresent(String.self, forKey: .selectedRuntime)
        runtimes = try c.decodeIfPresent([TranscriptionRuntimeInfo].self, forKey: .runtimes)
        languages = try c.decodeIfPresent([String].self, forKey: .languages)
        languageDescription = try c.decodeIfPresent(String.self, forKey: .languageDescription)
        state = try c.decodeIfPresent(String.self, forKey: .state)
        runtimeError = try c.decodeIfPresent(String.self, forKey: .runtimeError)
    }

    var effectiveReady: Bool {
        if ready { return true }
        return runtimes?.contains(where: { $0.available && $0.modelReady == true }) ?? false
    }

    var hasAvailableRuntime: Bool {
        guard let runtimes, !runtimes.isEmpty else { return true }
        return runtimes.contains(where: \.available)
    }

    var unavailableReason: String? {
        if let err = runtimeError, !err.isEmpty { return err }
        if let firstReason = runtimes?.first(where: { !$0.available })?.reason, !firstReason.isEmpty {
            return firstReason
        }
        return nil
    }

    /// Apple Silicon priority: external_coreml / coreml / mlx over cpu.
    static let appleSiliconRuntimePriority: [String] = [
        "external_coreml", "coreml", "mlx", "cpu"
    ]

    var preferredReadyRuntimeId: String? {
        guard let runtimes else { return nil }
        let readyRuntimes = runtimes.filter { $0.available && $0.modelReady == true }
        for candidate in Self.appleSiliconRuntimePriority {
            if let match = readyRuntimes.first(where: { $0.id == candidate }) {
                return match.id
            }
        }
        return readyRuntimes.first?.id
    }

    var preferredDownloadRuntimeId: String {
        guard let runtimes, !runtimes.isEmpty else { return selectedRuntime ?? "cpu" }
        let availableRuntimes = runtimes.filter(\.available)
        for candidate in Self.appleSiliconRuntimePriority {
            if let match = availableRuntimes.first(where: { $0.id == candidate }) {
                return match.id
            }
        }
        return availableRuntimes.first?.id ?? selectedRuntime ?? runtimes.first?.id ?? "cpu"
    }

    func bestRuntimeId(remembered: String? = nil) -> String {
        let availableRuntimes = (runtimes ?? []).filter(\.available)
        if let remembered, !remembered.isEmpty,
           availableRuntimes.contains(where: { $0.id == remembered }) {
            return remembered
        }
        if let readyId = preferredReadyRuntimeId {
            return readyId
        }
        if let sel = selectedRuntime, !sel.isEmpty,
           availableRuntimes.contains(where: { $0.id == sel }) {
            return sel
        }
        return preferredDownloadRuntimeId
    }

    private static let parakeetLanguages: Set<String> = [
        "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de",
        "el", "hu", "it", "lv", "lt", "mt", "pl", "pt", "ro", "sk",
        "sl", "es", "sv", "ru", "uk"
    ]

    func supportsLanguage(_ languageCode: String) -> Bool {
        let normalized = languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty || normalized == "auto" {
            return true
        }
        let shortCode = normalized.split(separator: "-").first.map(String.init) ?? normalized
        if id.hasPrefix("parakeet") {
            return Self.parakeetLanguages.contains(shortCode)
        }
        if id == "distil-large-v3" {
            return shortCode == "en"
        }
        if let languages, !languages.isEmpty {
            let lowered = Set(languages.map { $0.lowercased() })
            if lowered.contains("*") || lowered.contains("all") || lowered.contains("multi") {
                return true
            }
            return lowered.contains(normalized) || lowered.contains(shortCode)
        }
        return true
    }
}

struct TranscriptionModelsResponse: Codable {
    let recommendedModel: String?
    let recommendationReason: String?
    let models: [TranscriptionModelInfo]
}

struct HealthRuntimeItem: Codable {
    let ok: Bool?
    let status: String?
}

struct HealthRuntimeContainer: Codable {
    let ffmpeg: HealthRuntimeItem?
}

struct HealthStatus: Codable {
    let status: String?
    let version: String?
    let runtime: HealthRuntimeContainer?
    private let rawFfmpegAvailable: Bool?

    enum CodingKeys: String, CodingKey {
        case status, version, runtime
        case rawFfmpegAvailable = "ffmpegAvailable"
    }

    var ffmpegAvailable: Bool? {
        runtime?.ffmpeg?.ok ?? rawFfmpegAvailable
    }
}

struct ProjectsListResponse: Codable {
    let projects: [Project]
    let total: Int?
    let pages: Int?
}

struct ProjectCreateResponse: Codable {
    let projectId: String
    let message: String?
}

struct SegmentsListResponse: Codable {
    let segments: [SubtitleSegment]
    let total: Int?
}

struct TasksListResponse: Codable {
    let tasks: [TaskStatus]
    let version: Int?
    let unchanged: Bool?
}

struct TaskTriggerResponse: Codable {
    let taskId: String
    let message: String?
}

struct ExportResponse: Codable {
    let path: String?
    let taskId: String?
    let message: String?
}

struct TranscriptionCandidateRun: Identifiable, Codable, Hashable {
    let id: String
    let model: String
    let language: String
    let status: String
    let segmentsCount: Int
    let startedAt: String
    let finishedAt: String?
}

struct TranscriptionCandidatesResponse: Codable {
    let candidates: [TranscriptionCandidateRun]
}

struct EnsurePlayableVideoResponse: Codable {
    let taskId: String?
    let alreadyPlayable: Bool?
    let videoPath: String?
    let message: String?
}

struct ModelPrepareResponse: Codable {
    let taskId: String
    let modelId: String?
    let runtime: String?
    let message: String?
}

enum LibraryTabMode: String, CaseIterable, Identifiable {
    case projects = "全部"
    case playlists = "播放列表"
    case trash = "回收站"

    var id: String { rawValue }
}

struct PlaylistStageInfo: Codable, Hashable {
    var status: String
    var taskId: String?
    var attempt: Int?
    var errorCode: String?
    var error: String?
    var progress: Double

    enum CodingKeys: String, CodingKey {
        case status, taskId, attempt, errorCode, error, progress
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "skipped"
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId)
        attempt = try c.decodeIfPresent(Int.self, forKey: .attempt)
        errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        if let d = try? c.decode(Double.self, forKey: .progress) {
            progress = d
        } else if let i = try? c.decode(Int.self, forKey: .progress) {
            progress = Double(i)
        } else {
            progress = 0
        }
    }
}

struct PlaylistBatchSummary: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var status: String
    let createdAt: String
    var updatedAt: String
    var kind: String
    var sourceUrl: String?
    var sourceExternalId: String?
    var title: String
    var channel: String?
    var thumbnailUrl: String?
    var lastSyncedAt: String?
    var isPaused: Bool
    var itemCount: Int
    var completedCount: Int
    var failedCount: Int
    var progress: Double

    enum CodingKeys: String, CodingKey {
        case id, name, status, createdAt, updatedAt, kind
        case sourceUrl, sourceExternalId, title, channel, thumbnailUrl
        case lastSyncedAt, paused, itemCount, completedCount, failedCount, progress
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "pending"
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "youtube_playlist"
        sourceUrl = try c.decodeIfPresent(String.self, forKey: .sourceUrl)
        sourceExternalId = try c.decodeIfPresent(String.self, forKey: .sourceExternalId)
        let decodedTitle = try c.decodeIfPresent(String.self, forKey: .title)
        title = (decodedTitle?.isEmpty == false ? decodedTitle : nil) ?? (name.isEmpty ? "未命名播放列表" : name)
        channel = try c.decodeIfPresent(String.self, forKey: .channel)
        thumbnailUrl = try c.decodeIfPresent(String.self, forKey: .thumbnailUrl)
        lastSyncedAt = try c.decodeIfPresent(String.self, forKey: .lastSyncedAt)
        if let b = try? c.decode(Bool.self, forKey: .paused) {
            isPaused = b
        } else if let i = try? c.decode(Int.self, forKey: .paused) {
            isPaused = i != 0
        } else {
            isPaused = false
        }
        itemCount = try c.decodeIfPresent(Int.self, forKey: .itemCount) ?? 0
        completedCount = try c.decodeIfPresent(Int.self, forKey: .completedCount) ?? 0
        failedCount = try c.decodeIfPresent(Int.self, forKey: .failedCount) ?? 0
        if let d = try? c.decode(Double.self, forKey: .progress) {
            progress = d
        } else if let i = try? c.decode(Int.self, forKey: .progress) {
            progress = Double(i)
        } else {
            progress = 0
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(status, forKey: .status)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(sourceUrl, forKey: .sourceUrl)
        try c.encodeIfPresent(sourceExternalId, forKey: .sourceExternalId)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(channel, forKey: .channel)
        try c.encodeIfPresent(thumbnailUrl, forKey: .thumbnailUrl)
        try c.encodeIfPresent(lastSyncedAt, forKey: .lastSyncedAt)
        try c.encode(isPaused, forKey: .paused)
        try c.encode(itemCount, forKey: .itemCount)
        try c.encode(completedCount, forKey: .completedCount)
        try c.encode(failedCount, forKey: .failedCount)
        try c.encode(progress, forKey: .progress)
    }

    var isActive: Bool {
        ["pending", "queued", "running"].contains(status) && !isPaused
    }

    /// Accurate integer progress percentage (never rounds 28/29 up to 99% or 100%).
    var accurateProgressPercent: Int {
        guard itemCount > 0 else {
            return Int(floor(min(max(progress, 0), 100)))
        }
        if completedCount >= itemCount {
            return 100
        }
        let completedRatio = (Double(completedCount) / Double(itemCount)) * 100.0
        if !isActive {
            return min(99, max(0, Int(floor(completedRatio))))
        }
        let maxActiveRatio = (Double(completedCount + 1) / Double(itemCount)) * 100.0 - 0.1
        let clamped = min(max(progress, completedRatio), max(completedRatio, maxActiveRatio))
        return min(99, max(0, Int(floor(clamped))))
    }
}

struct PlaylistBatchItem: Identifiable, Codable, Hashable {
    let id: String
    var projectId: String?
    var sourceId: String?
    var sourceUrl: String?
    var position: Int
    var title: String
    var duration: Double?
    var thumbnailUrl: String?
    var sourceState: String?
    var status: String
    var error: String?
    var project: Project?
    var stages: [String: PlaylistStageInfo]

    enum CodingKeys: String, CodingKey {
        case id, projectId, sourceId, sourceUrl, position, title, duration
        case thumbnailUrl, sourceState, status, error, project, stages
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        projectId = try c.decodeIfPresent(String.self, forKey: .projectId)
        sourceId = try c.decodeIfPresent(String.self, forKey: .sourceId)
        sourceUrl = try c.decodeIfPresent(String.self, forKey: .sourceUrl)
        position = try c.decodeIfPresent(Int.self, forKey: .position) ?? 0
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "未命名剧集"
        if let d = try? c.decode(Double.self, forKey: .duration) {
            duration = d
        } else if let i = try? c.decode(Int.self, forKey: .duration) {
            duration = Double(i)
        } else {
            duration = nil
        }
        thumbnailUrl = try c.decodeIfPresent(String.self, forKey: .thumbnailUrl)
        sourceState = try c.decodeIfPresent(String.self, forKey: .sourceState)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "pending"
        error = try c.decodeIfPresent(String.self, forKey: .error)
        project = try c.decodeIfPresent(Project.self, forKey: .project)
        stages = try c.decodeIfPresent([String: PlaylistStageInfo].self, forKey: .stages) ?? [:]
    }

    var isRetryable: Bool {
        ["failed", "partial", "cancelled"].contains(status) && sourceState != "removed"
    }

    var statusLabel: String {
        switch sourceState {
        case "removed": return "已从源播放列表移除"
        case "permission_required": return "需要账号权限"
        case "unavailable": return "视频不可用"
        default: break
        }
        switch status {
        case "success": return "已完成"
        case "running": return "处理中"
        case "pending", "queued": return "等待中"
        case "paused": return "已暂停"
        case "partial": return "部分完成"
        case "failed": return "失败"
        case "cancelled": return "已取消"
        case "unavailable": return "不可用"
        default: return status
        }
    }

    func stageInfo(for key: String) -> PlaylistStageInfo? {
        if key == "extract_audio" {
            return stages["extractAudio"] ?? stages["extract_audio"]
        }
        return stages[key]
    }
}

struct PlaylistBatchDetail: Identifiable, Codable, Hashable {
    let batch: PlaylistBatchSummary
    var items: [PlaylistBatchItem]
    var id: String { batch.id }

    enum CodingKeys: String, CodingKey {
        case batch, items
    }

    init(batch: PlaylistBatchSummary, items: [PlaylistBatchItem] = []) {
        self.batch = batch
        self.items = items
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        batch = try c.decode(PlaylistBatchSummary.self, forKey: .batch)
        items = try c.decodeIfPresent([PlaylistBatchItem].self, forKey: .items) ?? []
    }
}

struct PlaylistBatchesListResponse: Codable {
    let batches: [PlaylistBatchDetail]
}

struct LibraryGroupSection: Identifiable, Equatable {
    let key: String
    let title: String
    let projects: [Project]
    var id: String { key }
}

struct FilteredPlaylistEntry: Identifiable, Equatable {
    let detail: PlaylistBatchDetail
    let items: [PlaylistBatchItem]
    var id: String { detail.id }
}

enum LibrarySortOption: String, CaseIterable, Identifiable {
    case updatedDesc = "最近更新"
    case createdDesc = "最近创建"
    case nameAsc = "名称 A–Z"
    case nameDesc = "名称 Z–A"

    var id: String { rawValue }
}

enum StudioWorkspaceMode: String, CaseIterable, Identifiable {
    case subtitles = "编辑"
    case style = "样式"
    case export = "导出"

    var id: String { rawValue }
}

struct SubtitleStyleConfig: Codable, Equatable {
    static let originalFontSizeRange: ClosedRange<Double> = 10...68
    static let translatedFontSizeRange: ClosedRange<Double> = 10...60
    static let bottomOffsetRange: ClosedRange<Double> = 0...260
    static let backgroundOpacityRange: ClosedRange<Double> = 0...0.92

    var overlayMode: PlayerSubtitleOverlayMode = .bilingual
    var originalFontSize: Double = 17
    var translatedFontSize: Double = 14
    var bottomOffset: Double = 22
    var backgroundOpacity: Double = 0.56
    var enableShadow: Bool = true

    init(
        overlayMode: PlayerSubtitleOverlayMode = .bilingual,
        originalFontSize: Double = 17,
        translatedFontSize: Double = 14,
        bottomOffset: Double = 22,
        backgroundOpacity: Double = 0.56,
        enableShadow: Bool = true
    ) {
        self.overlayMode = overlayMode
        self.originalFontSize = Self.clamp(originalFontSize, to: Self.originalFontSizeRange)
        self.translatedFontSize = Self.clamp(translatedFontSize, to: Self.translatedFontSizeRange)
        self.bottomOffset = Self.clamp(bottomOffset, to: Self.bottomOffsetRange)
        self.backgroundOpacity = Self.clamp(backgroundOpacity, to: Self.backgroundOpacityRange)
        self.enableShadow = enableShadow
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        overlayMode = try c.decodeIfPresent(PlayerSubtitleOverlayMode.self, forKey: .overlayMode) ?? .bilingual
        let rawOrig = try c.decodeIfPresent(Double.self, forKey: .originalFontSize) ?? 17
        let rawTrans = try c.decodeIfPresent(Double.self, forKey: .translatedFontSize) ?? 14
        let rawOffset = try c.decodeIfPresent(Double.self, forKey: .bottomOffset) ?? 22
        let rawOpacity = try c.decodeIfPresent(Double.self, forKey: .backgroundOpacity) ?? 0.56
        originalFontSize = Self.clamp(rawOrig, to: Self.originalFontSizeRange)
        translatedFontSize = Self.clamp(rawTrans, to: Self.translatedFontSizeRange)
        bottomOffset = Self.clamp(rawOffset, to: Self.bottomOffsetRange)
        backgroundOpacity = Self.clamp(rawOpacity, to: Self.backgroundOpacityRange)
        enableShadow = try c.decodeIfPresent(Bool.self, forKey: .enableShadow) ?? true
    }

    private static func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return range.lowerBound }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    var signatureKey: String {
        String(
            format: "%@|%.1f|%.1f|%.1f|%.2f|%d",
            overlayMode.rawValue,
            originalFontSize,
            translatedFontSize,
            bottomOffset,
            backgroundOpacity,
            enableShadow ? 1 : 0
        )
    }

    func toBackendStyleDictionary() -> [String: Any] {
        let modeValue: String
        switch overlayMode {
        case .bilingual: modeValue = "bilingual_original_first"
        case .original: modeValue = "original_only"
        case .translated: modeValue = "translated_only"
        case .off: modeValue = "off"
        }
        return [
            "fontFamily": "PingFang SC",
            "originalFontSize": originalFontSize,
            "translatedFontSize": translatedFontSize,
            "fontSize": originalFontSize,
            "marginV": bottomOffset,
            "referenceHeight": 420,
            "verticalPosition": max(0.0, min(100.0, 100.0 - (bottomOffset / 420.0 * 100.0))),
            "backgroundOpacity": backgroundOpacity,
            "backgroundMode": backgroundOpacity > 0.01 ? "black" : "none",
            "shadow": enableShadow,
            "overlayMode": overlayMode.rawValue,
            "mode": modeValue
        ]
    }

    static func fromBackendStyleDictionary(_ dict: [String: Any], fallback: SubtitleStyleConfig = SubtitleStyleConfig()) -> SubtitleStyleConfig {
        func doubleVal(_ key: String) -> Double? {
            if let d = dict[key] as? Double { return d }
            if let i = dict[key] as? Int { return Double(i) }
            if let n = dict[key] as? NSNumber { return n.doubleValue }
            return nil
        }

        var mode = fallback.overlayMode
        if let rawOverlay = dict["overlayMode"] as? String,
           let parsed = PlayerSubtitleOverlayMode(rawValue: rawOverlay) {
            mode = parsed
        } else if let rawMode = dict["mode"] as? String {
            switch rawMode {
            case "original_only": mode = .original
            case "translated_only": mode = .translated
            case "off": mode = .off
            case "bilingual_original_first", "bilingual_translated_first": mode = .bilingual
            default: break
            }
        }

        let orig = doubleVal("originalFontSize") ?? doubleVal("fontSize") ?? fallback.originalFontSize
        let trans = doubleVal("translatedFontSize") ?? fallback.translatedFontSize
        let offset: Double
        if let m = doubleVal("marginV") {
            offset = m
        } else if let vp = doubleVal("verticalPosition") {
            offset = max(0, (100.0 - vp) / 100.0 * 420.0)
        } else {
            offset = fallback.bottomOffset
        }

        let opacity: Double
        if let op = doubleVal("backgroundOpacity") {
            opacity = op
        } else if let bgMode = dict["backgroundMode"] as? String {
            opacity = bgMode == "none" ? 0.0 : fallback.backgroundOpacity
        } else {
            opacity = fallback.backgroundOpacity
        }

        let shadow: Bool
        if let s = dict["shadow"] as? Bool {
            shadow = s
        } else if let n = dict["shadow"] as? NSNumber {
            shadow = n.boolValue
        } else {
            shadow = fallback.enableShadow
        }

        return SubtitleStyleConfig(
            overlayMode: mode,
            originalFontSize: orig,
            translatedFontSize: trans,
            bottomOffset: offset,
            backgroundOpacity: opacity,
            enableShadow: shadow
        )
    }
}

enum PlayerSubtitleOverlayMode: String, Codable, CaseIterable, Identifiable {
    case bilingual = "双语"
    case original = "原文"
    case translated = "译文"
    case off = "关闭"

    var id: String { rawValue }
}

enum NativeAppearanceMode: String, CaseIterable, Identifiable {
    case light = "亮色"
    case dark = "暗色"

    var id: String { rawValue }
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case workflow = "流程"
    case quality = "质检"
    case tasks = "任务"

    var id: String { rawValue }
}

enum NativeSettingsTab: String, CaseIterable, Identifiable {
    case general = "通用"
    case ai = "AI 服务"
    case models = "转写模型"
    case shortcuts = "快捷键"

    var id: String { rawValue }
}

struct EditorOperationResponse: Codable {
    let revision: Int
    let operationId: String?
    let operation: String
    let affectedCount: Int
    let segments: [SubtitleSegment]
}

struct QualityIssue: Identifiable, Codable, Hashable {
    let id: String
    let ruleId: String
    let segmentId: String?
    let segmentIndex: Int?
    let severity: String
    let message: String
    let suggestion: String?
    let status: String

    enum CodingKeys: String, CodingKey {
        case id, ruleId, segmentId, segmentIndex, severity, message, suggestion, status
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        ruleId = try c.decodeIfPresent(String.self, forKey: .ruleId) ?? ""
        segmentId = try c.decodeIfPresent(String.self, forKey: .segmentId)
        segmentIndex = try c.decodeIfPresent(Int.self, forKey: .segmentIndex)
        severity = try c.decodeIfPresent(String.self, forKey: .severity) ?? "warning"
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        suggestion = try c.decodeIfPresent(String.self, forKey: .suggestion)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "open"
    }

    var supportsDeterministicFix: Bool {
        ["line_length", "number_mismatch", "duplicate", "empty_text"].contains(ruleId)
    }
}

struct QualityIssuesResponse: Codable {
    let issues: [QualityIssue]
    let total: Int
}

struct QualityFixPreview: Codable, Equatable {
    let before: String?
    let after: String?
}

struct QualityFixResponse: Codable {
    let applied: Bool?
    let preview: QualityFixPreview?
    let editor: EditorOperationResponse?
}

enum ToastSeverity: Equatable {
    case success
    case error
    case info
}

enum ToastTarget: Equatable {
    case main
    case settings
}

struct ToastBanner: Equatable, Identifiable {
    let id = UUID()
    let message: String
    let severity: ToastSeverity
}

struct LibraryScrollRevealRequest: Equatable {
    let id = UUID()
    let projectId: String
}

struct AppSettingsPayload: Codable {
    var defaultModel: String?
    var sourceLanguage: String?
    var translationTargetLanguage: String?
    var cleanProviderId: String?
    var translateProviderId: String?
    var contentProviderId: String?
    var transcriptionRuntimeByModel: [String: String]?
}

struct AppSettingsResponse: Codable {
    let settings: AppSettingsPayload
}

struct CloudAuthorizationItem: Codable, Hashable {
    let capability: String
    let providerId: String?
    let granted: Bool
    let disclosureVersion: String?

    enum CodingKeys: String, CodingKey {
        case capability, providerId, granted, disclosureVersion
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        capability = try c.decodeIfPresent(String.self, forKey: .capability) ?? ""
        providerId = try c.decodeIfPresent(String.self, forKey: .providerId)
        if let b = try? c.decode(Bool.self, forKey: .granted) {
            granted = b
        } else if let i = try? c.decode(Int.self, forKey: .granted) {
            granted = i != 0
        } else {
            granted = false
        }
        disclosureVersion = try c.decodeIfPresent(String.self, forKey: .disclosureVersion)
    }
}

struct CloudAuthorizationsResponse: Codable {
    let authorizations: [CloudAuthorizationItem]
}

struct CloudConsentRequest: Identifiable {
    enum ActionKind {
        case clean(Project)
        case translate(Project)
        case workflow(Project)
    }

    let id = UUID()
    let title: String
    let message: String
    let providerId: String
    let action: ActionKind
}

struct AIProviderCard: Identifiable, Codable, Hashable {
    let providerId: String
    var name: String
    var baseUrl: String
    var model: String
    var models: [String]
    var enabled: Bool
    var hasApiKey: Bool
    var thinkingEnabled: Bool
    var supportsThinking: Bool
    var lastTestStatus: String
    var lastLatencyMs: Int

    var id: String { providerId }

    enum CodingKeys: String, CodingKey {
        case providerId, name, baseUrl, model, models, enabled
        case hasApiKey, thinkingEnabled, supportsThinking, lastTestStatus, lastLatencyMs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        providerId = try c.decode(String.self, forKey: .providerId)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? providerId
        baseUrl = try c.decodeIfPresent(String.self, forKey: .baseUrl) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        models = try c.decodeIfPresent([String].self, forKey: .models) ?? []
        if let b = try? c.decode(Bool.self, forKey: .enabled) {
            enabled = b
        } else if let i = try? c.decode(Int.self, forKey: .enabled) {
            enabled = i != 0
        } else {
            enabled = true
        }
        if let b = try? c.decode(Bool.self, forKey: .hasApiKey) {
            hasApiKey = b
        } else if let i = try? c.decode(Int.self, forKey: .hasApiKey) {
            hasApiKey = i != 0
        } else {
            hasApiKey = false
        }
        if let b = try? c.decode(Bool.self, forKey: .thinkingEnabled) {
            thinkingEnabled = b
        } else if let i = try? c.decode(Int.self, forKey: .thinkingEnabled) {
            thinkingEnabled = i != 0
        } else {
            thinkingEnabled = false
        }
        if let b = try? c.decode(Bool.self, forKey: .supportsThinking) {
            supportsThinking = b
        } else if let i = try? c.decode(Int.self, forKey: .supportsThinking) {
            supportsThinking = i != 0
        } else {
            supportsThinking = false
        }
        lastTestStatus = try c.decodeIfPresent(String.self, forKey: .lastTestStatus) ?? ""
        lastLatencyMs = try c.decodeIfPresent(Int.self, forKey: .lastLatencyMs) ?? 0
    }
}

struct AIAssignments: Codable, Equatable {
    var cleanProviderId: String
    var translateProviderId: String
    var contentProviderId: String
}

struct AIProvidersResponse: Codable {
    let providers: [AIProviderCard]
    let assignments: AIAssignments
}

struct AIProviderSaveResponse: Codable {
    let provider: AIProviderCard
}

struct AIProviderTestResponse: Codable {
    let ok: Bool
    let latencyMs: Int
    let provider: AIProviderCard
}

struct LanguageOption: Identifiable, Hashable {
    let code: String
    let label: String
    var id: String { code }

    static let sourceOptions: [LanguageOption] = [
        .init(code: "auto", label: "自动检测"),
        .init(code: "zh", label: "中文"),
        .init(code: "en", label: "英语"),
        .init(code: "ja", label: "日语"),
        .init(code: "ko", label: "韩语"),
        .init(code: "fr", label: "法语"),
        .init(code: "de", label: "德语"),
        .init(code: "es", label: "西班牙语")
    ]

    static let targetOptions: [LanguageOption] = [
        .init(code: "zh", label: "简体中文"),
        .init(code: "en", label: "英语"),
        .init(code: "ja", label: "日语"),
        .init(code: "ko", label: "韩语"),
        .init(code: "fr", label: "法语"),
        .init(code: "de", label: "德语"),
        .init(code: "es", label: "西班牙语")
    ]

    static func normalizedTargetCode(_ raw: String?, fallback: String = "zh") -> String {
        let cleaned = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "none" {
            let cleanFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
            return (cleanFallback.isEmpty || cleanFallback == "none") ? "zh" : cleanFallback
        }
        return cleaned
    }

    static func label(for code: String) -> String {
        switch code {
        case "auto": "自动检测"
        case "zh", "zh-CN", "zh-Hans": "中文"
        case "en": "英语"
        case "ja": "日语"
        case "ko": "韩语"
        case "fr": "法语"
        case "de": "德语"
        case "es": "西班牙语"
        case "none": "未翻译"
        default: code.uppercased()
        }
    }
}

func formatTimestamp(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "00:00" }
    let total = Int(seconds.rounded(.down))
    let hrs = total / 3600
    let mins = (total % 3600) / 60
    let secs = total % 60
    if hrs > 0 {
        return String(format: "%d:%02d:%02d", hrs, mins, secs)
    }
    return String(format: "%02d:%02d", mins, secs)
}

func formatPreciseTimestamp(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "00:00.0" }
    let clamped = (seconds * 10).rounded(.down) / 10.0
    let totalWhole = Int(clamped.rounded(.down))
    let tenths = Int(((clamped - Double(totalWhole)) * 10).rounded()) % 10
    let hrs = totalWhole / 3600
    let mins = (totalWhole % 3600) / 60
    let secs = totalWhole % 60
    if hrs > 0 {
        return String(format: "%d:%02d:%02d.%d", hrs, mins, secs, tenths)
    }
    return String(format: "%02d:%02d.%d", mins, secs, tenths)
}
