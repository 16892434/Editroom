import AVFoundation
import os
import CoreImage
import QuartzCore

/// Owns the picture's AVPlayer, which swaps freshly built compositions in as the timeline changes,
/// and the sound's AudioStream, which plays the edit's sound as one continuous stream alongside it.
@MainActor
final class PlaybackEngine {
    /// The player being watched (silent: the sound is `audio`'s). While looping it swaps with `spare` at each loop.
    private(set) var player = AVPlayer()
    let audio = AudioStream()
    /// What the sound was last made from, so it's only built and read again when something audible changed.
    private var audioKey: Int?
    private var audioDuration: Double = 0
    private var hasAudio = false
    /// What the picture was last made from, so mute/solo/lock/audio-only edits never rebuild or flush video.
    private var videoKey: Int?
    private(set) var duration: Double = 0
    private(set) var fps: Double = 30
    /// An HDR project: frames are half-float HLG (8-bit would clip and band its highlights).
    private(set) var hdr = false
    private var frameFormat: OSType { hdr ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA }
    private var videoOutput: AVPlayerItemVideoOutput?
    private var signature: Int?
    private var isSeeking = false
    private var seekStartedAt = 0.0
    private var seekRetryCount = 0
    private var lastPausedAt = 0.0
    private var playToken: UInt64 = 0
    private var awaitingAudioStart = false
    private var scheduledStart: (time: Double, host: CMTime, needsSync: Bool)?
    private var targetTime: Double = 0
    private var endObserver: NSObjectProtocol?

    var onEnded: (() -> Void)?
    var isEmpty: Bool { player.currentItem == nil }

    init() {
        for p in [player, spare] { configure(p) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, (note.object as? AVPlayerItem) === self.player.currentItem else { return }
                // Looping with the spare ready: it takes over, with no seek.
                if self.loopsItself {
                    if self.swapAt == nil { self.startSpare(in: 0) }
                    self.swapToSpare()
                    return
                }
                self.audio.stop()
                self.onEnded?()
            }
        }
    }

    /// A picture player: silent, and on the sound's clock, so the two stay together.
    private func configure(_ p: AVPlayer) {
        p.automaticallyWaitsToMinimizeStalling = false
        p.actionAtItemEnd = .pause
        p.isMuted = true
        if let clock = audio.clock { p.sourceClock = clock }
    }

    var isPlaying: Bool { player.rate != 0 || afterSeek == .startPlayback || awaitingAudioStart }
    /// True only while `AVPlayer` itself is actively advancing (excludes waiting for an in-flight seek before Play).
    private var playerRunning: Bool { player.rate != 0 }
    /// A seek is still on its way (testing).
    var seekInFlight: Bool { isSeeking }

    var currentTime: Double {
        if isSeeking || awaitingAudioStart { return targetTime }
        let raw = player.currentTime().seconds
        if let s = scheduledStart {
            let nowHost = CMClockGetTime(CMClockGetHostTimeClock())
            if nowHost < s.host {
                // Hold the playhead at the scheduled start time until `host` arrives so it never dips
                // backwards or flashes the previous position before an internal seek lands.
                return s.time
            }
            let elapsed = (nowHost - s.host).seconds
            if s.needsSync {
                let expected = clamp(s.time + elapsed)
                if raw.isFinite && abs(raw - expected) <= 0.15 {
                    scheduledStart = nil
                    return max(0, raw)
                }
                if elapsed < 0.5 {
                    return expected
                }
            }
            scheduledStart = nil
        }
        return raw.isFinite ? max(0, raw) : targetTime
    }

    /// Rebuilds the player item. Changes that don't alter audio or video skip building that side completely,
    /// and visual tweaks that keep the edit structure only swap `videoComposition`.
    func rebuild(project: Project, media: MediaStore, at time: Double, refresh shouldRefresh: Bool = true) {
        fps = project.fps
        hdr = project.isHDR
        let total = project.duration

        // 1. Always push instant mute/solo and per-track linear gains to `AudioStream` right away.
        audio.setAudible(Dictionary(uniqueKeysWithValues: project.audioTracks.map { ($0.id, project.isAudible($0)) }))
        audio.setTrackGains(Dictionary(uniqueKeysWithValues: project.audioTracks.map { ($0.id, Float(dbToLinear($0.gainDB))) }))

        // 2. Audio: fingerprint BEFORE building `AVMutableComposition` so mute/solo/lock/gain/video-only edits
        //    do zero composition work and never touch running audio readers.
        let audioClips = project.clips.filter { $0.kind == .audio }
        let newAudioKey = Self.audioFingerprint(project: project, audioClips: audioClips, media: media)
        if total <= 0 {
            if audioKey != nil {
                audioKey = nil
                audioDuration = 0
                cancelAudioPrime()
        audio.stop()
                audio.load(nil, mix: nil, duration: 0, tracks: [:])
            }
        } else if newAudioKey != audioKey {
            audioKey = newAudioKey
            audioDuration = total
            let sound = CompositionBuilder.build(project: project, media: media, renderSize: CGSize(width: 16, height: 16),
                                                 includeVideo: false, includeAudio: true, keepAllTracks: true)
            let ducking = project.audioTracks.contains { $0.duckUnder != nil }
            let hasTransitions = project.clips.contains { $0.transitionIn != nil }
            let clipsByTrack = Dictionary(grouping: audioClips, by: \.trackID)
            var lanes: [UUID: AudioStream.LaneConfig] = [:]
            for t in project.audioTracks {
                let compTracks = sound?.audioTracks[t.id] ?? []
                let tClips = clipsByTrack[t.id] ?? []
                // Dominant sample rate by clip length so the reader doesn't resample.
                var lengths: [Double: Double] = [:]
                var needsSpectral = false
                for c in tClips {
                    if abs(c.speed - 1) > 1e-6 || c.isRamped { needsSpectral = true }
                    guard let asset = c.assetID, let rate = media.runtimes[asset]?.audioRate, rate > 0 else { continue }
                    lengths[rate, default: 0] += c.duration
                }
                let rate = lengths.max { $0.value < $1.value }.map(\.key).flatMap { (8000...192_000).contains($0) ? $0 : nil } ?? 48000
                let laneSig = Self.trackAudioSignature(track: t, clips: tClips, project: project, media: media,
                                                       ducking: ducking, hasTransitions: hasTransitions)
                lanes[t.id] = AudioStream.LaneConfig(tracks: compTracks, rate: rate, needsSpectral: needsSpectral,
                                                     signature: laneSig, clipBoost: sound?.audioTrackBoosts[t.id] ?? 1)
            }
            hasAudio = sound?.hasAudio == true
            audio.load(hasAudio ? sound?.composition : nil, mix: sound?.audioMix, duration: total, tracks: lanes)
            if hasAudio {
                AudioKeepAlive.shared.touch()
            } else {
                AudioKeepAlive.shared.stop()
            }
            if !isPlaying, hasAudio { scheduleAudioPrime(at: time, delay: 0.05) }
        } else if abs(audioDuration - total) > 1e-6 {
            audioDuration = total
            audio.setDuration(total)
        }

        // 3. Video: empty timeline tears down the player.
        guard total > 0 else {
            abandonHandoff()
            cancelAudioPrime()
            audio.stop()
            hasAudio = false
            AudioKeepAlive.shared.stop()
            player.replaceCurrentItem(with: nil)
            videoOutput = nil
            dropSpare()
            signature = nil
            videoKey = nil
            instruction = nil
            duration = 0
            isSeeking = false
            // Nothing to show: the last picture goes too, so a viewer that appears now (Magic starting, full
            // screen) is black rather than showing what was there before.
            lastFrame = nil
            lastPlayerFrame = nil
            endScrubFrames()
            return
        }

        // Fingerprint BEFORE building video so mute/solo/lock/audio-only/marker edits skip rebuilding and never
        // reassign `item.videoComposition` on an actively playing player (which would flush the compositor).
        let newVideoKey = Self.videoFingerprint(project: project, media: media, total: total)
        if newVideoKey == videoKey, let item = player.currentItem, item.status != .failed {
            duration = total
            return
        }

        // The picture, silent.
        guard let built = CompositionBuilder.build(project: project, media: media,
                                                   renderSize: CompositionBuilder.previewSize(for: project), includeAudio: false, keepAllTracks: true) else {
            abandonHandoff()
            cancelAudioPrime()
        audio.stop()
            player.replaceCurrentItem(with: nil)
            videoOutput = nil
            dropSpare()
            signature = nil
            videoKey = nil
            instruction = nil
            duration = 0
            isSeeking = false
            lastFrame = nil
            lastPlayerFrame = nil
            endScrubFrames()
            return
        }
        videoKey = newVideoKey
        duration = built.duration
        instruction = built.scrubInstruction
        renderSize = built.videoComposition.renderSize

        if handingOff {
            // The edit waiting to take over changed again: a tweak goes to it, anything else starts over.
            if built.signature == spareSignature, let s = spare.currentItem {
                s.videoComposition = built.videoComposition
                return
            }
            abandonHandoff()
        }

        if built.signature == signature, let item = player.currentItem {
            item.videoComposition = built.videoComposition
            if spareSignature == signature, let s = spare.currentItem {
                s.videoComposition = built.videoComposition
            }
            if !isPlaying && shouldRefresh && (!scrubActive || releaseScrubOnSeek) {
                // A tweak (a grade, say): the frame on screen redrawn with it now, until the player's own lands.
                if redrawShown(at: time) { releaseScrubOnSeek = true }
                refresh(at: time)
            }
            return
        }

        let item = AVPlayerItem(asset: built.composition)
        item.videoComposition = built.videoComposition
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: frameFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        item.add(output)
        if let span = loopSpan { item.forwardPlaybackEndTime = CompositionBuilder.time(span.end) }
        // Playing: the new edit takes over in step with the playhead, with no pause.
        if playerRunning, handOff(item, output: output, signature: built.signature) { return }
        install(item, output: output, signature: built.signature, at: time)
    }

    /// Fingerprint of everything that affects the audio `AVComposition` / `AVAudioMix` (excludes track mute/solo
    /// when nothing ducks, track lock, track gainDB which `AudioStream` applies dynamically, and non-audio edits).
    private static func audioFingerprint(project: Project, audioClips: [Clip], media: MediaStore) -> Int {
        var h = Hasher()
        let ducking = project.audioTracks.contains { $0.duckUnder != nil }
        for t in project.audioTracks {
            h.combine(t.id)
            h.combine(t.duckUnder)
            h.combine(t.duckDB)
            if ducking {
                h.combine(t.muted)
                h.combine(t.solo)
            }
        }
        for c in audioClips {
            h.combine(c)
            if let id = c.assetID, let rt = media.runtimes[id] {
                h.combine(ObjectIdentifier(rt))
                h.combine(rt.reversedAudio != nil)
                h.combine(rt.enhancedAudio != nil)
            } else {
                h.combine(0)
            }
            if ducking, let wf = media.waveform(c) {
                h.combine(wf.peaks.count)
            }
        }
        // Video transitions can crossfade linked audio clips; hash transition-bearing video clips when any exist.
        if project.clips.contains(where: { $0.transitionIn != nil }) {
            for c in project.clips where c.kind == .video {
                h.combine(c.id); h.combine(c.trackID); h.combine(c.linkID)
                h.combine(c.start); h.combine(c.duration); h.combine(c.sourceStart)
                h.combine(c.transitionIn)
            }
        }
        return h.finalize()
    }

    /// Per-track audio signature so `AudioStream` only restarts lanes that actually changed during live playback.
    private static func trackAudioSignature(track: Track, clips: [Clip], project: Project, media: MediaStore,
                                            ducking: Bool, hasTransitions: Bool) -> Int {
        var h = Hasher()
        h.combine(track.id)
        h.combine(track.duckUnder)
        h.combine(track.duckDB)
        if let voice = track.duckUnder {
            if let vt = project.audioTracks.first(where: { $0.id == voice }) {
                h.combine(project.isAudible(vt))
            }
            for vc in project.clips where vc.trackID == voice && vc.kind == .audio {
                h.combine(vc.start); h.combine(vc.duration); h.combine(vc.sourceStart)
                h.combine(vc.gainDB); h.combine(vc.fadeIn); h.combine(vc.fadeOut)
                h.combine(media.waveform(vc)?.peaks.count ?? 0)
            }
        }
        for c in clips {
            h.combine(c)
            if let id = c.assetID, let rt = media.runtimes[id] {
                h.combine(ObjectIdentifier(rt))
                h.combine(rt.reversedAudio != nil)
                h.combine(rt.enhancedAudio != nil)
            }
            if hasTransitions, let link = c.linkID {
                h.combine(project.audioCrossfade(c))
                h.combine(link)
            }
        }
        return h.finalize()
    }

    /// Fingerprint of everything that affects the video `AVComposition` or `AVVideoComposition`.
    private static func videoFingerprint(project: Project, media: MediaStore, total: Double) -> Int {
        var h = Hasher()
        let size = CompositionBuilder.previewSize(for: project)
        h.combine(Int(size.width)); h.combine(Int(size.height))
        h.combine(project.fps); h.combine(project.isHDR)
        h.combine(CompositionBuilder.time(total).value)
        h.combine(BaseVideo.track != nil)
        for t in project.videoTracks {
            h.combine(t.id)
            h.combine(t.hidden)
        }
        for c in project.clips where c.kind != .audio {
            h.combine(c)
            if let id = c.assetID {
                if c.kind == .image {
                    h.combine(media.still(id).map { ObjectIdentifier($0) })
                } else if let rt = media.runtimes[id] {
                    h.combine(ObjectIdentifier(rt))
                } else {
                    h.combine(0)
                }
            }
        }
        h.combine(project.captions)
        if let cap = project.captions, !cap.hidden {
            h.combine(project.captionFixes)
            for c in project.captionedClips {
                h.combine(c.id); h.combine(c.start); h.combine(c.duration); h.combine(c.sourceStart)
                h.combine(c.speed); h.combine(c.ramp); h.combine(c.reversed)
                if let id = c.assetID, let tr = media.transcript(id) {
                    h.combine(tr.words.count)
                    h.combine(tr.language)
                }
            }
        }
        return h.finalize()
    }

    /// The new edit becomes the player's at once, at `time` (a seek, so a moment's pause while playing).
    private func install(_ item: AVPlayerItem, output: AVPlayerItemVideoOutput, signature: Int, at time: Double) {
        let wasRunning = playerRunning
        let wasPendingPlay = afterSeek == .startPlayback || awaitingAudioStart
        playToken &+= 1
        awaitingAudioStart = false
        scheduledStart = nil
        retire()
        dropSpare()
        player.replaceCurrentItem(with: item)
        videoOutput = output
        self.signature = signature
        isSeeking = false
        movePicture(to: time)
        if wasRunning {
            player.playImmediately(atRate: 1)
            // The sound plays on regardless; the picture finds its place in it once the seek lands.
            afterSeek = .pictureToSound
        } else if wasPendingPlay {
            afterSeek = .startPlayback
        }
        if loopSpan != nil { primeSpare() }
    }

    /// Picture and sound start together, a moment from now (time for the sound to be read and queued).
    func play(from overrideTime: Double? = nil) {
        guard player.currentItem != nil else { return }
        cancelAudioPrime()
        endScrubFrames()
        if stillShowing {
            stillShowing = false
            restorePlayerFrame = false
        }
        if isSeeking {
            if CACurrentMediaTime() - seekStartedAt < 1.0 {
                // Wait for the in-flight seek to land cleanly before starting playback rather than calling
                // `playImmediately(atRate: 1)` (which can briefly play from the pre-seek position or cancel the seek).
                if let overrideTime { targetTime = clamp(overrideTime) }
                afterSeek = .startPlayback
                if hasAudio {
                    AudioKeepAlive.shared.touch()
                    audio.prime(at: targetTime)
                }
                return
            }
            // A seek that never completed (e.g. stalled/failed decoder): clear it so playback isn't wedged.
            isSeeking = false
            afterSeek = .none
        }
        let raw = player.currentTime().seconds
        let t = overrideTime.map { clamp($0) } ?? (raw.isFinite ? max(0, raw) : currentTime)
        if overrideTime != nil { targetTime = t }
        playToken &+= 1
        let token = playToken
        awaitingAudioStart = false
        if hasAudio { AudioKeepAlive.shared.touch() }
        // CoreAudio's HAL pulls audio `outputLatency` ahead of when it's heard, so `host` must always be
        // at least `outputLatency` in the future or the opening transient at `t` gets clipped. When
        // `AudioKeepAlive` is warm, the USB/Thunderbolt/speaker IOProc is already running so only a tiny
        // margin is needed; if cold after long idle, add extra headroom for DAC wake-up.
        let lat = audio.outputLatency
        let keepAliveHot = AudioKeepAlive.shared.isWarm
        let dacIdle = !keepAliveHot && (CACurrentMediaTime() - lastPausedAt > 2.0)
        let primed = hasAudio && audio.isPrimed(at: t)
        let margin = primed ? (dacIdle ? 0.035 : 0.014) : (dacIdle ? 0.045 : 0.025)
        let lead = lat + margin
        let host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: lead, preferredTimescale: 1_000_000_000))
        audio.setLoop(loopSpan)

        // Passing `.invalid` when the decoder is already parked at `t` avoids an internal re-seek/preroll on large long-GOP files.
        let parked = raw.isFinite && abs(raw - t) <= 1.2 / max(fps, 1)
        if !hasAudio {
            audio.start(at: t, host: host)
            scheduledStart = (t, host, !parked)
            lastSyncCheck = CACurrentMediaTime()
            player.setRate(1, time: parked ? .invalid : CompositionBuilder.time(t), atHostTime: host)
        } else if primed {
            scheduledStart = (t, host, !parked)
            lastSyncCheck = CACurrentMediaTime()
            player.setRate(1, time: parked ? .invalid : CompositionBuilder.time(t), atHostTime: host)
            audio.start(at: t, host: host) { [weak self] actualHost in
                guard abs((actualHost - host).seconds) > 0.004 else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.playToken == token else { return }
                    self.scheduledStart = (t, actualHost, true)
                    self.lastSyncCheck = CACurrentMediaTime()
                    self.player.setRate(1, time: CompositionBuilder.time(t), atHostTime: actualHost)
                }
            }
        } else {
            // Cold audio start: decode opening PCM first, then launch AVPlayer at the exact `actualHost`
            // `AudioStream` schedules (still `latency + 8ms` ahead) so picture and sound start locked together
            // with zero drift and `checkSoundSync()` never has to yank the playhead backwards.
            awaitingAudioStart = true
            let launchVideo: @MainActor (CMTime) -> Void = { [weak self] actualHost in
                guard let self, self.playToken == token, self.awaitingAudioStart else { return }
                self.awaitingAudioStart = false
                let cur = self.player.currentTime().seconds
                let stillParked = cur.isFinite && abs(cur - t) <= 1.2 / max(self.fps, 1)
                self.scheduledStart = (t, actualHost, !stillParked)
                self.lastSyncCheck = CACurrentMediaTime()
                self.player.setRate(1, time: stillParked ? .invalid : CompositionBuilder.time(t), atHostTime: actualHost)
            }
            audio.start(at: t, host: host) { actualHost in
                Task { @MainActor in launchVideo(actualHost) }
            }
            // Safety fallback: never leave AVPlayer permanently waiting if audio startup stalls.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.playToken == token, self.awaitingAudioStart else { return }
                let nowHost = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: 0.015, preferredTimescale: 1_000_000_000))
                launchVideo(nowHost)
            }
        }
    }

    private var primeWork: DispatchWorkItem?

    private func cancelAudioPrime() {
        primeWork?.cancel()
        primeWork = nil
    }

    /// Pre-primes `AudioStream` at `time` shortly after pausing, seeking, scrubbing, or rebuilding while paused.
    func scheduleAudioPrime(at time: Double, delay: Double = 0.035) {
        cancelAudioPrime()
        guard !isPlaying, duration > 0, hasAudio else { return }
        AudioKeepAlive.shared.touch()
        let target = clamp(time)
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isPlaying, self.duration > 0 else { return }
            self.audio.prime(at: target)
        }
        primeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func pause() {
        player.pause()
        // Where it stopped is where the picture belongs now (frames from elsewhere are kept off; see `take`).
        if !isSeeking && !awaitingAudioStart { targetTime = clamp(currentTime) }
        playToken &+= 1
        awaitingAudioStart = false
        scheduledStart = nil
        retire()
        cancelAudioPrime()
        audio.stop()
        lastPausedAt = CACurrentMediaTime()
        afterSeek = .none
        settleHandoff()
        cancelSwap()
        scheduleAudioPrime(at: targetTime, delay: 0.04)
    }

    /// Updates `targetTime` while paused without issuing a redundant seek when the viewer is already showing that frame.
    func setPausedTime(_ time: Double) {
        guard !isPlaying, !isSeeking else { return }
        targetTime = clamp(time)
        scheduleAudioPrime(at: targetTime, delay: 0.04)
    }

    /// What's done once a seek lands: start synchronized playback (Play pressed during a seek), start sound
    /// where the picture landed (a seek while playing), or put picture in step with sound (live edit).
    private enum AfterSeek { case none, startPlayback, startSound, pictureToSound }
    private var afterSeek = AfterSeek.none

    /// The picture is put in step with the sound as it plays: the sound leads, since a picture moving
    /// a frame can't be seen and a jump in the sound can be heard.
    private func syncPicture() {
        let host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: 0.03, preferredTimescale: 1_000_000_000))
        guard playerRunning, let t = audio.timelineTime(atHost: host) else { syncSound(); return }
        player.setRate(1, time: CompositionBuilder.time(t), atHostTime: host)
    }

    /// The sound starts again in step with the picture as it plays: at the moment, a little from now,
    /// that the picture's own clock says it'll be at.
    private func syncSound() {
        guard playerRunning, let timebase = player.currentItem?.timebase else { return }
        // Far enough ahead for the output's own delay (Bluetooth headphones), so the first sound isn't late.
        let host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: 0.06 + audio.outputLatency, preferredTimescale: 1_000_000_000))
        let t = CMSyncConvertTime(host, from: CMClockGetHostTimeClock(), to: timebase).seconds
        guard t.isFinite else { return }
        audio.setLoop(loopSpan)
        audio.start(at: t, host: host)
    }

    /// Each half second while playing: if the sound has come apart from the picture (more than about a
    /// frame), it's put back in step.
    private var lastSyncCheck = 0.0
    private func checkSoundSync() {
        let now = CACurrentMediaTime()
        guard playerRunning, !isSeeking, scheduledStart == nil, swapAt == nil, now - lastSyncCheck > 0.5 else { return }
        lastSyncCheck = now
        let host = CMClockGetTime(CMClockGetHostTimeClock())
        guard let heard = audio.timelineTime(atHost: host), let timebase = player.currentItem?.timebase else { return }
        let seen = CMSyncConvertTime(host, from: CMClockGetHostTimeClock(), to: timebase).seconds
        if seen.isFinite, abs(heard - seen) > 0.04 { syncPicture() }
    }

    /// Coalescing seek: only one seek is in flight, the latest request always wins. `fast` (scrubbing,
    /// skimming) lets the decoder land on the nearest frame it can show at once, within a little of
    /// the time, rather than decoding up from the last keyframe to the exact frame, which in long-GOP
    /// footage (a 4K screen recording, a phone clip) takes long enough to fall seconds behind a quick
    /// drag. The exact frame follows as soon as the scrub rests (`seek(to:)` again, not fast).
    func seek(to time: Double, fast: Bool = false) {
        settleHandoff()
        cancelAudioPrime()
        playToken &+= 1
        awaitingAudioStart = false
        scheduledStart = nil
        if stillShowing {
            stillShowing = false
            restorePlayerFrame = false
        }
        if playerRunning {
            cancelAudioPrime()
            audio.stop()
            afterSeek = .startSound
        } else if !fast, hasAudio, duration > 0 {
            // Prime opening audio in parallel with AVPlayer's exact seek (e.g. Up/Down cut jumps) so
            // pressing Play right away hits the warm/primed path with zero decode delay.
            AudioKeepAlive.shared.touch()
            audio.prime(at: clamp(time))
        }
        movePicture(to: time, fast: fast)
    }

    /// The picture's seek alone; the sound is left as it is.
    private func movePicture(to time: Double, fast: Bool = false) {
        targetTime = clamp(time)
        exactWanted = !fast
        seekRetryCount = 0
        cancelSwap()
        guard player.currentItem != nil else { return }
        if !isSeeking { performSeek() }
    }

    /// Whether the latest request wants the exact frame, and whether the seek in flight is exact.
    private var exactWanted = true
    private var seekingExact = true

    private var refreshPending = false

    private func refresh(at time: Double) {
        targetTime = clamp(time)
        seekRetryCount = 0
        if isSeeking { refreshPending = true } else { performSeek() }
    }

    private func clamp(_ t: Double) -> Double {
        max(0, min(t, duration - 0.5 / fps))
    }

    private func performSeek() {
        guard let item = player.currentItem else { isSeeking = false; return }
        isSeeking = true
        seekStartedAt = CACurrentMediaTime()
        let t = targetTime
        let exact = exactWanted
        seekingExact = exact
        let slack = exact ? CMTime.zero : CMTime(seconds: 0.75, preferredTimescale: 600)
        player.seek(to: CompositionBuilder.time(t), toleranceBefore: slack, toleranceAfter: slack) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                if abs(self.targetTime - t) > 1e-6 || self.refreshPending || (self.exactWanted && !exact) {
                    self.refreshPending = false
                    self.seekRetryCount = 0
                    self.performSeek()
                } else if !finished, self.seekRetryCount < 2, item.status != .failed {
                    self.seekRetryCount += 1
                    self.performSeek()
                } else {
                    self.seekRetryCount = 0
                    self.isSeeking = false
                    self.seekLanded = CACurrentMediaTime()
                    let action = self.afterSeek
                    self.afterSeek = .none
                    switch action {
                    case .startPlayback: self.play(from: self.targetTime)
                    case .startSound: self.syncSound()
                    case .pictureToSound: self.syncPicture()
                    case .none:
                        if !self.isPlaying { self.scheduleAudioPrime(at: self.targetTime, delay: 0.04) }
                    }
                }
            }
        }
    }

    // MARK: Seamless looping

    /// Looping: a second player waits at the loop's start, already decoded, and starts at the very
    /// moment the first reaches the end (its own clock, not a seek), so the loop has no pause. Then
    /// they swap, and the one that finished goes back to wait at the start for the next time round.
    private var spare = AVPlayer()
    private var spareOutput: AVPlayerItemVideoOutput?
    /// The edit the spare's item was made from (a different one is made again).
    private var spareSignature: Int?
    /// The spare is at the loop's start, decoded, ready to start.
    private var spareReady = false
    private var priming = 0
    /// When the spare is set to start (host time, seconds).
    private var swapAt: Double?

    /// What's being looped while playing (nil: not looping). The player stops itself at its end.
    var loopSpan: (start: Double, end: Double)? {
        didSet {
            guard loopSpan?.start != oldValue?.start || loopSpan?.end != oldValue?.end else { return }
            player.currentItem?.forwardPlaybackEndTime = loopSpan.map { CompositionBuilder.time($0.end) } ?? .invalid
            audio.setLoop(loopSpan)
            if handingOff {
                spare.currentItem?.forwardPlaybackEndTime = loopSpan.map { CompositionBuilder.time($0.end) } ?? .invalid
                return
            }
            if loopSpan == nil { dropSpare() } else { primeSpare() }
        }
    }

    /// Set when the spare takes over: the loop just started again (see `takeWrap`).
    private var wrapped = false

    /// True once after each loop: the playhead goes exactly to the start for that frame, the frame
    /// the viewer is showing, rather than wherever playback has got to by the time it's drawn.
    func takeWrap() -> Bool {
        defer { wrapped = false }
        return wrapped
    }

    /// The loop is taken care of here (the spare is ready, or already starting).
    var loopsItself: Bool { loopSpan != nil && (spareReady || swapAt != nil) }

    /// Each frame while playing: starts the spare just as the loop's end comes, and swaps once it has.
    func serviceLoop() {
        checkSoundSync()
        guard let span = loopSpan, player.currentItem != nil else { return }
        if let at = swapAt {
            if CACurrentMediaTime() >= at { swapToSpare() }
            return
        }
        guard spareReady, playerRunning else { return }
        let left = span.end - player.currentTime().seconds
        if left < 0.25 { startSpare(in: max(0, left)) }
    }

    /// Starts the waiting spare `seconds` from now, on the host clock.
    private func startSpare(in seconds: Double) {
        guard spareReady, swapAt == nil else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let at = CMTimeAdd(now, CMTime(seconds: seconds, preferredTimescale: 1_000_000_000))
        spare.setRate(1, time: .invalid, atHostTime: at)
        swapAt = at.seconds
        spareReady = false
    }

    /// The spare is playing: it becomes the player, and the old one goes to wait at the start.
    private func swapToSpare() {
        guard swapAt != nil else { return }
        swapAt = nil
        playToken &+= 1
        awaitingAudioStart = false
        scheduledStart = nil
        let handover = handingOff
        handingOff = false
        if !handover { wrapped = true }
        let old = player, oldOutput = videoOutput, oldSignature = signature
        isSeeking = false
        if handover { signature = spareSignature }
        player = spare
        videoOutput = spareOutput
        if handover {
            // The old edit plays on until the new one's first picture is out, which can take a few frames
            // after it starts: shown meanwhile, rather than the picture standing still. It's no use to loop with.
            retire()
            retiring = (old, oldOutput, CACurrentMediaTime() + 0.4)
            spare = AVPlayer()
            configure(spare)
            spareOutput = nil
            spareSignature = nil
            if loopSpan != nil { primeSpare() }
        } else {
            spare = old
            spareOutput = oldOutput
            spareSignature = oldSignature
            old.pause()
            primeSpare()
        }
    }

    /// The edit just handed over from, still playing until the new one shows its first picture (or `until`).
    private var retiring: (player: AVPlayer, output: AVPlayerItemVideoOutput?, until: Double)?

    private func retire() {
        guard let r = retiring else { return }
        retiring = nil
        r.player.pause()
        r.player.replaceCurrentItem(with: nil)
    }

    // MARK: Seamless edits while playing

    /// The spare holds a new edit, getting ready to take over from the player (see `handOff`).
    private var handingOff = false
    /// How long the last hand-over's seek and decode took, to judge how far ahead the next one starts.
    private var handoffPrep = 0.06

    /// Waits for `item` and `player` to become `.readyToPlay` using KVO instead of busy-polling on MainActor.
    private func waitReady(_ item: AVPlayerItem, player: AVPlayer, generation: Int) async -> Bool {
        if item.status == .readyToPlay && player.status == .readyToPlay { return true }
        if item.status == .failed || player.status == .failed { return false }
        return await withCheckedContinuation { cont in
            var resumed = false
            var itemObs: NSKeyValueObservation?
            var playerObs: NSKeyValueObservation?
            var timeout: DispatchWorkItem?
            @MainActor func finish(_ ok: Bool) {
                guard !resumed else { return }
                resumed = true
                itemObs?.invalidate(); itemObs = nil
                playerObs?.invalidate(); playerObs = nil
                timeout?.cancel(); timeout = nil
                cont.resume(returning: ok)
            }
            @MainActor func check() {
                if self.priming != generation || item.status == .failed || player.status == .failed { finish(false); return }
                if item.status == .readyToPlay && player.status == .readyToPlay { finish(true) }
            }
            itemObs = item.observe(\.status, options: [.new]) { _, _ in Task { @MainActor in check() } }
            playerObs = player.observe(\.status, options: [.new]) { _, _ in Task { @MainActor in check() } }
            let work = DispatchWorkItem { Task { @MainActor in finish(false) } }
            timeout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
            MainActor.assumeIsolated { check() }
        }
    }

    /// An edit that changes the timeline's structure (a clip moved, added, trimmed) needs a new player
    /// item. While playing, it's readied on the spare a little ahead of the playhead, then started at
    /// the moment the playhead gets there and swapped in, as a loop is: playback never stops. False
    /// when there isn't room ahead to do that (the end is too close); the edit is installed at once.
    private func handOff(_ item: AVPlayerItem, output: AVPlayerItemVideoOutput, signature sig: Int) -> Bool {
        if swapAt != nil { cancelSwap() }
        let now = player.currentTime().seconds
        guard now.isFinite else { return false }
        let end = min(duration, loopSpan?.end ?? .infinity)
        guard now + 0.6 < end - 0.1 else { return false }
        priming += 1
        let generation = priming
        spareReady = false
        spare.pause()
        spare.replaceCurrentItem(with: item)
        // Fast keyframe-only hint so AVPlayer doesn't waste decoder work on frame 0 while loading.
        let hintSlack = CMTime(seconds: 0.5, preferredTimescale: 600)
        spare.seek(to: CompositionBuilder.time(now + max(0.06, handoffPrep * 1.5 + 0.03)),
                   toleranceBefore: hintSlack, toleranceAfter: hintSlack)
        spareOutput = output
        spareSignature = sig
        handingOff = true
        let next = spare
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard await self.waitReady(item, player: next, generation: generation), generation == self.priming else {
                if self.handingOff, generation == self.priming { self.settleHandoff() }
                return
            }
            var lead = max(0.05, self.handoffPrep * 1.5 + 0.025)
            for _ in 0..<3 {
                guard item.status == .readyToPlay, self.isPlaying, generation == self.priming else { break }
                let asked = CACurrentMediaTime()
                let target = self.player.currentTime().seconds + lead
                guard target < end - 0.1 else { break }
                let landed = await next.seek(to: CompositionBuilder.time(target), toleranceBefore: .zero, toleranceAfter: .zero)
                guard generation == self.priming else { return }
                guard landed else { break }
                let ready = await next.preroll(atRate: 1)
                guard generation == self.priming else { return }
                guard ready, self.isPlaying else { break }
                let elapsed = CACurrentMediaTime() - asked
                self.handoffPrep = min(0.8, elapsed)
                // The moment the playing one reaches `target`, read off its own clock (exact, where
                // the time it reports is only near enough).
                let host = CMClockGetHostTimeClock()
                let at = self.player.currentItem?.timebase.map { CMSyncConvertTime(CompositionBuilder.time(target), from: $0, to: host) }
                    ?? CMTimeAdd(CMClockGetTime(host), CMTime(seconds: target - self.player.currentTime().seconds, preferredTimescale: 1_000_000_000))
                if at.isNumeric, at.seconds - CMClockGetTime(host).seconds > 0.01 {
                    next.setRate(1, time: CompositionBuilder.time(target), atHostTime: at)
                    self.swapAt = at.seconds
                    return
                }
                lead = max(lead * 2, self.handoffPrep * 1.6 + 0.05)
            }
            // Couldn't get ahead of the playhead (or playback stopped): put the edit in place now.
            self.settleHandoff()
        }
        return true
    }

    /// A hand-over still waiting is finished at once: the new edit goes in at the playhead.
    private func settleHandoff() {
        guard handingOff, let item = spare.currentItem, let output = spareOutput, let sig = spareSignature else { return }
        let t = player.currentTime().seconds
        handingOff = false
        priming += 1
        swapAt = nil
        spare.pause()
        spare.replaceCurrentItem(with: nil)
        spareOutput = nil
        spareSignature = nil
        install(item, output: output, signature: sig, at: t.isFinite ? t : targetTime)
    }

    /// The edit waiting to take over is out of date: it's dropped, and the player carries on as it was.
    private func abandonHandoff() {
        guard handingOff else { return }
        handingOff = false
        swapAt = nil
        dropSpare()
    }

    /// Stopped or moved before the spare took over: it goes back to waiting.
    private func cancelSwap() {
        guard swapAt != nil else { return }
        swapAt = nil
        spare.pause()
        primeSpare()
    }

    private func dropSpare() {
        priming += 1
        spareReady = false
        if swapAt != nil { spare.pause(); swapAt = nil }
        spare.replaceCurrentItem(with: nil)
        spareOutput = nil
        spareSignature = nil
    }

    /// Puts the spare at the loop's start, decoded and ready to go.
    private func primeSpare() {
        guard let span = loopSpan, let main = player.currentItem else { return }
        priming += 1
        let generation = priming
        spareReady = false
        let item: AVPlayerItem
        if spareSignature == signature, let current = spare.currentItem {
            item = current
        } else {
            item = AVPlayerItem(asset: main.asset)
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: frameFormat,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ])
            item.add(output)
            spare.replaceCurrentItem(with: item)
            spareOutput = output
            spareSignature = signature
        }
        item.videoComposition = main.videoComposition
        item.forwardPlaybackEndTime = CompositionBuilder.time(span.end)
        let player = spare
        Task { @MainActor [weak self] in
            guard let self, await self.waitReady(item, player: player, generation: generation),
                  generation == self.priming else { return }
            let landed = await player.seek(to: CompositionBuilder.time(span.start), toleranceBefore: .zero, toleranceAfter: .zero)
            guard landed, generation == self.priming, player.rate == 0 else { return }
            let ready = await player.preroll(atRate: 1)
            guard ready, generation == self.priming else { return }
            self.spareReady = true
        }
    }

    /// Pulls the newest decoded frame, if one arrived since the last call.
    func pullFrame() -> CVPixelBuffer? {
        if let at = swapAt, CACurrentMediaTime() >= at { swapToSpare() }
        if stillShowing {
            // ALWAYS drain the live player on every display tick — even when `scrubReady` also has a new
            // trim still to show — so `AVPlayerItemVideoOutput` stays hot and `lastPlayerFrame` tracks the
            // live playhead (never staying stale on an earlier clip when the trim handle is released).
            if let output = videoOutput, take(from: output, display: false) != nil {
                lastTaken = CACurrentMediaTime()
                retire()
            } else if let r = retiring {
                if CACurrentMediaTime() > r.until || !isPlaying { retire() }
                else if let o = r.output { _ = take(from: o, display: false) }
            }
            if let ready = scrubReady {
                scrubReady = nil
                lastFrame = ready.buffer
                return ready.buffer
            }
            return nil
        }
        if scrubActive {
            // Deliver the newest scrub frame first so release snap-back appears in ~2ms.
            if let ready = scrubReady {
                scrubReady = nil
                lastFrame = ready.buffer
                shownTime = ready.time
                return ready.buffer
            }
            // After a handle release (`releaseScrubOnSeek`), hand off to AVPlayer only once the exact seek
            // has landed AND a real pixel buffer is ready — never discarding the scrub frame early.
            if releaseScrubOnSeek && !isSeeking,
               let output = videoOutput, let frame = take(from: output) {
                lastTaken = CACurrentMediaTime()
                retire()
                scrubActive = false
                releaseScrubOnSeek = false
                return frame
            }
            // Otherwise keep draining stale player frames quietly so they never flash over the scrub frame.
            if let output = videoOutput, take(from: output, display: false) != nil {
                lastTaken = CACurrentMediaTime()
                retire()
            } else if let r = retiring {
                if CACurrentMediaTime() > r.until || !isPlaying { retire() }
                else if let o = r.output { _ = take(from: o, display: false) }
            }
            return nil
        }
        if let ready = scrubReady {
            scrubReady = nil
            lastFrame = ready.buffer
            shownTime = ready.time
            return ready.buffer
        }
        if restorePlayerFrame {
            restorePlayerFrame = false
            if isPlaying, let output = videoOutput, let live = take(from: output) {
                lastTaken = CACurrentMediaTime()
                retire()
                return live
            }
            // Only fall back to `lastPlayerFrame` when paused or when it is genuinely fresh at the current
            // playhead — never flash a stale frame from an earlier clip during live playback.
            if let back = lastPlayerFrame, !isPlaying || abs(lastPlayerFrameTime - currentTime) < 0.15 {
                lastFrame = back
                return back
            }
        }
        guard let output = videoOutput else { return nil }
        if let frame = take(from: output) {
            lastTaken = CACurrentMediaTime()
            retire()
            return frame
        }
        healIfStuck()
        // The new edit's first picture isn't out yet: the old one's, as it plays on.
        if let r = retiring {
            if CACurrentMediaTime() > r.until || !isPlaying { retire(); return nil }
            if let o = r.output, let frame = take(from: o) { return frame }
        }
        return nil
    }

    // MARK: A frame output that stopped

    /// When the player's frame output last gave the viewer a frame, and when the last seek landed.
    private var lastTaken = 0.0
    private var seekLanded = 0.0
    private var lastHeal = 0.0
    private static let log = Logger(subsystem: "com.wonderassembly.Editroom", category: "playback")

    /// Now and then (rarely, after quick jumps made while playing) the frame output stops handing out frames: the
    /// player plays on and the playhead moves, but the viewer keeps the last picture. Seen as the playhead getting
    /// away from the picture with no new frame for a quarter of a second, a fresh output takes over and the frame
    /// there is asked for again, so it's a moment's hitch rather than a picture that stays stuck. Noted in the
    /// system log (Console, "playback"), so a hitch can be told apart from something else.
    private func healIfStuck() {
        let now = CACurrentMediaTime()
        // Safety valve: if an AVPlayer seek callback was ever dropped, never leave `isSeeking` wedged forever.
        if isSeeking, now - seekStartedAt > 1.5 {
            isSeeking = false
            if afterSeek == .startPlayback {
                afterSeek = .none
                play(from: targetTime)
            }
        }
        guard !stillShowing, scrubReady == nil, !isSeeking, !handingOff, let item = player.currentItem,
              item.status == .readyToPlay, let old = videoOutput else { return }
        guard now - lastHeal > 0.5, now - lastTaken > 0.25 else { return }
        let stuck: Bool
        if playerRunning {
            stuck = abs(currentTime - shownTime) > 0.25
        } else {
            stuck = seekLanded > lastTaken && now - seekLanded > 0.25 && abs(targetTime - shownTime) > 1.5 / max(fps, 1)
        }
        guard stuck else { return }
        lastHeal = now
        let wait = Int((now - lastTaken) * 1000), at = playerRunning ? currentTime : targetTime, shown = shownTime
        Self.log.notice("Viewer stalled \(wait) ms (picture \(shown, format: .fixed(precision: 3)), playhead \(at, format: .fixed(precision: 3))): fresh frame output")
        let fresh = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: frameFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        item.remove(old)
        item.add(fresh)
        videoOutput = fresh
        // Paused: the frame where it is, asked for again.
        if !isPlaying { refresh(at: targetTime) }
    }

    /// The newest frame from `output` for now, if there's one not yet shown.
    private func take(from output: AVPlayerItemVideoOutput, display: Bool = true) -> CVPixelBuffer? {
        let t = output.itemTime(forHostTime: CACurrentMediaTime())
        guard output.hasNewPixelBuffer(forItemTime: t) else { return nil }
        var shown = CMTime.zero
        let frame = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: &shown)
        // Playing, a frame from somewhere else (a player just handed an edit drew one elsewhere before it
        // got to the playhead, or an internal seek hasn't landed yet) is never shown: the last frame stays up instead.
        if playerRunning, frame != nil, shown.isNumeric {
            let tol = 3 / max(fps, 1)
            if (t.isNumeric && abs(shown.seconds - t.seconds) > tol) || (scheduledStart != nil && abs(shown.seconds - currentTime) > tol) {
                return nil
            }
        }
        // Paused (or waiting on an in-flight seek before Play), a frame from anywhere but `targetTime`
        // (one decoded before a pause, arriving after a jump) is dropped too: it would flash the old place for a frame.
        let near = seekingExact ? 2.5 / max(fps, 1) : 0.8
        if !playerRunning, frame != nil, shown.isNumeric, abs(shown.seconds - targetTime) > near {
            Self.log.debug("Dropped a frame from \(shown.seconds, format: .fixed(precision: 3)) (playhead \(self.targetTime, format: .fixed(precision: 3)))")
            return nil
        }
        if frame != nil {
            if display { lastFrame = frame }
            lastPlayerFrame = frame
            if shown.isNumeric {
                shownTime = shown.seconds
                lastPlayerFrameTime = shown.seconds
            }
        }
        return frame
    }

    // MARK: Scrubbing from made-ahead frames

    /// The timeline as the player has it, for compositing scrub frames the same way.
    private var instruction: TimelineInstruction?
    private var renderSize = CGSize(width: 1920, height: 1080)
    private let scrubQueue = DispatchQueue(label: "editroom.scrub", qos: .userInteractive)
    private var scrubBusy = false
    /// The latest scrub frame asked for, waiting for the one being drawn.
    private var scrubNext: (time: Double, pictures: [Int: CIImage], still: CIImage?)?
    /// A drawn scrub frame for the viewer's next refresh.
    private var scrubReady: (buffer: CVPixelBuffer, time: Double)?
    /// Bumped when scrubbing ends, so a frame still being drawn doesn't land over the exact one.
    private var scrubGeneration = 0
    private var scrubPool: CVPixelBufferPool?
    private var scrubPoolSize = CGSize.zero
    private var scrubPoolHDR = false

    /// Shows the frame at `t` composited from made-ahead frames, if every video layer showing then has
    /// them. False when it can't (the player's seek has to do).
    func showScrubFrame(at t: Double, cache: ScrubCache) -> Bool {
        guard let instruction, duration > 0, !isPlaying else { return false }
        let at = clamp(t) + 1e-4
        var pictures: [Int: CIImage] = [:]
        for (i, layer) in instruction.layers.enumerated() where at >= layer.start && at < layer.end {
            switch layer.source {
            case .track, .reversed, .decoded:
                guard let s = layer.scrub, let img = cache.image(s.asset, at: s.time(at: at)) else { return false }
                pictures[i] = img
            default: continue
            }
        }
        scrubActive = true
        releaseScrubOnSeek = false
        scrubNext = (at, pictures, nil)
        drawScrubFrame()
        // The picture belongs here now: a seek still landing somewhere else (the one a pause makes) goes on to here
        // when it lands, and its frame from the old place is kept off the viewer (see `take`).
        targetTime = clamp(t)
        return true
    }

    /// Redraws the frame the player last showed, with the current instruction, from its pictures as they came
    /// from the files. False when they aren't all there (another frame, or a layer added).
    private func redrawShown(at t: Double) -> Bool {
        guard let instruction, let last = TimelineCompositor.lastPictures else { return false }
        let at = clamp(t) + 1e-4
        // The frame showing at the playhead starts at or before it, less than a frame earlier.
        guard last.time <= at + 1e-3, at - last.time < 1 / fps else { return false }
        var pictures: [Int: CIImage] = [:]
        for (i, layer) in instruction.layers.enumerated() where at >= layer.start && at < layer.end {
            switch layer.source {
            case .track, .reversed, .decoded:
                guard let img = last.pictures[layer.clipID] else { return false }
                pictures[i] = img
            default: continue
            }
        }
        guard !pictures.isEmpty else { return false }
        scrubActive = true
        scrubNext = (at, pictures, nil)
        drawScrubFrame()
        return true
    }

    /// The exact frame takes over: nothing drawn from scrub frames lands after this.
    /// One frame of a file filling the viewer (fitted, as the viewer fits the timeline): the new edge
    /// of a clip while it's trimmed. Drawn like a scrub frame, on the GPU straight into the viewer.
    func showStill(_ image: CIImage, orientation: CGImagePropertyOrientation, time: Double) {
        let src = orientation == .up ? image : image.oriented(orientation)
        let e = src.extent
        guard e.width > 0, e.height > 0 else { return }
        let size = renderSize
        let s = min(size.width / e.width, size.height / e.height)
        let fitted = src.transformed(by: CGAffineTransform(a: s, b: 0, c: 0, d: s,
                                                           tx: (size.width - e.width * s) / 2 - e.minX * s,
                                                           ty: (size.height - e.height * s) / 2 - e.minY * s))
        scrubNext = (time, [:], fitted.composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))))
        stillShowing = true
        drawScrubFrame()
    }

    /// A still went up (a trim's edge): when it ends, the player's last frame comes back, since
    /// nothing may have changed to make it draw a new one.
    private var stillShowing = false
    /// A scrub frame (timeline scrub or live keyframe/curve drag) is currently owning the viewer until
    /// `endScrubFrames()` hands back to `AVPlayer`, preventing late seek frames from flickering over it.
    private var scrubActive = false
    /// When true, `scrubActive` stays up while an exact seek runs in the background (so the viewer shows the
    /// destination frame instantly via `ScrubCache`) and hands off to `AVPlayer` as soon as the seek lands.
    private var releaseScrubOnSeek = false
    private var lastPlayerFrame: CVPixelBuffer?
    private var lastPlayerFrameTime: Double = -1
    private var restorePlayerFrame = false

    /// Immediately starts an exact `AVPlayer` seek while keeping the current scrub frame up until it lands.
    func settleAfterScrub(to time: Double) {
        releaseScrubOnSeek = true
        seek(to: time, fast: false)
    }

    func endStill() {
        guard stillShowing else { return }
        stillShowing = false
        endScrubFrames()
        // Immediately return to the live (or paused) player frame on the very next display tick —
        // `lastPlayerFrame` was kept fresh throughout `stillShowing`, so there is zero lag and no stale flash.
        restorePlayerFrame = true
    }

    func endScrubFrames() {
        scrubActive = false
        releaseScrubOnSeek = false
        scrubGeneration += 1
        scrubNext = nil
        scrubReady = nil
    }

    private func drawScrubFrame() {
        guard !scrubBusy, let job = scrubNext, let instruction else { return }
        scrubNext = nil
        scrubBusy = true
        let size = renderSize
        let hdr = instruction.hdr
        if scrubPool == nil || scrubPoolSize != size || scrubPoolHDR != hdr {
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey as String: hdr ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ] as CFDictionary, &pool)
            scrubPool = pool
            scrubPoolSize = size
            scrubPoolHDR = hdr
        }
        let pool = scrubPool
        let generation = scrubGeneration
        scrubQueue.async { [weak self] in
            var buffer: CVPixelBuffer?
            if let pool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
            if let buffer {
                let image = job.still ?? TimelineCompositor.compose(instruction, at: job.time, output: size) { i, _ in job.pictures[i] }
                // Drawn and tagged as the player's frames are, so the viewer shows them in the same colours.
                TimelineCompositor.render(image, to: buffer, size: size, hdr: hdr)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.scrubBusy = false
                    if let buffer, generation == self.scrubGeneration { self.scrubReady = (buffer, job.time) }
                    self.drawScrubFrame()
                }
            }
        }
    }

    /// The time of the frame last handed to the viewer (testing).
    private(set) var shownTime: Double = 0

    /// The most recent frame handed out, so a viewer that appears later can show it straight away.
    private(set) var lastFrame: CVPixelBuffer?

    /// Its tab went behind another: the players, their decoded frames and the sound's renderers are let go.
    /// The next rebuild makes them again.
    func unload() {
        abandonHandoff()
        cancelSwap()
        cancelAudioPrime()
        audio.stop()
        hasAudio = false
        AudioKeepAlive.shared.stop()
        audio.load(nil, mix: nil, duration: 0, tracks: [:])
        audioKey = nil
        audioDuration = 0
        videoKey = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        videoOutput = nil
        dropSpare()
        retire()
        signature = nil
        instruction = nil
        duration = 0
        isSeeking = false
        playToken &+= 1
        awaitingAudioStart = false
        scheduledStart = nil
        afterSeek = .none
        stillShowing = false
        endScrubFrames()
        restorePlayerFrame = false
        lastFrame = nil
        lastPlayerFrame = nil
        scrubPool = nil
        scrubPoolSize = .zero
    }
}
