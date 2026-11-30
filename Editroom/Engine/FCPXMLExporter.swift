import Foundation

/// Exports an Editroom `Project` as Final Cut Pro XML (FCPXML 1.10), compatible with Final Cut Pro
/// and DaVinci Resolve. Pure Swift with zero external dependencies.
enum FCPXMLExporter {
    /// UserDefaults key for opting into FCPXML in the Export sheet (Settings › General).
    static let enabledKey = "fcpxmlExportEnabled"

    /// Writes the project's timeline to `url` as UTF-8 FCPXML 1.10.
    static func export(project: Project, title: String, to url: URL) throws {
        let xml = generate(project: project, title: title)
        try xml.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Generates a complete FCPXML 1.10 document string for `project`.
    static func generate(project: Project, title: String) -> String {
        let seqName = title.isEmpty ? "Untitled" : title
        let seqFD = Rational.frameDuration(for: project.fps)
        let totalDuration = max(project.duration, seqFD.seconds)
        let totalFrames = max(1, Int((totalDuration / seqFD.seconds).rounded()))
        let seqDuration = Rational(totalFrames * seqFD.num, seqFD.den)

        // Identify linked video+audio pairs that share identical timing/asset so they export as a single
        // synced `<asset-clip>` instead of playing double audio.
        var linkedAudioByVideo: [UUID: Clip] = [:]
        var consumedAudioIDs = Set<UUID>()
        let audioClips = project.clips.filter { $0.kind == .audio }
        for v in project.clips where v.kind == .video {
            guard let link = v.linkID, let assetID = v.assetID,
                  let a = audioClips.first(where: {
                      $0.linkID == link && $0.assetID == assetID && !consumedAudioIDs.contains($0.id)
                          && abs($0.start - v.start) < 1e-4
                          && abs($0.duration - v.duration) < 1e-4
                          && abs($0.sourceStart - v.sourceStart) < 1e-4
                          && abs($0.speed - v.speed) < 1e-4
                          && $0.playsBackwards == v.playsBackwards
                          && !$0.isFreeze && !v.isFreeze
                  }) else { continue }
            linkedAudioByVideo[v.id] = a
            consumedAudioIDs.insert(a.id)
        }

        // Track lookup helpers.
        let videoTrackIndex = Dictionary(uniqueKeysWithValues: project.videoTracks.enumerated().map { ($1.id, $0) })
        let audioTrackIndex = Dictionary(uniqueKeysWithValues: project.audioTracks.enumerated().map { ($1.id, $0) })
        let videoTrackByID = Dictionary(uniqueKeysWithValues: project.videoTracks.map { ($0.id, $0) })
        let audioTrackByID = Dictionary(uniqueKeysWithValues: project.audioTracks.map { ($0.id, $0) })

        // Collect used resources.
        var nextResourceID = 2 // r1 is the sequence format
        func allocID() -> String {
            defer { nextResourceID += 1 }
            return "r\(nextResourceID)"
        }

        var assetResourceID: [UUID: String] = [:]
        var assetFormatID: [UUID: String] = [:]
        var usedAssets: [MediaAsset] = []
        let usedAssetIDs = Set(project.clips.compactMap(\.assetID))
        for asset in project.assets where usedAssetIDs.contains(asset.id) {
            usedAssets.append(asset)
            if asset.kind == .video || asset.kind == .image {
                if asset.width == project.width && asset.height == project.height && abs(asset.fps - project.fps) < 0.05 {
                    assetFormatID[asset.id] = "r1"
                } else {
                    assetFormatID[asset.id] = allocID()
                }
            }
            assetResourceID[asset.id] = allocID()
        }

        let needsDissolve = project.clips.contains { $0.transitionIn != nil }
        let needsTitle = project.clips.contains { $0.kind == .text }
        let needsSolid = project.clips.contains { $0.kind == .solid }
        let dissolveID = needsDissolve ? allocID() : nil
        let titleID = needsTitle ? allocID() : nil
        let solidID = needsSolid ? allocID() : nil

        // Partition clips: V1 forms the primary storyline (`<spine>`); V2+ become positive lanes (+1, +2...),
        // standalone A1/A2+ clips become negative lanes (-1, -2...).
        let v1ID = project.videoTracks.first?.id
        let v1Clips = project.clips
            .filter { $0.kind != .audio && $0.trackID == v1ID }
            .sorted { $0.start < $1.start }

        var connectedClips: [(clip: Clip, lane: Int)] = []
        for clip in project.clips {
            if clip.kind == .audio {
                guard !consumedAudioIDs.contains(clip.id) else { continue }
                let idx = audioTrackIndex[clip.trackID] ?? 0
                connectedClips.append((clip, -(idx + 1)))
            } else if clip.trackID != v1ID {
                let idx = videoTrackIndex[clip.trackID] ?? 1
                connectedClips.append((clip, max(1, idx)))
            }
        }
        connectedClips.sort {
            if abs($0.clip.start - $1.clip.start) > 1e-6 { return $0.clip.start < $1.clip.start }
            return $0.lane < $1.lane
        }

        // Build primary storyline items (clips + gaps covering 0 ... seqDuration).
        struct SpineSegment {
            var offset: Rational
            var duration: Rational
            var clip: Clip? // nil => gap
            var transitionIn: Transition?
            var children: [(clip: Clip, lane: Int)] = []
            var markers: [Marker] = []
        }

        func snap(_ seconds: Double) -> Rational {
            let frames = Int((max(0, seconds) / seqFD.seconds).rounded())
            return Rational(frames * seqFD.num, seqFD.den)
        }

        var segments: [SpineSegment] = []
        var cursor = Rational(0, seqFD.den)
        for clip in v1Clips {
            let start = snap(clip.start)
            let end = max(Rational(start.num + seqFD.num, seqFD.den), snap(clip.end))
            if start > cursor {
                segments.append(SpineSegment(offset: cursor, duration: start - cursor, clip: nil, transitionIn: nil))
                cursor = start
            }
            let actualStart = max(start, cursor)
            let dur = max(seqFD, end - actualStart)
            let trans = (clip.transitionIn != nil && segments.last?.clip != nil) ? clip.transitionIn : nil
            segments.append(SpineSegment(offset: actualStart, duration: dur, clip: clip, transitionIn: trans))
            cursor = actualStart + dur
        }
        if cursor < seqDuration {
            segments.append(SpineSegment(offset: cursor, duration: seqDuration - cursor, clip: nil, transitionIn: nil))
        }
        if segments.isEmpty {
            segments.append(SpineSegment(offset: Rational(0, seqFD.den), duration: seqDuration, clip: nil, transitionIn: nil))
        }

        // Attach connected clips to the spine segment that spans their start time.
        for item in connectedClips {
            let t = snap(item.clip.start)
            let idx = segments.lastIndex(where: { $0.offset <= t }) ?? 0
            segments[idx].children.append(item)
        }

        // Attach timeline markers to the spine segment spanning each marker's time.
        for marker in (project.markers ?? []).sorted(by: { $0.time < $1.time }) {
            let t = snap(marker.time)
            let idx = segments.lastIndex(where: { $0.offset <= t }) ?? 0
            segments[idx].markers.append(marker)
        }

        // Helper to emit a clip element (primary or connected).
        func emitClip(_ clip: Clip, offset: Rational, duration: Rational, lane: Int?,
                      nestedXML: String, indent: String) -> String {
            let laneAttr = lane.map { " lane=\"\($0)\"" } ?? ""
            let enabledAttr: String = {
                if clip.kind == .audio {
                    let audible = audioTrackByID[clip.trackID].map { project.isAudible($0) } ?? true
                    return audible ? "" : " enabled=\"0\""
                } else {
                    let hidden = videoTrackByID[clip.trackID]?.hidden == true
                    return hidden ? " enabled=\"0\"" : ""
                }
            }()

            // Helper for visual transform + audio volume children.
            var inner = ""
            if clip.isTransformable, let tr = clip.transform, !tr.isIdentity {
                // FCPXML position is in percent of frame height (+X right, +Y up); Editroom is fraction of
                // frame width/height (+X right, +Y down).
                let aspect = Double(project.width) / Double(max(1, project.height))
                let px = tr.x * 100.0 * aspect
                let py = -tr.y * 100.0
                inner += "\(indent)    <adjust-transform position=\"\(fmt(px)) \(fmt(py))\" scale=\"\(fmt(tr.scale)) \(fmt(tr.scale))\"/>\n"
            }

            // Speed / freeze timeMap.
            if clip.isFreeze || (clip.playsSource && abs(clip.speed - 1) > 1e-4) {
                let srcStart = Rational.seconds(clip.sourceStart)
                let srcEnd = clip.isFreeze ? srcStart : Rational.seconds(clip.sourceStart + clip.duration * clip.speed)
                inner += "\(indent)    <timeMap>\n"
                inner += "\(indent)        <timept time=\"0s\" value=\"\(srcStart.fcpxml)\" interp=\"smooth2\"/>\n"
                inner += "\(indent)        <timept time=\"\(duration.fcpxml)\" value=\"\(srcEnd.fcpxml)\" interp=\"smooth2\"/>\n"
                inner += "\(indent)    </timeMap>\n"
            }

            // Audio volume (either standalone audio clip or synced linked audio).
            func appendVolume(gainDB: Double, muted: Bool) {
                if muted {
                    inner += "\(indent)    <adjust-volume amount=\"-96dB\"/>\n"
                } else if abs(gainDB) > 0.05 {
                    inner += "\(indent)    <adjust-volume amount=\"\(fmt(gainDB))dB\"/>\n"
                }
            }

            switch clip.kind {
            case .text:
                let ref = titleID ?? "rTitle"
                let styleID = "ts_\(clip.id.uuidString.prefix(8))"
                let text = xmlEscape(clip.text.string)
                let font = xmlEscape(clip.text.fontName.isEmpty ? "Helvetica" : clip.text.fontName)
                let size = fmt(clip.text.size)
                let col = "\(fmt(clip.text.color.r)) \(fmt(clip.text.color.g)) \(fmt(clip.text.color.b)) \(fmt(clip.text.color.a))"
                let boldAttr = clip.text.bold ? " bold=\"1\"" : ""
                var out = "\(indent)<title ref=\"\(ref)\"\(laneAttr) offset=\"\(offset.fcpxml)\" name=\"\(xmlEscape(clip.text.string))\" duration=\"\(duration.fcpxml)\" start=\"0s\"\(enabledAttr)>\n"
                out += "\(indent)    <text>\n"
                out += "\(indent)        <text-style ref=\"\(styleID)\">\(text)</text-style>\n"
                out += "\(indent)    </text>\n"
                out += "\(indent)    <text-style-def id=\"\(styleID)\">\n"
                out += "\(indent)        <text-style font=\"\(font)\" fontSize=\"\(size)\" fontColor=\"\(col)\"\(boldAttr) alignment=\"center\"/>\n"
                out += "\(indent)    </text-style-def>\n"
                out += inner + nestedXML
                out += "\(indent)</title>\n"
                return out

            case .solid:
                let ref = solidID ?? "rSolid"
                let col = "\(fmt(clip.color.r)) \(fmt(clip.color.g)) \(fmt(clip.color.b)) \(fmt(clip.color.a))"
                var out = "\(indent)<video ref=\"\(ref)\"\(laneAttr) offset=\"\(offset.fcpxml)\" name=\"Solid\" duration=\"\(duration.fcpxml)\" start=\"0s\"\(enabledAttr)>\n"
                out += "\(indent)    <param name=\"Color\" key=\"9999/999166631/999166633/5/999166635\" value=\"\(col)\"/>\n"
                out += inner + nestedXML
                out += "\(indent)</video>\n"
                return out

            case .image:
                guard let assetID = clip.assetID, let ref = assetResourceID[assetID],
                      let asset = project.asset(assetID) else {
                    return "\(indent)<gap offset=\"\(offset.fcpxml)\" duration=\"\(duration.fcpxml)\"/>\n"
                }
                let name = xmlEscape(asset.name)
                if inner.isEmpty && nestedXML.isEmpty {
                    return "\(indent)<video ref=\"\(ref)\"\(laneAttr) offset=\"\(offset.fcpxml)\" name=\"\(name)\" duration=\"\(duration.fcpxml)\" start=\"0s\"\(enabledAttr)/>\n"
                }
                var out = "\(indent)<video ref=\"\(ref)\"\(laneAttr) offset=\"\(offset.fcpxml)\" name=\"\(name)\" duration=\"\(duration.fcpxml)\" start=\"0s\"\(enabledAttr)>\n"
                out += inner + nestedXML
                out += "\(indent)</video>\n"
                return out

            case .video:
                guard let assetID = clip.assetID, let ref = assetResourceID[assetID],
                      let asset = project.asset(assetID) else {
                    return "\(indent)<gap offset=\"\(offset.fcpxml)\" duration=\"\(duration.fcpxml)\"/>\n"
                }
                let name = xmlEscape(asset.name)
                let srcStart = clip.isFreeze ? Rational(0, seqFD.den) : snap(clip.sourceStart)
                // If linked audio is bundled with this video clip, emit `<asset-clip>` with the audio clip's gain.
                // Otherwise (audio detached/deleted/shifted), emit `<video>` so FCP/Resolve don't play unlinked audio.
                let tag: String
                if let linkedAudio = linkedAudioByVideo[clip.id] {
                    tag = "asset-clip"
                    let track = audioTrackByID[linkedAudio.trackID]
                    let audible = track.map { project.isAudible($0) } ?? true
                    let totalDB = linkedAudio.gainDB + (track?.gainDB ?? 0)
                    appendVolume(gainDB: totalDB, muted: !audible)
                } else if !asset.hasAudio {
                    tag = "asset-clip"
                } else {
                    tag = "video"
                }
                let formatAttr = assetFormatID[assetID].map { " format=\"\($0)\"" } ?? ""
                if inner.isEmpty && nestedXML.isEmpty {
                    return "\(indent)<\(tag) ref=\"\(ref)\"\(laneAttr) offset=\"\(offset.fcpxml)\" name=\"\(name)\" duration=\"\(duration.fcpxml)\" start=\"\(srcStart.fcpxml)\"\(formatAttr)\(enabledAttr)/>\n"
                }
                var out = "\(indent)<\(tag) ref=\"\(ref)\"\(laneAttr) offset=\"\(offset.fcpxml)\" name=\"\(name)\" duration=\"\(duration.fcpxml)\" start=\"\(srcStart.fcpxml)\"\(formatAttr)\(enabledAttr)>\n"
                out += inner + nestedXML
                out += "\(indent)</\(tag)>\n"
                return out

            case .audio:
                guard let assetID = clip.assetID, let ref = assetResourceID[assetID],
                      let asset = project.asset(assetID) else { return "" }
                let name = xmlEscape(asset.name)
                let srcStart = snap(clip.sourceStart)
                let track = audioTrackByID[clip.trackID]
                let audible = track.map { project.isAudible($0) } ?? true
                let totalDB = clip.gainDB + (track?.gainDB ?? 0)
                appendVolume(gainDB: totalDB, muted: !audible)
                // Use `<audio>` when extracting audio from a video file so it doesn't show picture on an audio lane.
                let tag = asset.kind == .audio ? "asset-clip" : "audio"
                if inner.isEmpty && nestedXML.isEmpty {
                    return "\(indent)<\(tag) ref=\"\(ref)\"\(laneAttr) offset=\"\(offset.fcpxml)\" name=\"\(name)\" duration=\"\(duration.fcpxml)\" start=\"\(srcStart.fcpxml)\" role=\"dialogue\"\(enabledAttr)/>\n"
                }
                var out = "\(indent)<\(tag) ref=\"\(ref)\"\(laneAttr) offset=\"\(offset.fcpxml)\" name=\"\(name)\" duration=\"\(duration.fcpxml)\" start=\"\(srcStart.fcpxml)\" role=\"dialogue\"\(enabledAttr)>\n"
                out += inner + nestedXML
                out += "\(indent)</\(tag)>\n"
                return out
            }
        }

        // Assemble XML document.
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        xml += "<!DOCTYPE fcpxml>\n"
        xml += "<fcpxml version=\"1.10\">\n"
        xml += "    <resources>\n"
        let colorSpace = project.isHDR ? "9-18-9 (Rec. 2020 HLG)" : "1-1-1 (Rec. 709)"
        xml += "        <format id=\"r1\" name=\"FFVideoFormat\(project.height)p\(fmtFPS(project.fps))\" frameDuration=\"\(seqFD.fcpxml)\" width=\"\(project.width)\" height=\"\(project.height)\" colorSpace=\"\(colorSpace)\"/>\n"

        // Additional asset formats (when differing from sequence format).
        for asset in usedAssets {
            guard let fid = assetFormatID[asset.id], fid != "r1" else { continue }
            let fd = Rational.frameDuration(for: asset.fps > 0 ? asset.fps : project.fps)
            let w = max(2, asset.width)
            let h = max(2, asset.height)
            xml += "        <format id=\"\(fid)\" frameDuration=\"\(fd.fcpxml)\" width=\"\(w)\" height=\"\(h)\"/>\n"
        }

        // Media assets.
        for asset in usedAssets {
            guard let rid = assetResourceID[asset.id] else { continue }
            let fileURL = FileManager.default.fileExists(atPath: asset.path)
                ? URL(fileURLWithPath: asset.path)
                : asset.url
            let src = xmlEscape(fileURL.absoluteString)
            let name = xmlEscape(asset.name)
            let dur = asset.kind == .image ? Rational(0, seqFD.den) : snap(max(asset.duration, seqFD.seconds))
            let hasVideo = asset.kind == .video || asset.kind == .image
            let hasAudio = asset.kind == .audio || asset.hasAudio
            var attrs = "id=\"\(rid)\" name=\"\(name)\" start=\"0s\" duration=\"\(dur.fcpxml)\""
            if hasVideo {
                attrs += " hasVideo=\"1\""
                if let fid = assetFormatID[asset.id] { attrs += " format=\"\(fid)\"" }
            }
            if hasAudio {
                attrs += " hasAudio=\"1\" audioSources=\"1\" audioChannels=\"2\" audioRate=\"48000\""
            }
            xml += "        <asset \(attrs)>\n"
            xml += "            <media-rep kind=\"original-media\" src=\"\(src)\"/>\n"
            xml += "        </asset>\n"
        }

        // Built-in FCP effects referenced by transitions, titles, or solids.
        if let id = dissolveID {
            xml += "        <effect id=\"\(id)\" name=\"Cross Dissolve\" uid=\"FxPlug:4731E73A-8DAC-4113-9A30-AE85B1761265\"/>\n"
        }
        if let id = titleID {
            xml += "        <effect id=\"\(id)\" name=\"Basic Title\" uid=\".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti\"/>\n"
        }
        if let id = solidID {
            xml += "        <effect id=\"\(id)\" name=\"Custom\" uid=\".../Generators.localized/Solids.localized/Custom.localized/Custom.motn\"/>\n"
        }

        xml += "    </resources>\n"
        xml += "    <library>\n"
        xml += "        <event name=\"\(xmlEscape(seqName))\">\n"
        xml += "            <project name=\"\(xmlEscape(seqName))\">\n"
        xml += "                <sequence format=\"r1\" duration=\"\(seqDuration.fcpxml)\" tcStart=\"0s\" tcFormat=\"NDF\" audioLayout=\"stereo\" audioRate=\"48k\">\n"
        xml += "                    <spine>\n"

        for seg in segments {
            // Optional transition before this clip.
            if let trans = seg.transitionIn, let did = dissolveID {
                let tDur = max(seqFD, snap(trans.duration))
                let half = Rational(tDur.num / 2, tDur.den)
                let tOff = max(Rational(0, seqFD.den), seg.offset - half)
                xml += "                        <transition name=\"Cross Dissolve\" offset=\"\(tOff.fcpxml)\" duration=\"\(tDur.fcpxml)\">\n"
                xml += "                            <filter-video ref=\"\(did)\" name=\"Cross Dissolve\"/>\n"
                xml += "                        </transition>\n"
            }

            // Build nested children (connected clips + markers) anchored to this segment's local start.
            let segLocalStart: Rational = {
                guard let c = seg.clip, c.kind == .video, !c.isFreeze else { return Rational(0, seqFD.den) }
                return snap(c.sourceStart)
            }()

            var nested = ""
            for child in seg.children {
                let relOffset = segLocalStart + (snap(child.clip.start) - seg.offset)
                let childDur = max(seqFD, snap(child.clip.duration))
                nested += emitClip(child.clip, offset: relOffset, duration: childDur, lane: child.lane,
                                   nestedXML: "", indent: "                            ")
            }
            for marker in seg.markers {
                let mStart = segLocalStart + (snap(marker.time) - seg.offset)
                let label = marker.name.isEmpty ? "Marker" : marker.name
                nested += "                            <marker start=\"\(mStart.fcpxml)\" duration=\"\(seqFD.fcpxml)\" value=\"\(xmlEscape(label))\"/>\n"
            }

            if let clip = seg.clip {
                xml += emitClip(clip, offset: seg.offset, duration: seg.duration, lane: nil,
                                nestedXML: nested, indent: "                        ")
            } else if nested.isEmpty {
                xml += "                        <gap name=\"Gap\" offset=\"\(seg.offset.fcpxml)\" duration=\"\(seg.duration.fcpxml)\" start=\"0s\"/>\n"
            } else {
                xml += "                        <gap name=\"Gap\" offset=\"\(seg.offset.fcpxml)\" duration=\"\(seg.duration.fcpxml)\" start=\"0s\">\n"
                xml += nested
                xml += "                        </gap>\n"
            }
        }

        xml += "                    </spine>\n"
        xml += "                </sequence>\n"
        xml += "            </project>\n"
        xml += "        </event>\n"
        xml += "    </library>\n"
        xml += "</fcpxml>\n"
        return xml
    }

    // MARK: - Helpers

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func fmt(_ v: Double) -> String {
        let rounded = (v * 1000).rounded() / 1000
        if abs(rounded - rounded.rounded()) < 1e-6 { return "\(Int(rounded.rounded()))" }
        return String(format: "%.3f", rounded)
            .replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\.$", with: "", options: .regularExpression)
    }

    private static func fmtFPS(_ fps: Double) -> String {
        abs(fps - fps.rounded()) < 0.01 ? "\(Int(fps.rounded()))" : String(format: "%.2f", fps)
    }

    /// Exact reduced rational time for FCPXML (`num/den` + `"s"`).
    private struct Rational: Comparable {
        let num: Int
        let den: Int

        init(_ n: Int, _ d: Int) {
            let d = max(1, d)
            let g = Self.gcd(abs(n), d)
            self.num = n / g
            self.den = d / g
        }

        var seconds: Double { Double(num) / Double(den) }

        var fcpxml: String {
            if num == 0 { return "0s" }
            if den == 1 { return "\(num)s" }
            return "\(num)/\(den)s"
        }

        static func frameDuration(for fps: Double) -> Rational {
            let candidates: [(Double, Int, Int)] = [
                (23.976, 1001, 24000),
                (24.0, 100, 2400),
                (25.0, 100, 2500),
                (29.97, 1001, 30000),
                (30.0, 100, 3000),
                (50.0, 100, 5000),
                (59.94, 1001, 60000),
                (60.0, 100, 6000),
                (120.0, 100, 12000),
            ]
            if let best = candidates.first(where: { abs($0.0 - fps) < 0.05 }) {
                return Rational(best.1, best.2)
            }
            let r = max(1, Int(fps.rounded()))
            return Rational(100, r * 100)
        }

        static func seconds(_ s: Double) -> Rational {
            Rational(Int((s * 60000).rounded()), 60000)
        }

        static func + (l: Rational, r: Rational) -> Rational {
            Rational(l.num * r.den + r.num * l.den, l.den * r.den)
        }

        static func - (l: Rational, r: Rational) -> Rational {
            Rational(l.num * r.den - r.num * l.den, l.den * r.den)
        }

        static func < (l: Rational, r: Rational) -> Bool {
            l.num * r.den < r.num * l.den
        }

        private static func gcd(_ a: Int, _ b: Int) -> Int {
            var a = a, b = b
            while b != 0 { let t = a % b; a = b; b = t }
            return max(1, a)
        }
    }
}
