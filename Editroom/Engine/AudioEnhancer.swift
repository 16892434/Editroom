import AVFoundation
import Accelerate

/// A file's sound split for Audio Enhance, made once and kept on disk: the voice on its own (Apple's voice
/// isolation), the voice polished (low cut, tone matched to a studio voice, compressed, room tail eased down), and
/// everything else (the sound with the voice taken out). An enhanced clip plays a mix of the three, so its sliders
/// change nothing but the mix. All three line up with the file's own time.
enum AudioEnhancer {
    struct Stems {
        let voice: URL
        let polished: URL
        let rest: URL
        var all: [URL] { [voice, polished, rest] }
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static var folder: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Editroom/Enhanced", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Named from the file (as reversed sound is), and the recipe's version, so a better recipe makes them again.
    static func stems(for source: URL) -> Stems {
        let name = ReverseAudio.cacheName(for: source) + "-e26"
        return Stems(voice: folder.appendingPathComponent(name + "-voice.wav"),
                     polished: folder.appendingPathComponent(name + "-polished.wav"),
                     rest: folder.appendingPathComponent(name + "-rest.wav"))
    }

    static func ready(_ s: Stems) -> Bool { s.all.allSatisfy { FileManager.default.fileExists(atPath: $0.path) } }

    static let rate = 48000.0
    static var format: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)! }
    /// Written as 16-bit WAV: a third the size of floats, and as good for listening.
    static var fileSettings: [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
         AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
    }

    /// Makes the three. `progress` goes 0...1. Throws if it's cancelled (the task) or the sound can't be read.
    static func render(asset: AVAsset, track: AVAssetTrack, to stems: Stems, progress: @escaping (Double) -> Void) throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("editroom-enhance-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let original = scratch.appendingPathComponent("original.caf")
        let voice = scratch.appendingPathComponent("voice.caf")
        let rest = scratch.appendingPathComponent("rest.caf")
        let rough = scratch.appendingPathComponent("rough.caf")
        let polished = scratch.appendingPathComponent("polished.caf")

        // 1. The file's sound, as floats at 48 kHz, lined up with the file's time (silence before a late start).
        try decode(asset: asset, track: track, to: original)
        try check()
        progress(0.1)
        // 2. The voice on its own, then put exactly in time with the original: the isolation's delay is more than it
        // says (by about 12 ms), so what's left of it is measured from the sound itself and taken off.
        let unaligned = scratch.appendingPathComponent("voice-unaligned.caf")
        try run(original, to: unaligned, through: [isolation()]) { progress(0.1 + 0.4 * $0) }
        try check()
        let isolated = scratch.appendingPathComponent("voice-isolated.caf")
        try shift(unaligned, by: try offset(of: unaligned, against: original), to: isolated)
        try check()
        // 3. Everything else (the original less the voice exactly as it came out), and how the voice's tone sits against
        // a studio voice's.
        let bands = try subtract(original, minus: isolated, to: rest)
        try check()
        progress(0.55)
        // 4. The voice polished: low cut, tone matched, compressed, room tail eased down.
        guard let level = LoudnessMeter.measure(AVURLAsset(url: isolated), mix: nil)?.lufs else {
            // No voice in it to speak of: the voice and polished stems are the same silence.
            try fm.copyItem(at: isolated, to: voice)
            try fm.copyItem(at: isolated, to: polished)
            return try finish(voice: voice, polished: polished, rest: rest, to: stems)
        }
        // Every version of the voice as loud as the original was, so turning the effect on or off is a fair comparison
        // (taking the noise out leaves the voice a few dB quieter, which sounds like less, not better).
        let target = LoudnessMeter.measure(AVURLAsset(url: original), mix: nil)?.lufs ?? level
        let leveled = scratch.appendingPathComponent("voice-leveled.caf")
        try scale(isolated, by: target - level, to: leveled)
        try check()
        // The air the isolation leaves out (it keeps little above about 11 kHz), from the recording itself, while the
        // voice speaks: crisp like the original (and Adobe's), with no hiss brought back between words. On the plain voice
        // too, so a low Enhance isn't dull.
        try addAir(to: leveled, from: original, while: isolated, level: level, to: voice)
        try check()
        // The polish, made from the plain voice before its air (as it always was): EQ and light compression, lined up with
        // it again afterwards (these units' delay isn't what they say either, about 90 ms, and the two are mixed by
        // Enhance, so the least slip would be heard as an echo), then the air added.
        let late = scratch.appendingPathComponent("rough-unaligned.caf")
        try run(leveled, to: late, through: [equalizer(bands), dynamics(level)]) { progress(0.6 + 0.25 * $0) }
        try check()
        let lined = scratch.appendingPathComponent("rough-lined.caf")
        try shift(late, by: try offset(of: late, against: leveled), to: lined)
        try check()
        try addAir(to: lined, from: original, while: isolated, level: level, to: rough)
        try check()
        // 5. As loud as the original, so moving Speech doesn't change the level, never clipping.
        let polishedLevel = LoudnessMeter.measure(AVURLAsset(url: rough), mix: nil)?.lufs ?? level
        try scale(rough, by: target - polishedLevel, to: polished)
        progress(0.9)
        progress(0.98)
        try finish(voice: voice, polished: polished, rest: rest, to: stems)
        progress(1)
    }

    private static func check() throws {
        if Task.isCancelled { throw CancellationError() }
    }

    /// Written as 16-bit WAV under their final names, the last one last, so a half-made set is never taken as ready.
    private static func finish(voice: URL, polished: URL, rest: URL, to stems: Stems) throws {
        for (from, to) in [(voice, stems.voice), (rest, stems.rest), (polished, stems.polished)] {
            // A temporary name that still ends in .wav, so the file is written as WAV.
            let tmp = to.deletingLastPathComponent().appendingPathComponent("part-" + UUID().uuidString + ".wav")
            try? FileManager.default.removeItem(at: tmp)
            let input = try AVAudioFile(forReading: from)
            var output: AVAudioFile? = try AVAudioFile(forWriting: tmp, settings: fileSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 1 << 16)!
            while input.framePosition < input.length {
                try input.read(into: buffer)
                if buffer.frameLength == 0 { break }
                try output?.write(from: buffer)
            }
            // Released, so it's closed (written out) before it's moved.
            output = nil
            try? FileManager.default.removeItem(at: to)
            try FileManager.default.moveItem(at: tmp, to: to)
        }
    }

    // MARK: Steps

    private static func decode(asset: AVAsset, track: AVAssetTrack, to url: URL) throws {
        guard let reader = try? AVAssetReader(asset: asset) else { throw Failure(message: "Couldn't read the sound.") }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw Failure(message: "Couldn't read the sound.") }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        var written: AVAudioFramePosition = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            // Lined up with the file's time: silence first if this starts later than where the file has got to.
            let at = AVAudioFramePosition((CMSampleBufferGetPresentationTimeStamp(sample).seconds * rate).rounded())
            if at > written + 1 {
                try writeSilence(Int(at - written), to: file)
                written = at
            }
            let length = CMBlockBufferGetDataLength(block)
            let frames = length / 8
            guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { continue }
            buffer.frameLength = AVAudioFrameCount(frames)
            var data = [Float](repeating: 0, count: frames * 2)
            data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            let l = buffer.floatChannelData![0], r = buffer.floatChannelData![1]
            for i in 0..<frames { l[i] = data[i * 2]; r[i] = data[i * 2 + 1] }
            try file.write(from: buffer)
            written += AVAudioFramePosition(frames)
            try check()
        }
        if reader.status == .failed { throw Failure(message: "Couldn't read the sound.") }
    }

    private static func writeSilence(_ frames: Int, to file: AVAudioFile) throws {
        var left = frames
        while left > 0 {
            let n = min(left, 1 << 15)
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
            b.frameLength = AVAudioFrameCount(n)
            for c in 0..<2 { memset(b.floatChannelData![c], 0, n * 4) }
            try file.write(from: b)
            left -= n
        }
    }

    /// A file through audio units, offline and as fast as it goes, kept in time (their delay taken off) and as long.
    private static func run(_ input: URL, to output: URL, through units: [AVAudioUnit], progress: (Double) -> Void) throws {
        let source = try AVAudioFile(forReading: input)
        let total = source.length
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        var last: AVAudioNode = player
        for u in units {
            engine.attach(u)
            engine.connect(last, to: u, format: format)
            last = u
        }
        engine.connect(last, to: engine.mainMixerNode, format: format)
        let chunk: AVAudioFrameCount = 4096
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: chunk)
        try engine.start()
        player.play()
        // The units' delay, read once they've rendered (before that some say none).
        var delay: AVAudioFramePosition?
        let lead = AVAudioFramePosition(rate * 0.5)
        var out: AVAudioFile? = try AVAudioFile(forWriting: output, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let read = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk)!
        let rendered = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: chunk)!
        var fed: AVAudioFramePosition = 0, made: AVAudioFramePosition = 0, kept: AVAudioFramePosition = 0
        while kept < total {
            // Fed a chunk ahead of what's rendered (silence after the end, to push the last of it through).
            if fed < total + (delay ?? lead) + AVAudioFramePosition(chunk) {
                let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk)!
                if source.framePosition < total {
                    try source.read(into: read, frameCount: chunk)
                    b.frameLength = read.frameLength
                    for c in 0..<2 { memcpy(b.floatChannelData![c], read.floatChannelData![c], Int(read.frameLength) * 4) }
                } else {
                    b.frameLength = chunk
                    for c in 0..<2 { memset(b.floatChannelData![c], 0, Int(chunk) * 4) }
                }
                player.scheduleBuffer(b, completionHandler: nil)
                fed += AVAudioFramePosition(b.frameLength)
            }
            let status = try engine.renderOffline(chunk, to: rendered)
            guard status == .success else { throw Failure(message: "Couldn't process the sound.") }
            if delay == nil { delay = AVAudioFramePosition((units.map { $0.auAudioUnit.latency }.reduce(0, +) * rate).rounded()) }
            let n = AVAudioFramePosition(rendered.frameLength)
            // The units' delay comes off the front; the end stops at the file's length.
            let from = max(0, (delay ?? 0) - made)
            made += n
            let take = min(n - from, total - kept)
            if take > 0 {
                let piece = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(take))!
                piece.frameLength = AVAudioFrameCount(take)
                for c in 0..<2 { memcpy(piece.floatChannelData![c], rendered.floatChannelData![c] + Int(from), Int(take) * 4) }
                try out?.write(from: piece)
                kept += take
            }
            if made % (AVAudioFramePosition(chunk) * 64) == 0 {
                progress(Double(kept) / Double(max(total, 1)))
                try check()
            }
        }
        engine.stop()
        out = nil
    }

    /// How many frames `voice` runs behind `original` (negative: ahead), up to 100 ms either way: where the two line up
    /// best over a few seconds from the middle of the file.
    private static func offset(of voice: URL, against original: URL) throws -> Int {
        let a = try AVAudioFile(forReading: original), b = try AVAudioFile(forReading: voice)
        let span = Int(min(Double(a.length), rate * 6)), reach = Int(rate * 0.1)
        guard span > reach * 4 else { return 0 }
        let start = max(reach, Int(a.length) / 2 - span / 2)
        func mono(_ f: AVAudioFile, from: Int, count: Int) throws -> [Float] {
            f.framePosition = AVAudioFramePosition(max(0, from))
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
            try f.read(into: buf, frameCount: AVAudioFrameCount(count))
            var out = [Float](repeating: 0, count: count)
            let pad = max(0, -from)
            for i in 0..<min(Int(buf.frameLength), count - pad) {
                out[pad + i] = (buf.floatChannelData![0][i] + buf.floatChannelData![1][i]) * 0.5
            }
            return out
        }
        // The detail (differenced twice, which weights the highs): the low end's broad peak would let the lag be a few
        // samples out, and a few samples between the plain and polished voices, mixed by Enhance, cancel the highs.
        func detail(_ x: [Float]) -> [Float] {
            var d = x
            for _ in 0..<2 { for i in stride(from: d.count - 1, to: 0, by: -1) { d[i] -= d[i - 1] }; d[0] = 0 }
            return d
        }
        let orig = detail(try mono(a, from: start, count: span))
        let shifted = detail(try mono(b, from: start - reach, count: span + 2 * reach))
        var result = [Float](repeating: 0, count: 2 * reach + 1)
        vDSP_conv(shifted, 1, orig, 1, &result, 1, vDSP_Length(result.count), vDSP_Length(span))
        var best: Float = 0
        var at: vDSP_Length = 0
        vDSP_maxvi(result, 1, &best, &at, vDSP_Length(result.count))
        return best > 0 ? Int(at) - reach : 0
    }

    /// `input` moved `frames` earlier (later when negative), kept as long.
    private static func shift(_ input: URL, by frames: Int, to output: URL) throws {
        let source = try AVAudioFile(forReading: input)
        let total = source.length
        var out: AVAudioFile? = try AVAudioFile(forWriting: output, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        var written: AVAudioFramePosition = 0
        if frames < 0 {
            try writeSilence(-frames, to: out!)
            written = AVAudioFramePosition(-frames)
        } else {
            source.framePosition = AVAudioFramePosition(frames)
        }
        let n: AVAudioFrameCount = 1 << 15
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        while written < total, source.framePosition < total {
            try source.read(into: buffer, frameCount: min(n, AVAudioFrameCount(total - written)))
            if buffer.frameLength == 0 { break }
            try out?.write(from: buffer)
            written += AVAudioFramePosition(buffer.frameLength)
        }
        if written < total, let o = out { try writeSilence(Int(total - written), to: o) }
        out = nil
    }

    /// The power above 10.5 kHz while the voice is quiet (the recording's hiss up there): the average over the quietest
    /// 15% of the voice's 50 ms stretches, however quiet those are. Without real pauses that's quiet speech, which only
    /// makes the estimate high, so less air goes in, never hiss.
    private static func airInPauses(_ original: URL, while voice: URL, level: Double) throws -> Double {
        let o = try AVAudioFile(forReading: original), v = try AVAudioFile(forReading: voice)
        let n: AVAudioFrameCount = 1 << 14
        let bo = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!, bv = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        let w = 2 * Double.pi * 10500 / rate, alpha = sin(w) / (2 * 0.7071), a0 = 1 + alpha
        let b0 = (1 + cos(w)) / 2 / a0, b1 = -(1 + cos(w)) / a0, b2 = b0, a1 = -2 * cos(w) / a0, a2 = (1 - alpha) / a0
        var z = [Double](repeating: 0, count: 8)
        let window = Int(rate * 0.05)
        var stretches: [(voice: Double, air: Double)] = []
        var voicePower = 0.0, airPower = 0.0, filled = 0
        while o.framePosition < o.length {
            try o.read(into: bo, frameCount: n)
            try v.read(into: bv, frameCount: bo.frameLength)
            let m = Int(min(bo.frameLength, bv.frameLength))
            if m == 0 { break }
            for i in 0..<m {
                let x = Double(bo.floatChannelData![0][i] + bo.floatChannelData![1][i]) * 0.5
                let y1 = b0 * x + b1 * z[0] + b2 * z[1] - a1 * z[2] - a2 * z[3]
                z[1] = z[0]; z[0] = x; z[3] = z[2]; z[2] = y1
                let y = b0 * y1 + b1 * z[4] + b2 * z[5] - a1 * z[6] - a2 * z[7]
                z[5] = z[4]; z[4] = y1; z[7] = z[6]; z[6] = y
                let s = Double(bv.floatChannelData![0][i] + bv.floatChannelData![1][i]) * 0.5
                voicePower += s * s
                airPower += y * y
                filled += 1
                if filled == window {
                    stretches.append((voicePower / Double(window), airPower / Double(window)))
                    voicePower = 0; airPower = 0; filled = 0
                }
            }
        }
        guard !stretches.isEmpty else { return 1e-12 }
        let quietest = stretches.sorted { $0.voice < $1.voice }.prefix(max(1, stretches.count * 15 / 100))
        return quietest.map(\.air).reduce(0, +) / Double(quietest.count)
    }

    /// The analysis bands, octaves centred here (Hz).
    static let bandCentres: [Double] = [125, 250, 500, 1000, 2000, 4000, 8000]
    /// A polished studio voice's balance across them (dB, against 1 kHz): fuller lows, an even middle, a little
    /// presence, rolling off at the top. Matched only part of the way, and never by much.
    static let studioVoice: [Double] = [-1, 3, 3, 0, -3, -5, -11]

    /// `original − voice` to `output`; returns the voice's level in each band (dB, against 1 kHz), from where it speaks.
    private static func subtract(_ original: URL, minus voice: URL, to output: URL) throws -> [Double] {
        let a = try AVAudioFile(forReading: original), b = try AVAudioFile(forReading: voice)
        var out: AVAudioFile? = try AVAudioFile(forWriting: output, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let n = 4096
        let ba = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
        let bb = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
        let log2n = vDSP_Length(12)
        guard let fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { throw Failure(message: "Couldn't analyse the sound.") }
        defer { vDSP_destroy_fftsetup(fft) }
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        var energy = [Double](repeating: 0, count: bandCentres.count)
        var mono = [Float](repeating: 0, count: n)
        var real = [Float](repeating: 0, count: n / 2), imag = [Float](repeating: 0, count: n / 2)
        while a.framePosition < a.length {
            try a.read(into: ba, frameCount: AVAudioFrameCount(n))
            try b.read(into: bb, frameCount: ba.frameLength)
            let frames = Int(min(ba.frameLength, bb.frameLength))
            if frames == 0 { break }
            ba.frameLength = AVAudioFrameCount(frames)
            for c in 0..<2 {
                vDSP_vsub(bb.floatChannelData![c], 1, ba.floatChannelData![c], 1, ba.floatChannelData![c], 1, vDSP_Length(frames))
            }
            try out?.write(from: ba)
            // The voice's spectrum, from stretches where it's speaking.
            guard frames == n else { continue }
            let l = bb.floatChannelData![0], r = bb.floatChannelData![1]
            var power: Float = 0
            for i in 0..<n { mono[i] = (l[i] + r[i]) * 0.5; power += mono[i] * mono[i] }
            guard power / Float(n) > 1e-5 else { continue }
            vDSP_vmul(mono, 1, window, 1, &mono, 1, vDSP_Length(n))
            real.withUnsafeMutableBufferPointer { rp in
                imag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    mono.withUnsafeBufferPointer { m in
                        m.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
                    }
                    vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                }
            }
            let hz = rate / Double(n)
            for (k, centre) in bandCentres.enumerated() {
                let lo = max(1, Int(centre / 1.414 / hz)), hi = min(n / 2 - 1, Int(centre * 1.414 / hz))
                var e = 0.0
                if hi >= lo { for i in lo...hi { e += Double(real[i] * real[i] + imag[i] * imag[i]) } }
                energy[k] += e
            }
        }
        out = nil
        let ref = energy[3] > 0 ? energy[3] : 1
        return energy.map { $0 > 0 ? 10 * log10($0 / ref) : 0 }
    }

    private static func isolation() -> AVAudioUnitEffect {
        let unit = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_AUSoundIsolation,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
        AudioUnitSetParameter(unit.audioUnit, AudioUnitParameterID(kAUSoundIsolationParam_WetDryMixPercent), kAudioUnitScope_Global, 0, 100, 0)
        return unit
    }

    /// The polish's shape at Enhance 100%: rumble and boom cut below about 100 Hz, and broad lifts through the voice's
    /// body (500 Hz), clarity (1.4 kHz), presence (3.2 kHz) and highs. A voice that's already bright (measured against a
    /// studio voice) gets less of the top, never more. (Pushed further, or rebuilt as boosts added onto the voice, it
    /// sounded worse: telephone-like, or simply not as good.)
    private static func equalizer(_ voice: [Double]) -> AVAudioUnitEQ {
        let eq = AVAudioUnitEQ(numberOfBands: 6)
        let shape: [(AVAudioUnitEQFilterType, Float, Float, Float)] = [
            (.highPass, 100, 0.7, 0),
            (.parametric, 500, 1.0, 2.5),
            (.parametric, 1400, 1.2, 5.5),
            (.parametric, 3200, 1.0, 4),
            (.highShelf, 7000, 1.0, 4),
        ]
        for (band, s) in zip(eq.bands, shape) {
            band.filterType = s.0
            band.frequency = s.1
            band.bandwidth = s.2
            band.gain = s.3
            band.bypass = false
        }
        // Already bright: the top eased back by up to 3 dB, a quarter of how much brighter than a studio voice it is.
        let bright = zip(studioVoice, voice).enumerated().filter { bandCentres[$0.offset] >= 2000 }.map { $0.element.1 - $0.element.0 }
        let ease = max(0, min(3, (bright.reduce(0, +) / Double(max(bright.count, 1))) * 0.25))
        let tame = eq.bands[5]
        tame.filterType = .highShelf
        tame.frequency = 4000
        tame.bandwidth = 1
        tame.gain = Float(-ease)
        tame.bypass = ease < 0.1
        return eq
    }

    /// `polished` with the recording's own air (above about 10.5 kHz) added while the voice speaks: the gate follows the
    /// isolated voice, opening over about 10 dB from 25 dB under its usual level, so hiss in the pauses stays out. Only
    /// what's above the recording's own hiss up there is added: the hiss is measured in the pauses first, and where the
    /// air isn't clearly louder than it (a hissy recording), little or none goes in.
    private static func addAir(to polished: URL, from original: URL, while voice: URL, level: Double, to output: URL) throws {
        let hiss = try airInPauses(original, while: voice, level: level)
        let p = try AVAudioFile(forReading: polished), o = try AVAudioFile(forReading: original), v = try AVAudioFile(forReading: voice)
        var out: AVAudioFile? = try AVAudioFile(forWriting: output, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let n: AVAudioFrameCount = 1 << 14
        let bp = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!, bo = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        let bv = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        // A steep high-pass (two RBJ biquads, 10.5 kHz), kept per channel.
        let w = 2 * Double.pi * 10500 / rate, alpha = sin(w) / (2 * 0.7071), a0 = 1 + alpha
        let b0 = (1 + cos(w)) / 2 / a0, b1 = -(1 + cos(w)) / a0, b2 = b0, a1 = -2 * cos(w) / a0, a2 = (1 - alpha) / a0
        var z = [[Double]](repeating: [0, 0, 0, 0], count: 4)
        func hp(_ x: Double, _ k: Int) -> Double {
            let y = b0 * x + b1 * z[k][0] + b2 * z[k][1] - a1 * z[k][2] - a2 * z[k][3]
            z[k] = [x, z[k][0], y, z[k][2]]
            return y
        }
        let attack = exp(-1 / (0.005 * rate)), release = exp(-1 / (0.08 * rate))
        let floor = level - 25
        var follow = 0.0
        // The air's own loudness, followed over about 50 ms, against the hiss's.
        let smooth = exp(-1 / (0.05 * rate))
        var airPower = 0.0
        while p.framePosition < p.length {
            try p.read(into: bp, frameCount: n)
            try o.read(into: bo, frameCount: bp.frameLength)
            try v.read(into: bv, frameCount: bp.frameLength)
            let frames = Int(min(bp.frameLength, bo.frameLength, bv.frameLength))
            if frames == 0 { break }
            bp.frameLength = AVAudioFrameCount(frames)
            for i in 0..<frames {
                let speak = Double(max(abs(bv.floatChannelData![0][i]), abs(bv.floatChannelData![1][i])))
                follow = speak > follow ? speak + (follow - speak) * attack : speak + (follow - speak) * release
                let db = 20 * log10(follow + 1e-9)
                let gate = min(1, max(0, (db - floor) / 10))
                let airL = hp(hp(Double(bo.floatChannelData![0][i]), 0), 2), airR = hp(hp(Double(bo.floatChannelData![1][i]), 1), 3)
                airPower = (airL * airL + airR * airR) / 2 + (airPower - (airL * airL + airR * airR) / 2) * smooth
                // Kept as much as it's above the hiss: none at the hiss's level, all of it at 4 times its power.
                let clean = min(1, max(0, (airPower / max(hiss, 1e-14) - 1) / 3))
                let open = Float(gate * clean)
                bp.floatChannelData![0][i] += Float(airL) * open
                bp.floatChannelData![1][i] += Float(airR) * open
            }
            try out?.write(from: bp)
        }
        out = nil
    }

    /// Words evened out (compressed above the voice's usual level), and the quiet room tail between them eased down.
    private static func dynamics(_ lufs: Double) -> AVAudioUnitEffect {
        let unit = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
        let au = unit.audioUnit
        func set(_ p: Int, _ v: Double) { AudioUnitSetParameter(au, AudioUnitParameterID(p), kAudioUnitScope_Global, 0, AudioUnitParameterValue(v), 0) }
        // Light (it keeps the voice's own life): only the loudest words, gently; the room between words eased down. Pushed
        // harder (denser, a deeper gate) the words' edges turned crunchy.
        set(Int(kDynamicsProcessorParam_Threshold), max(-40, min(0, lufs + 6)))
        set(Int(kDynamicsProcessorParam_HeadRoom), 10)
        set(Int(kDynamicsProcessorParam_ExpansionRatio), 2)
        set(Int(kDynamicsProcessorParam_ExpansionThreshold), max(-80, lufs - 24))
        set(Int(kDynamicsProcessorParam_AttackTime), 0.004)
        set(Int(kDynamicsProcessorParam_ReleaseTime), 0.12)
        return unit
    }

    /// Turned by `db` with a peak limiter at −1 dBTP, so it can't clip.
    private static func scale(_ input: URL, by db: Double, to output: URL) throws {
        let source = try AVAudioFile(forReading: input)
        var out: AVAudioFile? = try AVAudioFile(forWriting: output, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let gain = Float(pow(10, db / 20))
        var limiter = PeakLimiter(ceilingDB: -1)
        let n: AVAudioFrameCount = 1 << 15
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        var dropped = 0
        func emit(_ data: [Float]) throws {
            // The limiter's delay comes off the front.
            let skip = min(data.count / 2, max(0, limiter.latency - dropped))
            dropped += skip
            let frames = data.count / 2 - skip
            guard frames > 0 else { return }
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
            b.frameLength = AVAudioFrameCount(frames)
            for i in 0..<frames { b.floatChannelData![0][i] = data[(skip + i) * 2]; b.floatChannelData![1][i] = data[(skip + i) * 2 + 1] }
            try out?.write(from: b)
        }
        while source.framePosition < source.length {
            try source.read(into: buffer, frameCount: n)
            let frames = Int(buffer.frameLength)
            if frames == 0 { break }
            var data = [Float](repeating: 0, count: frames * 2)
            for i in 0..<frames { data[i * 2] = buffer.floatChannelData![0][i] * gain; data[i * 2 + 1] = buffer.floatChannelData![1][i] * gain }
            limiter.process(&data)
            try emit(data)
        }
        try emit(limiter.flush())
        out = nil
    }
}
