import AVFoundation
import AppKit
import CoreImage
import SwiftUI

final class PlayerLayerNSView: NSView {
    let playerLayer = AVPlayerLayer()
    private let stageLayer = CALayer()

    private static let disabledActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "transform": NSNull(),
        "sublayerTransform": NSNull(),
        "contentsRect": NSNull(),
        "cornerRadius": NSNull(),
        "maskedCorners": NSNull(),
        "backgroundColor": NSNull(),
        "opacity": NSNull()
    ]

    private var canonicalVideoSize = CGSize(width: 1280, height: 720)
    private var topRadius: CGFloat = 18
    private var bottomRadius: CGFloat = 0
    private weak var observedPlayer: AVPlayer?
    private weak var observedItem: AVPlayerItem?
    private var currentItemObserver: NSKeyValueObservation?
    private var presentationSizeObserver: NSKeyValueObservation?
    private var readyForDisplayObserver: NSKeyValueObservation?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.actions = Self.disabledActions
        layer?.masksToBounds = false
        layer?.backgroundColor = NSColor.clear.cgColor

        stageLayer.actions = Self.disabledActions
        stageLayer.masksToBounds = true
        stageLayer.cornerCurve = .continuous
        stageLayer.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: 1.0).cgColor
        layer?.addSublayer(stageLayer)

        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.clear.cgColor
        playerLayer.actions = Self.disabledActions
        playerLayer.bounds = CGRect(origin: .zero, size: canonicalVideoSize)
        stageLayer.addSublayer(playerLayer)

        readyForDisplayObserver = playerLayer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.syncPresentationSizeObserver(for: self.playerLayer.player?.currentItem)
                self.applyLayerTransformAndCorners()
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        currentItemObserver?.invalidate()
        presentationSizeObserver?.invalidate()
        readyForDisplayObserver?.invalidate()
    }

    func update(player: AVPlayer, topCornerRadius: CGFloat, bottomCornerRadius: CGFloat) {
        if playerLayer.player !== player {
            playerLayer.player = player
        }
        syncPlayerObserver(for: player)
        syncPresentationSizeObserver(for: player.currentItem)
        let cornersChanged = abs(topRadius - topCornerRadius) > 0.1 || abs(bottomRadius - bottomCornerRadius) > 0.1
        topRadius = topCornerRadius
        bottomRadius = bottomCornerRadius
        if cornersChanged {
            applyLayerTransformAndCorners()
        }
    }

    private func syncPlayerObserver(for player: AVPlayer) {
        guard observedPlayer !== player else { return }
        currentItemObserver?.invalidate()
        currentItemObserver = nil
        observedPlayer = player
        currentItemObserver = player.observe(\.currentItem, options: [.initial, .new]) { [weak self] player, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.observedPlayer === player else { return }
                self.syncPresentationSizeObserver(for: player.currentItem)
                self.applyLayerTransformAndCorners()
            }
        }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        superview?.layer?.actions = Self.disabledActions
    }

    override func layout() {
        super.layout()
        syncPresentationSizeObserver(for: playerLayer.player?.currentItem)
        applyLayerTransformAndCorners()
    }

    private func syncPresentationSizeObserver(for item: AVPlayerItem?) {
        guard observedItem !== item else { return }
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil
        observedItem = item
        guard let item else {
            canonicalVideoSize = CGSize(width: 1280, height: 720)
            return
        }
        if item.presentationSize.width > 16 && item.presentationSize.height > 16 {
            canonicalVideoSize = item.presentationSize
        } else {
            canonicalVideoSize = CGSize(width: 1280, height: 720)
        }
        presentationSizeObserver = item.observe(\.presentationSize, options: [.new]) { [weak self] item, _ in
            let size = item.presentationSize
            guard size.width > 16 && size.height > 16 else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.observedItem === item, self.canonicalVideoSize != size else { return }
                self.canonicalVideoSize = size
                self.applyLayerTransformAndCorners()
            }
        }
    }

    private static func disableActionsRecursively(on sublayer: CALayer) {
        sublayer.actions = disabledActions
        if let children = sublayer.sublayers {
            for child in children {
                disableActionsRecursively(on: child)
            }
        }
    }

    private func applyLayerTransformAndCorners() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        superview?.layer?.actions = Self.disabledActions

        if let rootLayer = layer {
            rootLayer.actions = Self.disabledActions
            rootLayer.masksToBounds = false
            rootLayer.cornerRadius = 0
            rootLayer.backgroundColor = NSColor.clear.cgColor
        }

        stageLayer.actions = Self.disabledActions
        stageLayer.frame = bounds
        stageLayer.masksToBounds = true
        stageLayer.cornerCurve = .continuous
        let effectiveRadius = max(topRadius, bottomRadius)
        stageLayer.cornerRadius = effectiveRadius
        if effectiveRadius <= 0.5 {
            stageLayer.maskedCorners = []
        } else if bottomRadius <= 0.5 {
            // Standalone CALayer (isGeometryFlipped == false) has MinY at bottom and MaxY at top.
            stageLayer.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        } else {
            stageLayer.maskedCorners = [
                .layerMinXMinYCorner,
                .layerMaxXMinYCorner,
                .layerMinXMaxYCorner,
                .layerMaxXMaxYCorner
            ]
        }

        Self.disableActionsRecursively(on: playerLayer)
        let cw = max(canonicalVideoSize.width, 1)
        let ch = max(canonicalVideoSize.height, 1)
        let targetBounds = CGRect(x: 0, y: 0, width: cw, height: ch)
        if playerLayer.bounds != targetBounds {
            playerLayer.bounds = targetBounds
        }

        let w = bounds.width
        let h = bounds.height
        if w > 0.5 && h > 0.5 {
            let aspectDiff = abs((w / h) - (cw / ch))
            let scale = aspectDiff < 0.03 ? max(w / cw, h / ch) : min(w / cw, h / ch)
            playerLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            playerLayer.transform = CATransform3DMakeScale(scale, scale, 1.0)
        }

        CATransaction.commit()
    }
}

struct PlayerLayerRepresentable: NSViewRepresentable {
    let player: AVPlayer
    let topCornerRadius: CGFloat
    let bottomCornerRadius: CGFloat

    func makeNSView(context: Context) -> PlayerLayerNSView {
        let view = PlayerLayerNSView()
        view.update(player: player, topCornerRadius: topCornerRadius, bottomCornerRadius: bottomCornerRadius)
        return view
    }

    func updateNSView(_ nsView: PlayerLayerNSView, context: Context) {
        nsView.update(player: player, topCornerRadius: topCornerRadius, bottomCornerRadius: bottomCornerRadius)
    }
}

struct PlayerHUDFeedback: Equatable {
    let id = UUID()
    let icon: String
    let text: String
}

@MainActor
final class PlayerTimeModel: ObservableObject {
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
}

enum VideoCompatibilityState: Equatable {
    case idle
    case checking
    case playable
    case incompatible(String)
}

@MainActor
final class PlayerController: ObservableObject {
    let player = AVPlayer()
    let timeModel = PlayerTimeModel()
    @Published var isPlaying = false
    @Published var playbackRate: Float = 1.0
    @Published var isMuted = false
    @Published var hudFeedback: PlayerHUDFeedback?
    @Published private(set) var activeSegmentIndex: Int?
    @Published private(set) var compatibilityState: VideoCompatibilityState = .idle
    @Published private(set) var videoAspectRatio: CGFloat = 16.0 / 9.0

    var onIncompatibleVideoDetected: ((URL) -> Void)?

    var currentTime: Double { timeModel.currentTime }
    var duration: Double { timeModel.duration }

    private var sortedSegments: [SubtitleSegment] = []
    private var loadedURL: URL?
    private var loadedFileSignature: String?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var videoPreferredTransform: CGAffineTransform = .identity
    private var hasPlayableVideoTrack: Bool = false
    private static let frameCaptureContext = CIContext(options: [.useSoftwareRenderer: false])
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var isScrubbing = false
    private var hudTask: Task<Void, Never>?
    private var compatibilityTask: Task<Void, Never>?
    private var itemStatusObserver: NSKeyValueObservation?
    private var itemPresentationSizeObserver: NSKeyValueObservation?

    init() {
        let interval = CMTime(seconds: 0.05, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let sec = time.seconds
            Task { @MainActor [weak self] in
                guard let self else { return }
                let playing = self.player.rate != 0
                if self.isPlaying != playing {
                    self.isPlaying = playing
                }
                if !self.isScrubbing, sec.isFinite,
                   (playing || abs(self.timeModel.currentTime - sec) >= 0.02) {
                    self.timeModel.currentTime = sec
                    let newIdx = self.resolveActiveSegmentIndex(at: sec + 0.015)
                    if self.activeSegmentIndex != newIdx {
                        self.activeSegmentIndex = newIdx
                    }
                }
                if let itemDuration = self.player.currentItem?.duration.seconds,
                   itemDuration.isFinite && itemDuration > 0,
                   abs(self.timeModel.duration - itemDuration) >= 0.02 {
                    self.timeModel.duration = itemDuration
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                if self?.isPlaying == true {
                    self?.isPlaying = false
                }
            }
        }
    }

    deinit {
        compatibilityTask?.cancel()
        itemStatusObserver?.invalidate()
        itemPresentationSizeObserver?.invalidate()
        if let observer = timeObserver {
            player.removeTimeObserver(observer)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }

    func updateSegments(_ segments: [SubtitleSegment]) {
        sortedSegments = segments.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.index < $1.index
        }
        let newIdx = resolveActiveSegmentIndex(at: timeModel.currentTime + 0.015)
        if activeSegmentIndex != newIdx {
            activeSegmentIndex = newIdx
        }
    }

    private func resolveActiveSegmentIndex(at time: Double) -> Int? {
        guard !sortedSegments.isEmpty else { return nil }
        var low = 0
        var high = sortedSegments.count - 1
        var candidate = -1
        while low <= high {
            let mid = (low + high) / 2
            if sortedSegments[mid].start <= time {
                candidate = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        guard candidate >= 0 else { return nil }
        var cursor = candidate
        var scanned = 0
        while cursor >= 0 && scanned < 12 {
            let seg = sortedSegments[cursor]
            if time >= seg.start && time <= seg.end {
                return seg.index
            }
            if seg.end + 2.0 < time && cursor < candidate - 2 {
                break
            }
            cursor -= 1
            scanned += 1
        }
        return nil
    }

    private static func fileSignature(for url: URL?) -> String? {
        guard let url else { return nil }
        guard url.isFileURL else { return url.absoluteString }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? -1
        let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(size)|\(mtime)"
    }

    func load(url: URL?) {
        let nextSig = Self.fileSignature(for: url)
        guard loadedURL != url || loadedFileSignature != nextSig else { return }
        compatibilityTask?.cancel()
        compatibilityTask = nil
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        itemPresentationSizeObserver?.invalidate()
        itemPresentationSizeObserver = nil

        loadedURL = url
        loadedFileSignature = nextSig
        videoOutput = nil
        videoPreferredTransform = .identity
        hasPlayableVideoTrack = false
        timeModel.currentTime = 0
        timeModel.duration = 0
        videoAspectRatio = 16.0 / 9.0
        isPlaying = false
        activeSegmentIndex = resolveActiveSegmentIndex(at: 0.015)
        guard let url else {
            compatibilityState = .idle
            player.replaceCurrentItem(with: nil)
            return
        }
        compatibilityState = .checking
        let item = AVPlayerItem(url: url)
        let outputAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: outputAttrs)
        item.add(output)
        videoOutput = output
        itemStatusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let status = item.status
            let dur = item.duration.seconds
            let pres = item.presentationSize
            let errMsg = item.error?.localizedDescription ?? "播放器无法打开该视频格式"
            Task { @MainActor [weak self] in
                guard let self, self.loadedURL == url else { return }
                if status == .readyToPlay {
                    if dur.isFinite && dur > 0 {
                        self.timeModel.duration = dur
                    }
                    if pres.width > 16 && pres.height > 16 {
                        self.videoAspectRatio = pres.width / pres.height
                    }
                } else if status == .failed {
                    self.compatibilityState = .incompatible(errMsg)
                    self.onIncompatibleVideoDetected?(url)
                }
            }
        }
        itemPresentationSizeObserver = item.observe(\.presentationSize, options: [.new]) { [weak self] item, _ in
            let pres = item.presentationSize
            guard pres.width > 16 && pres.height > 16 else { return }
            Task { @MainActor [weak self] in
                guard let self, self.loadedURL == url else { return }
                self.videoAspectRatio = pres.width / pres.height
            }
        }
        player.replaceCurrentItem(with: item)

        compatibilityTask = Task.detached(priority: .userInitiated) { [weak self] in
            let asset = AVURLAsset(url: url)
            do {
                let isPlayable = try await asset.load(.isPlayable)
                let assetDuration = try? await asset.load(.duration)
                let tracks = try await asset.load(.tracks)
                if Task.isCancelled { return }
                let videoTracks = tracks.filter { $0.mediaType == .video }
                var hasUndecodableVideo = false
                var detectedAspectRatio: CGFloat?
                var detectedTransform: CGAffineTransform = .identity
                let hasDecodableVideoCandidate = !videoTracks.isEmpty
                for track in videoTracks {
                    let decodable = try await track.load(.isDecodable)
                    if Task.isCancelled { return }
                    if !decodable {
                        hasUndecodableVideo = true
                        break
                    }
                    if detectedAspectRatio == nil,
                       let naturalSize = try? await track.load(.naturalSize),
                       let transform = try? await track.load(.preferredTransform) {
                        detectedTransform = transform
                        let oriented = naturalSize.applying(transform)
                        let w = abs(oriented.width)
                        let h = abs(oriented.height)
                        if w > 16 && h > 16 {
                            detectedAspectRatio = w / h
                        }
                    }
                }
                let durationSeconds = assetDuration?.seconds
                let finalAspectRatio = detectedAspectRatio
                let finalTransform = detectedTransform
                let finalHasPlayableVideo = hasDecodableVideoCandidate && !hasUndecodableVideo
                let incompatibleDetected = hasUndecodableVideo || (!tracks.isEmpty && !isPlayable)
                await MainActor.run { [weak self] in
                    guard let self, self.loadedURL == url else { return }
                    if let durationSeconds, durationSeconds.isFinite && durationSeconds > 0 {
                        self.timeModel.duration = durationSeconds
                    }
                    if let finalAspectRatio {
                        self.videoAspectRatio = finalAspectRatio
                    }
                    self.videoPreferredTransform = finalTransform
                    self.hasPlayableVideoTrack = finalHasPlayableVideo
                    if incompatibleDetected {
                        self.compatibilityState = .incompatible("当前视频编码（如 VP9 / WebM）不支持 macOS 原生硬件直解")
                        self.onIncompatibleVideoDetected?(url)
                    } else if case .checking = self.compatibilityState {
                        self.compatibilityState = .playable
                    }
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run { [weak self] in
                    guard let self, self.loadedURL == url else { return }
                    if case .checking = self.compatibilityState {
                        self.compatibilityState = .playable
                    }
                }
            }
        }
    }

    func togglePlayPause() {
        if player.rate != 0 {
            pause()
        } else {
            play()
        }
    }

    func play() {
        if duration > 0 && currentTime >= duration - 0.1 {
            seek(to: 0)
        }
        player.playImmediately(atRate: playbackRate)
        isPlaying = true
    }

    func pause() {
        if player.rate != 0 {
            player.pause()
        }
        isPlaying = false
    }

    func showHUD(icon: String, text: String, durationSeconds: Double = 0.72) {
        withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
            hudFeedback = PlayerHUDFeedback(icon: icon, text: text)
        }
        hudTask?.cancel()
        hudTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(durationSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                self?.hudFeedback = nil
            }
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        timeModel.currentTime = clamped
        let newIdx = resolveActiveSegmentIndex(at: clamped + 0.015)
        if activeSegmentIndex != newIdx {
            activeSegmentIndex = newIdx
        }
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func jump(by delta: Double) {
        seek(to: currentTime + delta)
    }

    func setRate(_ rate: Float) {
        playbackRate = rate
        if player.rate != 0 {
            player.rate = rate
        }
    }

    func toggleMute() {
        isMuted.toggle()
        player.isMuted = isMuted
    }

    func setScrubbing(_ active: Bool) {
        isScrubbing = active
    }

    /// Synchronously captures the currently displayed video frame for smooth hero-close takeoff.
    /// Returns `nil` for audio-only, incompatible, or unready media so callers cleanly fall back to cover art.
    func captureCurrentFrame(isAudioOnly: Bool = false) -> NSImage? {
        guard !isAudioOnly,
              let item = player.currentItem,
              item.status == .readyToPlay else {
            return nil
        }
        if case .incompatible = compatibilityState {
            return nil
        }
        let pres = item.presentationSize
        guard hasPlayableVideoTrack || (pres.width > 16 && pres.height > 16) else {
            return nil
        }
        let current = item.currentTime()
        let queryTime: CMTime = (current.isValid && !current.isIndefinite)
            ? current
            : CMTime(seconds: max(timeModel.currentTime, 0), preferredTimescale: 600)

        let needsRotationFix: Bool = {
            guard videoPreferredTransform != .identity, pres.width > 16, pres.height > 16 else { return false }
            return abs(videoPreferredTransform.b) > 0.1 || abs(videoPreferredTransform.c) > 0.1
        }()

        if !needsRotationFix, let output = videoOutput {
            let hostItemTime = output.itemTime(forHostTime: CACurrentMediaTime())
            let candidates: [CMTime] = [queryTime, hostItemTime]
            for t in candidates where t.isValid && !t.isIndefinite {
                if let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
                    let ciImage = CIImage(cvPixelBuffer: pb)
                    if let cgImage = Self.frameCaptureContext.createCGImage(ciImage, from: ciImage.extent) {
                        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                    }
                }
            }
        }

        // Fast fallback for paused/scrubbed local videos when videoOutput has no buffered frame
        // (or rotated portrait video requiring preferred track transform).
        if let url = loadedURL, url.isFileURL {
            let generator = AVAssetImageGenerator(asset: item.asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 960, height: 540)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
            if let cgImage = try? generator.copyCGImage(at: queryTime, actualTime: nil) {
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            }
        }
        return nil
    }
}

struct NativePlayerView: View {
    @ObservedObject var controller: PlayerController
    let videoURL: URL?
    var isAudioOnly: Bool = false
    let activeSegment: SubtitleSegment?
    @Binding var styleConfig: SubtitleStyleConfig
    let isTheaterMode: Bool
    let isFullscreen: Bool
    let isCompactPreview: Bool
    let cornerRadius: CGFloat
    let stageWidth: CGFloat
    let videoHeight: CGFloat
    let chromeHeight: CGFloat
    let hideVideoCanvas: Bool
    var activeMediaTask: TaskStatus? = nil
    var latestFailedMediaTask: TaskStatus? = nil
    var sanitizedFailedError: String? = nil
    var sanitizedFailedSuggestion: String? = nil
    var fallbackCoverImage: NSImage? = nil
    var onRetryMediaTask: (() -> Void)? = nil
    var onRepairIncompatibleVideo: (() -> Void)? = nil
    var onPauseResumeMediaTask: ((TaskStatus) -> Void)? = nil
    var onCancelMediaTask: ((TaskStatus) -> Void)? = nil
    let onToggleTheater: () -> Void
    let onToggleFullscreen: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.heroGeometryTracker) private var geometryTracker
    @State private var immersiveControlsVisible: Bool = true
    @State private var controlsHideTask: Task<Void, Never>?

    private var isImmersive: Bool {
        isFullscreen || isTheaterMode
    }

    private var showImmersiveChrome: Bool {
        immersiveControlsVisible || !controller.isPlaying
    }

    private var showDockedChrome: Bool {
        let minSafeChromeH = max(cornerRadius, 18.0)
        return !isImmersive && !isCompactPreview && chromeHeight >= minSafeChromeH
    }

    private var visibleChromeH: CGFloat {
        showDockedChrome ? max(chromeHeight, 0) : 0
    }

    private var chromeRevealOpacity: Double {
        guard showDockedChrome else { return 0 }
        let minSafeChromeH = max(cornerRadius, 18.0)
        return Double(min(max((chromeHeight - minSafeChromeH) / max(50.5 - minSafeChromeH, 1), 0), 1))
    }

    private var stageTopCornerRadius: CGFloat {
        max(cornerRadius, 0)
    }

    private var stageBottomCornerRadius: CGFloat {
        showDockedChrome ? 0 : max(cornerRadius, 0)
    }

    var body: some View {
        let vh = max(videoHeight, 1)
        let ch = visibleChromeH
        let revealOpacity = chromeRevealOpacity
        let dividerH = min(2.5, ch)
        let barH = max(ch - dividerH, 0)
        let outerCorner = max(cornerRadius, 0)

        VStack(spacing: 0) {
            videoStageArea
                .frame(height: vh)

            if showDockedChrome && ch > 0.5 {
                PlayerDockedProgressBar(
                    timeModel: controller.timeModel,
                    trackColor: ThemePalette.surfaceInset(for: colorScheme)
                )
                .frame(height: dividerH)
                .opacity(revealOpacity)
                .transition(.identity)

                transportBar(inImmersiveOverlay: false)
                    .frame(height: 48)
                    .frame(height: barH, alignment: .top)
                    .clipped()
                    .opacity(revealOpacity)
                    .background(ThemePalette.surface(for: colorScheme))
                    .transition(.identity)
            }
        }
        .frame(height: vh + ch, alignment: .top)
        .background(isImmersive ? Color.black : ThemePalette.surface(for: colorScheme))
        .clipShape(RoundedRectangle(cornerRadius: outerCorner, style: .continuous))
        .overlay {
            if !isImmersive && outerCorner > 0.5 {
                RoundedRectangle(cornerRadius: outerCorner, style: .continuous)
                    .strokeBorder(ThemePalette.cardStroke(for: colorScheme), lineWidth: 1)
            }
        }
        .shadow(
            color: isImmersive ? .clear : ThemePalette.cardShadow(for: colorScheme),
            radius: isImmersive ? 0 : (isCompactPreview ? 8 : 10),
            x: 0,
            y: isImmersive ? 0 : 3
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .transaction { $0.animation = nil }
        .onChange(of: isImmersive) { _, entering in
            if entering {
                wakeImmersiveControls()
            } else {
                controlsHideTask?.cancel()
                immersiveControlsVisible = true
            }
        }
        .onChange(of: controller.isPlaying) { _, playing in
            if isImmersive && playing {
                scheduleControlsHide()
            } else if !playing {
                controlsHideTask?.cancel()
                immersiveControlsVisible = true
            }
        }
    }

    private var videoStageArea: some View {
        ZStack {
            if videoURL != nil {
                PlayerLayerRepresentable(
                    player: controller.player,
                    topCornerRadius: stageTopCornerRadius,
                    bottomCornerRadius: stageBottomCornerRadius
                )
                .transaction { $0.animation = nil }
                .contentShape(Rectangle())
                .onTapGesture {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                        controller.togglePlayPause()
                    }
                    if !isCompactPreview {
                        controller.showHUD(
                            icon: controller.isPlaying ? "play.fill" : "pause.fill",
                            text: controller.isPlaying ? "播放" : "暂停"
                        )
                    }
                    if isImmersive {
                        wakeImmersiveControls()
                    }
                }
                .overlay {
                    if isAudioOnly {
                        VStack(spacing: isCompactPreview ? 6 : 10) {
                            Image(systemName: controller.isPlaying ? "waveform.circle.fill" : "waveform.circle")
                                .font(.system(size: isCompactPreview ? 28 : 46, weight: .light))
                                .foregroundStyle(ThemePalette.accent.opacity(0.9))
                                .symbolEffect(.pulse, isActive: controller.isPlaying)
                            if !isCompactPreview {
                                Text("纯音频项目")
                                    .font(.headline)
                                    .foregroundStyle(.white.opacity(0.9))
                                Text("支持原生播放、本地语音转写、AI 整理翻译与字幕导出")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.62))
                            }
                        }
                        .allowsHitTesting(false)
                    }
                }
                .overlay {
                    incompatibleVideoOverlay
                }
            } else {
                emptyMediaStageView
                .clipShape(
                    UnevenRoundedRectangle(
                        topLeadingRadius: stageTopCornerRadius,
                        bottomLeadingRadius: stageBottomCornerRadius,
                        bottomTrailingRadius: stageBottomCornerRadius,
                        topTrailingRadius: stageTopCornerRadius,
                        style: .continuous
                    )
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .opacity(hideVideoCanvas ? 0 : 1)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("rootWindowSpace"))
        } action: { rect in
            if rect.width > 1 && rect.height > 1 {
                geometryTracker.studioVideoRect = rect
                geometryTracker.studioVideoCorners = (top: stageTopCornerRadius, bottom: stageBottomCornerRadius)
            }
        }
        .onChange(of: stageTopCornerRadius) { _, nextTop in
            geometryTracker.studioVideoCorners = (top: nextTop, bottom: stageBottomCornerRadius)
        }
        .onChange(of: stageBottomCornerRadius) { _, nextBottom in
            geometryTracker.studioVideoCorners = (top: stageTopCornerRadius, bottom: nextBottom)
        }
        .overlay(alignment: .bottom) {
            if let seg = activeSegment, styleConfig.overlayMode != .off, !hideVideoCanvas {
                let safeW = max(stageWidth, 1)
                let safeH = max(videoHeight, 1)
                let ar = isAudioOnly ? (16.0 / 9.0) : max(controller.videoAspectRatio, 0.25)
                let stageAR = safeW / safeH
                let renderedW = stageAR > ar ? (safeH * ar) : safeW
                let renderedH = stageAR > ar ? safeH : (safeW / ar)
                let letterboxBottom = max((safeH - renderedH) * 0.5, 0)
                let stageScale = isImmersive
                    ? min(Double(renderedH) / 420.0, 1.45)
                    : min(Double(renderedH) / 380.0, 1.0)
                let isSmallStage = !isImmersive && renderedH < 220
                let horizontalInset: CGFloat = isImmersive
                    ? min(48, renderedW * 0.08)
                    : CGFloat(max(8, min(Double(renderedW) * 0.06, 24 * stageScale)))
                let effectiveBottomOffset: CGFloat = isImmersive
                    ? min(letterboxBottom + CGFloat(styleConfig.bottomOffset * stageScale) + (showImmersiveChrome ? 76 : 14), max(safeH - 80, 0))
                    : min(letterboxBottom + CGFloat(styleConfig.bottomOffset * stageScale), max(safeH - (isSmallStage ? 34 : 52), 0))
                subtitleOverlay(for: seg, renderedHeight: renderedH)
                    .frame(maxWidth: max(renderedW - horizontalInset * 2, 100))
                    .padding(.horizontal, horizontalInset)
                    .padding(.bottom, effectiveBottomOffset)
                    .animation(ThemePalette.Spring.snappy, value: showImmersiveChrome)
                    .transaction { if !isImmersive { $0.animation = nil } }
            }
        }
        .overlay(alignment: .topTrailing) {
            if isCompactPreview && videoURL != nil {
                let compactPlayAlpha = Double(min(max((280.0 - videoHeight) / 110.0, 0), 1))
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.76)) {
                        controller.togglePlayPause()
                    }
                } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 22, height: 22)
                        .background(.black.opacity(0.62), in: Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(.white.opacity(0.18), lineWidth: 0.6)
                        )
                }
                .buttonStyle(.plain)
                .padding(7)
                .opacity(compactPlayAlpha)
                .accessibilityLabel(controller.isPlaying ? "暂停预览" : "播放预览")
                .help(controller.isPlaying ? "暂停预览" : "播放预览")
                .transaction { $0.animation = nil }
            }
        }
        .overlay(alignment: .topTrailing) {
            if let hud = controller.hudFeedback, !isCompactPreview {
                HStack(spacing: 6) {
                    Image(systemName: hud.icon)
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(hud.text)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6.5)
                .background(.black.opacity(0.68), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(.white.opacity(0.14), lineWidth: 0.8)
                )
                .padding(isImmersive ? 22 : 14)
                .transition(.scale(scale: 0.92).combined(with: .opacity))
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            if isImmersive && showImmersiveChrome {
                Button(action: isFullscreen ? onToggleFullscreen : onToggleTheater) {
                    Label(
                        isFullscreen ? "退出全屏" : "退出剧场模式",
                        systemImage: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "rectangle.compress.vertical"
                    )
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.62), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(.white.opacity(0.16), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
                .padding(.leading, isFullscreen ? 20 : 86)
                .padding(.top, isFullscreen ? 20 : 12)
                .help(isFullscreen ? "退出全屏 (F / Esc)" : "退出剧场模式 (T / Esc)")
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .overlay(alignment: .bottom) {
            if isImmersive && showImmersiveChrome {
                transportBar(inImmersiveOverlay: true)
                    .environment(\.colorScheme, .dark)
                    .frame(height: 50)
                    .frame(maxWidth: 780)
                    .background(Color(red: 0.11, green: 0.12, blue: 0.15).opacity(0.86), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(.white.opacity(0.18), lineWidth: 0.8)
                    )
                    .shadow(color: .black.opacity(0.45), radius: 18, y: 6)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 22)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onContinuousHover { phase in
            guard isImmersive else { return }
            switch phase {
            case .active:
                wakeImmersiveControls()
            case .ended:
                scheduleControlsHide()
            }
        }
    }

    @ViewBuilder
    private var incompatibleVideoOverlay: some View {
        let isTranscoding = activeMediaTask?.type == "transcode_video"
        if isTranscoding, let task = activeMediaTask {
            ZStack {
                Color.black.opacity(0.56)
                if isCompactPreview {
                    VStack(spacing: 6) {
                        if task.isPaused {
                            Image(systemName: "pause.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(.orange)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        }
                        Text("\(task.isPaused ? "已暂停" : "转码") \(Int(task.progress.rounded()))%")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                    }
                } else {
                    VStack(spacing: 12) {
                        HStack(spacing: 8) {
                            Text(task.isPaused ? "硬件转码已暂停" : "正在使用 Apple 硬件加速转换为可播放格式")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                            Text("\(Int(task.progress.rounded()))%")
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                                .foregroundStyle(task.isPaused ? .orange : ThemePalette.accent)
                        }
                        ProgressView(value: min(max(task.progress, 0), 100), total: 100)
                            .progressViewStyle(.linear)
                            .tint(task.isPaused ? .orange : ThemePalette.accent)
                            .frame(width: 260)
                        if !task.message.isEmpty {
                            Text(task.message)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.78))
                                .lineLimit(1)
                        }
                        HStack(spacing: 10) {
                            if let onPauseResumeMediaTask {
                                Button {
                                    onPauseResumeMediaTask(task)
                                } label: {
                                    Label(task.isPaused ? "继续转码" : "暂停转码", systemImage: task.isPaused ? "play.fill" : "pause.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                }
                                .buttonStyle(.glass)
                                .tint(task.isPaused ? ThemePalette.accent : nil)
                                .controlSize(.small)
                            }
                            if let onCancelMediaTask {
                                Button(role: .destructive) {
                                    onCancelMediaTask(task)
                                } label: {
                                    Label("终止转码", systemImage: "stop.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                }
                                .buttonStyle(.glass)
                                .tint(nil)
                                .controlSize(.small)
                            }
                        }
                        .environment(\.colorScheme, .dark)
                        .padding(.top, 2)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                    .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(.white.opacity(0.18), lineWidth: 0.9)
                    )
                }
            }
            .environment(\.colorScheme, .dark)
        } else if case .incompatible(let reason) = controller.compatibilityState {
            ZStack {
                Color.black.opacity(0.52)
                if isCompactPreview {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                } else {
                    VStack(spacing: 11) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(.orange)
                        Text("该视频编码暂不支持原生画面预览")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.78))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                        if let onRepairIncompatibleVideo {
                            Button("立即转换兼容格式", action: onRepairIncompatibleVideo)
                                .buttonStyle(.glassProminent)
                                .tint(ThemePalette.accent)
                                .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 18)
                    .background(.black.opacity(0.74), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(.white.opacity(0.16), lineWidth: 0.8)
                    )
                }
            }
        }
    }

    private var emptyMediaStageView: some View {
        ZStack {
            Color(red: 0.07, green: 0.08, blue: 0.10)
                .overlay {
                    if let cover = fallbackCoverImage {
                        Image(nsImage: cover)
                            .resizable()
                            .scaledToFill()
                            .blur(radius: 18)
                            .opacity(0.32)
                    }
                }
                .clipped()
            Color.black.opacity(fallbackCoverImage == nil ? 0 : 0.45)

            if let task = activeMediaTask {
                if isCompactPreview {
                    VStack(spacing: 5) {
                        if task.isPaused {
                            Image(systemName: "pause.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(.orange)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        }
                        Text("\(Int(task.progress.rounded()))%")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                    }
                } else {
                    VStack(spacing: 12) {
                        if task.isPaused {
                            Image(systemName: "pause.circle.fill")
                                .font(.system(size: 26))
                                .foregroundStyle(.orange)
                        } else {
                            ProgressView()
                                .controlSize(.regular)
                                .tint(.white)
                        }
                        HStack(spacing: 8) {
                            Text(task.typeTitle)
                                .font(.headline)
                                .foregroundStyle(.white)
                            Text("\(Int(task.progress.rounded()))%")
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                                .foregroundStyle(task.isPaused ? .orange : ThemePalette.accent)
                        }
                        ProgressView(value: min(max(task.progress, 0), 100), total: 100)
                            .progressViewStyle(.linear)
                            .tint(task.isPaused ? .orange : ThemePalette.accent)
                            .frame(width: 240)
                        Text(task.message.isEmpty ? "正在准备媒体资源…" : task.message)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.84))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(.white.opacity(0.18), lineWidth: 0.9)
                    )
                }
            } else if let failed = latestFailedMediaTask {
                if isCompactPreview {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.orange)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(.orange)
                        Text(sanitizedFailedError ?? failed.error ?? (failed.message.isEmpty ? "媒体加载失败" : failed.message))
                            .font(.headline)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)
                        if let suggestion = sanitizedFailedSuggestion, !suggestion.isEmpty {
                            Text(suggestion)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.75))
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 360)
                        }
                        if let onRetryMediaTask {
                            Button("重试下载", action: onRetryMediaTask)
                                .buttonStyle(.glassProminent)
                                .tint(ThemePalette.accent)
                                .controlSize(.small)
                                .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                    .background(.black.opacity(0.60), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(.white.opacity(0.14), lineWidth: 0.8)
                    )
                }
            } else {
                VStack(spacing: isCompactPreview ? 6 : 10) {
                    Image(systemName: "film.stack")
                        .font(.system(size: isCompactPreview ? 22 : 36, weight: .light))
                        .foregroundStyle(.white.opacity(0.45))
                    if !isCompactPreview {
                        Text("当前项目尚未加载本地视频")
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.84))
                        Text("点击上方「生成字幕」将自动下载并识别，或检查「任务与工具」")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func wakeImmersiveControls() {
        withAnimation(.easeOut(duration: 0.18)) {
            immersiveControlsVisible = true
        }
        if controller.isPlaying {
            scheduleControlsHide()
        } else {
            controlsHideTask?.cancel()
        }
    }

    private func scheduleControlsHide() {
        controlsHideTask?.cancel()
        guard isImmersive && controller.isPlaying else { return }
        controlsHideTask = Task { [weak controller] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, controller?.isPlaying == true else { return }
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.25)) {
                    immersiveControlsVisible = false
                }
            }
        }
    }

    @ViewBuilder
    private func subtitleOverlay(for seg: SubtitleSegment, renderedHeight: CGFloat) -> some View {
        let stageScale: Double = isImmersive
            ? min(Double(max(renderedHeight, 1)) / 420.0, 1.45)
            : min(Double(max(renderedHeight, 1)) / 380.0, 1.0)
        let isSmallStage = !isImmersive && renderedHeight < 220
        let origSize: Double = max(styleConfig.originalFontSize * stageScale, 6.5)
        let transSize: Double = max(styleConfig.translatedFontSize * stageScale, 6.0)
        let orig = seg.primaryDisplayText
        let trans = seg.translatedText
        let showOrig = (styleConfig.overlayMode == .bilingual || styleConfig.overlayMode == .original) && !orig.isEmpty
        let showTrans = (styleConfig.overlayMode == .bilingual || styleConfig.overlayMode == .translated) && !trans.isEmpty

        if showOrig || showTrans {
            VStack(spacing: isImmersive ? 6 : CGFloat(max(1.5, 4 * stageScale))) {
                if showOrig {
                    Text(orig)
                        .font(.system(size: origSize, weight: .semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(isSmallStage ? 2 : nil)
                        .minimumScaleFactor(isSmallStage ? 0.65 : 1.0)
                }
                if showTrans {
                    Text(trans)
                        .font(.system(size: transSize, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .multilineTextAlignment(.center)
                        .lineLimit(isSmallStage ? 2 : nil)
                        .minimumScaleFactor(isSmallStage ? 0.65 : 1.0)
                }
            }
            .padding(.horizontal, isImmersive ? 18 : CGFloat(max(6, 14 * stageScale)))
            .padding(.vertical, isImmersive ? 10 : CGFloat(max(3, 8 * stageScale)))
            .background(
                .black.opacity(styleConfig.backgroundOpacity),
                in: RoundedRectangle(cornerRadius: isImmersive ? 12 : CGFloat(max(5, 10 * stageScale)), style: .continuous)
            )
            .shadow(
                color: styleConfig.enableShadow ? .black.opacity(0.35) : .clear,
                radius: styleConfig.enableShadow ? 6 : 0,
                y: styleConfig.enableShadow ? 2 : 0
            )
        }
    }

    private func transportBar(inImmersiveOverlay: Bool) -> some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.72)) {
                    controller.togglePlayPause()
                }
            } label: {
                Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 30, height: 30)
                    .background(ThemePalette.accent, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(videoURL == nil)
            .opacity(videoURL == nil ? 0.5 : 1.0)
            .accessibilityLabel(controller.isPlaying ? "暂停播放" : "开始播放")
            .help(controller.isPlaying ? "暂停 (Space)" : "播放 (Space)")

            Button {
                controller.jump(by: -5)
            } label: {
                Image(systemName: "gobackward.5")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(inImmersiveOverlay ? .white : .primary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .disabled(videoURL == nil)
            .accessibilityLabel("快退 5 秒")
            .help("快退 5 秒 (←，按住 Shift 快退 1 秒)")

            Button {
                controller.jump(by: 5)
            } label: {
                Image(systemName: "goforward.5")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(inImmersiveOverlay ? .white : .primary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .disabled(videoURL == nil)
            .accessibilityLabel("快进 5 秒")
            .help("快进 5 秒 (→，按住 Shift 快进 1 秒)")

            PlayerTimelineScrubberView(
                controller: controller,
                timeModel: controller.timeModel,
                isDisabled: videoURL == nil,
                inImmersiveOverlay: inImmersiveOverlay
            )

            Menu {
                ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                    Button {
                        controller.setRate(rate)
                    } label: {
                        HStack {
                            Text("\(String(format: "%.2g", rate))×")
                            if controller.playbackRate == rate {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text("\(String(format: "%.2g", controller.playbackRate))×")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(inImmersiveOverlay ? Color.white.opacity(0.85) : Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("播放倍速")

            Menu {
                ForEach(PlayerSubtitleOverlayMode.allCases) { mode in
                    Button {
                        styleConfig.overlayMode = mode
                    } label: {
                        HStack {
                            Text(mode.rawValue)
                            if styleConfig.overlayMode == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: styleConfig.overlayMode == .off ? "captions.bubble" : "captions.bubble.fill")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(styleConfig.overlayMode == .off ? (inImmersiveOverlay ? Color.white.opacity(0.7) : Color.secondary) : ThemePalette.accent)
                    .frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("切换叠加字幕轨道")
            .help("切换播放器叠加字幕显示")

            Button {
                controller.toggleMute()
            } label: {
                Image(systemName: controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(controller.isMuted ? (inImmersiveOverlay ? Color.white.opacity(0.6) : Color.secondary) : (inImmersiveOverlay ? Color.white : Color.primary))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(controller.isMuted ? "取消静音" : "静音")
            .help(controller.isMuted ? "取消静音 (M)" : "静音 (M)")

            if !isFullscreen {
                Button(action: onToggleTheater) {
                    Image(systemName: "rectangle.topthird.inset.filled")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isTheaterMode ? ThemePalette.accent : (inImmersiveOverlay ? .white : .primary))
                        .frame(width: 26, height: 24)
                        .background(
                            isTheaterMode ? ThemePalette.accent.opacity(inImmersiveOverlay ? 0.22 : 0.12) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(isTheaterMode ? "退出剧场模式" : "切换剧场模式")
                .help(isTheaterMode ? "退出剧场模式 (T)" : "剧场模式 (T)")
            }

            Button(action: onToggleFullscreen) {
                Image(systemName: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(inImmersiveOverlay ? .white : .primary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isFullscreen ? "退出全屏" : "全屏播放")
            .help(isFullscreen ? "退出全屏 (F / Esc)" : "全屏播放 (F)")
        }
        .padding(.horizontal, inImmersiveOverlay ? 16 : 14)
    }
}

private struct PlayerDockedProgressBar: View {
    @ObservedObject var timeModel: PlayerTimeModel
    let trackColor: Color

    var body: some View {
        let ratio = timeModel.duration > 0
            ? min(max(timeModel.currentTime / timeModel.duration, 0), 1)
            : 0

        ZStack(alignment: .leading) {
            Rectangle().fill(trackColor)
            Rectangle()
                .fill(ThemePalette.accent)
                .scaleEffect(x: CGFloat(ratio), y: 1, anchor: .leading)
        }
    }
}

private struct PlayerTimelineScrubberView: View {
    let controller: PlayerController
    @ObservedObject var timeModel: PlayerTimeModel
    let isDisabled: Bool
    let inImmersiveOverlay: Bool

    var body: some View {
        HStack(spacing: 10) {
            Text(formatTimestamp(timeModel.currentTime))
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(inImmersiveOverlay ? Color.white.opacity(0.78) : Color.secondary)

            Slider(
                value: Binding(
                    get: { timeModel.currentTime },
                    set: { newVal in controller.seek(to: newVal) }
                ),
                in: 0...max(timeModel.duration, 0.1),
                onEditingChanged: { editing in
                    controller.setScrubbing(editing)
                }
            )
            .controlSize(.small)
            .disabled(isDisabled)

            Text(formatTimestamp(timeModel.duration))
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(inImmersiveOverlay ? Color.white.opacity(0.78) : Color.secondary)
        }
    }
}
