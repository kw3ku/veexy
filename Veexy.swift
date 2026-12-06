// Veexy: a small Mac app that joins several videos into one longer MP4,
// with optional trimming per clip and a transition between clips.
// Build with ./build.sh

import AVFoundation
import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct Clip: Identifiable {
    let id = UUID()
    let url: URL
    let duration: Double
    let size: CGSize  // as displayed, after rotation
    let fileSize: Int64
    let thumbnail: NSImage?
    var trimStart: Double = 0
    var trimEnd: Double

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

/// Everything about the join besides the clips themselves.
struct Look: Sendable {
    var transition = Transition.none
    var length = 1.0
    var fill = false
    var fadeEdges = false
    var keepClipSound = true
    var music: URL?
    var musicVolume = 0.8
}

/// A saved project: a small text file that points at the videos and records the choices.
struct Project: Codable {
    struct Item: Codable {
        var path: String
        var trimStart: Double
        var trimEnd: Double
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
    @Published var music: URL? { didSet { schedulePreview() } }
    @Published var musicVolume = 0.8 { didSet { schedulePreview() } }

    /// The window's contents are saved after every change and restored at launch.
    var autosaves = true
    private var restoring = false

    private var look: Look {
        Look(
            transition: transition, length: transitionLength, fill: fillFrame,
            fadeEdges: fadeEdges, keepClipSound: keepClipSound, music: music,
            musicVolume: musicVolume)
    }
    @Published var previewAspect: CGFloat = 16.0 / 9.0

    /// Plays the joined result live, before anything is exported.
    let player = AVPlayer()
    let playhead = Playhead()
    private var previewTask: Task<Void, Never>?
    private var timeObserver: Any?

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
            cursor += clips[i].length
            if transition.overlaps, i < clips.count - 1 {
                cursor -= min(transitionLength, clips[i].length / 2, clips[i + 1].length / 2)
            }
        }
        return starts
    }

    private func schedulePreview() {
        previewTask?.cancel()
        previewTask = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if Task.isCancelled { return }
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
        let segments = clips.map { Segment(url: $0.url, start: $0.trimStart, end: $0.trimEnd) }
        guard
            let (composition, videoComposition, audioMix) = try? await Self.build(
                segments: segments, renderSize: renderSize, look: look), !Task.isCancelled
        else { return }
        let item = AVPlayerItem(asset: composition)
        item.videoComposition = videoComposition
        item.audioMix = audioMix
        let position = min(playhead.time, max(0, totalDuration - 0.05))
        player.pause()
        player.replaceCurrentItem(with: item)
        previewAspect = renderSize.width / renderSize.height
        seek(to: position)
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
        var total = clips.reduce(0) { $0 + $1.length }
        if transition.overlaps, clips.count > 1 {
            for i in 0..<(clips.count - 1) {
                total -= min(transitionLength, clips[i].length / 2, clips[i + 1].length / 2)
            }
        }
        return total
    }

    private func say(_ text: String, error: Bool = false) {
        message = text
        isError = error
    }

    func setTrim(id: Clip.ID, start: Double, end: Double) {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
        clips[i].trimStart = max(0, start)
        clips[i].trimEnd = min(clips[i].duration, end)
    }

    // MARK: Adding clips

    func add(_ urls: [URL]) async {
        var failed: [String] = []
        for url in urls {
            if let clip = await Self.loadClip(url) {
                clips.append(clip)
            } else {
                failed.append(url.lastPathComponent)
            }
        }
        if failed.isEmpty {
            say("\(clips.count) video\(clips.count == 1 ? "" : "s") ready.")
        } else {
            say("Could not read: \(failed.joined(separator: ", "))", error: true)
        }
    }

    nonisolated private static func loadClip(_ url: URL) async -> Clip? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
            let duration = try? await asset.load(.duration),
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
            let segments = clips.map {
                Segment(url: $0.url, start: $0.trimStart, end: $0.trimEnd)
            }
            let (composition, videoComposition, audioMix) = try await Self.build(
                segments: segments, renderSize: renderSize, look: look)
            guard
                let session = AVAssetExportSession(
                    asset: composition, presetName: AVAssetExportPresetHighestQuality)
            else { throw JoinError(text: "this Mac cannot export these videos") }
            try? FileManager.default.removeItem(at: output)
            session.videoComposition = videoComposition
            session.audioMix = audioMix
            session.outputURL = output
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
                progress = 1
                lastOutput = output
                say(
                    "Saved \(output.lastPathComponent) "
                        + "(\(Self.format(totalDuration)), \(clips.count) videos).")
            case .cancelled:
                try? FileManager.default.removeItem(at: output)
                say("Cancelled.")
            default:
                try? FileManager.default.removeItem(at: output)
                throw session.error ?? JoinError(text: "export failed")
            }
        } catch {
            lastErrorDetail = String(describing: error as NSError)
            say("Could not join: \(error.localizedDescription)", error: true)
        }
    }

    var lastErrorDetail = ""

    func cancel() { session?.cancelExport() }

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
        let transition = look.transition
        let length = look.length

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
            let asked = seconds(transition == .fadeBlack ? length / 2 : length)
            for i in 0..<(count - 1) {
                let limit = CMTimeMinimum(
                    half(sources[i].range.duration), half(sources[i + 1].range.duration))
                boundary.append(transition == .none ? .zero : CMTimeMinimum(asked, limit))
            }
        }
        func overlap(_ i: Int) -> CMTime {
            transition.overlaps && i >= 0 && i < boundary.count ? boundary[i] : .zero
        }
        func fade(_ i: Int) -> CMTime {
            transition == .fadeBlack && i >= 0 && i < boundary.count ? boundary[i] : .zero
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
                if transition == .slide {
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

        // 5. Fade the clips' sound along with the picture.
        let parameters = audioTracks.map { AVMutableAudioMixInputParameters(track: $0) }
        var needsMix = false
        if transition != .none, count > 1 {
            for i in 0..<(count - 1) {
                let outRange: CMTimeRange
                let inRange: CMTimeRange
                if transition.overlaps {
                    outRange = CMTimeRange(start: starts[i + 1], duration: overlap(i))
                    inRange = outRange
                } else {
                    outRange = CMTimeRange(start: starts[i + 1] - fade(i), duration: fade(i))
                    inRange = CMTimeRange(start: starts[i + 1], duration: fade(i))
                }
                guard outRange.duration > .zero else { continue }
                parameters[i % 2].setVolumeRamp(
                    fromStartVolume: 1, toEndVolume: 0, timeRange: outRange)
                parameters[(i + 1) % 2].setVolumeRamp(
                    fromStartVolume: 0, toEndVolume: 1, timeRange: inRange)
                needsMix = true
            }
        }
        if edgeIn > .zero {
            parameters[0].setVolumeRamp(
                fromStartVolume: 0, toEndVolume: 1,
                timeRange: CMTimeRange(start: .zero, duration: edgeIn))
            needsMix = true
        }
        if edgeOut > .zero {
            parameters[(count - 1) % 2].setVolumeRamp(
                fromStartVolume: 1, toEndVolume: 0,
                timeRange: CMTimeRange(start: total - edgeOut, duration: edgeOut))
            needsMix = true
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

        var audioMix: AVMutableAudioMix?
        if needsMix, !mixInputs.isEmpty {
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
        Project(
            clips: clips.map {
                Project.Item(path: $0.url.path, trimStart: $0.trimStart, trimEnd: $0.trimEnd)
            },
            transition: transition.key, transitionLength: transitionLength,
            outputSize: outputSize.key, fillFrame: fillFrame, fadeEdges: fadeEdges,
            keepClipSound: keepClipSound, music: music?.path, musicVolume: musicVolume)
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

    private func autosave() {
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
        music = nil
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
        var loaded: [Clip] = []
        for item in project.clips {
            let url = URL(fileURLWithPath: item.path)
            guard var clip = await Self.loadClip(url) else {
                missing.append(url.lastPathComponent)
                continue
            }
            clip.trimStart = min(max(0, item.trimStart), max(0, clip.duration - 0.1))
            clip.trimEnd = min(clip.duration, max(item.trimEnd, clip.trimStart + 0.1))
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
        if let path = project.music {
            if FileManager.default.fileExists(atPath: path) {
                music = URL(fileURLWithPath: path)
            } else {
                missing.append(URL(fileURLWithPath: path).lastPathComponent)
            }
        }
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

struct TrimSheet: View {
    let clip: Clip
    let onDone: (Double, Double) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var start: Double
    @State private var end: Double
    @State private var player: AVPlayer

    private let minimum = 0.1

    init(clip: Clip, onDone: @escaping (Double, Double) -> Void) {
        self.clip = clip
        self.onDone = onDone
        _start = State(initialValue: clip.trimStart)
        _end = State(initialValue: clip.trimEnd)
        _player = State(initialValue: AVPlayer(url: clip.url))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Trim \(clip.url.lastPathComponent)")
                .font(.headline).lineLimit(1).truncationMode(.middle)
            PlayerView(player: player)
                .frame(width: 600, height: 338)
                .clipShape(RoundedRectangle(cornerRadius: 6))

            row("Start", value: $start) {
                start = max(0, min(playhead, end - minimum))
            }
            row("End", value: $end) {
                end = min(clip.duration, max(playhead, start + minimum))
            }

            HStack {
                Text(
                    "Keeps \(Joiner.formatPrecise(end - start)) of "
                        + Joiner.formatPrecise(clip.duration)
                )
                .foregroundStyle(.secondary)
                Spacer()
                Button("Play selection") { playSelection() }
                Button("Reset") {
                    start = 0
                    end = clip.duration
                }
                Button("Cancel") { dismiss() }
                Button("Done") {
                    onDone(start, end)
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
        .onAppear { seek(start) }
        .onDisappear { player.pause() }
    }

    private func row(_ title: String, value: Binding<Double>, setToPlayhead: @escaping () -> Void)
        -> some View
    {
        HStack {
            Text(title).frame(width: 36, alignment: .leading)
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
    @ObservedObject var joiner = Joiner.shared
    @State private var trimming: Clip?

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 330)
            Divider()
            stage
        }
        .frame(minWidth: 1040, minHeight: 730)
        .sheet(item: $trimming) { clip in
            TrimSheet(clip: clip) { start, end in
                joiner.setTrim(id: clip.id, start: start, end: end)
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
            if !joiner.clips.isEmpty {
                Text("Drag a clip to reorder  ·  scissors to trim")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .padding(16)
        .background(Color.primary.opacity(0.035).ignoresSafeArea())
    }

    private var clipList: some View {
        ZStack {
            List {
                ForEach(Array(joiner.clips.enumerated()), id: \.element.id) { index, clip in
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
                        .help("Trim this clip")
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
                VStack(spacing: 8) {
                    Image(systemName: "film.stack").font(.system(size: 30))
                    Text("Drop videos here").font(.headline)
                    Text("or click Add videos…").font(.caption)
                }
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
                    }
                    Toggle("Keep clip sound", isOn: $joiner.keepClipSound)
                        .help("Turn off to hear only the music")
                        .padding(.leading, 8)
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
        if clip.isTrimmed {
            return "\(Joiner.format(clip.length)) kept of \(Joiner.format(clip.duration))"
                + "  ·  \(shape)"
        }
        return "\(Joiner.format(clip.duration))  ·  \(shape)"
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
        panel.allowedContentTypes = [.audio, .movie]
        panel.prompt = "Use as music"
        if panel.runModal() == .OK { joiner.music = panel.url }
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
            }
        }
        // Project test: `--selftest-project <project> <result file> <output.mp4>`.
        if let i = args.firstIndex(of: "--selftest-project"), args.count > i + 3 {
            Task { @MainActor in
                let joiner = Joiner.shared
                joiner.autosaves = false
                await joiner.open(URL(fileURLWithPath: args[i + 1]))
                let opened = joiner.message
                await joiner.join(to: URL(fileURLWithPath: args[i + 3]))
                let line =
                    "\(joiner.isError ? "ERROR" : "OK"): \(opened) \(joiner.message) "
                    + "[expected \(joiner.totalDuration)s] \(joiner.lastErrorDetail)\n"
                try? line.write(toFile: args[i + 2], atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
            return
        }
        // Layout check: `--snapshot <png> <input>...` loads clips and saves a picture of the window.
        if let i = args.firstIndex(of: "--snapshot"), args.count > i + 1 {
            let inputs = args[(i + 2)...].map { URL(fileURLWithPath: $0) }
            Task { @MainActor in
                Joiner.shared.transition = .crossfade
                await Joiner.shared.add(inputs)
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
                joiner.setTrim(id: first.id, start: trim[0], end: trim[1])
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
            CommandGroup(replacing: .newItem) {
                Button("New Project") { Joiner.shared.reset() }
                    .keyboardShortcut("n")
                Button("Open Project…") { ProjectPanels.open() }
                    .keyboardShortcut("o")
                Button("Save Project…") { ProjectPanels.save() }
                    .keyboardShortcut("s")
            }
        }
    }
}
