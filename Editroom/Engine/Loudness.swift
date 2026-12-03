import AVFoundation

/// Level analysis from the waveform peaks the app already keeps for drawing.
@MainActor
enum AudioLevels {
    /// A clip's typical level in dB, from the peaks over its source range, ignoring near-silence.
    static func envelopeDB(_ c: Clip, media: MediaStore) -> Double? {
        guard let wf = media.waveform(c), !wf.peaks.isEmpty else { return nil }
        let lo = max(0, Int(c.sourceStart * wf.peaksPerSecond))
        let hi = min(wf.peaks.count, Int((c.sourceStart + c.sourceLength) * wf.peaksPerSecond))
        guard hi > lo else { return nil }
        var sum = 0.0, n = 0
        for i in lo..<hi where wf.peaks[i] > 0.003 {
            let v = Double(wf.peaks[i])
            sum += v * v
            n += 1
        }
        guard n > 0 else { return nil }
        return 10 * log10(sum / Double(n))
    }

    /// A clip's loudest peak in dB over its source range.
    static func peakDB(_ c: Clip, media: MediaStore) -> Double? {
        guard let wf = media.waveform(c), !wf.peaks.isEmpty else { return nil }
        let lo = max(0, Int(c.sourceStart * wf.peaksPerSecond))
        let hi = min(wf.peaks.count, Int((c.sourceStart + c.sourceLength) * wf.peaksPerSecond))
        guard hi > lo, let peak = wf.peaks[lo..<hi].max(), peak > 0 else { return nil }
        return 20 * log10(Double(peak))
    }

    /// Stretches of time where a track has sound, for ducking another track under it.
    static func activity(on trackID: UUID, project: Project, media: MediaStore) -> [(start: Double, end: Double)] {
        var spans: [(Double, Double)] = []
        let step = 0.05
        for c in project.clips where c.trackID == trackID && c.kind == .audio {
            guard let wf = media.waveform(c), !wf.peaks.isEmpty else { continue }
            var open: Double?
            var t = c.start
            while t < c.end {
                let src = c.sourceTime(at: t)
                let lo = max(0, Int(src * wf.peaksPerSecond))
                let hi = min(wf.peaks.count - 1, Int(c.sourceTime(at: t + step) * wf.peaksPerSecond))
                var peak: Float = 0
                if hi >= lo { for i in lo...hi { peak = max(peak, wf.peaks[i]) } }
                let active = Double(peak) * dbToLinear(c.gainDB) * c.fadeGain(at: t) > 0.03
                if active, open == nil { open = t }
                if !active, let s = open { spans.append((s, t)); open = nil }
                t += step
            }
            if let s = open { spans.append((s, c.end)) }
        }
        // Short pauses between words don't let the music back up.
        spans.sort { $0.0 < $1.0 }
        var merged: [(start: Double, end: Double)] = []
        for s in spans {
            if let last = merged.last, s.0 - last.end < 0.35 {
                merged[merged.count - 1].end = max(last.end, s.1)
            } else {
                merged.append((s.0, s.1))
            }
        }
        return merged
    }

    /// The ducking gain at a time: down by `amount` while there's activity, easing down just before
    /// it starts and back up after it stops.
    static func duckGain(at t: Double, spans: [(start: Double, end: Double)], low: Double) -> Double {
        let attack = 0.15, release = 0.5
        var g = 1.0
        for s in spans {
            if t < s.start - attack || t > s.end + release { continue }
            let f: Double
            if t < s.start { f = (s.start - t) / attack } else if t > s.end { f = (t - s.end) / release } else { f = 0 }
            g = min(g, low + (1 - low) * f)
        }
        return g
    }
}

/// Integrated loudness (ITU-R BS.1770, as LUFS), sample peak and true peak of a timeline's audio mix or a file.
enum LoudnessMeter {
    struct Result {
        let lufs: Double
        let peakDB: Double
        /// Including peaks between samples (dBTP).
        let truePeakDB: Double
    }

    private struct Biquad {
        let b0, b1, b2, a1, a2: Double
        var z1 = 0.0, z2 = 0.0
        mutating func run(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }
    }

    static func measure(_ built: BuiltTimeline, gainDB: Double = 0, limitDB: Double? = nil) -> Result? {
        let boostDB = built.audioBoost > 1.0001 ? 20 * log10(Double(built.audioBoost)) : 0
        return measure(built.composition, mix: built.audioMix, gainDB: gainDB + boostDB, limitDB: limitDB)
    }

    /// An exported file's sound, as it came out.
    static func measure(file url: URL) -> Result? {
        measure(AVURLAsset(url: url), mix: nil)
    }

    /// `gainDB` and a limiter at `limitDB` are applied as the sound is read, as an export with them would make it.
    static func measure(_ asset: AVAsset, mix: AVAudioMix?, gainDB: Double = 0, limitDB: Double? = nil) -> Result? {
        let tracks = asset.tracks(withMediaType: .audio)
        guard !tracks.isEmpty, let reader = try? AVAssetReader(asset: asset) else { return nil }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        output.audioMix = mix
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        // K-weighting at 48 kHz: a high shelf, then a high-pass.
        func filters() -> [Biquad] {
            [Biquad(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285, a1: -1.69065929318241, a2: 0.73248077421585),
             Biquad(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621)]
        }
        var left = filters(), right = filters()
        // Mean square in 100ms steps; blocks are four steps (400ms, 75% overlap).
        let step = 4800
        var steps: [Double] = []
        var acc = 0.0, count = 0
        var peak: Float = 0, truePeak: Float = 0
        var detector = TruePeakDetector()
        var limiter = limitDB.map { PeakLimiter(ceilingDB: $0) }
        let gain = Float(pow(10, gainDB / 20))
        var finished = false
        while !finished {
            var data: [Float]
            if let sample = output.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
                let length = CMBlockBufferGetDataLength(block)
                data = [Float](repeating: 0, count: length / 4)
                data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
                if gain != 1 { for k in data.indices { data[k] *= gain } }
                limiter?.process(&data)
            } else {
                // The limiter's last moments, and the detector's.
                data = limiter?.flush() ?? []
                data += [Float](repeating: 0, count: TruePeakDetector.half * 2)
                finished = true
            }
            var i = 0
            while i + 1 < data.count {
                let l = data[i], r = data[i + 1]
                peak = max(peak, abs(l), abs(r))
                truePeak = max(truePeak, detector.push(l, r))
                var x = Double(l), y = Double(r)
                x = left[1].run(left[0].run(x))
                y = right[1].run(right[0].run(y))
                acc += x * x + y * y
                count += 1
                if count == step {
                    steps.append(acc / Double(step))
                    acc = 0
                    count = 0
                }
                i += 2
            }
        }
        guard steps.count >= 4 else { return nil }
        var blocks: [Double] = []
        for k in 0...(steps.count - 4) { blocks.append((steps[k] + steps[k + 1] + steps[k + 2] + steps[k + 3]) / 4) }
        func lufs(_ power: Double) -> Double { -0.691 + 10 * log10(max(power, 1e-12)) }
        let absolute = blocks.filter { lufs($0) > -70 }
        guard !absolute.isEmpty else { return nil }
        let relativeGate = lufs(absolute.reduce(0, +) / Double(absolute.count)) - 10
        let gated = absolute.filter { lufs($0) > relativeGate }
        guard !gated.isEmpty else { return nil }
        let integrated = lufs(gated.reduce(0, +) / Double(gated.count))
        func db(_ v: Float) -> Double { v > 0 ? 20 * log10(Double(v)) : -120 }
        return Result(lufs: integrated, peakDB: db(peak), truePeakDB: db(max(truePeak, peak)))
    }
}
