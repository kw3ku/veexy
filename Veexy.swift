// Veexy: a small Mac app that joins several videos into one longer MP4,
// with optional trimming per clip and a transition between clips.
// Build with ./build.sh

import AVFoundation
import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct Clip: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let duration: Double
    let size: CGSize  // as displayed, after rotation
    let fileSize: Int64
    let thumbnail: NSImage?
    var trimStart: Double = 0
    var trimEnd: Double
    var volume = 1.0
    var cut: Cut?  // how this clip leads into the next; nil follows the main setting

    var length: Double { max(0, trimEnd - trimStart) }
    var isTrimmed: Bool { trimStart > 0.01 || trimEnd < duration - 0.01 }
}

enum OutputSize: String, CaseIterable, Identifiable {
    case matchFirst = "Same as first video"
    case landscape = "Landscape 1080p (1920 × 1080)"
    case portrait = "Portrait 1080p (1080 × 1920)"
    case square = "Square (1080 × 1080)"
    var id: String { rawValue }

    func size(first: CGSize) -> CGSize {
        switch self {
        case .matchFirst:
            // Encoders need even dimensions.
            return CGSize(
                width: max(2, (first.width / 2).rounded() * 2),
                height: max(2, (first.height / 2).rounded() * 2))
        case .landscape: return CGSize(width: 1920, height: 1080)
        case .portrait: return CGSize(width: 1080, height: 1920)
        case .square: return CGSize(width: 1080, height: 1080)
        }
    }
}

enum Transition: String, CaseIterable, Identifiable {
    case none = "None (straight cut)"
    case crossfade = "Crossfade"
    case fadeBlack = "Fade through black"
    case slide = "Slide"
    var id: String { rawValue }
    /// Crossfade and slide play the end of one clip over the start of the next.
    var overlaps: Bool { self == .crossfade || self == .slide }
    var shortName: String { self == .none ? "Straight cut" : rawValue }
}

/// What happens between one clip and the next.
struct Cut: Equatable, Sendable {
    var transition = Transition.none
    var length = 1.0

    var label: String {
        transition == .none
            ? transition.shortName : "\(transition.shortName) · \(length.formatted()) s"
    }
}

struct JoinError: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

extension Transition {
    /// A stable name for saved projects (the display text may change).
    var key: String { String(describing: self) }
}

extension OutputSize {
    var key: String { String(describing: self) }
}

/// Everything about the join besides the clips and the cuts between them.
struct Look: Equatable, Sendable {
    var fill = false
    var fadeEdges = false
    var keepClipSound = true
    var music: URL?
    var musicVolume = 0.8
}

/// A saved project: a small text file that points at the videos and records the choices.
struct Project: Codable {
    struct Item: Codable, Equatable {
        var path: String
        var trimStart: Double
        var trimEnd: Double
        // Added in 1.1. Left out when unused, so older projects still open.
        var volume: Double?
        var transition: String?
        var transitionLength: Double?
    }
    var version = 1
    var clips: [Item]
    var transition: String
    var transitionLength: Double
    var outputSize: String
    var fillFrame: Bool
    var fadeEdges: Bool
    var keepClipSound: Bool
    var music: String?
    var musicVolume: Double
}

/// One clip's part in the join: which file, and which seconds of it to keep.
struct Segment: Sendable {
    let url: URL
    let start: Double
    let end: Double
    let volume: Double
    let cut: Cut  // into the next clip; ignored on the last one
}

/// A clip in a project whose file was not there when the project was opened. It is kept,
/// with its place in the order, so that saving does not lose it.
struct MissingClip: Equatable {
    let index: Int
    let item: Project.Item
}

/// Everything undo and redo can bring back.
struct Snapshot: Equatable {
    var clips: [Clip] = []
    var missing: [MissingClip] = []
    var missingMusic: String?
    var cut = Cut()
    var look = Look()
    var outputSize = OutputSize.matchFirst
}

/// The preview's position, kept apart from Joiner so that only the small views that
/// show it redraw many times a second.
@MainActor
final class Playhead: ObservableObject {
    @Published var time: Double = 0
    @Published var isPlaying = false
}

@MainActor
final class Joiner: ObservableObject {
    static let shared = Joiner()

    @Published var clips: [Clip] = [] { didSet { schedulePreview() } }
    @Published var outputSize = OutputSize.matchFirst { didSet { schedulePreview() } }
    @Published var transition = Transition.none { didSet { schedulePreview() } }
    @Published var transitionLength = 1.0 { didSet { schedulePreview() } }
    @Published var fillFrame = false { didSet { schedulePreview() } }
    @Published var fadeEdges = false { didSet { schedulePreview() } }
    @Published var keepClipSound = true { didSet { schedulePreview() } }
    @Published var music: URL? {
        didSet {
            if music != nil { missingMusic = nil }
            schedulePreview()
        }
    }
    @Published var musicVolume = 0.8 { didSet { schedulePreview() } }

    @Published var missing: [MissingClip] = [] { didSet { schedulePreview() } }
    private var missingMusic: String?

    /// The window's contents are saved after every change and restored at launch.
    var autosaves = true
    private var restoring = false

    private var look: Look {
        Look(
            fill: fillFrame, fadeEdges: fadeEdges, keepClipSound: keepClipSound, music: music,
            musicVolume: musicVolume)
    }

    private var segments: [Segment] {
        clips.indices.map { i in
            Segment(
                url: clips[i].url, start: clips[i].trimStart, end: clips[i].trimEnd,
                volume: clips[i].volume, cut: cut(after: i))
        }
    }

    /// The transition after a clip: its own if it has one, otherwise the main setting.
    func cut(after i: Int) -> Cut {
        clips[i].cut ?? Cut(transition: transition, length: transitionLength)
    }

    /// How long a clip plays over the start of the next one.
    private func overlap(after i: Int) -> Double {
        guard i < clips.count - 1, cut(after: i).transition.overlaps else { return 0 }
        return min(cut(after: i).length, clips[i].length / 2, clips[i + 1].length / 2)
    }

    // MARK: Undo

    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    private var settled = Snapshot()

    private var snapshot: Snapshot {
        Snapshot(
            clips: clips, missing: missing, missingMusic: missingMusic,
            cut: Cut(transition: transition, length: transitionLength), look: look,
            outputSize: outputSize)
    }

    /// Called once changes pause, so dragging a slider makes one undo step, not dozens.
    private func recordHistory() {
        let now = snapshot
        guard !restoring, now != settled else { return }
        undoStack.append(settled)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack = []
        settled = now
    }

    func undo() {
        guard !isExporting, !restoring else { return }
        recordHistory()
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(settled)
        show(previous)
    }

    func redo() {
        guard !isExporting, !restoring else { return }
        recordHistory()
        guard let next = redoStack.popLast() else { return }
        undoStack.append(settled)
        show(next)
    }

    private func show(_ state: Snapshot) {
        settled = state
        transition = state.cut.transition
        transitionLength = state.cut.length
        outputSize = state.outputSize
        fillFrame = state.look.fill
        fadeEdges = state.look.fadeEdges
        keepClipSound = state.look.keepClipSound
        music = state.look.music
        musicVolume = state.look.musicVolume
        missing = state.missing
        missingMusic = state.missingMusic
        clips = state.clips
    }

    @Published var previewAspect: CGFloat = 16.0 / 9.0

    /// Plays the joined result live, before anything is exported.
    let player = AVPlayer()
    let playhead = Playhead()
    private var previewTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var previewFailed = false

    init() {
        let interval = CMTime(value: 1, timescale: 30)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) {
            [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                if time.seconds.isFinite, self.player.rate != 0 {
                    self.playhead.time = time.seconds
                }
                self.playhead.isPlaying = self.player.rate != 0
            }
        }
    }

    /// Where each clip starts in the joined video.
    var clipStarts: [Double] {
        var starts: [Double] = []
        var cursor = 0.0
        for i in clips.indices {
            starts.append(cursor)
            cursor += clips[i].length - overlap(after: i)
        }
        return starts
    }

    private func schedulePreview() {
        previewTask?.cancel()
        previewTask = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if Task.isCancelled { return }
            recordHistory()
            autosave()
            await rebuildPreview()
        }
    }

    private func rebuildPreview() async {
        guard !clips.isEmpty else {
            player.replaceCurrentItem(with: nil)
            playhead.time = 0
            playhead.isPlaying = false
            return
        }
        let renderSize = outputSize.size(first: clips[0].size)
        let composition: AVMutableComposition
        let videoComposition: AVMutableVideoComposition
        let audioMix: AVMutableAudioMix?
        do {
            (composition, videoComposition, audioMix) = try await Self.build(
                segments: segments, renderSize: renderSize, look: look)
        } catch {
            if !Task.isCancelled {
                previewFailed = true
                say("Could not preview: \(error.localizedDescription)", error: true)
            }
            return
        }
        if Task.isCancelled { return }
        if previewFailed {
            previewFailed = false
            say("\(clips.count) video\(clips.count == 1 ? "" : "s") ready.")
        }
        let item = AVPlayerItem(asset: composition)
        item.videoComposition = videoComposition
        item.audioMix = audioMix
        let position = min(playhead.time, max(0, totalDuration - 0.05))
        let wasPlaying = player.rate != 0
        player.pause()
        player.replaceCurrentItem(with: item)
        previewAspect = renderSize.width / renderSize.height
        seek(to: position)
        if wasPlaying {
            player.play()
            playhead.isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        let clamped = min(max(0, seconds), totalDuration)
        player.pause()
        playhead.time = clamped
        playhead.isPlaying = false
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero,
            toleranceAfter: .zero)
    }

    func togglePlay() {
        guard player.currentItem != nil else { return }
        if player.rate != 0 {
            player.pause()
            playhead.isPlaying = false
            return
        }
        if playhead.time >= totalDuration - 0.1 {
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player.play()
        playhead.isPlaying = true
    }
    @Published var isExporting = false
    @Published var progress: Double = 0
    @Published var message = "Add videos, drag them into order, then click Join."
    @Published var isError = false
    @Published var lastOutput: URL?

    private var session: AVAssetExportSession?

    /// Length of the joined video, allowing for clips that overlap during a transition.
    var totalDuration: Double {
        clips.indices.reduce(0) { $0 + clips[$1].length - overlap(after: $1) }
    }

    private func say(_ text: String, error: Bool = false) {
        message = text
        isError = error
    }

    func edit(id: Clip.ID, start: Double, end: Double, volume: Double) {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
        var clip = clips[i]
        clip.trimStart = max(0, start)
        clip.trimEnd = min(clip.duration, end)
        clip.volume = min(1, max(0, volume))
        clips[i] = clip
    }

    /// Gives one cut its own transition, or with nil goes back to the main setting.
    func setCut(_ cut: Cut?, after id: Clip.ID) {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
        clips[i].cut = cut
    }

    // MARK: Adding clips

    /// Three short made-up clips, for someone trying Veexy for the first time.
    func addSamples() async {
        say("Making three sample clips…")
        do {
            await add(try await Samples.files())
        } catch {
            say("Could not make the sample clips. Add videos of your own to start.", error: true)
        }
    }

    func add(_ urls: [URL]) async {
        var failed: [String] = []
        var loaded: [Clip] = []
        say("Reading \(urls.count) video\(urls.count == 1 ? "" : "s")…")
        for url in urls {
            if let clip = await Self.loadClip(url) {
                loaded.append(clip)
            } else {
                failed.append(url.lastPathComponent)
            }
        }
        let added = Set(loaded.map(\.url.path))
        if missing.contains(where: { added.contains($0.item.path) }) {
            missing.removeAll { added.contains($0.item.path) }
        }
        clips += loaded
        if failed.isEmpty {
            say("\(clips.count) video\(clips.count == 1 ? "" : "s") ready.")
        } else {
            say("Could not read: \(failed.joined(separator: ", "))", error: true)
        }
    }

    /// Uses a song, or the sound of a video, as the music. Says so if there is no sound in it.
    func setMusic(_ url: URL) async {
        let name = url.lastPathComponent
        do {
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
            guard !tracks.isEmpty else {
                say("\(name) has no sound in it, so it cannot be used as music.", error: true)
                return
            }
            music = url
            say("Added \(name) as music.")
        } catch {
            say("Could not read \(name): \(error.localizedDescription)", error: true)
        }
    }

    nonisolated private static func loadClip(_ url: URL) async -> Clip? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
            // The picture's own length: a file's sound can run on after the picture ends.
            let duration = try? await track.load(.timeRange).duration,
            let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform),
            duration.seconds.isFinite, duration.seconds > 0
        else { return nil }
        let rect = CGRect(origin: .zero, size: natural).applying(transform)
        let size = CGSize(width: abs(rect.width), height: abs(rect.height))

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        let time = CMTime(seconds: min(1, duration.seconds / 2), preferredTimescale: 600)
        var thumbnail: NSImage?
        if let image = try? await generator.image(at: time).image {
            thumbnail = NSImage(cgImage: image, size: .zero)
        }
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return Clip(
            url: url, duration: duration.seconds, size: size, fileSize: Int64(bytes),
            thumbnail: thumbnail, trimEnd: duration.seconds)
    }

    // MARK: Joining

    func join(to output: URL) async {
        guard !isExporting, !clips.isEmpty else { return }
        lastErrorDetail = ""
        for source in clips.map(\.url) + [music].compactMap({ $0 })
        where Self.sameFile(source, output) {
            say(
                "\(output.lastPathComponent) is one of the files in this project. "
                    + "Choose another name so the original is not replaced.", error: true)
            return
        }

        // Rough size of the result: each file's size, scaled by how much of it is kept.
        let needed = clips.reduce(Int64(0)) {
            $0 + Int64(Double($1.fileSize) * ($1.duration > 0 ? $1.length / $1.duration : 1))
        }
        let folder = output.deletingLastPathComponent()
        if let free = try? folder.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey
        ]).volumeAvailableCapacityForImportantUsage, free < needed {
            let f = ByteCountFormatter()
            say(
                "Not enough free disk space: the joined video needs roughly "
                    + "\(f.string(fromByteCount: needed)) and only "
                    + "\(f.string(fromByteCount: free)) is free.", error: true)
            return
        }

        player.pause()
        playhead.isPlaying = false
        isExporting = true
        progress = 0
        say("Joining…")
        defer {
            isExporting = false
            session = nil
        }

        do {
            let renderSize = outputSize.size(first: clips[0].size)
            // The "Made with Veexy" card, when the person chose it: the last clip fades into it.
            var pieces = segments
            let signed = Signature.isOn
            if signed, let last = pieces.popLast() {
                let card = try await Signature.clip(size: renderSize)
                pieces.append(
                    Segment(
                        url: last.url, start: last.start, end: last.end, volume: last.volume,
                        cut: Cut(transition: .crossfade, length: Signature.fade)))
                pieces.append(Segment(url: card, start: 0, end: Signature.seconds, volume: 0, cut: Cut()))
            }
            let (composition, videoComposition, audioMix) = try await Self.build(
                segments: pieces, renderSize: renderSize, look: look)
            guard
                let session = AVAssetExportSession(
                    asset: composition, presetName: AVAssetExportPresetHighestQuality)
            else { throw JoinError(text: "this Mac cannot export these videos") }
            // Write somewhere temporary on the same disk first. A file already at the chosen
            // place is only replaced once the new one is complete.
            let files = FileManager.default
            let temporary = try files.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: output,
                create: true)
            defer { try? files.removeItem(at: temporary) }
            let partial = temporary.appendingPathComponent("joined.mp4")
            session.videoComposition = videoComposition
            session.audioMix = audioMix
            session.outputURL = partial
            session.outputFileType = .mp4
            session.shouldOptimizeForNetworkUse = true
            self.session = session

            let poll = Task {
                while !Task.isCancelled {
                    self.progress = Double(session.progress)
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
            await session.export()
            poll.cancel()

            switch session.status {
            case .completed:
                if files.fileExists(atPath: output.path) {
                    _ = try files.replaceItemAt(
                        output, withItemAt: partial, options: .usingNewMetadataOnly)
                } else {
                    try files.moveItem(at: partial, to: output)
                }
                progress = 1
                Counts.saved()
                lastOutput = output
                say(
                    "Saved \(output.lastPathComponent) "
                        + "(\(Self.format(totalDuration + (signed ? Signature.seconds - Signature.fade : 0))), "
                        + "\(clips.count) videos).")
            case .cancelled:
                say("Cancelled.")
            default:
                throw session.error ?? JoinError(text: "export failed")
            }
        } catch {
            lastErrorDetail = String(describing: error as NSError)
            say("Could not join: \(error.localizedDescription)", error: true)
        }
    }

    var lastErrorDetail = ""

    func cancel() { session?.cancelExport() }

    private static func sameFile(_ a: URL, _ b: URL) -> Bool {
        func identity(_ url: URL) -> NSObjectProtocol? {
            let fresh = URL(fileURLWithPath: url.path).resolvingSymlinksInPath()
            return try? fresh.resourceValues(forKeys: [.fileResourceIdentifierKey])
                .fileResourceIdentifier
        }
        guard let x = identity(a), let y = identity(b) else { return false }
        return x.isEqual(y)
    }

    private struct Source {
        let asset: AVURLAsset  // kept alive: its tracks are unusable once it is released
        let video: AVAssetTrack
        let range: CMTimeRange  // the part of the file that is kept
        let audio: AVAssetTrack?
        let audioRange: CMTimeRange
        let fit: CGAffineTransform  // upright, scaled and centred in the output frame
        let crop: CGRect?  // when filling: the part of the picture that lands inside the frame
        let frameRate: Float
    }

    /// Lays the clips end to end on two alternating tracks, so neighbouring clips can
    /// overlap during a transition. Each clip is scaled to fit (black bars) or fill
    /// (cropped edges) the output frame. Music, if any, goes on a track of its own.
    nonisolated private static func build(
        segments: [Segment], renderSize: CGSize, look: Look
    ) async throws -> (AVMutableComposition, AVMutableVideoComposition, AVMutableAudioMix?) {
        // 1. Read every clip.
        var sources: [Source] = []
        for segment in segments {
            let asset = AVURLAsset(url: segment.url)
            let name = segment.url.lastPathComponent
            guard let video = try await asset.loadTracks(withMediaType: .video).first else {
                throw JoinError(text: "\(name) has no video")
            }
            let full = try await video.load(.timeRange)
            let (natural, preferred, rate) = try await video.load(
                .naturalSize, .preferredTransform, .nominalFrameRate)

            let start = full.start + CMTime(seconds: segment.start, preferredTimescale: 600)
            let wanted = CMTime(seconds: segment.end - segment.start, preferredTimescale: 600)
            let range = CMTimeRange(start: start, duration: CMTimeMinimum(wanted, full.end - start))
            guard range.duration > .zero else {
                throw JoinError(text: "\(name) is trimmed down to nothing")
            }

            let audio = try await asset.loadTracks(withMediaType: .audio).first
            var audioRange = CMTimeRange.zero
            if let audio { audioRange = try await audio.load(.timeRange).intersection(range) }

            let rect = CGRect(origin: .zero, size: natural).applying(preferred)
            let across = renderSize.width / abs(rect.width)
            let down = renderSize.height / abs(rect.height)
            let scale = look.fill ? max(across, down) : min(across, down)
            let fit =
                preferred
                .concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(
                    CGAffineTransform(
                        translationX: (renderSize.width - abs(rect.width) * scale) / 2,
                        y: (renderSize.height - abs(rect.height) * scale) / 2))
            // When filling, the picture is larger than the frame. Cropping it to the part
            // that shows keeps the overflow from covering the neighbouring clip in a slide.
            var crop: CGRect?
            if look.fill {
                crop = CGRect(origin: .zero, size: renderSize)
                    .applying(fit.inverted())
                    .intersection(CGRect(origin: .zero, size: natural))
            }
            sources.append(
                Source(
                    asset: asset, video: video, range: range, audio: audio,
                    audioRange: audioRange, fit: fit, crop: crop, frameRate: rate))
        }

        // 2. How long each boundary's transition is. It never takes more than half of
        //    either neighbouring clip. For "fade through black" this is the length of
        //    each half (fade out, then fade in) and the clips do not overlap.
        let count = sources.count
        func half(_ t: CMTime) -> CMTime { CMTimeMultiplyByRatio(t, multiplier: 1, divisor: 2) }
        func seconds(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 600) }
        var boundary: [CMTime] = []
        if count > 1 {
            for i in 0..<(count - 1) {
                let cut = segments[i].cut
                let asked = seconds(cut.transition == .fadeBlack ? cut.length / 2 : cut.length)
                let limit = CMTimeMinimum(
                    half(sources[i].range.duration), half(sources[i + 1].range.duration))
                boundary.append(cut.transition == .none ? .zero : CMTimeMinimum(asked, limit))
            }
        }
        func overlap(_ i: Int) -> CMTime {
            i >= 0 && i < boundary.count && segments[i].cut.transition.overlaps ? boundary[i] : .zero
        }
        func fade(_ i: Int) -> CMTime {
            i >= 0 && i < boundary.count && segments[i].cut.transition == .fadeBlack ? boundary[i] : .zero
        }
        // Fade from black at the very start and to black at the very end.
        var edgeIn = CMTime.zero
        var edgeOut = CMTime.zero
        if look.fadeEdges, let first = sources.first, let last = sources.last {
            edgeIn = CMTimeMinimum(seconds(0.75), half(first.range.duration))
            edgeOut = CMTimeMinimum(seconds(0.75), half(last.range.duration))
        }

        // 3. Place the clips on alternating tracks.
        let composition = AVMutableComposition()
        var videoTracks: [AVMutableCompositionTrack] = []
        var audioTracks: [AVMutableCompositionTrack] = []
        for _ in 0..<2 {
            guard
                let v = composition.addMutableTrack(
                    withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
                let a = composition.addMutableTrack(
                    withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw JoinError(text: "could not set up the joined video") }
            videoTracks.append(v)
            audioTracks.append(a)
        }

        var starts: [CMTime] = []
        var cursor = CMTime.zero
        for (i, source) in sources.enumerated() {
            starts.append(cursor)
            try videoTracks[i % 2].insertTimeRange(source.range, of: source.video, at: cursor)
            if look.keepClipSound, let audio = source.audio, source.audioRange.duration > .zero {
                try audioTracks[i % 2].insertTimeRange(
                    source.audioRange, of: audio,
                    at: cursor + (source.audioRange.start - source.range.start))
            }
            cursor = cursor + source.range.duration - overlap(i)
        }
        let total = cursor

        // 4. Describe what is on screen at every moment.
        var instructions: [AVMutableVideoCompositionInstruction] = []
        let width = renderSize.width
        for (i, source) in sources.enumerated() {
            let track = videoTracks[i % 2]
            let bodyStart = starts[i] + overlap(i - 1)
            let bodyEnd = starts[i] + source.range.duration - overlap(i)

            if bodyEnd > bodyStart {
                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
                layer.setTransform(source.fit, at: bodyStart)
                if let crop = source.crop { layer.setCropRectangle(crop, at: bodyStart) }
                if fade(i - 1) > .zero {
                    layer.setOpacityRamp(
                        fromStartOpacity: 0, toEndOpacity: 1,
                        timeRange: CMTimeRange(start: bodyStart, duration: fade(i - 1)))
                }
                if fade(i) > .zero {
                    layer.setOpacityRamp(
                        fromStartOpacity: 1, toEndOpacity: 0,
                        timeRange: CMTimeRange(start: bodyEnd - fade(i), duration: fade(i)))
                }
                if i == 0, edgeIn > .zero {
                    layer.setOpacityRamp(
                        fromStartOpacity: 0, toEndOpacity: 1,
                        timeRange: CMTimeRange(start: bodyStart, duration: edgeIn))
                }
                if i == count - 1, edgeOut > .zero {
                    layer.setOpacityRamp(
                        fromStartOpacity: 1, toEndOpacity: 0,
                        timeRange: CMTimeRange(start: bodyEnd - edgeOut, duration: edgeOut))
                }
                let instruction = AVMutableVideoCompositionInstruction()
                instruction.timeRange = CMTimeRange(start: bodyStart, end: bodyEnd)
                instruction.layerInstructions = [layer]
                instructions.append(instruction)
            }

            if overlap(i) > .zero {
                let next = sources[i + 1]
                let range = CMTimeRange(start: bodyEnd, duration: overlap(i))
                let outgoing = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
                let incoming = AVMutableVideoCompositionLayerInstruction(
                    assetTrack: videoTracks[(i + 1) % 2])
                if let crop = source.crop { outgoing.setCropRectangle(crop, at: range.start) }
                if let crop = next.crop { incoming.setCropRectangle(crop, at: range.start) }
                if segments[i].cut.transition == .slide {
                    outgoing.setTransformRamp(
                        fromStart: source.fit,
                        toEnd: source.fit.concatenating(
                            CGAffineTransform(translationX: -width, y: 0)),
                        timeRange: range)
                    incoming.setTransformRamp(
                        fromStart: next.fit.concatenating(
                            CGAffineTransform(translationX: width, y: 0)),
                        toEnd: next.fit, timeRange: range)
                } else {
                    outgoing.setTransform(source.fit, at: range.start)
                    outgoing.setOpacityRamp(
                        fromStartOpacity: 1, toEndOpacity: 0, timeRange: range)
                    incoming.setTransform(next.fit, at: range.start)
                }
                let instruction = AVMutableVideoCompositionInstruction()
                instruction.timeRange = range
                instruction.layerInstructions = [outgoing, incoming]  // first is on top
                instructions.append(instruction)
            }
        }

        // 5. Set each clip's volume, and fade its sound along with the picture. Every clip
        //    states its own volume, because the one before it on the same track may have
        //    left the track silent.
        let parameters = audioTracks.map { AVMutableAudioMixInputParameters(track: $0) }
        var needsMix = false
        for (i, source) in sources.enumerated() {
            let track = parameters[i % 2]
            let volume = Float(segments[i].volume)
            let fadeIn = i == 0 ? edgeIn : overlap(i - 1) + fade(i - 1)
            let fadeOut = i == count - 1 ? edgeOut : overlap(i) + fade(i)
            let end = starts[i] + source.range.duration
            if fadeIn > .zero {
                track.setVolumeRamp(
                    fromStartVolume: 0, toEndVolume: volume,
                    timeRange: CMTimeRange(start: starts[i], duration: fadeIn))
            }
            // A level "ramp" holds the volume steady. Separate setVolume points would
            // glide from one clip's volume to the next one's.
            let steady = CMTimeRange(start: starts[i] + fadeIn, end: end - fadeOut)
            if steady.duration > .zero {
                track.setVolumeRamp(
                    fromStartVolume: volume, toEndVolume: volume, timeRange: steady)
            }
            if fadeOut > .zero {
                track.setVolumeRamp(
                    fromStartVolume: volume, toEndVolume: 0,
                    timeRange: CMTimeRange(start: end - fadeOut, duration: fadeOut))
            }
            if volume != 1 || fadeIn > .zero || fadeOut > .zero { needsMix = true }
        }
        var mixInputs = zip(audioTracks, parameters).filter { !$0.0.segments.isEmpty }.map(\.1)

        // 6. Music runs under the whole video: repeated if it is shorter, faded out at
        //    the end so it never stops dead.
        if let musicURL = look.music {
            let asset = AVURLAsset(url: musicURL)
            let name = musicURL.lastPathComponent
            guard let source = try await asset.loadTracks(withMediaType: .audio).first else {
                throw JoinError(text: "\(name) has no sound in it")
            }
            let full = try await source.load(.timeRange)
            guard full.duration >= seconds(0.5) else {
                throw JoinError(text: "\(name) is too short to use as music")
            }
            guard
                let track = composition.addMutableTrack(
                    withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw JoinError(text: "could not add the music") }
            var at = CMTime.zero
            while at < total {
                let piece = CMTimeMinimum(full.duration, total - at)
                try track.insertTimeRange(
                    CMTimeRange(start: full.start, duration: piece), of: source, at: at)
                at = at + piece
            }
            let volume = Float(look.musicVolume)
            let music = AVMutableAudioMixInputParameters(track: track)
            if edgeIn > .zero {
                music.setVolumeRamp(
                    fromStartVolume: 0, toEndVolume: volume,
                    timeRange: CMTimeRange(start: .zero, duration: edgeIn))
            } else {
                music.setVolume(volume, at: .zero)
            }
            let tail = CMTimeMinimum(seconds(2), half(total))
            music.setVolumeRamp(
                fromStartVolume: volume, toEndVolume: 0,
                timeRange: CMTimeRange(start: total - tail, duration: tail))
            mixInputs.append(music)
            needsMix = true
        }

        // Clips take turns on two sound tracks. Without a mix the saved file keeps both, and
        // many apps and websites play only the first one, so every other clip goes silent.
        var audioMix: AVMutableAudioMix?
        if needsMix || mixInputs.count > 1, !mixInputs.isEmpty {
            let mix = AVMutableAudioMix()
            mix.inputParameters = mixInputs
            audioMix = mix
        }
        for track in videoTracks + audioTracks where track.segments.isEmpty {
            composition.removeTrack(track)
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.instructions = instructions
        videoComposition.renderSize = renderSize
        let rate = sources.map(\.frameRate).max() ?? 30
        let fps = Int32(min(60, max(24, rate.rounded())))
        videoComposition.frameDuration = CMTime(value: 1, timescale: fps)
        return (composition, videoComposition, audioMix)
    }

    // MARK: Projects

    /// Everything needed to rebuild the window as it is now. Clips are stored as file
    /// paths; the videos themselves are not copied.
    var project: Project {
        var items = clips.map { clip in
            Project.Item(
                path: clip.url.path, trimStart: clip.trimStart, trimEnd: clip.trimEnd,
                volume: clip.volume == 1 ? nil : clip.volume,
                transition: clip.cut?.transition.key, transitionLength: clip.cut?.length)
        }
        for gone in missing { items.insert(gone.item, at: min(gone.index, items.count)) }
        return Project(
            clips: items,
            transition: transition.key, transitionLength: transitionLength,
            outputSize: outputSize.key, fillFrame: fillFrame, fadeEdges: fadeEdges,
            keepClipSound: keepClipSound, music: music?.path ?? missingMusic,
            musicVolume: musicVolume)
    }

    private static var autosaveURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Veexy/last-session.json")
    }

    private func write(_ project: Project, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(project).write(to: url, options: .atomic)
    }

    func autosave() {
        guard autosaves, !restoring, let url = Self.autosaveURL else { return }
        try? write(project, to: url)
    }

    func save(to url: URL) {
        do {
            try write(project, to: url)
            say("Saved project \(url.lastPathComponent).")
        } catch {
            say("Could not save the project: \(error.localizedDescription)", error: true)
        }
    }

    func open(_ url: URL) async {
        guard !isExporting else { return }
        do {
            let project = try JSONDecoder().decode(Project.self, from: Data(contentsOf: url))
            let missing = await apply(project)
            if missing.isEmpty {
                say("Opened \(url.lastPathComponent).")
            } else {
                say("Opened, but could not find: \(missing.joined(separator: ", "))", error: true)
            }
        } catch {
            say("Could not open that project: \(error.localizedDescription)", error: true)
        }
    }

    /// Brings back whatever was in the window when the app was last used.
    func restoreLastSession() async {
        guard let url = Self.autosaveURL, let data = try? Data(contentsOf: url),
            let project = try? JSONDecoder().decode(Project.self, from: data),
            !project.clips.isEmpty
        else { return }
        let missing = await apply(project)
        settled = snapshot  // nothing to undo yet
        undoStack = []
        if missing.isEmpty {
            say("Picked up where you left off. File > New Project starts fresh.")
        } else {
            say(
                "Picked up where you left off, but could not find: "
                    + missing.joined(separator: ", "), error: true)
        }
    }

    func reset() {
        guard !isExporting else { return }
        clips = []
        missing = []
        music = nil
        missingMusic = nil
        transition = .none
        transitionLength = 1
        outputSize = .matchFirst
        fillFrame = false
        fadeEdges = false
        keepClipSound = true
        musicVolume = 0.8
        lastOutput = nil
        say("Add videos, drag them into order, then click Join.")
    }

    /// Returns the names of files that could no longer be found.
    private func apply(_ project: Project) async -> [String] {
        restoring = true
        defer {
            restoring = false
            autosave()
        }
        var missing: [String] = []
        var gone: [MissingClip] = []
        var loaded: [Clip] = []
        for (index, item) in project.clips.enumerated() {
            let url = URL(fileURLWithPath: item.path)
            guard var clip = await Self.loadClip(url) else {
                missing.append(url.lastPathComponent)
                gone.append(MissingClip(index: index, item: item))
                continue
            }
            clip.trimStart = min(max(0, item.trimStart), max(0, clip.duration - 0.1))
            clip.trimEnd = min(clip.duration, max(item.trimEnd, clip.trimStart + 0.1))
            clip.volume = min(1, max(0, item.volume ?? 1))
            if let key = item.transition,
                let own = Transition.allCases.first(where: { $0.key == key })
            {
                clip.cut = Cut(
                    transition: own, length: item.transitionLength ?? project.transitionLength)
            }
            loaded.append(clip)
        }
        transition = Transition.allCases.first { $0.key == project.transition } ?? .none
        transitionLength = project.transitionLength
        outputSize = OutputSize.allCases.first { $0.key == project.outputSize } ?? .matchFirst
        fillFrame = project.fillFrame
        fadeEdges = project.fadeEdges
        keepClipSound = project.keepClipSound
        musicVolume = min(1, max(0, project.musicVolume))
        music = nil
        missingMusic = nil
        if let path = project.music {
            if FileManager.default.fileExists(atPath: path) {
                music = URL(fileURLWithPath: path)
            } else {
                missing.append(URL(fileURLWithPath: path).lastPathComponent)
                missingMusic = path
            }
        }
        self.missing = gone
        clips = loaded
        return missing
    }

    static func format(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// Minutes, seconds and tenths, for trimming.
    static func formatPrecise(_ seconds: Double) -> String {
        let tenths = Int((max(0, seconds) * 10).rounded())
        return String(format: "%d:%02d.%d", tenths / 600, (tenths / 10) % 60, tenths % 10)
    }
}

// MARK: Trim window

struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {}
}

/// The trim window's player, with its position for the timer.
@MainActor
final class TrimPlayer: ObservableObject {
    let player: AVPlayer
    @Published var time = 0.0
    @Published var isPlaying = false
    private var observer: Any?

    init(url: URL) {
        player = AVPlayer(url: url)
        observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 20), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                if time.seconds.isFinite { self.time = time.seconds }
                self.isPlaying = self.player.rate != 0
            }
        }
    }

    deinit {
        if let observer { player.removeTimeObserver(observer) }
    }
}

struct TrimSheet: View {
    let clip: Clip
    let onDone: (Double, Double, Double) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var start: Double
    @State private var end: Double
    @State private var volume: Double
    @StateObject private var clock: TrimPlayer
    @State private var paused = false
    private var player: AVPlayer { clock.player }

    private let minimum = 0.1

    init(clip: Clip, onDone: @escaping (Double, Double, Double) -> Void) {
        self.clip = clip
        self.onDone = onDone
        _start = State(initialValue: clip.trimStart)
        _end = State(initialValue: clip.trimEnd)
        _volume = State(initialValue: clip.volume)
        _clock = StateObject(wrappedValue: TrimPlayer(url: clip.url))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Trim \(clip.url.lastPathComponent)")
                .font(.headline).lineLimit(1).truncationMode(.middle)
            PlayerView(player: player)
                .frame(width: 600, height: 338)
                .clipShape(RoundedRectangle(cornerRadius: 6))

            timer

            row("Start", value: $start) {
                start = max(0, min(playhead, end - minimum))
            }
            row("End", value: $end) {
                end = min(clip.duration, max(playhead, start + minimum))
            }
            HStack {
                Text("Sound").frame(width: 46, alignment: .leading)
                Image(systemName: volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                Slider(value: $volume, in: 0...1).frame(width: 180)
                Text("\(Int((volume * 100).rounded()))%")
                    .font(.body.monospacedDigit())
                Spacer()
            }
            .help("How loud this clip is in the joined video")

            HStack {
                Text(
                    "Keeps \(Joiner.formatPrecise(end - start)) of "
                        + Joiner.formatPrecise(clip.duration)
                )
                .foregroundStyle(.secondary)
                Spacer()
                Button(clock.isPlaying ? "Pause" : paused ? "Resume" : "Play selection") {
                    if clock.isPlaying {
                        player.pause()
                        paused = true
                    } else if paused {
                        player.currentItem?.forwardPlaybackEndTime = time(end)
                        player.play()
                        paused = false
                    } else {
                        playSelection()
                    }
                }
                Button("Reset") {
                    start = 0
                    end = clip.duration
                    volume = 1
                }
                Button("Cancel") { dismiss() }
                Button("Done") {
                    onDone(start, end, volume)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .onChange(of: start) { value in
            if value > end - minimum { start = max(0, end - minimum) }
            seek(start)
        }
        .onChange(of: end) { value in
            if value < start + minimum { end = min(clip.duration, start + minimum) }
            seek(end)
        }
        .onChange(of: volume) { value in player.volume = Float(value) }
        .onAppear {
            player.volume = Float(volume)
            seek(start)
        }
        .onDisappear { player.pause() }
    }

    /// What is playing now: how far into the part being kept, and where that is in the file.
    private var timer: some View {
        let kept = max(end - start, minimum)
        let played = min(max(0, clock.time - start), kept)
        return VStack(spacing: 6) {
            HStack {
                Image(systemName: clock.isPlaying ? "play.fill" : "pause.fill")
                    .foregroundStyle(clock.isPlaying ? Color.accentColor : .secondary)
                    .frame(width: 18)
                Text("\(Joiner.formatPrecise(played)) / \(Joiner.formatPrecise(end - start))")
                    .font(.title3.monospacedDigit().bold())
                Text("of the part you keep").foregroundStyle(.secondary)
                Spacer()
                Text("\(Joiner.formatPrecise(clock.time)) in the original")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: played, total: kept)
        }
    }

    private func row(_ title: String, value: Binding<Double>, setToPlayhead: @escaping () -> Void)
        -> some View
    {
        HStack {
            Text(title).frame(width: 46, alignment: .leading)
            Slider(value: value, in: 0...max(clip.duration, minimum))
            Text(Joiner.formatPrecise(value.wrappedValue))
                .font(.body.monospacedDigit())
                .frame(width: 62, alignment: .trailing)
            Button("Set to playhead", action: setToPlayhead)
                .help("Use the moment currently showing in the player")
        }
    }

    private var playhead: Double {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? seconds : 0
    }

    private func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 600)
    }

    private func seek(_ seconds: Double) {
        player.pause()
        paused = false
        player.currentItem?.forwardPlaybackEndTime = .invalid
        player.seek(to: time(seconds), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func playSelection() {
        player.currentItem?.forwardPlaybackEndTime = time(end)
        player.seek(to: time(start), toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            player.play()
        }
    }
}

// MARK: Main window

/// The live preview picture, without the system's own playback controls.
struct PreviewPlayer: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {}
}

/// Play button and the "0:03 / 0:12" readout.
struct Transport: View {
    @ObservedObject var joiner: Joiner
    @ObservedObject var playhead: Playhead

    var body: some View {
        HStack(spacing: 12) {
            Button {
                joiner.togglePlay()
            } label: {
                Image(systemName: playhead.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Color.accentColor))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])
            .help("Play or pause (Space)")
            .disabled(joiner.clips.isEmpty || joiner.isExporting)

            Text("\(Joiner.formatPrecise(playhead.time))  /  \(Joiner.format(joiner.totalDuration))")
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer()
            if let index = currentClip {
                Text("Clip \(index + 1) of \(joiner.clips.count)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var currentClip: Int? {
        joiner.clipStarts.lastIndex { $0 <= playhead.time + 0.001 }
    }
}

/// Every clip drawn to scale along the joined video. Click or drag to move through it.
struct TimelineStrip: View {
    @ObservedObject var joiner: Joiner
    @ObservedObject var playhead: Playhead

    var body: some View {
        GeometryReader { geo in
            let total = max(joiner.totalDuration, 0.001)
            let starts = joiner.clipStarts
            let width = geo.size.width
            let height = geo.size.height
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.07))
                ForEach(Array(joiner.clips.enumerated()), id: \.element.id) { index, clip in
                    if index < starts.count {
                        let active =
                            playhead.time >= starts[index] - 0.001
                            && playhead.time < starts[index] + clip.length
                        segment(clip, number: index + 1, active: active)
                            .frame(
                                width: max(3, CGFloat(clip.length / total) * width - 2),
                                height: height
                            )
                            .offset(x: CGFloat(starts[index] / total) * width + 1)
                    }
                }
                if !joiner.clips.isEmpty {
                    Capsule()
                        .fill(Color.white)
                        .frame(width: 3, height: height + 10)
                        .shadow(color: .black.opacity(0.6), radius: 1.5)
                        .offset(x: CGFloat(min(playhead.time / total, 1)) * width - 1.5, y: -5)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { value in
                    guard !joiner.clips.isEmpty, !joiner.isExporting else { return }
                    joiner.seek(to: Double(value.location.x / width) * total)
                })
        }
        .frame(height: 60)
    }

    private func segment(_ clip: Clip, number: Int, active: Bool) -> some View {
        ZStack(alignment: .bottomLeading) {
            GeometryReader { geo in
                if let image = clip.thumbnail {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else {
                    Color.gray.opacity(0.4)
                }
            }
            LinearGradient(
                colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
            Text("\(number)")
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(active ? Color.accentColor : Color.white.opacity(0.25),
                    lineWidth: active ? 2.5 : 1)
        )
        .opacity(0.94)
    }
}

struct ContentView: View {
    /// Asked once, after the first saved video. The answer stays on this Mac unless they choose to write.
    @AppStorage("askedEasy") private var askedEasy = false
    /// The "Made with Veexy" ending: asked once after a saved video, and theirs to change in the options.
    @AppStorage(Signature.switchKey) private var madeWith = false
    @AppStorage(Signature.askedKey) private var askedMadeWith = false
    @State private var copiedCaption = false
    @ObservedObject var joiner = Joiner.shared
    @ObservedObject var updates = Updates.shared
    @State private var trimming: Clip?

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 330)
            Divider()
            stage
        }
        // Small enough for a 13-inch laptop screen with the Dock showing. The preview takes whatever is left.
        .frame(minWidth: 960, minHeight: 560)
        .sheet(item: $trimming) { clip in
            TrimSheet(clip: clip) { start, end, volume in
                joiner.edit(id: clip.id, start: start, end: end, volume: volume)
            }
        }
    }

    // MARK: Left side: the clips

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Clips").font(.title3.bold())
                if !joiner.clips.isEmpty {
                    Text("\(joiner.clips.count)")
                        .font(.caption.bold().monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
                Spacer()
                Menu {
                    Button("New Project") { joiner.reset() }
                    Button("Open Project…") { ProjectPanels.open() }
                    Button("Save Project…") { ProjectPanels.save() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Project")
                .disabled(joiner.isExporting)
                Button {
                    chooseVideos()
                } label: {
                    Label("Add videos…", systemImage: "plus")
                }
                .disabled(joiner.isExporting)
            }
            clipList
            if !joiner.missing.isEmpty {
                HStack {
                    Label(
                        "\(joiner.missing.count) missing",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(.orange)
                    Spacer()
                    Button("Forget") { joiner.missing = [] }
                        .disabled(joiner.isExporting)
                }
                .font(.callout)
                .help(
                    "Could not find: "
                        + joiner.missing.map { ($0.item.path as NSString).lastPathComponent }
                        .joined(separator: ", ")
                        + ". They come back if the files are there next time you open this.")
            }
            if !joiner.clips.isEmpty {
                Text("Drag a clip to reorder  ·  scissors to trim and set volume")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            if let version = updates.newer {
                HStack(spacing: 6) {
                    Text("Veexy \(version) is out.")
                    Button("Get it") { NSWorkspace.shared.open(Reach.download) }
                        .buttonStyle(.link)
                        .help("Opens veexy.app and downloads the new version. It is free")
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            HStack(spacing: 6) {
                Button("Send feedback") { Reach.feedback() }
                    .buttonStyle(.link)
                    .help("Tell us what went wrong, or what you would like Veexy to do")
                Text("·").foregroundStyle(.secondary)
                Button("Buy us a coffee") {
                    Counts.send(.coffee)
                    NSWorkspace.shared.open(Reach.coffee)
                }
                    .buttonStyle(.link)
                    .help("Veexy is free. If it saved you time, you can chip in")
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(16)
        .background(Color.primary.opacity(0.035).ignoresSafeArea())
    }

    private var clipList: some View {
        ZStack {
            List {
                ForEach(Array(joiner.clips.enumerated()), id: \.element.id) { index, clip in
                    VStack(spacing: 5) {
                        HStack(spacing: 10) {
                            Text("\(index + 1)")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 18, alignment: .trailing)
                            Group {
                                if let image = clip.thumbnail {
                                    Image(nsImage: image).resizable().scaledToFit()
                                } else {
                                    Color.gray.opacity(0.3)
                                }
                            }
                            .frame(width: 64, height: 40)
                            .background(Color.black)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(clip.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                Text(detail(for: clip))
                                    .font(.caption)
                                    .lineLimit(1)
                                    .foregroundStyle(clip.isTrimmed ? Color.accentColor : .secondary)
                            }
                            Spacer(minLength: 4)
                            Button {
                                joiner.player.pause()
                                trimming = clip
                            } label: {
                                Image(systemName: "scissors")
                                    .foregroundStyle(clip.isTrimmed ? Color.accentColor : .secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Trim this clip or change its volume")
                            .disabled(joiner.isExporting)
                            Button {
                                joiner.clips.removeAll { $0.id == clip.id }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help("Remove")
                            .disabled(joiner.isExporting)
                        }
                        .padding(.vertical, 7)
                        .padding(.horizontal, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 9)
                                .fill(Color(nsColor: .controlBackgroundColor))
                                .shadow(color: .black.opacity(0.07), radius: 1.5, y: 1)
                        )
                        if index < joiner.clips.count - 1 { cutMenu(after: index, clip: clip) }
                    }
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 3, leading: 2, bottom: 3, trailing: 2))
                }
                .onMove { from, to in
                    if !joiner.isExporting { joiner.clips.move(fromOffsets: from, toOffset: to) }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)

            if joiner.clips.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "film.stack").font(.system(size: 30))
                    Text("Drop videos here").font(.headline)
                    VStack(alignment: .leading, spacing: 6) {
                        FirstStep(number: 1, text: "Add two or more videos")
                        FirstStep(number: 2, text: "Drag them into order")
                        FirstStep(number: 3, text: "Click Join videos to save one MP4")
                    }
                    Button("Try it with sample clips") {
                        Counts.send(.samples)
                        Task { await joiner.addSamples() }
                    }
                    .help("Adds three short made-up clips, so you can try Veexy straight away")
                }
                .padding(12)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(
                            Color.secondary.opacity(0.45),
                            style: StrokeStyle(lineWidth: 1.5, dash: [7, 6]))
                )
                .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !joiner.isExporting else { return false }
            Task { await joiner.add(urls) }
            return true
        }
    }

    /// Sits between two clips and changes just the cut between them.
    private func cutMenu(after index: Int, clip: Clip) -> some View {
        let cut = joiner.cut(after: index)
        let main = Cut(transition: joiner.transition, length: joiner.transitionLength)
        return Menu {
            Toggle(
                "Same as main setting (\(main.label))",
                isOn: Binding(
                    get: { clip.cut == nil },
                    set: { _ in joiner.setCut(nil, after: clip.id) }))
            Divider()
            ForEach(Transition.allCases) { kind in
                Toggle(
                    kind.shortName,
                    isOn: Binding(
                        get: { clip.cut?.transition == kind },
                        set: { _ in
                            joiner.setCut(
                                Cut(transition: kind, length: cut.length), after: clip.id)
                        }))
            }
            Divider()
            Menu("Length") {
                ForEach([0.5, 1, 1.5, 2], id: \.self) { length in
                    Toggle(
                        "\(length.formatted()) s",
                        isOn: Binding(
                            get: { cut.length == length },
                            set: { _ in
                                joiner.setCut(
                                    Cut(transition: cut.transition, length: length),
                                    after: clip.id)
                            }))
                }
            }
            .disabled(cut.transition == .none)
        } label: {
            HStack(spacing: 4) {
                Text(cut.label)
                Image(systemName: "chevron.down").imageScale(.small)
            }
            .font(.caption.weight(clip.cut == nil ? .regular : .semibold))
            .foregroundStyle(clip.cut == nil ? Color.secondary : Color.accentColor)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Change the transition between these two clips only")
        .disabled(joiner.isExporting)
    }

    // MARK: Right side: preview, timeline, settings

    private var stage: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 14).fill(Color.black)
                    .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                if joiner.clips.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "play.rectangle").font(.system(size: 44))
                        Text("Your joined video previews here")
                    }
                    .foregroundStyle(Color.white.opacity(0.45))
                } else {
                    PreviewPlayer(player: joiner.player)
                        .aspectRatio(joiner.previewAspect, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .padding(10)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onTapGesture { joiner.togglePlay() }

            Transport(joiner: joiner, playhead: joiner.playhead)
            TimelineStrip(joiner: joiner, playhead: joiner.playhead)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Text("Transition").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                        .frame(width: 72, alignment: .leading)
                    Picker("", selection: $joiner.transition) {
                        ForEach(Transition.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 180)
                    Picker("", selection: $joiner.transitionLength) {
                        Text("0.5 seconds").tag(0.5)
                        Text("1 second").tag(1.0)
                        Text("1.5 seconds").tag(1.5)
                        Text("2 seconds").tag(2.0)
                    }
                    .labelsHidden()
                    .frame(width: 120)
                    .disabled(joiner.transition == .none)
                    .help("Used for every cut, except ones changed in the clip list")
                    Toggle("Fade in and out", isOn: $joiner.fadeEdges)
                        .help("Fade from black at the very start and to black at the very end")
                        .padding(.leading, 8)
                    Spacer()
                }
                HStack(spacing: 10) {
                    Text("Shape").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                        .frame(width: 72, alignment: .leading)
                    Picker("", selection: $joiner.outputSize) {
                        ForEach(OutputSize.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 230)
                    Picker("", selection: $joiner.fillFrame) {
                        Text("Fit (black bars)").tag(false)
                        Text("Fill (crop edges)").tag(true)
                    }
                    .labelsHidden()
                    .frame(width: 150)
                    .help("What to do with clips whose shape differs from the video's")
                    Spacer()
                }
                HStack(spacing: 10) {
                    Text("Music").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                        .frame(width: 72, alignment: .leading)
                    if let music = joiner.music {
                        Image(systemName: "music.note").foregroundStyle(.secondary)
                        Text(music.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 200, alignment: .leading)
                        Button {
                            joiner.music = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Remove the music")
                        Image(systemName: "speaker.wave.2.fill").foregroundStyle(.secondary)
                        Slider(value: $joiner.musicVolume, in: 0...1)
                            .frame(width: 110)
                            .help("Music volume")
                    } else {
                        Button("Add music…") { chooseMusic() }
                            .help("Choose a song, or a video to use its sound")
                        Text("or drop a song or video here")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Toggle("Keep clip sound", isOn: $joiner.keepClipSound)
                        .help("Turn off to hear only the music")
                        .padding(.leading, 8)
                    Spacer()
                }
                .contentShape(Rectangle())
                .dropDestination(for: URL.self) { urls, _ in
                    guard !joiner.isExporting, let url = urls.first else { return false }
                    Task { await joiner.setMusic(url) }
                    return true
                }
                HStack(spacing: 10) {
                    Text("Ending").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                        .frame(width: 72, alignment: .leading)
                    Toggle("End with a short “Made with Veexy” card", isOn: $madeWith)
                        .help("Adds a one-second card after your last clip, in the saved video only. Off unless you tick it")
                    Spacer()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
            .disabled(joiner.isExporting)

            if joiner.isExporting {
                ProgressView(value: joiner.progress)
            }

            if joiner.lastOutput != nil, !joiner.isExporting, !askedEasy {
                HStack(spacing: 10) {
                    Text("You saved a video. Was that easy?").font(.callout)
                    Button("Yes") {
                        askedEasy = true
                        Counts.send(.easyYes)
                    }
                    Button("Not really") {
                        askedEasy = true
                        Counts.send(.easyNo)
                        Reach.feedback(subject: "Veexy was not easy the first time")
                    }
                    .help("Opens an email to us, so you can say what got in the way")
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.10)))
            }

            if joiner.lastOutput != nil, !joiner.isExporting, askedEasy, !askedMadeWith, !madeWith {
                HStack(spacing: 10) {
                    Text("Add a short “Made with Veexy” ending to your videos? It is how other people find us.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Add it") {
                        madeWith = true
                        askedMadeWith = true
                        Counts.send(.endingYes)
                    }
                    .help("Your next saved videos end with a one-second card. Untick Ending to stop")
                    Button("No thanks") {
                        askedMadeWith = true
                        Counts.send(.endingNo)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.10)))
            }

            HStack {
                Text(joiner.message)
                    .font(.callout)
                    .foregroundStyle(joiner.isError ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if joiner.isExporting {
                    Button("Cancel") { joiner.cancel() }
                } else {
                    if let output = joiner.lastOutput {
                        Button(copiedCaption ? "Copied" : "Copy caption") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(Signature.caption, forType: .string)
                            copiedCaption = true
                        }
                        .help("Copies “\(Signature.caption)” to paste into your post")
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([output])
                        }
                    }
                    Button {
                        chooseOutput()
                    } label: {
                        Label("Join videos", systemImage: "film.stack")
                            .frame(minWidth: 110)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .disabled(joiner.clips.isEmpty)
                }
            }
        }
        .padding(16)
    }

    private func detail(for clip: Clip) -> String {
        let shape = "\(Int(clip.size.width)) × \(Int(clip.size.height))"
        var parts = [
            clip.isTrimmed && clip.volume == 1
                ? "\(Joiner.format(clip.length)) of \(Joiner.format(clip.duration))"
                : Joiner.format(clip.length)
        ]
        if clip.volume < 1 {
            parts.append(clip.volume == 0 ? "muted" : "\(Int((clip.volume * 100).rounded()))% sound")
        }
        // There is only room for the shape when there is nothing more important to say.
        if parts.count == 1, !clip.isTrimmed { parts.append(shape) }
        return parts.joined(separator: " · ")
    }

    private func chooseVideos() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .video]
        panel.prompt = "Add"
        if panel.runModal() == .OK {
            let urls = panel.urls
            Task { await joiner.add(urls) }
        }
    }

    private func chooseMusic() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .movie, .video, .mpeg4Movie, .mpeg4Audio]
        panel.message = "Choose a song, or a video (such as an MP4) to use its sound."
        // Start where the clips are, rather than wherever a dialog was last used.
        panel.directoryURL = joiner.clips.last?.url.deletingLastPathComponent()
        panel.prompt = "Use as music"
        if panel.runModal() == .OK, let url = panel.url {
            Task { await joiner.setMusic(url) }
        }
    }

    private func chooseOutput() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = "joined.mp4"
        panel.directoryURL = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)
            .first
        if panel.runModal() == .OK, let url = panel.url {
            Task { await joiner.join(to: url) }
        }
    }
}

/// The open and save dialogs for project files.
@MainActor
enum ProjectPanels {
    static let fileExtension = "veexy"
    private static var type: UTType { UTType(filenameExtension: fileExtension) ?? .json }

    static func open() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [type, .json]
        if panel.runModal() == .OK, let url = panel.url {
            Task { await Joiner.shared.open(url) }
        }
    }

    static func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = "My video.\(fileExtension)"
        if panel.runModal() == .OK, let url = panel.url { Joiner.shared.save(to: url) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard Joiner.shared.isExporting else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Veexy is still joining your videos."
        alert.informativeText = "If you quit now, the joined video will not be saved."
        alert.addButton(withTitle: "Keep joining")
        alert.addButton(withTitle: "Quit anyway")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) { Joiner.shared.autosave() }

    /// A Veexy left open for days still asks about updates once a day, when someone comes back to it.
    func applicationDidBecomeActive(_ notification: Notification) {
        let testing = CommandLine.arguments.contains { $0.hasPrefix("--selftest") || $0 == "--snapshot" }
        if !testing {
            Updates.shared.checkIfDue()
            Self.fitWindows()
        }
    }

    /// Pulls a window that is bigger than the screen, or partly off it, back inside. A size remembered
    /// from a larger screen would otherwise leave the Join button below the bottom edge.
    @MainActor
    static func fitWindows() {
        for window in NSApp.windows where window.isVisible && window.styleMask.contains(.resizable) {
            guard let room = (window.screen ?? NSScreen.main)?.visibleFrame else { continue }
            let frame = fitted(window.frame, in: room)
            if frame != window.frame { window.setFrame(frame, display: true, animate: false) }
        }
    }

    static func fitted(_ frame: CGRect, in room: CGRect) -> CGRect {
        var fit = frame
        fit.size.width = min(frame.width, room.width)
        fit.size.height = min(frame.height, room.height)
        fit.origin.x = min(max(frame.minX, room.minX), room.maxX - fit.width)
        fit.origin.y = min(max(frame.minY, room.minY), room.maxY - fit.height)
        return fit
    }

    // Self-test: `--selftest <transition> <seconds> <trim start,end of clip 1 or -> <result file>
    // <output.mp4> <input>...` joins without the window and quits.
    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        let testing = args.contains { $0.hasPrefix("--selftest") || $0 == "--snapshot" }
        Task { @MainActor in
            if testing {
                Joiner.shared.autosaves = false  // tests must not touch the user's session
            } else {
                await Joiner.shared.restoreLastSession()
                Updates.shared.checkIfDue()
                try? await Task.sleep(nanoseconds: 300_000_000)
                Self.fitWindows()
            }
        }
        // Update test: `--selftest-update <result file>` asks the address in VEEXY_UPDATE_URL once.
        if let i = args.firstIndex(of: "--selftest-update"), args.count > i + 1 {
            let result = args[i + 1]
            Task { @MainActor in
                let line: String
                switch await Updates.shared.check(remember: false) {
                case .newer(let version): line = "OK: newer \(version)"
                case .upToDate: line = "OK: up to date"
                case .unreachable: line = "FAIL: no answer"
                }
                try? (line + "\n").write(toFile: result, atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
            return
        }
        // Samples test: `--selftest-samples <result file> <output.mp4>` makes the sample clips and joins them.
        if let i = args.firstIndex(of: "--selftest-samples"), args.count > i + 2 {
            Task { @MainActor in
                let joiner = Joiner.shared
                joiner.autosaves = false
                await joiner.addSamples()
                await joiner.join(to: URL(fileURLWithPath: args[i + 2]))
                await Counts.flush()
                let line =
                    "\(joiner.isError ? "ERROR" : "OK"): \(joiner.clips.count) clips. \(joiner.message) "
                    + "[expected \(joiner.totalDuration)s] \(joiner.lastErrorDetail)\n"
                try? line.write(toFile: args[i + 1], atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
            return
        }
        // Project test: `--selftest-project <project> <result file> <output.mp4>`.
        if let i = args.firstIndex(of: "--selftest-project"), args.count > i + 3 {
            Task { @MainActor in
                let joiner = Joiner.shared
                joiner.autosaves = false
                await joiner.open(URL(fileURLWithPath: args[i + 1]))
                let opened = joiner.message
                // Saved again straight away, so tests can check that nothing is lost.
                joiner.save(to: URL(fileURLWithPath: args[i + 2] + ".veexy"))
                await joiner.join(to: URL(fileURLWithPath: args[i + 3]))
                let line =
                    "\(joiner.isError ? "ERROR" : "OK"): \(opened) \(joiner.message) "
                    + "[expected \(joiner.totalDuration)s] \(joiner.lastErrorDetail)\n"
                try? line.write(toFile: args[i + 2], atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
            return
        }
        // Music test: `--selftest-music <result file> <music>`.
        if let i = args.firstIndex(of: "--selftest-music"), args.count > i + 2 {
            Task { @MainActor in
                let joiner = Joiner.shared
                await joiner.setMusic(URL(fileURLWithPath: args[i + 2]))
                try? "\(joiner.music?.lastPathComponent ?? "none"): \(joiner.message)"
                    .write(toFile: args[i + 1], atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
            return
        }
        // Undo test: `--selftest-undo <result file> <input>...`.
        if let i = args.firstIndex(of: "--selftest-undo"), args.count > i + 2 {
            let inputs = args[(i + 2)...].map { URL(fileURLWithPath: $0) }
            Task { @MainActor in
                let joiner = Joiner.shared
                func settle() async { try? await Task.sleep(nanoseconds: 600_000_000) }
                var states: [String] = []
                @MainActor func note() {
                    states.append(
                        "\(joiner.clips.count) \(joiner.transition.key) "
                            + "\(joiner.clips.first?.cut?.transition.key ?? "main")")
                }
                await joiner.add(inputs)
                await settle()
                joiner.transition = .crossfade
                await settle()
                joiner.setCut(Cut(transition: .slide, length: 1), after: joiner.clips[0].id)
                await settle()
                joiner.reset()
                note()
                for _ in 0..<5 { joiner.undo(); await settle(); note() }
                for _ in 0..<5 { joiner.redo(); await settle(); note() }
                try? states.joined(separator: "\n")
                    .write(toFile: args[i + 1], atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
            return
        }
        // Layout check: `-NSTreatUnknownArgumentsAsOpen NO --snapshot <png> <input>...` loads
        // clips, or one .veexy project, and saves a picture of the window. Without the first
        // option macOS opens the inputs as documents and shows no window.
        if let i = args.firstIndex(of: "--snapshot"), args.count > i + 1 {
            let inputs = args[(i + 2)...].map { URL(fileURLWithPath: $0) }
            Task { @MainActor in
                if let project = inputs.first, project.pathExtension == "veexy" {
                    await Joiner.shared.open(project)
                } else {
                    Joiner.shared.transition = .crossfade
                    await Joiner.shared.add(inputs)
                }
                // VEEXY_WINDOW=960x560 asks for a window whose inside is that size, to check small screens.
                if let asked = ProcessInfo.processInfo.environment["VEEXY_WINDOW"]?.split(separator: "x"),
                    asked.count == 2, let w = Double(asked[0]), let h = Double(asked[1])
                {
                    NSApp.windows.forEach { $0.setContentSize(NSSize(width: w, height: h)) }
                }
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                Joiner.shared.seek(to: 2.6)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let biggest = NSApp.windows.max {
                    $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
                }
                if let view = biggest?.contentView,
                    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
                {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: args[i + 1]))
                }
                let item = Joiner.shared.player.currentItem
                let state =
                    "windows=\(NSApp.windows.map { "\(Int($0.frame.width))x\(Int($0.frame.height)) visible=\($0.isVisible)" }) ready=\(item?.status == .readyToPlay) size=\(String(describing: item?.presentationSize)) "
                    + "at=\(Joiner.shared.player.currentTime().seconds) error=\(String(describing: item?.error))\n"
                try? state.write(toFile: args[i + 1] + ".txt", atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
            return
        }
        guard let i = args.firstIndex(of: "--selftest"), args.count > i + 6 else { return }
        let resultPath = args[i + 4]
        let output = URL(fileURLWithPath: args[i + 5])
        let inputs = args[(i + 6)...].map { URL(fileURLWithPath: $0) }
        Task { @MainActor in
            let joiner = Joiner.shared
            joiner.transition =
                Transition.allCases.first { "\($0)" == args[i + 1] } ?? .none
            joiner.transitionLength = Double(args[i + 2]) ?? 1
            await joiner.add(inputs)
            let trim = args[i + 3].split(separator: ",").compactMap { Double($0) }
            if trim.count == 2, let first = joiner.clips.first {
                joiner.edit(id: first.id, start: trim[0], end: trim[1], volume: 1)
            }
            await joiner.join(to: output)
            let line =
                "\(joiner.isError ? "ERROR" : "OK"): \(joiner.message) "
                + "[expected \(joiner.totalDuration)s] \(joiner.lastErrorDetail)\n"
            try? line.write(toFile: resultPath, atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }
}

@main
struct VeexyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        Window("Veexy", id: "main") {
            ContentView()
        }
        .commands {
            CommandGroup(after: .appInfo) { UpdateCommands() }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { Joiner.shared.undo() }
                    .keyboardShortcut("z")
                Button("Redo") { Joiner.shared.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .newItem) {
                Button("New Project") { Joiner.shared.reset() }
                    .keyboardShortcut("n")
                Button("Open Project…") { ProjectPanels.open() }
                    .keyboardShortcut("o")
                Button("Save Project…") { ProjectPanels.save() }
                    .keyboardShortcut("s")
            }
            CommandGroup(replacing: .help) {
                Button("Send Feedback…") { Reach.feedback() }
                Button("Report a Problem on GitHub") { NSWorkspace.shared.open(Reach.issues) }
                Divider()
                Button("Veexy Website") { NSWorkspace.shared.open(Reach.site) }
                Button("Buy Us a Coffee") {
                    Counts.send(.coffee)
                    NSWorkspace.shared.open(Reach.coffee)
                }
            }
        }
    }
}

/// Once a day Veexy asks veexy.app whether there is a newer version, and says so if there is.
///
/// The question carries the Veexy version, the macOS version and four yes/no marks: whether this is
/// the first question today, this week, this month, and ever. Those marks let us count how many Macs
/// use Veexy without giving any Mac a name or number. Nothing about the videos is sent, and the
/// "Check for Updates Automatically" item in the Veexy menu turns the question off.
@MainActor
final class Updates: ObservableObject {
    static let shared = Updates()
    static let switchKey = "checkForUpdates"
    private static let lastKey = "lastUpdateCheck"

    /// The newer version, once one has been found.
    @Published var newer: String?
    private var asking = false

    enum Answer: Equatable { case upToDate, newer(String), unreachable }

    static var isOn: Bool { UserDefaults.standard.object(forKey: switchKey) as? Bool ?? true }

    static var current: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    private static var address: URL {
        if let other = ProcessInfo.processInfo.environment["VEEXY_UPDATE_URL"], let url = URL(string: other) {
            return url  // tests ask a stand-in on this Mac
        }
        return URL(string: "https://veexy.app/api/version")!
    }

    /// Days, weeks and months are counted in UTC so every Mac agrees with the server on where they start.
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// True when `a` is a later version than `b`: 1.10 is later than 1.9.
    static func isLater(_ a: String, than b: String) -> Bool {
        let left = a.split(separator: ".").map { Int($0) ?? 0 }
        let right = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(left.count, right.count) {
            let l = i < left.count ? left[i] : 0
            let r = i < right.count ? right[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    /// The address to ask, with the marks worked out from when this Mac last asked.
    static func question(last: Date?, now: Date = Date()) -> URL {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        func first(_ unit: Calendar.Component) -> String {
            guard let last else { return "1" }
            return calendar.isDate(last, equalTo: now, toGranularity: unit) ? "0" : "1"
        }
        var parts = URLComponents(url: address, resolvingAgainstBaseURL: false)!
        parts.queryItems = [
            URLQueryItem(name: "v", value: current),
            URLQueryItem(name: "os", value: "\(system.majorVersion).\(system.minorVersion)"),
            URLQueryItem(name: "d", value: first(.day)),
            URLQueryItem(name: "w", value: first(.weekOfYear)),
            URLQueryItem(name: "m", value: first(.month)),
            URLQueryItem(name: "n", value: last == nil ? "1" : "0"),
        ]
        return parts.url!
    }

    /// Asks when the switch is on and nobody has asked yet today.
    func checkIfDue() {
        guard Self.isOn else { return }
        let last = UserDefaults.standard.object(forKey: Self.lastKey) as? Date
        if let last, Self.calendar.isDate(last, inSameDayAs: Date()) { return }
        // Opening Veexy asks from two places at once (launch, and the window coming forward).
        // Only the first may go out, or one Mac would be counted twice.
        guard !asking else { return }
        asking = true
        Task {
            await check()
            asking = false
        }
    }

    @discardableResult
    func check(remember: Bool = true) async -> Answer {
        // A test asks as a Mac that has never asked, and leaves this Mac's own date alone.
        let last = remember ? UserDefaults.standard.object(forKey: Self.lastKey) as? Date : nil
        var request = URLRequest(url: Self.question(last: last))
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .unreachable }
        if remember { UserDefaults.standard.set(Date(), forKey: Self.lastKey) }
        guard let latest = reply["latest"] as? String, Self.isLater(latest, than: Self.current) else {
            newer = nil
            return .upToDate
        }
        newer = latest
        return .newer(latest)
    }

    /// The menu's "Check for Updates…": asks now and says what came back.
    func checkAndTell() {
        Task {
            let alert = NSAlert()
            switch await check() {
            case .newer(let version):
                alert.messageText = "Veexy \(version) is available"
                alert.informativeText = "You have \(Self.current). The new one is free too."
                alert.addButton(withTitle: "Download")
                alert.addButton(withTitle: "Later")
                if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(Reach.download) }
            case .upToDate:
                alert.messageText = "You have the newest Veexy"
                alert.informativeText = "Veexy \(Self.current) is the latest version."
                alert.runModal()
            case .unreachable:
                alert.messageText = "Could not check for updates"
                alert.informativeText = "Veexy could not reach veexy.app. Check your internet connection and try again."
                alert.runModal()
            }
        }
    }
}

/// Anonymous counts: when someone does one of a few named things (saves a video, answers "Was that
/// easy?", chooses the ending, clicks the coffee link), Veexy tells veexy.app the name of the thing and
/// the Veexy version. No ID, nothing about the video, and the same menu switch as the update check
/// turns it off. The list of names is short and fixed; see `Counts.Event`.
@MainActor
enum Counts {
    enum Event: String {
        case save, firstSave = "first_save", easyYes = "easy_yes", easyNo = "easy_no"
        case endingYes = "ending_yes", endingNo = "ending_no", coffee, samples
    }

    private static var pending: [Task<Void, Never>] = []
    private static let firstSaveKey = "countedFirstSave"

    private static var testing: Bool {
        CommandLine.arguments.contains { $0.hasPrefix("--selftest") || $0 == "--snapshot" }
    }

    /// Where counts go. Tests name a stand-in on this Mac; without one a test sends nothing.
    private static var address: URL? {
        if let other = ProcessInfo.processInfo.environment["VEEXY_COUNT_URL"] { return URL(string: other) }
        return testing ? nil : URL(string: "https://veexy.app/api/version")
    }

    static func send(_ event: Event) {
        guard Updates.isOn || testing, let address,
            var parts = URLComponents(url: address, resolvingAgainstBaseURL: false)
        else { return }
        parts.queryItems = [
            URLQueryItem(name: "e", value: event.rawValue),
            URLQueryItem(name: "v", value: Updates.current),
        ]
        guard let url = parts.url else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        pending.append(Task { _ = try? await URLSession.shared.data(for: request) })
    }

    /// A saved video, and the very first one on this Mac.
    static func saved() {
        send(.save)
        guard !testing, !UserDefaults.standard.bool(forKey: firstSaveKey) else { return }
        UserDefaults.standard.set(true, forKey: firstSaveKey)
        send(.firstSave)
    }

    /// Waits for counts on their way, so a test can quit straight after.
    static func flush() async {
        let waiting = pending
        pending = []
        for task in waiting { await task.value }
    }
}

/// The two update items in the Veexy menu.
struct UpdateCommands: View {
    @AppStorage(Updates.switchKey) private var automatic = true

    var body: some View {
        Button("Check for Updates…") { Updates.shared.checkAndTell() }
        Toggle("Check for Updates and Send Anonymous Counts", isOn: $automatic)
    }
}

/// Where people can find and write to the makers of Veexy.
enum Reach {
    static let site = URL(string: "https://veexy.app")!
    /// A page on our own site that passes people on to the payment page, so that address can change without a new Veexy.
    static let coffee = URL(string: "https://veexy.app/coffee.html")!
    /// Passes people on to the newest download, so the file's address can change without a new Veexy.
    static let download = URL(string: "https://veexy.app/download?src=app")!
    static let issues = URL(string: "https://github.com/kw3ku/veexy/issues/new")!
    static let address = "hello@veexy.app"

    /// An email that already says which Veexy and which macOS, so nobody has to look them up.
    static var feedbackLink: URL { feedbackLink(subject: "Veexy feedback") }

    static func feedbackLink(subject: String) -> URL {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let system = ProcessInfo.processInfo.operatingSystemVersion
        var link = URLComponents()
        link.scheme = "mailto"
        link.path = address
        link.queryItems = [
            URLQueryItem(name: "subject", value: subject),
            URLQueryItem(
                name: "body",
                value: "\n\n\nVeexy \(version), macOS \(system.majorVersion)."
                    + "\(system.minorVersion).\(system.patchVersion)"),
        ]
        return link.url ?? site
    }

    static func feedback(subject: String = "Veexy feedback") {
        NSWorkspace.shared.open(feedbackLink(subject: subject))
    }
}

/// One numbered line of the short guide a new person sees before adding anything.
struct FirstStep: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            Text("\(number)")
                .font(.caption.bold())
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.secondary.opacity(0.18)))
            Text(text).font(.callout)
        }
    }
}

/// Three short made-up clips, so a new person can try Veexy before finding videos of their own.
/// They are drawn here, so nothing extra ships with the app, and kept in Application Support.
enum Samples {
    struct Look {
        let name: String
        let top: [CGFloat]
        let bottom: [CGFloat]
    }

    static let looks = [
        Look(name: "Sample 1", top: [0.99, 0.66, 0.30], bottom: [0.87, 0.31, 0.36]),
        Look(name: "Sample 2", top: [0.33, 0.67, 0.99], bottom: [0.22, 0.29, 0.70]),
        Look(name: "Sample 3", top: [0.40, 0.82, 0.58], bottom: [0.09, 0.45, 0.46]),
    ]
    static let width = 1280, height = 720, rate = 30, frames = 90

    static var folder: URL {
        // Tests name their own folder, so they never touch the real one.
        if let other = ProcessInfo.processInfo.environment["VEEXY_SAMPLES"] {
            return URL(fileURLWithPath: other, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Veexy/Samples", isDirectory: true)
    }

    /// The three clips, made the first time they are asked for.
    static func files() async throws -> [URL] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var made: [URL] = []
        for look in looks {
            let url = folder.appendingPathComponent(look.name + ".mp4")
            if !FileManager.default.fileExists(atPath: url.path) {
                try await write(to: url) { draw(look, at: $0, into: $1) }
            }
            made.append(url)
        }
        return made
    }

    /// Writes a short silent film, asking `draw` for each frame. Also used for the "Made with Veexy" ending.
    static func write(
        to url: URL, width: Int = Samples.width, height: Int = Samples.height, frames: Int = Samples.frames,
        draw: (Double, CVPixelBuffer) -> Void
    ) async throws {
        // Written beside the real name first, so a half-made clip is never picked up later.
        let part = url.deletingLastPathComponent().appendingPathComponent("making " + url.lastPathComponent)
        try? FileManager.default.removeItem(at: part)
        let writer = try AVAssetWriter(outputURL: part, fileType: .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            var waited = 0
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
                waited += 1
                if waited > 2000 { throw CocoaError(.fileWriteUnknown) }  // ten seconds with no progress
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let buffer else { throw CocoaError(.fileWriteUnknown) }
            draw(Double(frame) / Double(max(frames - 1, 1)), buffer)
            let time = CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(rate))
            guard adaptor.append(buffer, withPresentationTime: time) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(rate)))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        try FileManager.default.moveItem(at: part, to: url)
    }

    /// A soft two-colour background, a light disc that drifts across, and the clip's name.
    private static func draw(_ look: Look, at progress: Double, into buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let space = CGColorSpaceCreateDeviceRGB()
        guard
            let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        let w = CGFloat(width), h = CGFloat(height)
        let colors =
            [
                CGColor(red: look.top[0], green: look.top[1], blue: look.top[2], alpha: 1),
                CGColor(red: look.bottom[0], green: look.bottom[1], blue: look.bottom[2], alpha: 1),
            ] as CFArray
        if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
            context.drawLinearGradient(
                gradient, start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])
        }
        let x = w * (0.18 + 0.64 * CGFloat(progress))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
        context.fillEllipse(in: CGRect(x: x - 130, y: h * 0.5 - 130, width: 260, height: 260))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.30))
        context.fillEllipse(in: CGRect(x: x - 70, y: h * 0.5 - 70, width: 140, height: 140))

        let words = NSAttributedString(
            string: look.name,
            attributes: [
                .font: NSFont.systemFont(ofSize: 96, weight: .bold),
                .foregroundColor: NSColor.white,
            ])
        let line = CTLineCreateWithAttributedString(words)
        let box = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        context.textPosition = CGPoint(x: (w - box.width) / 2 - box.minX, y: h * 0.14)
        CTLineDraw(line, context)
    }
}

/// The short "Made with Veexy" card a person can choose to end their videos with.
/// It is off unless they say yes, and it is added only to the saved file.
enum Signature {
    static let switchKey = "madeWithVeexy"
    static let askedKey = "askedMadeWithVeexy"
    static let seconds = 1.5
    static let fade = 0.4
    static let caption = "Made with @VeexyApp, free for Mac: veexy.app"

    static var isOn: Bool {
        // Tests say what they want, and never read this Mac's own choice.
        if let forced = ProcessInfo.processInfo.environment["VEEXY_MADE_WITH"] { return forced == "1" }
        if CommandLine.arguments.contains(where: { $0.hasPrefix("--selftest") }) { return false }
        return UserDefaults.standard.bool(forKey: switchKey)
    }

    static var folder: URL {
        Samples.folder.deletingLastPathComponent().appendingPathComponent("Ending", isDirectory: true)
    }

    /// The card as a film in the video's own shape, made the first time that shape is asked for.
    static func clip(size: CGSize) async throws -> URL {
        let width = max(2, Int(size.width / 2) * 2), height = max(2, Int(size.height / 2) * 2)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Made with Veexy \(width)x\(height).mp4")
        if !FileManager.default.fileExists(atPath: url.path) {
            let icon = await MainActor.run {
                NSApp.applicationIconImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
            }
            try await Samples.write(
                to: url, width: width, height: height, frames: Int(seconds * Double(Samples.rate))
            ) { _, buffer in draw(icon: icon, width: width, height: height, into: buffer) }
        }
        return url
    }

    private static func draw(icon: CGImage?, width: Int, height: Int, into buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard
            let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        let w = CGFloat(width), h = CGFloat(height), unit = min(w, h)
        context.setFillColor(CGColor(red: 0.965, green: 0.941, blue: 0.902, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))

        let side = unit * 0.24
        if let icon {
            context.interpolationQuality = .high
            context.draw(icon, in: CGRect(x: (w - side) / 2, y: h * 0.5 + unit * 0.03, width: side, height: side))
        }
        func line(_ text: String, size: CGFloat, weight: NSFont.Weight, serif: Bool, grey: CGFloat, y: CGFloat) {
            var font = NSFont.systemFont(ofSize: size, weight: weight)
            if serif, let design = font.fontDescriptor.withDesign(.serif),
                let other = NSFont(descriptor: design, size: size)
            {
                font = other
            }
            let words = NSAttributedString(
                string: text,
                attributes: [.font: font, .foregroundColor: NSColor(white: grey, alpha: 1)])
            let made = CTLineCreateWithAttributedString(words)
            let box = CTLineGetBoundsWithOptions(made, .useOpticalBounds)
            context.textPosition = CGPoint(x: (w - box.width) / 2 - box.minX, y: y)
            CTLineDraw(made, context)
        }
        line("Made with Veexy", size: unit * 0.085, weight: .bold, serif: true, grey: 0.12, y: h * 0.5 - unit * 0.10)
        line("Free for Mac · veexy.app", size: unit * 0.042, weight: .medium, serif: false, grey: 0.40, y: h * 0.5 - unit * 0.19)
    }
}
