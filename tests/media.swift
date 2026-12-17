// Test helper: makes small coloured videos with a tone, and measures finished ones.
//   media make <out.mp4> <width> <height> <seconds> <r,g,b 0-255> <tone Hz> [audio seconds]
//   media duration <file>            -> seconds
//   media size <file>                -> WxH
//   media color <file> <time>        -> r g b at the centre of the frame
//   media level <file> <from> <to>   -> loudness (RMS, 0 to 1)
import AVFoundation
import AppKit

func fail(_ text: String) -> Never {
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(1)
}

func make(_ a: [String]) async throws {
    let url = URL(fileURLWithPath: a[0])
    let w = Int(a[1])!, h = Int(a[2])!, length = Double(a[3])!
    let rgb = a[4].split(separator: ",").map { UInt8($0)! }
    let tone = Double(a[5])!
    let audioLength = a.count > 6 ? Double(a[6])! : length
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let video = AVAssetWriterInput(
        mediaType: .video,
        outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
        ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: video,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
    let audio = AVAssetWriterInput(
        mediaType: .audio,
        outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96000,
        ])
    writer.add(video)
    if audioLength > 0 { writer.add(audio) }  // 0 makes a video with no sound track
    guard writer.startWriting() else { throw writer.error! }
    writer.startSession(atSourceTime: .zero)

    var pixels: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &pixels)
    CVPixelBufferLockBaseAddress(pixels!, [])
    let base = CVPixelBufferGetBaseAddress(pixels!)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRow(pixels!)
    for y in 0..<h {
        for x in 0..<w {
            let p = base + y * stride + x * 4
            p[0] = rgb[2]; p[1] = rgb[1]; p[2] = rgb[0]; p[3] = 255
        }
    }
    CVPixelBufferUnlockBaseAddress(pixels!, [])

    var format: CMAudioFormatDescription?
    var asbd = AudioStreamBasicDescription(
        mSampleRate: 44100, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
        mBitsPerChannel: 16, mReserved: 0)
    CMAudioFormatDescriptionCreate(
        allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
        magicCookie: nil, extensions: nil, formatDescriptionOut: &format)

    func wait(_ input: AVAssetWriterInput) async throws {
        var tries = 0
        while !input.isReadyForMoreMediaData {
            try await Task.sleep(nanoseconds: 2_000_000)
            tries += 1
            if tries > 5000 || writer.status != .writing {
                fail("could not write \(url.lastPathComponent): status \(writer.status.rawValue) \(String(describing: writer.error)) after \(tries) tries")
            }
        }
    }
    let chunk = 1470  // one 30th of a second
    let videoFrames = Int(length * 30), audioFrames = Int(audioLength * 30)
    for i in 0..<max(videoFrames, audioFrames) {
        if i < videoFrames {
            try await wait(video)
            adaptor.append(pixels!, withPresentationTime: CMTime(value: Int64(i), timescale: 30))
            if i == videoFrames - 1 { video.markAsFinished() }
        }
        if i < audioFrames {
            try await wait(audio)
            var samples = [Int16](repeating: 0, count: chunk)
            for n in 0..<chunk {
                let t = Double(i * chunk + n) / 44100
                samples[n] = Int16(16000 * sin(2 * .pi * tone * t))
            }
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: chunk * 2, blockAllocator: nil,
                customBlockSource: nil, offsetToData: 0, dataLength: chunk * 2,
                flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            CMBlockBufferReplaceDataBytes(
                with: samples, blockBuffer: block!, offsetIntoDestination: 0,
                dataLength: chunk * 2)
            var buffer: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: nil, dataBuffer: block!, formatDescription: format!,
                sampleCount: chunk,
                presentationTimeStamp: CMTime(value: Int64(i * chunk), timescale: 44100),
                packetDescriptions: nil, sampleBufferOut: &buffer)
            audio.append(buffer!)
            if i == audioFrames - 1 { audio.markAsFinished() }
        }
    }
    await writer.finishWriting()
    if writer.status != .completed { throw writer.error! }
}

func level(_ url: URL, _ from: Double, _ to: Double) async throws -> Double {
    let asset = AVURLAsset(url: url)
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    if tracks.isEmpty { return 0 }
    let reader = try AVAssetReader(asset: asset)
    let out = AVAssetReaderAudioMixOutput(
        audioTracks: tracks,
        audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
    reader.add(out)
    reader.timeRange = CMTimeRange(
        start: CMTime(seconds: from, preferredTimescale: 44100),
        end: CMTime(seconds: to, preferredTimescale: 44100))
    reader.startReading()
    var sum = 0.0, count = 0
    while let buffer = out.copyNextSampleBuffer() {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
        let bytes = CMBlockBufferGetDataLength(block)
        var samples = [Int16](repeating: 0, count: bytes / 2)
        CMBlockBufferCopyDataBytes(
            block, atOffset: 0, dataLength: bytes, destination: &samples)
        for s in samples { sum += pow(Double(s) / 32768, 2) }
        count += samples.count
    }
    return count == 0 ? 0 : (sum / Double(count)).squareRoot()
}

@main
struct Media {
    static func main() async {
        let a = Array(CommandLine.arguments.dropFirst())
        guard a.count >= 2 else { fail("usage: media make|duration|size|color|level ...") }
        let url = URL(fileURLWithPath: a[1])
        let asset = AVURLAsset(url: url)
        do {
            switch a[0] {
            case "make": try await make(Array(a.dropFirst()))
            case "duration":
                print(String(format: "%.3f", try await asset.load(.duration).seconds))
            case "size":
                let s = try await asset.loadTracks(withMediaType: .video)[0].load(.naturalSize)
                print("\(Int(s.width))x\(Int(s.height))")
            case "color":
                let g = AVAssetImageGenerator(asset: asset)
                g.requestedTimeToleranceBefore = .zero
                g.requestedTimeToleranceAfter = .zero
                let at = CMTime(seconds: Double(a[2])!, preferredTimescale: 600)
                let image = try await g.image(at: at).image
                let rep = NSBitmapImageRep(cgImage: image)
                let c = rep.colorAt(x: image.width / 2, y: image.height / 2)!
                print(
                    [c.redComponent, c.greenComponent, c.blueComponent]
                        .map { String(Int($0 * 255)) }.joined(separator: " "))
            case "level":
                print(String(format: "%.4f", try await level(url, Double(a[2])!, Double(a[3])!)))
            default: fail("unknown command \(a[0])")
            }
        } catch { fail("\(error)") }
    }
}
