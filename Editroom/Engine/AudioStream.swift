import AVFoundation
import Accelerate
import AppKit
import AudioToolbox
import CoreAudio
import os

/// Playback sound as continuous streams, one per audio track ("lanes"), all on one clock. Each track's
/// sound is read from the edit's composition (AVAssetReader, with the edit's audio mix) and queued on
/// its own audio renderer a little ahead of what's being heard, so changes while playing never stop or
/// swap anything: the next sound queued simply comes from the new edit, carrying on sample for sample.
/// When nothing near the playhead changed, it's the same sound and the join can't be heard. Muting or
/// soloing a track sets its renderer's volume, heard at once.
///
/// Times: the renderers run on the synchronizer's continuous clock ("render time"). Each queued buffer
/// is stamped with render time = timeline time + an offset, which grows by the loop's length each time a
/// loop goes round, so looping is gapless too.
final class AudioStream: @unchecked Sendable {
    let synchronizer = AVSampleBufferRenderSynchronizer()
    private let queue = DispatchQueue(label: "editroom.audio-stream", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var timerRunning = false

    /// Snapshot of playback state and stretch map for lock-free main-thread `timelineTime(atHost:)`.
    private struct SyncState {
        var generation: UInt64 = 0
        var primeGeneration: UInt64 = 0
        var playing = false
        var stretches: [(render: CMTime, offset: CMTime)] = []
        var primedTime: Double?
    }
    private let syncLock = OSAllocatedUnfairLock(initialState: SyncState())

    /// State describing audio buffers already pre-decoded and enqueued while paused (`rate == 0`).
    private struct PrimedState {
        let time: CMTime
        let compositionID: ObjectIdentifier
        let duration: CMTime
    }
    private var primed: PrimedState?

    /// Lock-free check for whether audio is already decoded and sitting in CoreAudio's queue at `t`.
    func isPrimed(at t: Double) -> Bool {
        syncLock.withLock {
            guard !$0.playing, let pt = $0.primedTime else { return false }
            return abs(pt - t) < 0.002
        }
    }

    /// Per-track config passed on `load`.
    struct LaneConfig {
        var tracks: [CMPersistentTrackID]
        var rate: Double
        var needsSpectral: Bool
        var signature: Int
        var clipBoost: Float = 1
    }

    /// How far ahead of what's heard the sound is queued: enough to ride out a busy moment, little
    /// enough that a change is heard soon after it's made. On top of the output's own delay (`latency`).
    private static let ahead = CMTime(seconds: 0.2, preferredTimescale: 48000)
    /// A new reader starts at least this far before where its sound is wanted, and what it reads first is
    /// dropped: a freshly started decoder and resampler take up to about 0.1s to settle, which would click.
    private static let lead = CMTime(seconds: 0.25, preferredTimescale: 48000)
    /// Shorter decoder priming lead for fresh starts from pause (no prior stream to phase-match against).
    private static let startLead = CMTime(seconds: 0.05, preferredTimescale: 48000)

    /// One audio track's sound: its own renderer, and what's queued on it.
    private final class Lane {
        var renderer = AVSampleBufferAudioRenderer()
        /// Its sound in the composition: one track, or more where sounds overlap under a transition.
        var tracks: [CMPersistentTrackID]
        /// The rate its sound is read at: its own (most of its clips'), so the reader doesn't resample.
        /// AVFoundation's resampling can come out a few samples early or late from one reader to the
        /// next, which would be heard where one takes over from another; the renderer resamples instead,
        /// once, as the single stream it is.
        var rate: Double
        var needsSpectral: Bool
        var signature: Int
        /// Extra linear boost above 0 dB (> 1.0) from `track.gainDB`, applied to float PCM buffers before enqueuing.
        var boost: Float = 1
        /// Headroom factor (> 1.0) divided out of `AVAudioMix` when clips on this lane have positive `clip.gainDB`.
        var clipBoost: Float = 1
        var feed: Feed?
        /// Where the last non-silent queued sound ends on `renderer`, in render and timeline time.
        var queuedEnd: (render: CMTime, media: CMTime)?
        /// How far ahead `feed` has been pumped (including skipped silent gap buffers).
        var readEnd: (render: CMTime, media: CMTime)?
        /// Read but not yet queued: sound further ahead than `ahead` (after a silence), held back so an
        /// edit made meanwhile still reaches it.
        var held: (buffer: CMSampleBuffer, render: CMTime, media: CMTime, length: CMTime)?
        /// Set on a live handoff so `pump()` decodes and enqueues the first buffer immediately instead of
        /// waiting for `limit` to catch up to `readEnd`.
        var needsPrime = false

        init(_ config: LaneConfig) {
            tracks = config.tracks
            rate = config.rate
            needsSpectral = config.needsSpectral
            signature = config.signature
            clipBoost = config.clipBoost
        }
    }

    /// How much earlier than it's heard the output needs its sound: next to nothing for the speakers, around
    /// 0.15-0.3s for Bluetooth headphones, which take the sound that long to send. Everything is queued this much
    /// further ahead, or it reaches them late and is dropped: choppy, or silent.
    private var latency = CMTime.zero
    private let latencyLock = OSAllocatedUnfairLock(initialState: 0.0)
    /// The output's delay in seconds, for starting the picture with the sound.
    var outputLatency: Double { latencyLock.withLock { $0 } }

    /// The current output's delay, as macOS reports it.
    private static func measureLatency() -> Double {
        func get<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ fallback: T) -> T {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var value = fallback
            var size = UInt32(MemoryLayout<T>.size)
            return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : fallback
        }
        let device: AudioObjectID = get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                                        kAudioObjectPropertyScopeGlobal, AudioObjectID(0))
        guard device != 0 else { return 0 }
        let rate: Float64 = get(device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 0)
        guard rate > 0 else { return 0 }
        let frames: UInt32 = get(device, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, 0)
            + get(device, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput, 0)
            + get(device, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, 0)
        // Read all output streams (multi-stream devices like Apple Studio Display can expose >1 stream)
        // and take the highest stream latency so we never under-report hardware output delay.
        var streamAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                    mScope: kAudioObjectPropertyScopeOutput,
                                                    mElement: kAudioObjectPropertyElementMain)
        var dataSize: UInt32 = 0
        var streamFrames: UInt32 = 0
        if AudioObjectGetPropertyDataSize(device, &streamAddr, 0, nil, &dataSize) == noErr, dataSize >= MemoryLayout<AudioStreamID>.size {
            let count = Int(dataSize) / MemoryLayout<AudioStreamID>.size
            var streams = [AudioStreamID](repeating: 0, count: count)
            if AudioObjectGetPropertyData(device, &streamAddr, 0, nil, &dataSize, &streams) == noErr {
                for s in streams where s != 0 {
                    streamFrames = max(streamFrames, get(s, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal, 0))
                }
            }
        }
        return min(1, Double(frames + streamFrames) / rate)
    }

    /// Reads the output's delay again (on `queue`).
    private func updateLatency() {
        let seconds = Self.measureLatency()
        latency = CMTime(seconds: seconds, preferredTimescale: 48000)
        latencyLock.withLock { $0 = seconds }
    }

    private struct Feed {
        let reader: AVAssetReader
        let output: AVAssetReaderAudioMixOutput
        /// render time − timeline time for this stretch.
        let offset: CMTime
        /// Sound before this timeline time is the reader settling, not queued.
        let from: CMTime
        /// Where this stretch ends (the loop's end, or the edit's).
        let until: CMTime
        let rate: Double
    }

    // Only touched on `queue`.
    private var composition: AVComposition?
    private var mix: AVAudioMix?
    private var duration = CMTime.zero
    private var loop: (start: CMTime, end: CMTime)?
    /// By timeline track.
    private var lanes: [UUID: Lane] = [:]
    /// Pre-attached idle renderers so dragging a clip onto a brand-new audio track while playing never calls
    /// `synchronizer.addRenderer` mid-playback (which briefly interrupts every other track).
    private static let sparePoolSize = 6
    private var spareRenderers: [AVSampleBufferAudioRenderer] = []
    /// Which tracks are heard (muted and unsoloed ones aren't); a track not listed is.
    private var audible: [UUID: Bool] = [:]
    /// Per-track linear gain (from track.gainDB); attenuation goes straight to renderer.volume, boost (>1) to PCM.
    private var trackGains: [UUID: Float] = [:]
    /// Where each stretch of render time starts, for telling which timeline time is being heard.
    private var stretches: [(render: CMTime, offset: CMTime)] = []
    private var playing = false
    /// The tracks of the last load: a lane of any other track is only waiting to be taken out once stopped.
    private var wanted = Set<UUID>()
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var flushObserver: NSObjectProtocol?

    private static func settings(rate: Double) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    init() {
        let seconds = Self.measureLatency()
        latency = CMTime(seconds: seconds, preferredTimescale: 48000)
        latencyLock.withLock { $0 = seconds }
        // Another output picked (headphones on, off): its delay is read again.
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.updateLatency()
        }
        deviceListener = listener
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        // The output changed under a renderer (another device, or the same one set up again): it throws away what
        // it had queued. Its sound is queued again from just ahead of what's heard, rather than left silent.
        flushObserver = NotificationCenter.default.addObserver(forName: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: nil, queue: nil) { [weak self] note in
            guard let renderer = note.object as? AVSampleBufferAudioRenderer else { return }
            self?.queue.async {
                guard let self, let lane = self.lanes.values.first(where: { $0.renderer === renderer }) else { return }
                self.clearPrime()
                guard self.playing else { return }
                lane.queuedEnd = nil
                self.updateLatency()
                self.join(lane)
            }
        }
        // Starts suspended so idle / background tabs cause zero timer wakeups; resumed on `start()`.
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.pump() }
        timer = t
        // Pre-attach spare renderers so creating new audio tracks while playing needs zero `addRenderer` calls.
        for _ in 0..<Self.sparePoolSize {
            let r = AVSampleBufferAudioRenderer()
            synchronizer.addRenderer(r)
            spareRenderers.append(r)
        }
    }

    deinit {
        if let obs = flushObserver { NotificationCenter.default.removeObserver(obs) }
        if let listener = deviceListener {
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                     mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        }
        if let t = timer {
            if !timerRunning { t.resume() }
            t.cancel()
        }
    }

    /// The clock the sound plays to; the video players follow it too, so picture and sound never drift.
    var clock: CMClock? { synchronizer.timebase.sourceClock }

    // MARK: Called from the main thread

    /// The edit's sound changed (nil: it has none). `tracks` gives each timeline track's sound in the
    /// composition, its rate, and its per-track signature. Playing, only tracks whose signature changed
    /// restart their reader; unchanged tracks keep streaming uninterrupted from their current feed.
    /// Moving a clip vertically from one track to another hands off at the exact queued sample boundary
    /// so there is zero silent dropout and zero double-playback.
    func load(_ composition: AVComposition?, mix: AVAudioMix?, duration: Double,
              tracks: [UUID: LaneConfig]) {
        let mix = mix?.copy() as? AVAudioMix
        queue.async {
            self.composition = composition
            self.mix = mix
            self.duration = CompositionBuilder.time(duration)
            if !self.playing && self.primed != nil { self.clearPrime() }
            let tracks = composition == nil
                ? tracks.mapValues { LaneConfig(tracks: [], rate: 48000.0, needsSpectral: false, signature: $0.signature) }
                : tracks
            self.wanted = Set(tracks.keys)
            // Detect vertical track moves while playing (whether the source or target lane has other clips or is
            // empty): hand off at the active lane's exact `queuedEnd` so the outgoing lane plays out its queued
            // audio without flushing and the receiving lane picks up at the exact next sample.
            var emptying: [Lane] = []
            var joining: [Lane] = []
            var updated: [Lane] = []
            let now = self.synchronizer.currentTime()
            // A track gone: its renderer goes, but only once stopped. Adding or taking out a renderer while the
            // synchronizer plays interrupts every track's sound for a moment, so meanwhile it drains cleanly and
            // once completely finished its already-attached renderer can be recycled into `spareRenderers`.
            for (id, lane) in self.lanes where tracks[id] == nil {
                if self.playing {
                    let wasEmpty = lane.tracks.isEmpty
                    lane.tracks = []
                    if !wasEmpty {
                        emptying.append(lane)
                    } else if lane.feed == nil, lane.queuedEnd.map({ $0.render <= now }) ?? true {
                        // Already finished draining: recycle its warm renderer without detaching from synchronizer.
                        lane.renderer.flush()
                        lane.queuedEnd = nil
                        lane.readEnd = nil
                        self.spareRenderers.append(lane.renderer)
                        self.lanes[id] = nil
                    }
                } else {
                    self.silence(lane)
                    self.synchronizer.removeRenderer(lane.renderer, at: .invalid)
                    self.lanes[id] = nil
                }
            }
            for (id, t) in tracks {
                if let lane = self.lanes[id] {
                    let wasEmpty = lane.tracks.isEmpty
                    let changed = lane.signature != t.signature || lane.rate != t.rate || lane.needsSpectral != t.needsSpectral
                        || abs(lane.clipBoost - t.clipBoost) > 1e-4 || wasEmpty != t.tracks.isEmpty
                    lane.tracks = t.tracks
                    lane.rate = t.rate
                    lane.needsSpectral = t.needsSpectral
                    lane.signature = t.signature
                    lane.clipBoost = t.clipBoost
                    if t.tracks.isEmpty {
                        if self.playing {
                            if !wasEmpty { emptying.append(lane) }
                        } else {
                            self.silence(lane)
                        }
                    } else if self.playing, changed {
                        if wasEmpty { joining.append(lane) } else { updated.append(lane) }
                    }
                } else {
                    let lane = Lane(t)
                    // Only draw from the pre-attached spare pool while playing; when stopped, attaching a fresh
                    // renderer is glitch-free and preserves the full spare pool for the next playback session.
                    if self.playing, let spare = self.spareRenderers.popLast() {
                        lane.renderer = spare
                    } else {
                        self.synchronizer.addRenderer(lane.renderer)
                    }
                    self.applyGain(id, to: lane)
                    self.lanes[id] = lane
                    if self.playing, !t.tracks.isEmpty { joining.append(lane) }
                }
            }
            let minHandoff = self.synchronizer.currentTime() + self.latency + CMTime(seconds: 0.03, preferredTimescale: 48000)
            let hasReceivers = !joining.isEmpty || !updated.isEmpty
            let emptyingEnd = hasReceivers
                ? emptying.compactMap(\.queuedEnd).filter { $0.render > minHandoff }.max(by: { $0.render < $1.render })
                : nil
            let donorEnd = (updated.count + joining.count > 1)
                ? updated.compactMap(\.queuedEnd).filter { $0.render > minHandoff }.max(by: { $0.render < $1.render })
                : nil
            if emptyingEnd != nil {
                // Let emptying lanes play out their already-queued audio without flushing, and preserve
                // `queuedEnd` so a rapid move back to the same lane never enqueues out-of-order timestamps.
                for lane in emptying {
                    lane.feed?.reader.cancelReading()
                    lane.feed = nil
                    lane.held = nil
                    lane.readEnd = nil
                }
            } else {
                for lane in emptying { self.silence(lane) }
            }
            for lane in joining {
                self.continueWithNewSound(lane, minEnd: emptyingEnd, fallbackEnd: donorEnd, minStart: minHandoff, pumpNow: false)
            }
            for lane in updated {
                self.continueWithNewSound(lane, minEnd: emptyingEnd, fallbackEnd: donorEnd, minStart: minHandoff, pumpNow: false)
            }
            if self.playing && (!joining.isEmpty || !updated.isEmpty) { self.pump() }
        }
    }

    /// Updates total timeline duration without restarting active audio readers.
    func setDuration(_ duration: Double) {
        let d = CompositionBuilder.time(duration)
        queue.async { self.duration = d }
    }

    /// A lane with nothing to play: its reading stops and what it had queued goes.
    private func silence(_ lane: Lane) {
        lane.feed?.reader.cancelReading()
        lane.feed = nil
        lane.held = nil
        lane.queuedEnd = nil
        lane.readEnd = nil
        lane.renderer.flush()
    }

    /// Applies audibility (mute/solo) and per-track gain: <= 0 dB goes straight to the hardware renderer volume
    /// (instant, zero latency), while boost above 0 dB (> 1.0) is applied to float PCM buffers in `pump()`.
    private func applyGain(_ id: UUID, to lane: Lane) {
        let linear: Float = audible[id] == false ? 0 : (trackGains[id] ?? 1)
        let vol = min(1, max(0, linear))
        if lane.renderer.volume != vol { lane.renderer.volume = vol }
        lane.boost = linear > 1 ? linear : 1
    }

    /// Which tracks are heard. Takes effect at once.
    func setAudible(_ audible: [UUID: Bool]) {
        queue.async {
            self.audible = audible
            for (id, lane) in self.lanes { self.applyGain(id, to: lane) }
        }
    }

    /// Per-track linear gains (from `track.gainDB`). Attenuation takes effect at once without restarting readers.
    func setTrackGains(_ gains: [UUID: Float]) {
        queue.async {
            self.trackGains = gains
            var boostChanged = false
            for (id, lane) in self.lanes {
                let prev = lane.boost
                self.applyGain(id, to: lane)
                if abs(lane.boost - prev) > 1e-4 { boostChanged = true }
            }
            if !self.playing && boostChanged && self.primed != nil { self.clearPrime() }
        }
    }

    /// What's looped (nil: nothing). Playing, it takes effect from what's queued next.
    func setLoop(_ span: (start: Double, end: Double)?) {
        queue.async {
            let new = span.map { (start: CompositionBuilder.time($0.start), end: CompositionBuilder.time($0.end)) }
            guard new?.start != self.loop?.start || new?.end != self.loop?.end else { return }
            self.loop = new
            if self.playing {
                self.lanes.values.forEach { self.continueWithNewSound($0) }
            } else if let p = self.primed, let new, p.time + self.latency + Self.ahead >= new.end {
                self.clearPrime()
            }
        }
    }

    /// Discards any paused pre-primed buffers (must be called on `queue`).
    private func clearPrime() {
        guard primed != nil else { return }
        primed = nil
        syncLock.withLock { $0.primedTime = nil }
        guard !playing else { return }
        for lane in lanes.values {
            lane.feed?.reader.cancelReading()
            lane.feed = nil
            lane.held = nil
            lane.needsPrime = false
            lane.queuedEnd = nil
            lane.readEnd = nil
            lane.renderer.flush()
        }
    }

    /// Pre-decodes and enqueues the opening stretch of audio at `t` while paused (`rate == 0`) so
    /// pressing Play starts audio immediately on the next hardware cycle with zero decode delay.
    func prime(at t: Double) {
        let (gen, pgen) = syncLock.withLock { state -> (UInt64, UInt64) in
            state.primeGeneration &+= 1
            return (state.generation, state.primeGeneration)
        }
        queue.async {
            guard self.syncLock.withLock({ $0.generation == gen && $0.primeGeneration == pgen }) else { return }
            guard !self.playing, let comp = self.composition else { return }
            let start = CompositionBuilder.time(t)
            guard start < self.duration else { return }
            let compID = ObjectIdentifier(comp)
            if let p = self.primed,
               abs((p.time - start).seconds) < 1e-3,
               p.compositionID == compID,
               p.duration == self.duration {
                return
            }
            for lane in self.lanes.values {
                lane.feed?.reader.cancelReading()
                lane.feed = nil
                lane.held = nil
                lane.needsPrime = false
                lane.queuedEnd = nil
                lane.readEnd = nil
                lane.renderer.flush()
            }
            for r in self.spareRenderers { r.flush() }
            while self.spareRenderers.count < Self.sparePoolSize {
                let r = AVSampleBufferAudioRenderer()
                self.synchronizer.addRenderer(r)
                self.spareRenderers.append(r)
            }
            self.synchronizer.setRate(0, time: start)
            self.stretches = [(start, .zero)]
            for lane in self.lanes.values where !lane.tracks.isEmpty {
                lane.readEnd = (start, start)
                lane.feed = self.makeFeed(lane, from: start, offset: .zero, lead: Self.startLead)
            }
            self.pump(until: start + self.latency + Self.ahead)
            guard self.syncLock.withLock({ $0.generation == gen && $0.primeGeneration == pgen }) else { return }
            self.primed = PrimedState(time: start, compositionID: compID, duration: self.duration)
            self.syncLock.withLock {
                guard $0.generation == gen && $0.primeGeneration == pgen else { return }
                $0.primedTime = start.seconds
            }
        }
    }

    /// Pre-warms idle spare renderers and empty lanes with a 5ms silent buffer so their CoreAudio
    /// output queues are already initialized if a clip is dragged onto them mid-playback.
    private func warmIdleRenderers(at start: CMTime) {
        guard let warmup = Self.makeSilentWarmupBuffer(at: start) else { return }
        for r in spareRenderers where r.isReadyForMoreMediaData {
            r.enqueue(warmup)
        }
        for lane in lanes.values where lane.tracks.isEmpty && lane.renderer.isReadyForMoreMediaData {
            lane.renderer.enqueue(warmup)
        }
    }

    /// Starts the sound at timeline time `t`, heard from host time `host` (the picture starts then too).
    /// `onHostReady` is invoked with the actual `startHost` passed to `synchronizer.setRate(1, ...)` so the
    /// picture player can lock onto the exact same host time even if cold audio decoding pushed `startHost` forward.
    func start(at t: Double, host: CMTime, onHostReady: (@Sendable (CMTime) -> Void)? = nil) {
        // Synchronously invalidate the previous playback generation before hopping to `queue` so
        // `timelineTime(atHost:)` can never return a stale time from a prior playback session while
        // `queue` is still draining or decoding the new start position.
        let gen = syncLock.withLock { state -> UInt64 in
            state.generation &+= 1
            state.playing = false
            state.stretches = []
            state.primedTime = nil
            return state.generation
        }
        queue.async {
            guard self.syncLock.withLock({ $0.generation == gen }) else { return }
            let start = CompositionBuilder.time(t)
            let compID = self.composition.map(ObjectIdentifier.init)
            let usePrimed = !self.playing
                && !self.lanes.values.contains(where: { $0.renderer.status == .failed })
                && (self.primed.map {
                    abs(($0.time - start).seconds) < 0.002
                        && $0.compositionID == compID
                        && $0.duration == self.duration
                } ?? false)
            self.primed = nil
            AudioKeepAlive.shared.setPlaying(true)

            if usePrimed {
                // Opening audio buffers are already sitting in CoreAudio's queue — just start the clock!
                let minHost = CMClockGetTime(CMClockGetHostTimeClock()) + self.latency + CMTime(seconds: 0.008, preferredTimescale: 1_000_000_000)
                let startHost = CMTimeMaximum(host, minHost)
                self.synchronizer.setRate(1, time: start, atHostTime: startHost)
                self.playing = true
                self.stretches = [(start, .zero)]
                self.syncLock.withLock {
                    guard $0.generation == gen else { return }
                    $0.playing = true
                    $0.stretches = self.stretches
                }
                onHostReady?(startHost)
                if !self.timerRunning, let t = self.timer {
                    self.timerRunning = true
                    t.resume()
                }
                self.pump()
                self.warmIdleRenderers(at: start)
                return
            }

            for lane in self.lanes.values {
                lane.feed?.reader.cancelReading()
                lane.renderer.flush()
            }
            for r in self.spareRenderers { r.flush() }
            // Top up the spare pool before starting the synchronizer so creating new tracks while playing
            // never needs `addRenderer` mid-playback.
            if !self.playing {
                while self.spareRenderers.count < Self.sparePoolSize {
                    let r = AVSampleBufferAudioRenderer()
                    self.synchronizer.addRenderer(r)
                    self.spareRenderers.append(r)
                }
            }
            self.synchronizer.setRate(0, time: start)
            self.stretches = [(start, .zero)]
            // Decode and enqueue the opening buffers BEFORE starting the clock so the first buffer never arrives late.
            for lane in self.lanes.values {
                lane.held = nil
                lane.needsPrime = false
                lane.queuedEnd = nil
                lane.readEnd = lane.tracks.isEmpty ? nil : (start, start)
                lane.feed = self.makeFeed(lane, from: start, offset: .zero, lead: Self.startLead)
            }
            self.pump(until: start + self.latency + Self.ahead)
            guard self.syncLock.withLock({ $0.generation == gen }) else { return }
            // Never start the clock closer than `latency + 8ms` after decode finishes, or CoreAudio's HAL
            // render callback will already be past `start` and clip the opening audio transient.
            let minHost = CMClockGetTime(CMClockGetHostTimeClock()) + self.latency + CMTime(seconds: 0.008, preferredTimescale: 1_000_000_000)
            let startHost = CMTimeMaximum(host, minHost)
            // Render time is timeline time at the start.
            self.synchronizer.setRate(1, time: start, atHostTime: startHost)
            self.playing = true
            self.syncLock.withLock {
                guard $0.generation == gen else { return }
                $0.playing = true
                $0.stretches = self.stretches
            }
            onHostReady?(startHost)
            if !self.timerRunning, let t = self.timer {
                self.timerRunning = true
                t.resume()
            }
            self.warmIdleRenderers(at: start)
        }
    }

    func stop() {
        // Synchronously clear `playing` so `timelineTime(atHost:)` returns nil immediately even if `queue`
        // is busy decoding from the prior playback session.
        syncLock.withLock { state in
            state.generation &+= 1
            state.playing = false
            state.stretches = []
            state.primedTime = nil
        }
        AudioKeepAlive.shared.setPlaying(false)
        queue.async {
            self.playing = false
            self.primed = nil
            self.synchronizer.rate = 0
            if self.timerRunning, let t = self.timer {
                self.timerRunning = false
                t.suspend()
            }
            // Renderers of tracks that went while playing go now (or return to the spare pool).
            for (id, lane) in self.lanes where !self.wanted.contains(id) {
                lane.renderer.flush()
                if self.spareRenderers.count < Self.sparePoolSize {
                    self.spareRenderers.append(lane.renderer)
                } else {
                    self.synchronizer.removeRenderer(lane.renderer, at: .invalid)
                }
                self.lanes[id] = nil
            }
            // Refill spare pool while stopped so future new tracks added during playback never glitch.
            while self.spareRenderers.count < Self.sparePoolSize {
                let r = AVSampleBufferAudioRenderer()
                self.synchronizer.addRenderer(r)
                self.spareRenderers.append(r)
            }
            for r in self.spareRenderers { r.flush() }
            for lane in self.lanes.values {
                lane.feed?.reader.cancelReading()
                lane.feed = nil
                lane.held = nil
                lane.needsPrime = false
                lane.renderer.flush()
                lane.queuedEnd = nil
                lane.readEnd = nil
            }
            self.stretches = []
        }
    }

    /// The timeline time being heard at host time `host` (nil while stopped), for checking against the picture.
    /// Lock-free with respect to `queue`, so the main thread never stalls on `AVAssetReader` I/O or decoding.
    func timelineTime(atHost host: CMTime) -> Double? {
        let state = syncLock.withLock { $0 }
        guard state.playing else { return nil }
        let render = CMSyncConvertTime(host, from: CMClockGetHostTimeClock(), to: synchronizer.timebase)
        guard let stretch = state.stretches.last(where: { $0.render <= render }) ?? state.stretches.first else { return nil }
        return (render - stretch.offset).seconds
    }

    // MARK: On the queue

    private func stretch(at render: CMTime) -> (render: CMTime, offset: CMTime)? {
        stretches.last(where: { $0.render <= render }) ?? stretches.first
    }

    /// The sound queued on a lane from here on is read from the current edit (and loop): what's already
    /// queued plays out, and the new sound follows it exactly. When another lane is handing off audio
    /// (`minEnd` from an emptying lane, or `fallbackEnd` from an active updated lane for an idle receiver),
    /// the new feed starts at that exact sample boundary so there is zero silent dropout and zero overlap.
    private func continueWithNewSound(
        _ lane: Lane,
        minEnd: (render: CMTime, media: CMTime)? = nil,
        fallbackEnd: (render: CMTime, media: CMTime)? = nil,
        minStart: CMTime? = nil,
        pumpNow: Bool = true
    ) {
        lane.feed?.reader.cancelReading()
        lane.feed = nil
        lane.held = nil
        guard !lane.tracks.isEmpty else { return }
        let floor = minStart ?? (synchronizer.currentTime() + latency + CMTime(seconds: 0.03, preferredTimescale: 48000))
        let own = lane.queuedEnd.flatMap { $0.render > floor ? $0 : nil }
        let end: (render: CMTime, media: CMTime)?
        if let own {
            end = (minEnd.map { $0.render > own.render ? $0 : own }) ?? own
        } else {
            end = minEnd ?? fallbackEnd
        }
        // A lane that has run out (its sound ended) and has no handoff boundary starts just ahead of what's heard.
        guard let end else {
            join(lane, pumpNow: pumpNow)
            return
        }
        lane.readEnd = end
        lane.needsPrime = true
        lane.feed = makeFeed(lane, from: end.media, offset: end.render - end.media)
        if pumpNow { pump() }
    }

    /// A lane joins in while playing: its sound starts a moment ahead of what's being heard.
    private func join(_ lane: Lane, pumpNow: Bool = true) {
        guard !lane.tracks.isEmpty else { return }
        let at = synchronizer.currentTime() + latency + CMTime(seconds: 0.1, preferredTimescale: 48000)
        guard let stretch = stretch(at: at) else { return }
        let media = at - stretch.offset
        lane.feed?.reader.cancelReading()
        lane.held = nil
        lane.readEnd = (at, media)
        lane.feed = makeFeed(lane, from: media, offset: stretch.offset)
        if pumpNow { pump() }
    }

    /// A reader of a lane's sound from timeline time `start`, to the loop's end or the edit's.
    private func makeFeed(_ lane: Lane, from start: CMTime, offset: CMTime, lead: CMTime = AudioStream.lead) -> Feed? {
        guard let composition else { return nil }
        let tracks = lane.tracks.compactMap { composition.track(withTrackID: $0) }
        guard !tracks.isEmpty else { return nil }
        var start = start
        var offset = offset
        if let loop, start >= loop.end - CMTime(seconds: 1 / lane.rate, preferredTimescale: 96000) {
            // At the loop's end: on round to its start.
            offset = offset + (loop.end - loop.start)
            start = loop.start
        }
        let end = loop.map { min($0.end, duration) } ?? duration
        guard end > start, let reader = try? AVAssetReader(asset: composition) else { return nil }
        // Read on a little past a loop's end and cut there here: a reader's last moments before the end
        // of what it's asked for come out slightly differently, which would differ from a join's.
        let readEnd = min(duration, end + Self.lead)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: Self.settings(rate: lane.rate))
        let own = AVMutableAudioMix()
        own.inputParameters = mix?.inputParameters.filter { lane.tracks.contains($0.trackID) } ?? []
        output.audioMix = own
        // Spectral FFT pitch/time processing is only needed when a track has retimed/ramped clips.
        if lane.needsSpectral { output.audioTimePitchAlgorithm = .spectral }
        // Queued buffers stay with the renderer while the reader reads on, so each gets its own copy.
        output.alwaysCopiesSampleData = true
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        // On a tenth of a second from the timeline's start (a whole number of samples at every usual
        // rate), as every reader of this edit starts, so any that does resample does so alike.
        let readStart = CMTime(value: CMTimeValue(max(0, ((start - lead).seconds * 10).rounded(.down))), timescale: 10)
        reader.timeRange = CMTimeRange(start: readStart, end: readEnd)
        guard reader.startReading() else { return nil }
        if stretches.last?.offset != offset {
            stretches.append((start + offset, offset))
            if stretches.count > 8 { stretches.removeFirst(stretches.count - 8) }
            syncLock.withLock { $0.stretches = self.stretches }
        }
        return Feed(reader: reader, output: output, offset: offset, from: start, until: end, rate: lane.rate)
    }

    /// Keeps every lane topped up to `ahead` of what's being heard (or up to `customLimit` when priming).
    private func pump(until customLimit: CMTime? = nil) {
        guard playing || customLimit != nil else { return }
        let limit = customLimit ?? (synchronizer.currentTime() + latency + Self.ahead)
        for lane in lanes.values {
            // A renderer that has failed (the output turned it down): a fresh one in its place, picking up just
            // ahead of what's heard, rather than silence until Editroom is opened again.
            if lane.renderer.status == .failed {
                let volume = lane.renderer.volume
                synchronizer.removeRenderer(lane.renderer, at: .invalid)
                lane.renderer = AVSampleBufferAudioRenderer()
                lane.renderer.volume = volume
                synchronizer.addRenderer(lane.renderer)
                lane.queuedEnd = nil
                join(lane)
                continue
            }
            while lane.renderer.isReadyForMoreMediaData {
                if let h = lane.held {
                    let primeLimit = lane.needsPrime ? limit + CMTime(seconds: 0.5, preferredTimescale: 48000) : limit
                    guard h.render < primeLimit else {
                        lane.needsPrime = false
                        break
                    }
                    let nextEnd = (h.render + h.length, h.media + h.length)
                    // Skip all-zero gap buffers emitted by AVAssetReaderAudioMixOutput across empty timeline
                    // ranges so an idle track never queues future silence ahead of another track's handoff.
                    if !Self.isSilent(h.buffer) {
                        let totalBoost = lane.boost * lane.clipBoost
                        if abs(totalBoost - 1) > 1e-4 { Self.applyBoost(totalBoost, to: h.buffer) }
                        lane.renderer.enqueue(h.buffer)
                        lane.queuedEnd = nextEnd
                    }
                    lane.readEnd = nextEnd
                    lane.held = nil
                    lane.needsPrime = false
                    continue
                }
                guard let feed = lane.feed, let end = lane.readEnd, end.render < limit || lane.needsPrime else { break }
                guard let read = feed.output.copyNextSampleBuffer().flatMap({ Self.cut($0, at: feed.until, rate: feed.rate) }) else {
                    // This stretch is done: round the loop, or that's the end of this track's sound.
                    lane.feed = loop.flatMap { makeFeed(lane, from: $0.end, offset: feed.offset) }
                    continue
                }
                // The reader's settling-in sound, before where it was wanted, is dropped.
                guard let buffer = Self.trimmed(read, from: feed.from, rate: feed.rate) else { continue }
                let media = CMSampleBufferGetPresentationTimeStamp(buffer)
                let length = CMSampleBufferGetDuration(buffer)
                guard media.isNumeric, length.isNumeric, let stamped = Self.retimed(buffer, by: feed.offset) else { continue }
                lane.held = (stamped, media + feed.offset, media, length)
            }
        }
    }

    /// Creates a tiny (256-sample, ~5ms) all-zero 48kHz stereo float32 buffer to pre-warm idle renderers.
    private static func makeSilentWarmupBuffer(at pts: CMTime) -> CMSampleBuffer? {
        let frames = 256
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var fmt: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                                             layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                             extensions: nil, formatDescriptionOut: &fmt) == noErr,
              let fmt else { return nil }
        let byteCount = frames * Int(asbd.mBytesPerFrame)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                                                 blockLength: byteCount, blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: byteCount,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block,
              CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0,
                                         dataLength: byteCount) == kCMBlockBufferNoErr else { return nil }
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault,
                                                                   dataBuffer: block, formatDescription: fmt,
                                                                   sampleCount: frames, presentationTimeStamp: pts,
                                                                   packetDescriptions: nil,
                                                                   sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    /// True when every 32-bit float PCM sample in the buffer is exact digital zero (e.g. empty timeline gaps).
    private static func isSilent(_ buffer: CMSampleBuffer) -> Bool {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return true }
        var lengthAtOffset = 0, totalLength = 0
        var ptr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
                                          totalLengthOut: &totalLength, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let base = ptr, lengthAtOffset == totalLength, totalLength >= 4 else { return false }
        let count = vDSP_Length(totalLength / MemoryLayout<Float>.size)
        var peak: Float = 0
        base.withMemoryRebound(to: Float.self, capacity: Int(count)) { floats in
            vDSP_maxmgv(floats, 1, &peak, count)
        }
        return peak == 0
    }

    /// Multiplies 32-bit float PCM samples in-place for track boost (> 0 dB) using Accelerate.
    private static func applyBoost(_ gain: Float, to buffer: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return }
        var lengthAtOffset = 0, totalLength = 0
        var ptr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
                                          totalLengthOut: &totalLength, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let base = ptr, lengthAtOffset == totalLength, totalLength >= 4 else { return }
        var g = gain
        let count = vDSP_Length(totalLength / MemoryLayout<Float>.size)
        base.withMemoryRebound(to: Float.self, capacity: Int(count)) { floats in
            vDSP_vsmul(floats, 1, &g, floats, 1, count)
        }
    }

    /// The part of a buffer before timeline time `until` (nil if none of it is).
    private static func cut(_ buffer: CMSampleBuffer, at until: CMTime, rate: Double) -> CMSampleBuffer? {
        let start = CMSampleBufferGetPresentationTimeStamp(buffer)
        let count = CMSampleBufferGetNumSamples(buffer)
        let keep = Int(((until - start).seconds * rate).rounded())
        guard keep > 0 else { return nil }
        guard keep < count else { return buffer }
        var out: CMSampleBuffer?
        CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: buffer, sampleRange: CFRange(location: 0, length: keep), sampleBufferOut: &out)
        return out
    }

    /// The part of a buffer from timeline time `from` on (nil if it all comes before).
    private static func trimmed(_ buffer: CMSampleBuffer, from: CMTime, rate: Double) -> CMSampleBuffer? {
        let start = CMSampleBufferGetPresentationTimeStamp(buffer)
        let count = CMSampleBufferGetNumSamples(buffer)
        guard start < from else { return buffer }
        let skip = Int(((from - start).seconds * rate).rounded())
        guard skip < count else { return nil }
        var out: CMSampleBuffer?
        CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: buffer, sampleRange: CFRange(location: skip, length: count - skip),
                                               sampleBufferOut: &out)
        return out
    }

    private static func retimed(_ buffer: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        guard offset != .zero else { return buffer }
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: max(1, count))
        CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
        for i in timing.indices {
            timing[i].presentationTimeStamp = timing[i].presentationTimeStamp + offset
            timing[i].decodeTimeStamp = .invalid
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: buffer, sampleTimingEntryCount: count,
                                              sampleTimingArray: &timing, sampleBufferOut: &out)
        return out
    }
}

/// Keeps CoreAudio's default output device IOProc and external USB/Thunderbolt speaker DSPs
/// (such as Apple Studio Display, HDMI monitors, and USB DACs) awake while actively editing so
/// pressing Play after pausing for several seconds never clips the opening frames of audio.
/// Automatically shuts down when Editroom resigns active, when the Mac/display sleeps, or after
/// 3 minutes of paused inactivity so macOS system sleep and Bluetooth handoff work normally.
final class AudioKeepAlive: @unchecked Sendable {
    static let shared = AudioKeepAlive()

    private struct RenderState {
        var phase: Float = 0
        var lock = os_unfair_lock()
        var playing = false
    }

    private struct Status {
        var running = false
        var startedAt = 0.0
    }

    private static let idleTimeout: TimeInterval = 180
    private static let warmDuration: TimeInterval = 0.35

    private let queue = DispatchQueue(label: "editroom.audio-keepalive", qos: .utility)
    private let statusLock = OSAllocatedUnfairLock(initialState: Status())
    private let renderState: UnsafeMutablePointer<RenderState>

    // Owned strictly on `queue`.
    private var unit: AudioUnit?
    private var idleWork: DispatchWorkItem?
    private var appActive = true
    private var armed = false
    private var playing = false
    private var observers: [NSObjectProtocol] = []
    private var deviceListener: AudioObjectPropertyListenerBlock?

    /// True once the output device IOProc has been running long enough for external speaker amps
    /// (e.g. Studio Display A13 DSP) to be fully awake and un-muted.
    var isWarm: Bool {
        statusLock.withLock { $0.running && (CACurrentMediaTime() - $0.startedAt) >= Self.warmDuration }
    }

    private init() {
        renderState = UnsafeMutablePointer<RenderState>.allocate(capacity: 1)
        renderState.initialize(to: RenderState())

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let active = NSApp?.isActive ?? true
            self.queue.async {
                self.appActive = active
                if !active { self.stopUnit() }
            }
        }

        let nc = NotificationCenter.default
        let ws = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async {
                guard let self else { return }
                self.appActive = false
                self.cancelIdleTimer()
                self.stopUnit()
            }
        })
        observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async {
                guard let self else { return }
                self.appActive = true
                if self.armed {
                    self.startUnitIfNeeded()
                    self.resetIdleTimer()
                }
            }
        })
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            observers.append(ws.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async {
                    guard let self else { return }
                    self.cancelIdleTimer()
                    self.stopUnit()
                }
            })
        }

        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            guard self.unit != nil else { return }
            // Rebuild cleanly onto the newly selected default output device.
            self.stopUnit()
            if self.appActive && self.armed {
                self.startUnitIfNeeded()
            }
        }
        deviceListener = listener
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, listener)
    }

    /// Signals active editing with audio (pause, scrub, seek, load, play): keeps the output device awake
    /// while Editroom is in the foreground and resets the idle auto-stop timer.
    func touch() {
        queue.async {
            self.armed = true
            guard self.appActive else { return }
            self.startUnitIfNeeded()
            self.resetIdleTimer()
        }
    }

    /// Suppresses the sub-audible keep-alive tone to exact digital zero while `AudioStream` is playing
    /// real timeline audio, while keeping the output IOProc continuously alive across play/pause transitions.
    func setPlaying(_ isPlaying: Bool) {
        os_unfair_lock_lock(&renderState.pointee.lock)
        renderState.pointee.playing = isPlaying
        os_unfair_lock_unlock(&renderState.pointee.lock)
        queue.async {
            self.playing = isPlaying
            if isPlaying {
                self.cancelIdleTimer()
            } else if self.armed && self.appActive {
                self.startUnitIfNeeded()
                self.resetIdleTimer()
            }
        }
    }

    /// Disarms and immediately releases the output device (e.g. tab suspended or empty project).
    func stop() {
        queue.async {
            self.armed = false
            self.cancelIdleTimer()
            self.stopUnit()
        }
    }

    // MARK: On `queue`

    private func resetIdleTimer() {
        cancelIdleTimer()
        guard !playing else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.playing else { return }
            self.stopUnit()
        }
        idleWork = work
        queue.asyncAfter(deadline: .now() + Self.idleTimeout, execute: work)
    }

    private func cancelIdleTimer() {
        idleWork?.cancel()
        idleWork = nil
    }

    private func startUnitIfNeeded() {
        guard unit == nil else { return }
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_DefaultOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else { return }
        var au: AudioUnit?
        guard AudioComponentInstanceNew(comp, &au) == noErr, let au else { return }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        guard AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                   &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr else {
            AudioComponentInstanceDispose(au)
            return
        }

        let renderProc: AURenderCallback = { inRefCon, _, _, _, inNumberFrames, ioData in
            guard let ioData else { return noErr }
            let state = inRefCon.assumingMemoryBound(to: RenderState.self)
            var isPlaying = false
            if os_unfair_lock_trylock(&state.pointee.lock) {
                isPlaying = state.pointee.playing
                os_unfair_lock_unlock(&state.pointee.lock)
            }
            let bufs = UnsafeMutableAudioBufferListPointer(ioData)
            if isPlaying {
                for buf in bufs {
                    if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
                }
                return noErr
            }
            // Infrasonic 18 Hz sine at -90 dBFS (3.2e-5): non-zero in 16-bit and 24-bit USB audio
            // streams so Studio Display / HDMI / DAC DSP auto-mute never engages, while >50-80 dB
            // below human hearing threshold on any speaker or headphone.
            var phase = state.pointee.phase
            let step: Float = 2 * .pi * 18.0 / 48000.0
            let twoPi: Float = 2 * .pi
            let amp: Float = 3.2e-5
            let frames = Int(inNumberFrames)
            for i in 0..<frames {
                let s = sinf(phase) * amp
                phase += step
                if phase >= twoPi { phase -= twoPi }
                for buf in bufs {
                    if let data = buf.mData?.assumingMemoryBound(to: Float.self) {
                        data[i] = s
                    }
                }
            }
            state.pointee.phase = phase
            return noErr
        }

        var cb = AURenderCallbackStruct(inputProc: renderProc, inputProcRefCon: renderState)
        guard AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                   &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr,
              AudioUnitInitialize(au) == noErr,
              AudioOutputUnitStart(au) == noErr else {
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            return
        }

        unit = au
        let now = CACurrentMediaTime()
        statusLock.withLock {
            $0.running = true
            $0.startedAt = now
        }
    }

    private func stopUnit() {
        guard let au = unit else { return }
        unit = nil
        statusLock.withLock { $0.running = false }
        AudioOutputUnitStop(au)
        AudioUnitUninitialize(au)
        AudioComponentInstanceDispose(au)
    }
}
