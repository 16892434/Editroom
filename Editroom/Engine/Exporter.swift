import Combine
import AVFoundation
import AppKit
import VideoToolbox

struct ExportSettings: Equatable {
    enum Format: String, CaseIterable { case mp4 = "Video", wav = "Audio", fcpxml = "FCPXML" }
    enum Quality: String, CaseIterable { case high = "High", web = "Web" }
    enum Codec: String, CaseIterable { case h264 = "H.264", hevc = "HEVC" }

    var format = Format.mp4
    /// Output height; nil keeps the sequence size.
    var height: Int?
    var codec = Codec.h264
    var quality = Quality.high
    var includeAudio = true
    /// Target integrated loudness in LUFS; nil leaves levels as they are.
    var loudness: Double?
    /// The output's shape. Anything but the sequence's own crops the picture to fit.
    var shape = Shape.original
    /// Which part of the picture to keep when cropping, as the crop's centre (0...1 across and down).
    var reframe = CGPoint(x: 0.5, y: 0.5)
    /// Export just the in/out range, when the timeline has one.
    var rangeOnly = false

    /// What gets exported: the whole timeline, or just its in/out range moved to start at zero.
    func output(_ project: Project) -> Project {
        guard rangeOnly, let r = project.playRange else { return project }
        return project.cropped(to: r)
    }

    enum Shape: String, CaseIterable {
        case original, vertical, square, portrait

        var label: String {
            switch self {
            case .original: return "Sequence shape"
            case .vertical: return "Vertical 9:16"
            case .square: return "Square 1:1"
            case .portrait: return "Portrait 4:5"
            }
        }

        /// Height over width, or nil for the sequence's own shape.
        var tallness: Double? {
            switch self {
            case .original: return nil
            case .vertical: return 16.0 / 9.0
            case .square: return 1
            case .portrait: return 5.0 / 4.0
            }
        }
    }

    func renderSize(for project: Project) -> CGSize {
        func even(_ v: Double) -> CGFloat { max(2, CGFloat((v / 2).rounded() * 2)) }
        if let tall = shape.tallness {
            // The resolution names the short side; crops are never taller-than-wide in the other direction.
            let short = Double(height ?? min(project.width, project.height))
            return CGSize(width: even(short), height: even(short * tall))
        }
        let h = Double(height ?? project.height)
        let w = h * Double(project.width) / Double(max(1, project.height))
        return CGSize(width: even(w), height: even(h))
    }

    /// Whether the output crops the sequence's picture.
    func crops(_ project: Project) -> Bool {
        let s = renderSize(for: project)
        return abs(Double(s.width / s.height) - Double(project.aspect)) > 0.01
    }

    func videoBitrate(size: CGSize, fps: Double) -> Int {
        var bpp = quality == .high ? 0.2 : 0.085
        if codec == .hevc { bpp *= 0.62 }
        return Int(Double(size.width * size.height) * min(fps, 60) * bpp)
    }

    var fileExtension: String {
        switch format {
        case .mp4: "mp4"
        case .wav: "wav"
        case .fcpxml: "fcpxml"
        }
    }
}

@MainActor
final class Exporter: ObservableObject {
    enum State: Equatable {
        case idle
        case running
        case done(URL)
        case failed(String)
    }

    @Published private(set) var state = State.idle
    @Published private(set) var progress = 0.0
    /// The finished file's loudness, when the export had a loudness target.
    private(set) var reached: LoudnessMeter.Result?
    private var job: ExportJob?

    func reset() {
        if state != .running { state = .idle }
    }

    func cancel() {
        job?.cancelled = true
        measuringCancelled = true
    }

    private var measuringCancelled = false

    func start(project whole: Project, media: MediaStore, settings: ExportSettings, url: URL) {
        guard state != .running else { return }
        let project = settings.output(whole)
        progress = 0
        reached = nil
        if settings.format == .fcpxml {
            state = .running
            do {
                let title = url.deletingPathExtension().lastPathComponent
                try FCPXMLExporter.export(project: project, title: title, to: url)
                progress = 1
                state = .done(url)
            } catch {
                state = .failed(error.localizedDescription)
            }
            return
        }
        if media.needsReversedAudio(project) || media.needsEnhancedAudio(project) {
            // Reversed or enhanced clips' sound is still being made: wait for it first.
            state = .running
            measuringCancelled = false
            Task {
                await media.prepareReversedAudio(for: project)
                await media.prepareEnhancedAudio(for: project)
                guard !measuringCancelled else { state = .idle; return }
                state = .idle
                start(project: project, media: media, settings: settings, url: url)
            }
            return
        }
        let wantsAudio = settings.format == .wav || settings.includeAudio
        if let target = settings.loudness, wantsAudio,
           let mix = CompositionBuilder.build(project: project, media: media, renderSize: CGSize(width: 16, height: 16),
                                              includeVideo: false, includeAudio: true), mix.hasAudio {
            // As Premiere does: every track turned by the same amount to reach the target, and where that takes
            // peaks over the ceiling, a true-peak limiter on the way out keeps them under it (issue #24). The mix is
            // measured again through the limiter, which takes off a little loudness, and that's made up.
            state = .running
            measuringCancelled = false
            let ceiling = Self.ceiling(settings)
            Task.detached(priority: .userInitiated) {
                var gain = 0.0
                var limit: Double?
                if let first = LoudnessMeter.measure(mix) {
                    gain = min(target - first.lufs, 40)
                    if first.truePeakDB + gain > ceiling {
                        limit = ceiling
                        // Where the loud moments carry much of the loudness, limiting them takes some off, and making that
                        // up gives the limiter more to do: a few rounds settle it (one, for most mixes).
                        for _ in 0..<4 {
                            guard let limited = LoudnessMeter.measure(mix, gainDB: gain, limitDB: ceiling) else { break }
                            let short = target - limited.lufs
                            gain = min(gain + short, 40)
                            if abs(short) < 0.1 { break }
                        }
                    }
                }
                let (g, l) = (gain, limit)
                await MainActor.run {
                    guard !self.measuringCancelled else {
                        self.state = .idle
                        return
                    }
                    // The gain goes on the samples as they're written, not on the tracks' volume, which the mix
                    // can't take past full.
                    self.begin(project: project, media: media, settings: settings, url: url, gain: g, limit: l, measure: true)
                }
            }
            return
        }
        begin(project: project, media: media, settings: settings, url: url)
    }

    /// The highest true peak a loudness-targeted export may have: −1 dBTP, as streaming services ask, with room in a
    /// compressed file for the encoder's own overshoot.
    static func ceiling(_ settings: ExportSettings) -> Double { settings.format == .wav ? -1.1 : -1.5 }

    private func begin(project: Project, media: MediaStore, settings: ExportSettings, url: URL, gain: Double = 0, limit: Double? = nil, measure: Bool = false) {
        progress = 0
        let wav = settings.format == .wav
        let size = settings.renderSize(for: project)
        guard let built = CompositionBuilder.build(project: project, media: media, renderSize: size,
                                                   includeVideo: !wav, includeAudio: wav || settings.includeAudio,
                                                   reframe: settings.crops(project) ? settings.reframe : nil,
                                                   // Video drawn bigger than its pixels (a 1080p sequence at 4K) is upscaled, not stretched.
                                                   upscale: true) else {
            state = .failed("The timeline is empty.")
            return
        }
        if wav && !built.hasAudio {
            state = .failed("There's no audio on the timeline.")
            return
        }
        do {
            let job = try ExportJob(built: built, settings: settings, size: size, fps: project.fps, url: url, gainDB: gain, limitDB: limit)
            self.job = job
            state = .running
            job.run(progress: { [weak self] p in
                Task { @MainActor in
                    guard let self, self.state == .running else { return }
                    self.progress = max(self.progress, p)
                }
            }, completion: { [weak self] error in
                Task { @MainActor in
                    guard let self else { return }
                    self.job = nil
                    // The upscaler's frames (a few hundred MB at 4K) aren't kept between exports.
                    Upscaler.shared.purge()
                    if let error {
                        self.state = (error as? ExportJob.Cancelled) != nil ? .idle : .failed(error.localizedDescription)
                    } else if measure {
                        // What the file came out at, to say so (and whether the target was met).
                        let reached = await Task.detached(priority: .userInitiated) { LoudnessMeter.measure(file: url) }.value
                        self.reached = reached
                        self.progress = 1
                        self.state = .done(url)
                    } else {
                        self.progress = 1
                        self.state = .done(url)
                    }
                }
            })
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}

/// Exports run one after another in the background while editing carries on. Each one renders the
/// timeline as it was when it was added.
@MainActor
final class ExportQueue: ObservableObject {
    enum Status: Equatable { case waiting, running, done, failed(String), cancelled }

    struct Item: Identifiable {
        let id = UUID()
        let url: URL
        let project: Project
        let settings: ExportSettings
        var status = Status.waiting
        /// The finished file's loudness, when it had a target.
        var reached: LoudnessMeter.Result?
        var name: String { url.lastPathComponent }

        /// "−14.0 LUFS", and the target when it was missed by more than a little (on near-silent sound, say).
        var loudnessNote: String? {
            guard let target = settings.loudness, let reached else { return nil }
            let got = String(format: "%.1f LUFS", reached.lufs).replacingOccurrences(of: "-", with: "−")
            return abs(reached.lufs - target) > 1 ? got + " (target \(Int(target.rounded())))".replacingOccurrences(of: "-", with: "−") : got
        }
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var progress = 0.0
    private var startedAt = Date()
    private let exporter = Exporter()
    private weak var media: MediaStore?
    private var bag: [Any] = []
    private var clearTimer: Timer?

    init() {
        bag.append(exporter.$progress.sink { [weak self] p in self?.progress = p })
        bag.append(exporter.$state.sink { [weak self] state in
            // Published before the value changes; read it on the next turn.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.exporterChanged(state) } }
        })
    }

    var current: Item? { items.first { $0.status == .running } }
    var waiting: Int { items.filter { $0.status == .waiting }.count }
    var isBusy: Bool { items.contains { $0.status == .running || $0.status == .waiting } }

    /// Seconds left on the current export, once there's enough progress to guess.
    var timeLeft: Double? {
        guard current != nil, progress > 0.03 else { return nil }
        let elapsed = Date().timeIntervalSince(startedAt)
        return elapsed / progress * (1 - progress)
    }

    func add(project: Project, media: MediaStore, settings: ExportSettings, url: URL) {
        self.media = media
        clearTimer?.invalidate()
        items.append(Item(url: url, project: project, settings: settings))
        startNext()
    }

    func cancel(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if items[i].status == .running {
            exporter.cancel()
        } else if items[i].status == .waiting {
            items[i].status = .cancelled
        }
    }

    func clearFinished() {
        items.removeAll { $0.status != .running && $0.status != .waiting }
    }

    private func startNext() {
        guard current == nil, let media, let i = items.firstIndex(where: { $0.status == .waiting }) else {
            if !isBusy, !items.isEmpty { scheduleClear() }
            return
        }
        items[i].status = .running
        progress = 0
        startedAt = Date()
        let item = items[i]
        exporter.reset()
        exporter.start(project: item.project, media: media, settings: item.settings, url: item.url)
    }

    private func exporterChanged(_ state: Exporter.State) {
        guard let i = items.firstIndex(where: { $0.status == .running }) else { return }
        switch exporter.state {
        case .running: return
        case .done:
            items[i].reached = exporter.reached
            items[i].status = .done
        case .failed(let message): items[i].status = .failed(message)
        case .idle: items[i].status = .cancelled
        }
        startNext()
    }

    /// Finished exports stay in the toolbar a little while, then tidy themselves away.
    private func scheduleClear() {
        clearTimer?.invalidate()
        let allCancelled = items.allSatisfy { $0.status == .cancelled }
        let delay: TimeInterval = allCancelled ? 4 : 12
        clearTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isBusy, !self.holdOpen else { return }
                self.clearFinished()
            }
        }
    }

    /// Set while the list is open, so finished items don't vanish from under the mouse.
    var holdOpen = false {
        didSet { if !holdOpen, !isBusy { scheduleClear() } }
    }
}

/// Reads the composition through the custom compositor and audio mix, and encodes it.
final class ExportJob {
    struct Cancelled: Error {}

    private let reader: AVAssetReader
    private let writer: AVAssetWriter
    private var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = []
    private let duration: Double
    private let url: URL
    /// An HDR project's export: frames are HLG in Rec.2020.
    private var hdr = false
    var cancelled = false

    /// Set: the sound goes through a true-peak limiter with this ceiling (dBTP) on its way to the file.
    private var limiter: PeakLimiter?
    /// Gain put on the sound on its way to the file (a loudness target's), before the limiter.
    private var gain: Float = 1
    /// The sound is read as floats and worked on (gain, limiter) before it's written.
    private var processing = false
    private var limitedFormat: CMAudioFormatDescription?

    /// Where the limited sound started, and how many frames of it have gone out.
    private var limitedStart: CMTime?
    private var limitedFrames = 0

    /// A buffer of sound through the limiter: as many frames as went in, from `latency` frames earlier.
    private func limited(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        if limitedStart == nil { limitedStart = CMSampleBufferGetPresentationTimeStamp(sample) }
        let length = CMBlockBufferGetDataLength(block)
        var data = [Float](repeating: 0, count: length / 4)
        data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
        if gain != 1 { for k in data.indices { data[k] *= gain } }
        limiter?.process(&data)
        // The first `latency` frames out are the limiter filling up: silence from before the start, dropped.
        let skip = max(0, (limiter?.latency ?? 0) - limitedFrames) * 2
        limitedFrames += data.count / 2
        guard skip < data.count else { return nil }
        return floatBuffer(Array(data[skip...]))
    }

    private func limitedTail() -> CMSampleBuffer? {
        guard var l = limiter, limitedStart != nil else { return nil }
        let rest = l.flush()
        limiter = l
        // The flush gives the last `latency` frames read; as many come out as went in, so whatever hasn't gone out yet is
        // at the end of it (a sound shorter than the latency has silence before it there).
        let owed = min(rest.count, max(0, limitedFrames - emittedFrames) * 2)
        return owed > 0 ? floatBuffer(Array(rest.suffix(owed))) : nil
    }

    /// Frames handed to the writer so far.
    private var emittedFrames = 0

    private func floatBuffer(_ data: [Float]) -> CMSampleBuffer? {
        guard let format = limitedFormat, let start = limitedStart, !data.isEmpty else { return nil }
        let frames = data.count / 2
        let bytes = frames * 8
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: 0,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        guard data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) }) == noErr
        else { return nil }
        let pts = start + CMTime(value: CMTimeValue(emittedFrames), timescale: 48000)
        emittedFrames += frames
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format,
                                                                   sampleCount: frames, presentationTimeStamp: pts,
                                                                   packetDescriptions: nil, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    init(built: BuiltTimeline, settings: ExportSettings, size: CGSize, fps: Double, url: URL, gainDB: Double = 0, limitDB: Double? = nil) throws {
        self.url = url
        duration = built.duration
        try? FileManager.default.removeItem(at: url)
        let wav = settings.format == .wav
        reader = try AVAssetReader(asset: built.composition)
        writer = try AVAssetWriter(outputURL: url, fileType: wav ? .wav : .mp4)
        writer.shouldOptimizeForNetworkUse = true

        if !wav {
            // An HDR project: 10-bit HEVC in HLG, Rec.2020 (H.264 can't carry HDR), as an iPhone records it.
            hdr = built.videoComposition.colorTransferFunction == AVVideoTransferFunction_ITU_R_2100_HLG
            let output = AVAssetReaderVideoCompositionOutput(
                videoTracks: built.composition.tracks(withMediaType: .video),
                videoSettings: [kCVPixelBufferPixelFormatTypeKey as String:
                                    hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA])
            output.videoComposition = built.videoComposition
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw NSError(domain: "Editroom", code: 2, userInfo: [NSLocalizedDescriptionKey: "Couldn't set up video rendering."]) }
            reader.add(output)

            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: settings.videoBitrate(size: size, fps: fps),
                AVVideoExpectedSourceFrameRateKey: Int(fps.rounded()),
                AVVideoMaxKeyFrameIntervalKey: Int((fps * 2).rounded()),
            ]
            if hdr {
                compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
            } else if settings.codec == .h264 {
                compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: settings.codec == .h264 && !hdr ? AVVideoCodecType.h264 : AVVideoCodecType.hevc,
                AVVideoWidthKey: Int(size.width),
                AVVideoHeightKey: Int(size.height),
                AVVideoCompressionPropertiesKey: compression,
                AVVideoColorPropertiesKey: hdr ? [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
                ] : [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
                ],
            ])
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw NSError(domain: "Editroom", code: 3, userInfo: [NSLocalizedDescriptionKey: "This resolution isn't supported by the encoder."]) }
            writer.add(input)
            pairs.append((output, input))
        }

        if built.hasAudio {
            // Boosted (> 0 dB track/clip gain) or limited sound is read as 32-bit floats so headroom divided out
            // of `AVAudioMix` (which clamps at 1.0) is restored cleanly without intermediate integer clipping.
            let boost = built.audioBoost
            let float = limitDB != nil || gainDB != 0 || boost > 1.0001
            processing = float
            gain = Float(pow(10, gainDB / 20)) * boost
            limiter = limitDB.map { PeakLimiter(ceilingDB: $0) }
            if float {
                var asbd = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
                                                       mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                       mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                                                       mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
                CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                               magicCookie: nil, extensions: nil, formatDescriptionOut: &limitedFormat)
            }
            let pcm: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: float ? 32 : wav ? 24 : 16,
                AVLinearPCMIsFloatKey: float,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            let output = AVAssetReaderAudioMixOutput(audioTracks: built.composition.tracks(withMediaType: .audio), audioSettings: pcm)
            output.audioMix = built.audioMix
            output.audioTimePitchAlgorithm = .spectral
            output.alwaysCopiesSampleData = false
            if reader.canAdd(output) {
                reader.add(output)
                var stereo = AudioChannelLayout()
                stereo.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
                let layout = Data(bytes: &stereo, count: MemoryLayout<AudioChannelLayout>.size)
                var wavOut = pcm
                wavOut[AVLinearPCMBitDepthKey] = 24
                wavOut[AVLinearPCMIsFloatKey] = false
                var settingsOut: [String: Any] = wav ? wavOut : [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: settings.quality == .high ? 256_000 : 160_000,
                ]
                settingsOut[AVChannelLayoutKey] = layout
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settingsOut)
                input.expectsMediaDataInRealTime = false
                if writer.canAdd(input) {
                    writer.add(input)
                    pairs.append((output, input))
                }
            }
        }
        guard !pairs.isEmpty else { throw NSError(domain: "Editroom", code: 4, userInfo: [NSLocalizedDescriptionKey: "Nothing to export."]) }
    }

    func run(progress: @escaping (Double) -> Void, completion: @escaping (Error?) -> Void) {
        guard writer.startWriting() else { return completion(writer.error ?? Cancelled()) }
        guard reader.startReading() else {
            writer.cancelWriting()
            return completion(reader.error ?? Cancelled())
        }
        writer.startSession(atSourceTime: .zero)

        let lock = NSLock()
        var completed = false
        // Set by whichever ends the export first: the watchdog, or the tracks running out.
        var claimed = false
        // Time awake, so a Mac that slept mid-export isn't taken for a stall.
        var lastActivity = ProcessInfo.processInfo.systemUptime
        let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        // One for each track, held while it reads or appends a sample: the reader and writer mustn't be
        // cancelled from another thread in the middle of either (cancelling the reader under a read crashes).
        let busy = pairs.map { _ in NSLock() }

        func touch() {
            lock.lock()
            lastActivity = ProcessInfo.processInfo.systemUptime
            lock.unlock()
        }

        func stopped() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return claimed
        }

        func finish(_ error: Error?) {
            lock.lock()
            guard !completed else { lock.unlock(); return }
            completed = true
            lock.unlock()
            watchdog.cancel()
            completion(error)
        }

        // Detect VideoToolbox / AVAssetWriter stalls or silent failures so exports never hang forever.
        watchdog.schedule(deadline: .now() + 5, repeating: 5)
        watchdog.setEventHandler { [weak self] in
            guard let self else { watchdog.cancel(); return }
            if self.cancelled { return }
            lock.lock()
            let done = completed
            let taken = claimed
            let idle = ProcessInfo.processInfo.systemUptime - lastActivity
            lock.unlock()
            if done { watchdog.cancel(); return }
            if taken {
                // Either this watchdog has ended the export, or the writer is finishing: a failure there still ends it.
                if self.writer.status == .failed { finish(self.writer.error ?? Cancelled()) }
                return
            }

            let error: Error
            if self.reader.status == .failed || self.writer.status == .failed {
                error = self.reader.error ?? self.writer.error
                    ?? NSError(domain: "Editroom", code: 5, userInfo: [NSLocalizedDescriptionKey: "Export failed unexpectedly."])
            } else if idle >= 90 {
                error = NSError(domain: "Editroom", code: 6, userInfo: [
                    NSLocalizedDescriptionKey: "Export stalled — the video encoder stopped responding. Try exporting at a lower resolution or shorter segment."
                ])
            } else {
                return
            }
            lock.lock()
            if claimed { lock.unlock(); return }
            claimed = true
            lock.unlock()

            // With no read or append under way the reader and writer can be cancelled from here. If a track is
            // stuck in one, the export is reported as over and the reader is cancelled once that call returns.
            let held = busy.filter { $0.lock(before: Date().addingTimeInterval(2)) }
            if held.count == busy.count {
                self.reader.cancelReading()
                self.writer.cancelWriting()
            }
            held.forEach { $0.unlock() }
            try? FileManager.default.removeItem(at: self.url)
            finish(error)
        }
        watchdog.resume()

        let group = DispatchGroup()
        let total = max(duration, 0.001)
        for (index, pair) in pairs.enumerated() {
            let (output, input) = pair
            let queue = DispatchQueue(label: "editroom.export.\(index)")
            var lastReported = -1.0
            let limiting = processing && output is AVAssetReaderAudioMixOutput
            // The limiter's last moments, once the sound has all been read, still to go in.
            var tail: CMSampleBuffer?
            var tailDone = false
            var trackFinished = false
            func finishTrack() {
                guard !trackFinished else { return }
                trackFinished = true
                busy[index].withLock { input.markAsFinished() }
                group.leave()
            }
            group.enter()
            input.requestMediaDataWhenReady(on: queue) { [weak self] in
                while input.isReadyForMoreMediaData {
                    let keepGoing = autoreleasepool { () -> Bool in
                        guard let self, !self.cancelled, !stopped() else {
                            finishTrack()
                            return false
                        }
                        if let t = tail {
                            tail = nil
                            tailDone = true
                            if !busy[index].withLock({ input.append(t) }) || stopped() { finishTrack(); return false }
                            touch()
                            return true
                        }
                        let next = busy[index].withLock { output.copyNextSampleBuffer() }
                        if stopped() { finishTrack(); return false }
                        guard var sample = next else {
                            if limiting, !tailDone, let t = self.limitedTail() {
                                tail = t
                                return true
                            }
                            finishTrack()
                            return false
                        }
                        if limiting {
                            guard let limited = self.limited(sample) else { return true }
                            sample = limited
                        }
                        if index == 0 {
                            let p = CMSampleBufferGetPresentationTimeStamp(sample).seconds / total
                            if p - lastReported >= 0.005 {
                                lastReported = p
                                progress(min(1, p))
                            }
                        }
                        // Frames are Rec.709 once composited (HLG in an HDR project), whatever the sources were. Without
                        // this the encoder sees a source's tags (or ICC profile) and converts the colours a second time.
                        if let frame = CMSampleBufferGetImageBuffer(sample) {
                            TimelineCompositor.tag(frame, hdr: self.hdr)
                        }
                        if !busy[index].withLock({ input.append(sample) }) || stopped() {
                            finishTrack()
                            return false
                        }
                        touch()
                        return true
                    }
                    if !keepGoing { return }
                }
            }
        }

        group.notify(queue: .global(qos: .userInitiated)) { [self] in
            lock.lock()
            let byWatchdog = claimed
            claimed = true
            lock.unlock()
            if byWatchdog {
                // The watchdog has ended the export and removed the file. No track is reading now, so the reader
                // can go if the watchdog had to leave it (the locks keep this apart from a watchdog still at work).
                // Not the writer: cancelling it removes whatever is at its path, by now perhaps a newer export.
                busy.forEach { $0.lock() }
                reader.cancelReading()
                busy.forEach { $0.unlock() }
                return
            }
            if cancelled {
                reader.cancelReading()
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: url)
                finish(Cancelled())
            } else if reader.status == .failed {
                writer.cancelWriting()
                finish(reader.error ?? Cancelled())
            } else if writer.status == .failed {
                finish(writer.error ?? Cancelled())
            } else {
                writer.finishWriting { [self] in
                    finish(writer.status == .completed ? nil : (writer.error ?? Cancelled()))
                }
            }
        }
    }
}
