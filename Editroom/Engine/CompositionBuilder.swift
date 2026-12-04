import AVFoundation
import AppKit
import CoreImage

struct BuiltTimeline {
    let composition: AVComposition
    let videoComposition: AVVideoComposition
    /// Full-timeline instruction used by `PlaybackEngine.showScrubFrame`, while `videoComposition.instructions`
    /// may be split per time interval so AVFoundation only decodes active video tracks.
    let scrubInstruction: TimelineInstruction
    let audioMix: AVAudioMix?
    let duration: Double
    let signature: Int
    let hasAudio: Bool
    /// Each timeline audio track's composition tracks (only tracks with sound on them): one, or more where
    /// sounds overlap under a transition.
    var audioTracks: [UUID: [CMPersistentTrackID]] = [:]
    /// Linear headroom factor (> 1) divided out of `audioMix` so positive track/clip gains aren't clamped
    /// to 1.0 (0 dB) by `AVMutableAudioMixInputParameters`; multiplied back on float PCM in Export/Loudness.
    var audioBoost: Float = 1
    /// Per-track clip headroom factor (> 1) when `keepAllTracks == true` (playback), applied in `AudioStream`.
    var audioTrackBoosts: [UUID: Float] = [:]
}

/// A tiny black movie stretched under everything so the composition always has video to drive rendering.
enum BaseVideo {
    /// The file, its track and the track's length, from the one load.
    private struct Loaded {
        let asset: AVURLAsset
        let track: AVAssetTrack
        let range: CMTimeRange
    }

    /// Loaded once, however many ask at the same time (each tab's editor, the self-test): two loads at once used to
    /// each keep their own file, and could leave the track of the one let go, which can't be read. The base video then
    /// silently dropped out of the composition, and exports stopped at the last clip (a title or solid at the end cut).
    private static let loading = Task<Loaded?, Never> {
        guard let url = Bundle.main.url(forResource: "Base", withExtension: "mp4") else { return nil }
        let a = AVURLAsset(url: url)
        guard let t = try? await a.loadTracks(withMediaType: .video).first,
              let r = try? await t.load(.timeRange) else { return nil }
        return Loaded(asset: a, track: t, range: r)
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded: Loaded?

    static var track: AVAssetTrack? { lock.lock(); defer { lock.unlock() }; return loaded?.track }
    static var range: CMTimeRange { lock.lock(); defer { lock.unlock() }; return loaded?.range ?? .zero }

    static func load() async {
        let l = await loading.value
        lock.lock()
        loaded = l
        lock.unlock()
    }
}

enum CompositionBuilder {
    static let timescale: CMTimeScale = 60000

    static func time(_ seconds: Double) -> CMTime {
        CMTime(value: CMTimeValue((seconds * Double(timescale)).rounded()), timescale: timescale)
    }

    static func frameDuration(fps: Double) -> CMTime {
        let rounded = fps.rounded()
        if abs(fps - rounded) < 0.001 { return CMTime(value: 1, timescale: CMTimeScale(rounded)) }
        // NTSC style rates: 23.976, 29.97, 59.94
        return CMTime(value: 1001, timescale: CMTimeScale((fps * 1.001).rounded()) * 1000)
    }

    static func previewSize(for project: Project) -> CGSize {
        let w = Double(project.width), h = Double(project.height)
        let s = min(1, 1920 / max(w, h))
        return CGSize(width: max(2, (w * s / 2).rounded() * 2), height: max(2, (h * s / 2).rounded() * 2))
    }

    @MainActor
    /// With `reframe`, the sequence is scaled to cover `renderSize` and cropped around that point
    /// (0...1 across and down), for outputs of a different shape.
    /// With `keepAllTracks` (the player), hidden tracks stay in the composition, left out of the picture,
    /// so hiding one changes only the layers and the player takes that as it plays, with no new item
    /// and no pause. Muted and unsoloed tracks keep their sound at their own level: the player silences
    /// each track's sound itself (AudioStream), at once.
    static func build(project: Project, media: MediaStore, renderSize: CGSize,
                      includeVideo: Bool = true, includeAudio: Bool = true, reframe: CGPoint? = nil,
                      keepAllTracks: Bool = false, upscale: Bool = false) -> BuiltTimeline? {
        // The sequence is laid out on `canvas`, then `offset` picks the output's window from it.
        var canvas = renderSize
        var offset = CGPoint.zero
        if let center = reframe, renderSize.height > 0 {
            let pa = project.aspect, oa = renderSize.width / renderSize.height
            if abs(pa - oa) > 0.001 {
                canvas = pa > oa ? CGSize(width: (renderSize.height * pa).rounded(), height: renderSize.height)
                                 : CGSize(width: renderSize.width, height: (renderSize.width / pa).rounded())
                let ox = min(max(0, center.x * canvas.width - renderSize.width / 2), canvas.width - renderSize.width)
                let top = min(max(0, center.y * canvas.height - renderSize.height / 2), canvas.height - renderSize.height)
                // Core Image counts up from the bottom.
                offset = CGPoint(x: ox, y: canvas.height - renderSize.height - top)
            }
        }
        let total = project.duration
        guard total > 0 else { return nil }
        let comp = AVMutableComposition()
        var hasher = Hasher()
        hasher.combine(Int(renderSize.width)); hasher.combine(Int(renderSize.height))
        hasher.combine(project.fps); hasher.combine(time(total).value)
        // HDR (HLG): HDR clips come through composition tracks as they are, SDR clips are read from their files
        // (AVFoundation would brighten them into HDR), and everything is put together in HDR.
        let hdr = project.isHDR
        hasher.combine(hdr)
        hasher.combine(includeVideo); hasher.combine(includeAudio)

        if let base = BaseVideo.track, let t = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try? t.insertTimeRange(BaseVideo.range, of: base, at: .zero)
            t.scaleTimeRange(CMTimeRange(start: .zero, duration: BaseVideo.range.duration), toDuration: time(total))
            hasher.combine(1)
        }

        // Pre-index clips by track (sorted by start) and linked video clips once: turns O(N^2) build into O(N log N).
        let clipsByTrack = Dictionary(grouping: project.clips, by: \.trackID)
            .mapValues { $0.sorted { $0.start < $1.start } }
        let hasTransitions = project.clips.contains { $0.transitionIn != nil }
        let tol = 0.5 / project.fps

        // Video
        var layers: [RenderLayer] = []
        var requiredTracks: [CMPersistentTrackID] = []
        let frame = CGRect(origin: .zero, size: canvas)

        if includeVideo {
            for track in project.videoTracks where keepAllTracks || !track.hidden {
                hasher.combine(track.id)
                let layersBefore = layers.count, tracksBefore = requiredTracks.count
                defer {
                    // A hidden track keeps its place in the composition but adds nothing to the picture.
                    if track.hidden {
                        layers.removeSubrange(layersBefore...)
                        requiredTracks.removeSubrange(tracksBefore...)
                    }
                }
                let clips = clipsByTrack[track.id] ?? []
                // Clips alternate between two composition tracks, so neighbours can overlap in a transition.
                var compTracks: [AVMutableCompositionTrack?] = [nil, nil]
                var cursors: [CMTime] = [.zero, .zero]
                for (index, clip) in clips.enumerated() {
                    let plan: TransitionPlan
                    if hasTransitions && clip.kind != .audio {
                        let prev = index > 0 && clips[index - 1].kind != .audio && abs(clips[index - 1].end - clip.start) <= tol ? clips[index - 1] : nil
                        let next = index + 1 < clips.count && clips[index + 1].kind != .audio && abs(clips[index + 1].start - clip.end) <= tol ? clips[index + 1] : nil
                        plan = project.transitionPlan(clip, previous: prev, next: next)
                    } else {
                        plan = TransitionPlan()
                    }
                    switch clip.kind {
                    case .video where clip.playsBackwards:
                        // Read backwards from the file as it plays; no composition track needed.
                        guard let id = clip.assetID, let rt = media.runtimes[id],
                              let frames = hdr && rt.sourceColor.isHDR ? rt.hdrFrames : rt.reverseFrames,
                              let asset = project.asset(id) else { continue }
                        let length = asset.duration
                        var shown = clip
                        shown.start -= plan.leadIn
                        shown.sourceStart = clip.sourceTime(at: shown.start)
                        hash(shown, media: media, into: &hasher)
                        let limit = Int(max(canvas.width, canvas.height).rounded())
                        let fills = asset.height > 0 && canvas.height > 0 && abs((Double(asset.width) / Double(asset.height)) / Double(canvas.width / canvas.height) - 1) < 0.005
                        layers.append(RenderLayer(clip: clip, source: .reversed(frames, rt.orientation, limit: limit, clock: SourceClock(shown), length: length),
                                                  cube: GradeBaker.cube(for: clip.grade), color: rt.sourceColor, plan: plan,
                                                  scrub: rt.sourceColor.isStandard ? ScrubSource(asset: id, clock: SourceClock(shown), reversedLength: length) : nil,
                                                  fillsCanvas: fills))
                    case .video where clip.assetID.flatMap { media.runtimes[$0] }.map { hdr ? !$0.sourceColor.isHDR : !$0.sourceColor.isStandard } == true:
                        // Read from the file as it plays, so the compositor gets the file's own pixels; no composition
                        // track needed. An SDR project: HDR and Log. An HDR project: SDR and Log.
                        guard let id = clip.assetID, let rt = media.runtimes[id], let frames = rt.reverseFrames else { continue }
                        var shown = clip
                        shown.start -= plan.leadIn
                        if !clip.isFreeze { shown.sourceStart = clip.sourceTime(at: shown.start) }
                        hash(shown, media: media, into: &hasher)
                        let limit = Int(max(canvas.width, canvas.height).rounded())
                        let asset = project.asset(id)
                        let fills = asset.map { $0.height > 0 && canvas.height > 0 && abs((Double($0.width) / Double($0.height)) / Double(canvas.width / canvas.height) - 1) < 0.005 } ?? false
                        layers.append(RenderLayer(clip: clip, source: .decoded(frames, rt.orientation, limit: limit, clock: SourceClock(shown)),
                                                  cube: GradeBaker.cube(for: clip.grade), color: rt.sourceColor, plan: plan,
                                                  scrub: rt.sourceColor.isStandard ? ScrubSource(asset: id, clock: SourceClock(shown)) : nil,
                                                  fillsCanvas: fills))
                    case .video:
                        guard let id = clip.assetID, let rt = media.runtimes[id], let src = rt.videoTrack else { continue }
                        let lane = index % 2
                        if compTracks[lane] == nil {
                            compTracks[lane] = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                            if let ct = compTracks[lane] { requiredTracks.append(ct.trackID) }
                        }
                        // The stretch of media actually shown, including any a transition borrows.
                        var shown = clip
                        shown.start -= plan.leadIn
                        if !clip.isFreeze { shown.sourceStart = clip.sourceTime(at: shown.start) }
                        shown.duration += plan.leadIn + plan.tailOut
                        guard let ct = compTracks[lane], insert(shown, source: src, range: rt.videoRange, into: ct, cursor: &cursors[lane]) else { continue }
                        hash(shown, media: media, into: &hasher)
                        let asset = project.asset(id)
                        let fills = asset.map { $0.height > 0 && canvas.height > 0 && abs((Double($0.width) / Double($0.height)) / Double(canvas.width / canvas.height) - 1) < 0.005 } ?? false
                        layers.append(RenderLayer(clip: clip, source: .track(ct.trackID, rt.orientation), cube: GradeBaker.cube(for: clip.grade), color: rt.sourceColor, plan: plan,
                                                  scrub: rt.sourceColor.isStandard ? ScrubSource(asset: id, clock: SourceClock(shown)) : nil,
                                                  fillsCanvas: fills))
                    case .image:
                        guard let cg = media.still(clip.assetID) else { continue }
                        let img = CIImage(cgImage: cg)
                        let e = img.extent
                        let s = min(frame.width / e.width, frame.height / e.height)
                        let fitted = img.transformed(by: CGAffineTransform(a: s, b: 0, c: 0, d: s,
                                                                           tx: (frame.width - e.width * s) / 2,
                                                                           ty: (frame.height - e.height * s) / 2))
                        let hasAlpha = cg.alphaInfo != .none && cg.alphaInfo != .noneSkipFirst && cg.alphaInfo != .noneSkipLast
                        let fills = !hasAlpha && e.height > 0 && canvas.height > 0 && abs((e.width / e.height) / (canvas.width / canvas.height) - 1) < 0.005
                        layers.append(RenderLayer(clip: clip, source: .image(fitted), cube: GradeBaker.cube(for: clip.grade), plan: plan, fillsCanvas: fills))
                    case .solid:
                        let c = clip.color
                        // Solids aren't graded, like titles: their colour is what's set.
                        layers.append(RenderLayer(clip: clip, source: .color(CIColor(red: c.r, green: c.g, blue: c.b, alpha: c.a)), cube: nil, plan: plan, fillsCanvas: c.a >= 0.999))
                    case .text:
                        guard let img = TextRenderer.image(clip.text, renderSize: canvas) else { continue }
                        // Titles aren't graded (one from before keeps its grade saved, but it isn't drawn), nor are solids.
                        layers.append(RenderLayer(clip: clip, source: .image(img), cube: nil, plan: plan))
                    case .audio:
                        continue
                    }
                }
            }
        }

        // Audio
        var mixParams: [AVMutableAudioMixInputParameters] = []
        var audioTracks: [UUID: [CMPersistentTrackID]] = [:]
        var audioBoost: Float = 1
        var audioTrackBoosts: [UUID: Float] = [:]
        if includeAudio {
            // `AVMutableAudioMixInputParameters` silently clamps any volume > 1.0 (0 dB) to 1.0.
            // Pre-compute the peak linear gain so we can normalize all mix ramps into [0, 1] and
            // restore the exact headroom factor on 32-bit float PCM during export, loudness, and playback.
            if !keepAllTracks {
                var peakGain = 1.0
                for track in project.audioTracks where project.isAudible(track) {
                    let tg = dbToLinear(track.gainDB)
                    for clip in (clipsByTrack[track.id] ?? []) where clip.kind == .audio {
                        peakGain = max(peakGain, tg * dbToLinear(clip.gainDB))
                    }
                }
                audioBoost = Float(peakGain)
            }
            for track in project.audioTracks where keepAllTracks || project.isAudible(track) {
                hasher.combine(track.id)
                let audible = keepAllTracks || project.isAudible(track)
                let clips = (clipsByTrack[track.id] ?? []).filter { $0.kind == .audio }
                // Sounds crossing under a transition overlap, so they take turns on two (or more) composition tracks.
                var rolls: [(track: AVMutableCompositionTrack, params: AVMutableAudioMixInputParameters, cursor: CMTime)] = []
                // Playback (`keepAllTracks`) applies per-track gain dynamically in `AudioStream`, so dragging track
                // gain never rebuilds the composition or restarts audio readers.
                let trackGain = keepAllTracks ? 1.0 : (audible ? dbToLinear(track.gainDB) : 0)
                let headroom: Float
                if keepAllTracks {
                    let clipPeak = clips.reduce(1.0) { max($0, dbToLinear($1.gainDB)) }
                    headroom = Float(clipPeak)
                    if headroom > 1.0001 { audioTrackBoosts[track.id] = headroom }
                } else {
                    headroom = audioBoost
                }
                // Ducking under another track: the level follows that track's sound.
                let duckSpans: [(start: Double, end: Double)]? = !audible ? nil : track.duckUnder.flatMap { voice in
                    guard let v = project.audioTracks.first(where: { $0.id == voice }), project.isAudible(v) else { return nil }
                    return AudioLevels.activity(on: voice, project: project, media: media)
                }
                let duckLow = dbToLinear(track.duckDB)
                for clip in clips {
                    guard clip.speedRange.hi <= 32, clip.speedRange.lo >= 1.0 / 32,
                          let id = clip.assetID, let rt = media.runtimes[id], var src = rt.audioTrack else { continue }
                    var clip = clip
                    var sourceRange = rt.audioRange
                    if clip.playsBackwards {
                        // The reversed sound runs from the end of the file's sound; line it up with the
                        // file's length, which a reversed clip's source time is measured from.
                        guard let r = media.reversedAudio(id), let length = project.asset(id)?.duration else { hasher.combine(-1); continue }
                        clip.sourceStart += r.range.duration.seconds - length
                        clip.ramp = clip.ramp?.shifted(by: r.range.duration.seconds - length)
                        src = r.track
                        sourceRange = r.range
                        hasher.combine(-2)
                    }
                    // Under a transition the sound plays on past its edges, as its picture does.
                    let x = hasTransitions ? project.audioCrossfade(clip) : AudioCrossfade()
                    let edges = clip
                    if x.leadIn > 0 || x.tailOut > 0 {
                        clip.start -= x.leadIn
                        clip.sourceStart = edges.sourceTime(at: clip.start)
                        clip.duration += x.leadIn + x.tailOut
                    }
                    // Voice Isolation: the file's two made-ahead sounds (the voice, everything else), each at its share,
                    // in place of the file's own sound. Until they're made it plays as it was (a rebuild follows).
                    var sources: [(track: AVAssetTrack, range: CMTimeRange, share: Double)] = [(src, sourceRange, 1)]
                    if let e = clip.voiceIsolation, e.on, !clip.playsBackwards {
                        if let stems = media.enhancedAudio(id) {
                            let mix = e.mix
                            sources = zip(stems, [mix.voice, mix.rest]).filter { $0.1 > 0.001 }.map { ($0.0.track, $0.0.range, $0.1) }
                            hasher.combine(e)
                        } else {
                            hasher.combine(-3)
                        }
                    }
                    hash(clip, media: media, into: &hasher)
                    hasher.combine(x)
                    let gain = Float(trackGain * dbToLinear(clip.gainDB)) / headroom
                    let spans = duckSpans ?? []
                    let retimed = abs(clip.speed - 1) > 1e-6 || clip.isRamped
                    for source in sources {
                        let at = time(clip.start)
                        if !rolls.contains(where: { $0.cursor <= at }) {
                            guard let ct = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                            let p = AVMutableAudioMixInputParameters(track: ct)
                            mixParams.append(p)
                            audioTracks[track.id, default: []].append(ct.trackID)
                            rolls.append((ct, p, .zero))
                        }
                        guard let r = rolls.firstIndex(where: { $0.cursor <= at }),
                              insert(clip, source: source.track, range: source.range, into: rolls[r].track, cursor: &rolls[r].cursor) else { continue }
                        let p = rolls[r].params
                        if retimed { p.audioTimePitchAlgorithm = .spectral }
                        // Its volume is set up to its scheduled end (a crossfade's included) even where its media runs out
                        // sooner, and two ramps may never overlap on one track (AVFoundation throws, issue #22): the next
                        // sound starts on this track no earlier.
                        rolls[r].cursor = CMTimeMaximum(rolls[r].cursor, time(clip.end))
                        let gain = gain * Float(source.share)
                        if !spans.isEmpty || !x.isNone {
                            // Breakpoint-based piecewise-linear ramps: fine steps only inside fades, crossfades and
                            // duck attack/release transitions, with single flat ramps across steady stretches.
                            var marks: [Double] = [clip.start, clip.end]
                            func addSteps(from a: Double, to b: Double, step: Double) {
                                let lo = max(clip.start, a), hi = min(clip.end, b)
                                guard hi > lo + 1e-4 else { return }
                                var t = lo
                                while t < hi - 1e-4 { marks.append(t); t += step }
                                marks.append(hi)
                            }
                            if edges.fadeIn > 0 { addSteps(from: edges.start, to: edges.start + edges.fadeIn, step: edges.inCurve == .linear ? edges.fadeIn : 0.05) }
                            if edges.fadeOut > 0 { addSteps(from: edges.end - edges.fadeOut, to: edges.end, step: edges.outCurve == .linear ? edges.fadeOut : 0.05) }
                            if let f = x.fadeIn { addSteps(from: f.start, to: f.end, step: 1.0 / 60) }
                            if let f = x.fadeOut { addSteps(from: f.start, to: f.end, step: 1.0 / 60) }
                            // Only inspect duck spans that overlap this clip (binary/range filter on sorted spans).
                            let relevant = spans.filter { $0.end + 0.5 > clip.start && $0.start - 0.15 < clip.end }
                            for s in relevant {
                                for pt in [s.start - 0.15, s.start, s.end, s.end + 0.5] where pt > clip.start && pt < clip.end {
                                    marks.append(pt)
                                }
                            }
                            marks.sort()
                            // Deduplicate points closer than 1e-4s so AVFoundation never gets a zero-length ramp.
                            var pts: [Double] = []
                            for m in marks where pts.last.map({ m - $0 >= 1e-4 }) ?? true { pts.append(m) }
                            if let last = pts.last, clip.end - last < 1e-4 { pts[pts.count - 1] = clip.end } else if pts.last != clip.end { pts.append(clip.end) }
                            func level(_ t: Double) -> Float {
                                let own = edges.fadeGain(at: min(max(t, edges.start), edges.end))
                                let duck = relevant.isEmpty ? 1 : AudioLevels.duckGain(at: t, spans: relevant, low: duckLow)
                                return gain * Float(own * x.gain(at: t) * duck)
                            }
                            for i in 0..<(pts.count - 1) {
                                let t0 = pts[i], t1 = pts[i + 1]
                                let r0 = time(t0), r1 = time(t1)
                                guard r1 > r0 else { continue }
                                p.setVolumeRamp(fromStartVolume: level(t0), toEndVolume: level(t1), timeRange: CMTimeRange(start: r0, end: r1))
                            }
                            continue
                        }
                        let start = time(clip.start), end = time(clip.end)
                        let fi = min(time(clip.fadeIn), end - start)
                        let fo = min(time(clip.fadeOut), end - start - fi)
                        if fi > .zero {
                            ramp(p, from: start, duration: fi, gain: gain, curve: clip.inCurve, rising: true)
                        }
                        // Held for exactly its own stretch. A plain setVolume isn't kept until the next one: AVFoundation
                        // slides from each to the next, so a clip sharing a composition track with a louder one later
                        // came out louder (the three sounds of an Voice Isolation made that common).
                        if end - fo > start + fi {
                            p.setVolumeRamp(fromStartVolume: gain, toEndVolume: gain, timeRange: CMTimeRange(start: start + fi, end: end - fo))
                        }
                        if fo > .zero {
                            ramp(p, from: end - fo, duration: fo, gain: gain, curve: clip.outCurve, rising: false)
                        }
                    }
                }
            }
        }

        let vc = AVMutableVideoComposition()
        vc.frameDuration = frameDuration(fps: project.fps)
        vc.renderSize = renderSize
        if hdr {
            // HLG in Rec.2020: HDR clips' composition tracks arrive as they are (PQ made HLG).
            vc.customVideoCompositorClass = HDRTimelineCompositor.self
            vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_2020
            vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_2100_HLG
            vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_2020
        } else {
            // The timeline is Rec.709. Only SDR clips go through composition tracks (AVFoundation leaves
            // them as they are); HDR and Log clips are read straight from their files and converted by
            // the compositor (SourceColor), because AVFoundation's conversion of them is inaccurate.
            vc.customVideoCompositorClass = TimelineCompositor.self
            vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        }
        let range = CMTimeRange(start: .zero, duration: CMTimeMaximum(comp.duration, time(total)))
        // Captions: read from what's said in the captioned clips, unless the caption track is hidden.
        var captions: [CaptionLayer] = []
        if includeVideo, let track = project.captions, !track.hidden {
            captions = CaptionRenderer.layers(CaptionLayout.blocks(project) { media.transcript($0.id) }, style: track.style)
        }
        let fullInstruction = TimelineInstruction(timeRange: range, layers: layers, trackIDs: requiredTracks, canvas: canvas, offset: offset,
                                                  captions: captions, upscale: upscale && !hdr, hdr: hdr)
        // Split instructions by active composition tracks when multiple tracks exist, so AVFoundation only
        // decodes tracks visible at the current time instead of keeping every track's decoder running.
        vc.instructions = Self.buildInstructions(range: range, layers: layers, requiredTracks: requiredTracks,
                                                 canvas: canvas, offset: offset, captions: captions,
                                                 upscale: upscale && !hdr, hdr: hdr, fallback: fullInstruction)

        var mix: AVMutableAudioMix?
        if !mixParams.isEmpty {
            mix = AVMutableAudioMix()
            mix?.inputParameters = mixParams
        }

        return BuiltTimeline(composition: comp.copy() as! AVComposition, videoComposition: vc, scrubInstruction: fullInstruction,
                             audioMix: mix, duration: total, signature: hasher.finalize(), hasAudio: !mixParams.isEmpty,
                             audioTracks: audioTracks, audioBoost: audioBoost, audioTrackBoosts: audioTrackBoosts)
    }

    /// Splits the timeline into contiguous intervals whenever the set of active video composition tracks changes,
    /// keeping `requiredSourceTrackIDs` minimal per interval.
    private static func buildInstructions(range: CMTimeRange, layers: [RenderLayer], requiredTracks: [CMPersistentTrackID],
                                          canvas: CGSize, offset: CGPoint, captions: [CaptionLayer],
                                          upscale: Bool, hdr: Bool, fallback: TimelineInstruction) -> [TimelineInstruction] {
        guard requiredTracks.count > 1, range.duration > .zero else { return [fallback] }
        let start = range.start, end = range.end
        var cuts: [CMTime] = [start, end]
        cuts.reserveCapacity(layers.count * 2 + 2)
        for layer in layers {
            if case .track = layer.source {
                let s = CMTimeClampToRange(time(layer.start), range: range)
                let e = CMTimeClampToRange(time(layer.end), range: range)
                if s > start && s < end { cuts.append(s) }
                if e > start && e < end { cuts.append(e) }
            }
        }
        cuts.sort { CMTimeCompare($0, $1) < 0 }
        var unique: [CMTime] = []
        for t in cuts where unique.last.map({ CMTimeCompare(t, $0) > 0 }) ?? true { unique.append(t) }
        guard unique.count > 2 else { return [fallback] }

        // Build spans and coalesce adjacent intervals that require the exact same composition tracks.
        var spans: [(start: CMTime, end: CMTime, tracks: [CMPersistentTrackID], trackSet: Set<CMPersistentTrackID>)] = []
        for i in 0..<(unique.count - 1) {
            let a = unique[i], b = unique[i + 1]
            let aSec = a.seconds, bSec = b.seconds
            var ids: [CMPersistentTrackID] = []
            var seen = Set<CMPersistentTrackID>()
            for layer in layers where layer.end > aSec - 1e-3 && layer.start < bSec + 1e-3 {
                if case .track(let tid, _) = layer.source, seen.insert(tid).inserted { ids.append(tid) }
            }
            if let last = spans.last, last.trackSet == seen {
                spans[spans.count - 1].end = b
            } else {
                spans.append((a, b, ids, seen))
            }
        }
        guard spans.count > 1 else { return [fallback] }
        return spans.map { s in
            let aSec = s.start.seconds, bSec = s.end.seconds
            let subLayers = layers.filter { $0.end > aSec - 1e-3 && $0.start < bSec + 1e-3 }
            let subCaptions = captions.filter { $0.end > aSec - 1e-3 && $0.start < bSec + 1e-3 }
            return TimelineInstruction(timeRange: CMTimeRange(start: s.start, end: s.end), layers: subLayers,
                                       trackIDs: s.tracks, canvas: canvas, offset: offset,
                                       captions: subCaptions, upscale: upscale, hdr: hdr)
        }
    }

    /// Volume ramps are linear, so curved fades are approximated with short linear pieces.
    private static func ramp(_ p: AVMutableAudioMixInputParameters, from start: CMTime, duration: CMTime,
                             gain: Float, curve: FadeCurve, rising: Bool) {
        let pieces = curve == .linear ? 1 : 16
        var t0 = start
        for i in 0..<pieces {
            let x0 = Double(i) / Double(pieces), x1 = Double(i + 1) / Double(pieces)
            let t1 = i == pieces - 1 ? start + duration : start + CMTimeMultiplyByFloat64(duration, multiplier: x1)
            guard t1 > t0 else { continue }
            let v0 = gain * Float(curve.apply(rising ? x0 : 1 - x0))
            let v1 = gain * Float(curve.apply(rising ? x1 : 1 - x1))
            p.setVolumeRamp(fromStartVolume: v0, toEndVolume: v1, timeRange: CMTimeRange(start: t0, end: t1))
            t0 = t1
        }
    }

    @MainActor private static func hash(_ clip: Clip, media: MediaStore, into hasher: inout Hasher) {
        hasher.combine(clip.assetID)
        // The file the item has open: reloaded from disk (a rotated copy saved over it), it's a new one, so the
        // player builds afresh instead of keeping what it made from the old file.
        if let id = clip.assetID, let rt = media.runtimes[id] { hasher.combine(ObjectIdentifier(rt)) }
        hasher.combine(clip.start)
        hasher.combine(clip.duration)
        hasher.combine(clip.sourceStart)
        hasher.combine(clip.speed)
        hasher.combine(clip.reversed)
        hasher.combine(clip.ramp)
    }

    /// Places one clip's media on a composition track, applying speed by scaling the inserted range.
    private static func insert(_ clip: Clip, source: AVAssetTrack, range: CMTimeRange,
                               into track: AVMutableCompositionTrack, cursor: inout CMTime) -> Bool {
        let start = time(clip.start)
        let end = time(clip.end)
        guard start >= cursor, end > start else { return false }
        if clip.isFreeze {
            // One source frame stretched over the whole clip.
            let frame = CMTime(value: 1, timescale: 60)
            var at = time(clip.sourceStart)
            if at < range.start { at = range.start }
            if at + frame > range.end { at = range.end - frame }
            guard at >= range.start else { return false }
            do { try track.insertTimeRange(CMTimeRange(start: at, duration: frame), of: source, at: start) } catch { return false }
            track.scaleTimeRange(CMTimeRange(start: start, duration: frame), toDuration: end - start)
            cursor = end
            return true
        }
        if clip.isRamped { return insertRamped(clip, source: source, range: range, into: track, cursor: &cursor) }
        let unity = abs(clip.speed - 1) < 1e-9
        var srcStart = time(clip.sourceStart)
        var tgtDur = end - start
        var srcDur = unity ? tgtDur : time(clip.duration * clip.speed)
        if srcStart < range.start { srcStart = range.start }
        let available = range.end - srcStart
        guard available > .zero else { return false }
        if srcDur > available {
            srcDur = available
            tgtDur = unity ? available : CMTimeMinimum(tgtDur, CMTimeMultiplyByFloat64(available, multiplier: 1 / clip.speed))
        }
        guard srcDur > .zero, tgtDur > .zero else { return false }
        do {
            try track.insertTimeRange(CMTimeRange(start: srcStart, duration: srcDur), of: source, at: start)
        } catch {
            return false
        }
        if srcDur != tgtDur {
            track.scaleTimeRange(CMTimeRange(start: start, duration: srcDur), toDuration: tgtDur)
        }
        cursor = start + tgtDur
        return true
    }

    /// A ramped clip: its footage in short pieces, each played at its own speed, so the speed
    /// changes smoothly (about every frame through a ramp; one piece where it holds steady).
    private static func insertRamped(_ clip: Clip, source: AVAssetTrack, range: CMTimeRange,
                                     into track: AVMutableCompositionTrack, cursor: inout CMTime) -> Bool {
        guard let ramp = clip.ramp else { return false }
        let start = time(clip.start)
        guard start >= cursor, clip.duration > 0 else { return false }
        let lo = range.start.seconds, hi = range.end.seconds
        let s0 = max(lo, clip.sourceStart)
        let s1 = min(hi, clip.sourceTime(at: clip.end))
        guard s1 > s0 else { return false }
        // Where the footage is cut into pieces: the ramp's marks, and steps through each ramp.
        var cuts = [s0, s1]
        for (a, b) in [(ramp.inFrom, ramp.inTo), (ramp.outFrom, ramp.outTo)] where b > a {
            let steps = max(4, min(90, Int((clip.timelineSpan(from: a, to: b) * 30).rounded(.up))))
            for i in 0...steps { cuts.append(a + (b - a) * Double(i) / Double(steps)) }
        }
        cuts = Array(Set(cuts.filter { $0 >= s0 && $0 <= s1 })).sorted()
        var at = start
        for (a, b) in zip(cuts, cuts.dropFirst()) where b - a > 1e-6 {
            let srcRange = CMTimeRange(start: time(a), end: time(b))
            let end = time(clip.start + clip.timelineSpan(from: clip.sourceStart, to: b))
            guard srcRange.duration > .zero, end > at else { continue }
            do { try track.insertTimeRange(srcRange, of: source, at: at) } catch { return false }
            if srcRange.duration != end - at { track.scaleTimeRange(CMTimeRange(start: at, duration: srcRange.duration), toDuration: end - at) }
            at = end
        }
        cursor = at
        return at > start
    }
}

// MARK: - Text

enum TextRenderer {
    private struct Key: Hashable {
        let style: TextStyle
        let w: Int
        let h: Int
    }

    @MainActor private static var cache: [Key: CIImage] = [:]

    static func font(_ style: TextStyle, size: CGFloat) -> NSFont {
        if !style.fontName.isEmpty {
            let manager = NSFontManager.shared
            if let f = manager.font(withFamily: style.fontName, traits: style.bold ? .boldFontMask : [], weight: 5, size: size) { return f }
            if let f = NSFont(name: style.fontName, size: size) { return f }
        }
        return NSFont.systemFont(ofSize: size, weight: style.bold ? .bold : .regular)
    }

    @MainActor
    static func image(_ style: TextStyle, renderSize: CGSize) -> CIImage? {
        guard !style.string.isEmpty else { return nil }
        let key = Key(style: style, w: Int(renderSize.width), h: Int(renderSize.height))
        if let hit = cache[key] { return hit }

        let pt = CGFloat(style.size) * renderSize.height / 1080
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let c = style.color
        let attr = NSMutableAttributedString(string: style.string, attributes: [
            .font: font(style, size: pt),
            .foregroundColor: NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a),
            .paragraphStyle: para,
        ])
        if let tracking = style.tracking, tracking != 0 {
            track(attr, by: CGFloat(tracking / 100) * pt, width: renderSize.width * 0.94)
        }
        let opts: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let bounds = attr.boundingRect(with: CGSize(width: renderSize.width * 0.94, height: .greatestFiniteMagnitude), options: opts)
        // Sizes given for a 1080-pixel-tall frame, at this one's size.
        let k = renderSize.height / 1080
        let outline = style.showsOutline ? style.outline : nil
        let shadow = style.showsShadow ? style.shadow : nil
        let outlineW = CGFloat(outline?.width ?? 0) * k
        let shadowReach = shadow.map { CGFloat($0.blur * 1.5 + $0.distance) * k } ?? 0
        let pad = ceil(pt * 0.25 + outlineW + shadowReach)
        let tw = ceil(bounds.width), th = ceil(bounds.height)
        let w = Int(tw + pad * 2), h = Int(th + pad * 2)
        guard w > 0, h > 0, w < 16384, h < 16384,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let r = CGRect(x: pad, y: pad, width: tw, height: th)
        if let shadow {
            // One shadow for the letters and their outline together, not one for each.
            let s = shadow.color
            ctx.setShadow(offset: shadow.offset(scale: k), blur: CGFloat(shadow.blur) * k,
                          color: CGColor(srgbRed: s.r, green: s.g, blue: s.b, alpha: CGFloat(shadow.opacity)))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        if let outline, outlineW > 0 {
            // A stroke centred on the letters' edge, drawn under them: what shows outside is half its width.
            let o = outline.color
            let stroke = NSMutableAttributedString(attributedString: attr)
            let all = NSRange(location: 0, length: stroke.length)
            let ns = NSColor(srgbRed: o.r, green: o.g, blue: o.b, alpha: o.a)
            stroke.addAttributes([.foregroundColor: ns, .strokeColor: ns, .strokeWidth: 200 * outlineW / pt], range: all)
            ctx.setLineJoin(.round)
            stroke.draw(with: r, options: opts)
        }
        attr.draw(with: r, options: opts)
        if shadow != nil { ctx.endTransparencyLayer() }
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return nil }

        let cx = style.x * renderSize.width
        let cy = (1 - style.y) * renderSize.height
        let image = CIImage(cgImage: cg).transformed(by: CGAffineTransform(
            translationX: (cx - CGFloat(w) / 2).rounded(), y: (cy - CGFloat(h) / 2).rounded()))
        if cache.count > 64 { cache.removeAll() }
        cache[key] = image
        return image
    }

    /// Spreads the letters by `amount` points on top of the font's kerning, with none after each line's last letter:
    /// tracking follows every letter, so a line ending in it would sit off-centre. Lines that wrap on their own at
    /// `width` get a line break where they wrap first (after the spaces there, so no letter pair changes), so that
    /// taking the tracking off a line's end can't move where the lines wrap.
    @MainActor private static func track(_ attr: NSMutableAttributedString, by amount: CGFloat, width: CGFloat) {
        func isBreak(_ c: unichar) -> Bool { CharacterSet.newlines.contains(UnicodeScalar(c) ?? " ") }
        func isSpace(_ c: unichar) -> Bool { CharacterSet.whitespaces.contains(UnicodeScalar(c) ?? "x") }
        func untrackLineEnds() {
            let s = attr.string as NSString
            var lastLetter: Int?
            func untrack(to end: Int) {
                if let lastLetter { attr.addAttribute(.tracking, value: CGFloat(0), range: NSRange(location: lastLetter, length: end - lastLetter)) }
                lastLetter = nil
            }
            var i = 0
            while i < s.length {
                let c = s.character(at: i)
                if isBreak(c) { untrack(to: i) } else if !isSpace(c) { lastLetter = i }
                i = NSMaxRange(s.rangeOfComposedCharacterSequence(at: i))
            }
            untrack(to: s.length)
        }
        attr.addAttribute(.tracking, value: amount, range: NSRange(location: 0, length: attr.length))
        untrackLineEnds()

        // Where the lines wrap. Narrower by any negative tracking, which a line gets back when its last letter
        // loses it, so a line that only just fits still fits.
        let storage = NSTextStorage(attributedString: attr)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width - max(0, -amount), height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let s = attr.string as NSString
        var wraps: [Int] = []
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, _, _, glyphs, _ in
            let end = NSMaxRange(layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
            if end < s.length, !isBreak(s.character(at: end - 1)) { wraps.append(end) }
        }
        guard !wraps.isEmpty else { return }
        for end in wraps.reversed() { attr.replaceCharacters(in: NSRange(location: end, length: 0), with: "\u{2028}") }
        untrackLineEnds()
    }
}
