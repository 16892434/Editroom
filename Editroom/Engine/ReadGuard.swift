import AVFoundation
import CoreImage
import os

/// Coordinates background media indexing (scrub caches, scene tags, analysis, transcripts) so they yield
/// hardware decoders, GPU and disk I/O while the user is actively playing back a timeline.
enum PlaybackGate {
    private struct State {
        var activePlayers = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private static let lock = OSAllocatedUnfairLock(initialState: State())

    static var isPlaying: Bool {
        lock.withLock { $0.activePlayers > 0 }
    }

    static func beginPlayback() {
        lock.withLock { $0.activePlayers += 1 }
    }

    static func endPlayback() {
        let resume: [CheckedContinuation<Void, Never>] = lock.withLock {
            $0.activePlayers = max(0, $0.activePlayers - 1)
            guard $0.activePlayers == 0 else { return [] }
            let list = $0.waiters
            $0.waiters.removeAll(keepingCapacity: true)
            return list
        }
        for c in resume { c.resume() }
    }

    /// Suspends asynchronously without polling while any timeline is playing.
    static func waitUntilIdle() async {
        guard isPlaying else { return }
        await withCheckedContinuation { cont in
            let resumeNow = lock.withLock { state -> Bool in
                if state.activePlayers == 0 { return true }
                state.waiters.append(cont)
                return false
            }
            if resumeNow { cont.resume() }
        }
    }
}

/// Long reads of a file (decoding a whole clip's sound) block the thread they run on. They run here, on
/// threads of their own and a few at a time, never on the shared pool that every `async` task needs: a
/// batch of them (35 clips coming in at once) must not leave imports, scans and everything else waiting.
enum BlockingWork {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "editroom.reading"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 3
        return queue
    }()

    static func run<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { c in
            queue.addOperation {
                c.resume(returning: body())
            }
        }
    }
}

/// Ends an asset read that stops giving samples, as one does when its file is renamed, moved or replaced
/// (by Dropbox, say) partway through: without it the read waits forever. Call `tick()` for each sample.
/// A read that is only slow (a busy external drive) is left alone: ending a read from another thread
/// while it waits can crash AVFoundation (issue #47), so it happens only once the file is gone or changed.
final class StallGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    private var timer: DispatchSourceTimer?

    init(_ reader: AVAssetReader, after seconds: Double = 15) {
        let url = (reader.asset as? AVURLAsset)?.url
        func stamp() -> [FileAttributeKey: AnyHashable]? {
            guard let url, let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            return [.size: a[.size] as? AnyHashable, .modificationDate: a[.modificationDate] as? AnyHashable]
                .compactMapValues { $0 }
        }
        let original = stamp()
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self, weak reader] in
            guard let self else { return }
            self.lock.lock()
            let stalled = Date().timeIntervalSince(self.last) > seconds
            self.lock.unlock()
            if stalled, url != nil, stamp() != original {
                reader?.cancelReading()
                self.stop()
            }
        }
        timer = t
        t.resume()
    }

    func tick() {
        lock.lock()
        last = Date()
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let t = timer
        timer = nil
        lock.unlock()
        t?.cancel()
    }

    deinit { timer?.cancel() }
}

/// Decodes sampled frames from a video using `AVAssetReader` + `BlockingWork` + `StallGuard` instead of
/// `AVAssetImageGenerator.images(for:)`, which can hang indefinitely in CoreMedia's seek path on some
/// macOS / Apple-Silicon combinations (issue #28). Tightly spaced timestamps decode in one sequential
/// pass; widely spaced timestamps (long files) use short targeted reads so only the needed frames decode.
enum VideoFrameSampler {
    private static let videoSpace: CGColorSpace = {
        let tags = [
            kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
            kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ] as CFDictionary
        return CVImageBufferCreateColorSpaceFromAttachments(tags)?.takeRetainedValue()
            ?? CGColorSpace(name: CGColorSpace.itur_709)!
    }()

    /// Returns `(requestedTime, cgImage)` pairs in ascending time order for `times`.
    static func frames(in url: URL, at times: [Double], maxSize: CGSize,
                       stallTimeout: Double = 10) async -> [(time: Double, image: CGImage)] {
        let sorted = times.filter { $0.isFinite && $0 >= 0 }.sorted()
        guard !sorted.isEmpty else { return [] }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let transform = try? await track.load(.preferredTransform),
              let trackRange = try? await track.load(.timeRange) else { return [] }
        let orientation = MediaStore.orientation(for: transform)
        let color = SourceColor.of(track)

        // Group adjacent timestamps within 3s into a single sequential reader pass; wider gaps use
        // targeted short reads so sampling a 1-hour movie never decodes the whole file.
        var runs: [[Double]] = []
        for t in sorted {
            if let last = runs.last?.last, t - last <= 3.0 {
                runs[runs.count - 1].append(t)
            } else {
                runs.append([t])
            }
        }

        return await BlockingWork.run {
            var out: [(time: Double, image: CGImage)] = []
            out.reserveCapacity(sorted.count)
            let trackStart = max(0, trackRange.start.seconds)
            let trackEnd = max(trackStart, trackRange.end.seconds)
            var settings: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: color.isStandard
                    ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            settings.merge(color.readSettings) { $1 }

            func makeCGImage(_ buffer: CVPixelBuffer) -> CGImage? {
                autoreleasepool {
                    var image = CIImage(cvPixelBuffer: buffer)
                    if orientation != .up { image = image.oriented(orientation) }
                    let e = image.extent
                    guard e.width > 0, e.height > 0 else { return nil }
                    let s = min(1, maxSize.width / e.width, maxSize.height / e.height)
                    var xf = CGAffineTransform(translationX: -e.minX, y: -e.minY)
                    if s < 1 { xf = xf.concatenating(CGAffineTransform(scaleX: s, y: s)) }
                    image = image.transformed(by: xf)
                    image = color.toRec709(image)
                    let rect = CGRect(x: 0, y: 0, width: max(1, (e.width * s).rounded()), height: max(1, (e.height * s).rounded()))
                    return TimelineCompositor.context.createCGImage(image, from: rect, format: .RGBA8, colorSpace: Self.videoSpace)
                }
            }

            for run in runs {
                guard let first = run.first, let last = run.last else { continue }
                guard let reader = try? AVAssetReader(asset: asset) else { continue }
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else { continue }
                reader.add(output)
                let startSec = max(trackStart, min(first, max(trackStart, trackEnd - 1.0 / 30.0)))
                let durSec = run.count == 1 ? min(3.0, max(0.5, trackEnd - startSec + 0.5)) : max(0.5, (last - startSec) + 1.5)
                reader.timeRange = CMTimeRange(start: CMTime(seconds: startSec, preferredTimescale: 60000),
                                               duration: CMTime(seconds: durSec, preferredTimescale: 60000))
                guard reader.startReading() else { continue }
                let stall = StallGuard(reader, after: stallTimeout)
                defer {
                    stall.stop()
                    reader.cancelReading()
                }

                var idx = 0
                var lastBuf: CVPixelBuffer?
                while idx < run.count, let sample = output.copyNextSampleBuffer() {
                    stall.tick()
                    guard let buf = CMSampleBufferGetImageBuffer(sample) else { continue }
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                    lastBuf = buf
                    guard pts.isFinite else { continue }
                    if pts >= run[idx] - 0.02 {
                        guard let cg = makeCGImage(buf) else {
                            while idx < run.count && pts >= run[idx] - 0.02 { idx += 1 }
                            continue
                        }
                        while idx < run.count && pts >= run[idx] - 0.02 {
                            out.append((run[idx], cg))
                            idx += 1
                        }
                    }
                }
                if idx < run.count, let buf = lastBuf, let cg = makeCGImage(buf) {
                    while idx < run.count {
                        out.append((run[idx], cg))
                        idx += 1
                    }
                }
            }
            return out
        }
    }
}
