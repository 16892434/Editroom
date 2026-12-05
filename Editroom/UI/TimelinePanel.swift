import SwiftUI

struct TimelinePanel: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(spacing: 0) {
            TimelineToolbar(model: model)
            Hairline()
            HStack(spacing: 0) {
                TrackHeaders(model: model, view: model.view)
                    .frame(width: TimelineLayout.headerWidth(model))
                Hairline(vertical: true)
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        TimelineCanvasView(model: model)
                            .clipped()
                        RowScaleBar(model: model, view: model.view)
                            .frame(width: RangeBarStyle.thickness)
                    }
                    HStack(spacing: 0) {
                        ZoomScrollBar(model: model, view: model.view)
                        Theme.panel.frame(width: RangeBarStyle.thickness)
                    }
                    .frame(height: RangeBarStyle.thickness)
                }
            }
        }
        .background(Theme.bg)
    }
}

// MARK: - Toolbar

struct TimelineToolbar: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        // Left: tools and the edits they go with. Right: editing modes and zoom.
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                ToolKey(symbol: "cursorarrow", on: model.tool == .move, help: "Select (V or A)") { model.tool = .move }
                ToolKey(symbol: "scissors", on: model.tool == .cut, help: "Cut (C)") { model.tool = .cut }
            }
            .padding(3)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.bg))
            TextAction(title: "Split", help: "Split at Playhead (⌘K)") { model.splitAtPlayhead() }
            TextAction(title: "Delete", help: "Delete (⌫)") { model.deleteSelected() }
                .disabled(model.selection.isEmpty && model.mediaSelection.isEmpty && model.folderSelection.isEmpty)
            if model.project.inPoint != nil || model.project.outPoint != nil {
                RangeReadout(model: model).padding(.leading, 4)
            }
            Spacer()
            ToggleChip(title: "Strip", on: model.thumbnails, help: "Filmstrip: pictures in clips. Off shows clips as flat color by type") { model.thumbnails.toggle() }
            ToggleChip(title: "Snap", on: model.snapping, help: "Snapping (S)") { model.snapping.toggle() }
            ToggleChip(title: "Sticky", on: model.sticky, help: "Sticky Edges (R): clips touching a clip that changes length move with it") { model.sticky.toggle() }
            ToggleChip(title: "Skim", on: model.skimming, help: "Skimming (K): hover the timeline to preview frames") { model.skimming.toggle() }
            ToggleChip(title: "Audio", on: model.audioScrub, help: "Audio Scrubbing (⇧S): hear sound while dragging the playhead or skimming") { model.audioScrub.toggle() }
            IconButton(symbol: "arrow.left.and.right", help: "Zoom to Fit (⇧Z)") { model.zoomToFit() }
                .padding(.leading, 4)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(Theme.panel).panelTopLight()
    }
}

/// The in/out range: click In or Out to go there, ✕ to clear it.
struct RangeReadout: View {
    @ObservedObject var model: EditorModel
    @ObservedObject private var themes = ThemeStore.shared
    @State private var hoveringClear = false

    var body: some View {
        let p = model.project
        let range = p.playRange
        HStack(spacing: 6) {
            point("In", p.inPoint ?? 0)
            point("Out", p.outPoint ?? p.duration)
            if let r = range {
                Text("· " + Self.length(r.end - r.start))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.textFaint)
            }
            Button { model.clearRange() } label: {
                Text("✕").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(hoveringClear ? Theme.text : Theme.textFaint)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringClear = $0 }
            .help("Clear In and Out (⇧X)")
        }
        .padding(.leading, 10).padding(.trailing, 4)
        .frame(height: 24)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.bg))
    }

    private func point(_ label: String, _ t: Double) -> some View {
        Button { model.seek(to: t) } label: {
            HStack(spacing: 5) {
                Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.textFaint)
                Text(Timecode.string(t, fps: model.project.fps))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.text)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Go to \(label) (\(label == "In" ? "I" : "O") sets it)")
    }

    static func length(_ s: Double) -> String {
        if s < 60 { return s < 10 ? String(format: "%.1fs", s) : "\(Int(s.rounded()))s" }
        return Timecode.short(s)
    }
}

/// One key of the tool selector.
struct ToolKey: View {
    let symbol: String
    let on: Bool
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Glyph(symbol: symbol, size: 12)
                .foregroundStyle(on || hovering ? Theme.text : Theme.textDim)
                .frame(width: 30, height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(on ? Theme.raised : .clear))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Theme.ink.opacity(on ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(help)
    }
}

/// A labelled on/off toggle.
struct ToggleChip: View {
    let title: String
    let on: Bool
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            // On is the same grey as the Split and Delete commands, off matches a disabled Delete: its
            // own 0.4 with macOS halving a disabled button again, so 0.2. Neither has a key behind it,
            // only a faint one on hover.
            Text(title).font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(on ? (hovering ? Theme.text : Theme.textDim) : Theme.textDim.opacity(hovering ? 0.6 : 0.2))
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hovering ? Theme.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(help)
    }
}

/// A plain text command button.
struct TextAction: View {
    let title: String
    let help: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovering ? Theme.text : Theme.textDim)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hovering ? Theme.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.4)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(help)
    }
}

// MARK: - Zoom / scroll bars

enum RangeBarStyle {
    static let thickness: CGFloat = 15
    static let handle: CGFloat = 11
}

/// A scrollbar thumb with a grip at each end: drag the middle to scroll, drag a grip to zoom.
private struct RangeThumb: View {
    let vertical: Bool
    let hot: Int?     // 0 = start grip, 1 = body, 2 = end grip
    let active: Bool

    var body: some View {
        let lit = hot != nil || active
        ZStack {
            Capsule().fill(Theme.ink.opacity(lit ? 0.3 : 0.2))
            if vertical {
                VStack { grip(0); Spacer(minLength: 0); grip(2) }
            } else {
                HStack { grip(0); Spacer(minLength: 0); grip(2) }
            }
        }
    }

    private func grip(_ part: Int) -> some View {
        Circle()
            .fill(Theme.bg)
            // The grips work as a pair, so they light up as a pair.
            .overlay(Circle().strokeBorder(hot == 0 || hot == 2 ? Theme.ink : Theme.ink.opacity(0.6), lineWidth: 2))
            .frame(width: RangeBarStyle.handle, height: RangeBarStyle.handle)
    }
}

/// What a bar drag started from. Captured once on mouse-down; every later position is computed
/// from this, never from the previous frame, so a drag can't drift, flip handles or snap.
private final class BarDrag {
    var part = 1
    var pps: CGFloat = 0
    var scrollX: CGFloat = 0
    var scrollY: CGFloat = 0
    var rowHeight: CGFloat = 0
    var length: CGFloat = 0
    var content: CGFloat = 0
    var start: CGFloat = 0
    /// Whether the playhead was inside the viewport when a zoom drag began.
    var playheadOnScreen = true
    /// Screen-x of the playhead at drag start, held fixed while zooming when on-screen.
    var playheadAnchor: CGFloat = 0
    /// Thumb-length change per point of mouse travel while zooming with a grip.
    var zoomScale: CGFloat = 2
    /// What sat in the middle of the timeline when a row-zoom drag began.
    var anchor: (fixed: CGFloat, rows: CGFloat) = (0, 0)
}

/// Where a thumb's two edges end up when one grip is dragged. The dragged edge follows the mouse
/// exactly; the other edge mirrors it. An edge already at the end of the bar stays there, so the
/// other edge alone carries the change, and a grip at the end can't be pulled further out.
/// `move` is the mouse travel along the bar since the drag began; lengths are in bar points.
/// `mirror` is how far the other edge travels for each point the dragged one does: 1 keeps the
/// middle of the thumb fixed, 0 keeps the other edge fixed.
func gripDrag(part: Int, start a0: CGFloat, end b0: CGFloat, move: CGFloat, bar: CGFloat,
              minLength: CGFloat, maxLength: CGFloat, mirror: CGFloat = 1) -> (start: CGFloat, end: CGFloat) {
    // Positive `grow` pulls the dragged grip outward.
    var grow = part == 2 ? move : -move
    grow = min(grow, part == 2 ? bar - b0 : a0)
    func edges(_ g: CGFloat) -> (start: CGFloat, end: CGFloat) {
        part == 2 ? (max(0, a0 - g * mirror), b0 + g) : (a0 - g, min(bar, b0 + g * mirror))
    }
    func fits(_ g: CGFloat) -> Bool {
        let e = edges(g)
        return e.end - e.start >= minLength - 0.0001 && e.end - e.start <= maxLength + 0.0001
    }
    if !fits(grow) {
        // Length only ever increases with `grow`, so close in on the limit from the starting size.
        var ok: CGFloat = 0, bad = grow
        for _ in 0..<40 {
            let mid = (ok + bad) / 2
            if fits(mid) { ok = mid } else { bad = mid }
        }
        grow = ok
    }
    return edges(grow)
}

private func barPart(at p: CGFloat, thumb: CGFloat, length: CGFloat) -> Int? {
    guard p >= thumb - 2, p <= thumb + length + 2 else { return nil }
    let grip = min(RangeBarStyle.handle + 3, length / 3)
    if p < thumb + grip { return 0 }
    if p > thumb + length - grip { return 2 }
    return 1
}

/// Horizontal bar under the timeline. The bar is the whole scrollable timeline and the thumb is what's
/// on screen. Drag the thumb to scroll; drag either grip to zoom both sides, centred on the playhead.
struct ZoomScrollBar: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var view: TimelineViewState
    @State private var drag: BarDrag?
    @State private var hot: Int?

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let extent = CGFloat(model.extent)
            let minLen = RangeBarStyle.handle * 2 + 6
            let len = max(minLen, min(1, view.viewWidth / view.pps / extent) * w)
            let x = min(max(0, view.scrollX / view.pps / extent * w), w - len)
            ZStack(alignment: .topLeading) {
                Theme.panel
                RangeThumb(vertical: false, hot: hot, active: drag != nil)
                    .frame(width: len, height: RangeBarStyle.handle)
                    .offset(x: x, y: (geo.size.height - RangeBarStyle.handle) / 2)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard drag == nil else { return }
                if case .active(let p) = phase { hot = barPart(at: p.x, thumb: x, length: len) } else { hot = nil }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        let d: BarDrag
                        if let existing = drag {
                            d = existing
                        } else {
                            d = BarDrag()
                            if let part = barPart(at: v.startLocation.x, thumb: x, length: len) {
                                d.part = part
                            } else {
                                // Click on the empty bar: centre the thumb there, then keep dragging it.
                                let start = (v.startLocation.x - len / 2) / w * extent
                                model.setView(scrollX: start * view.pps)
                                d.part = 1
                            }
                            d.pps = view.pps
                            d.scrollX = view.scrollX
                            // Anchor on the playhead when it's visible; when it's off-screen, each grip
                            // moves only its own edge 1:1 under the cursor (Premiere / After Effects style).
                            let px0 = CGFloat(model.playhead) * view.pps - view.scrollX
                            let onScreen = px0 >= 0 && px0 <= view.viewWidth
                            d.playheadOnScreen = onScreen
                            d.playheadAnchor = px0
                            if onScreen {
                                let t = px0 / max(1, view.viewWidth)
                                if d.part == 2 {
                                    d.zoomScale = t <= 0.5 ? 1 / max(0.5, 1 - t) : 2
                                } else if d.part == 0 {
                                    d.zoomScale = t >= 0.5 ? 1 / max(0.5, t) : 2
                                }
                            } else {
                                d.zoomScale = 1
                            }
                            drag = d
                            hot = d.part
                        }
                        let dx = v.translation.width
                        if d.part == 1 {
                            model.setView(scrollX: d.scrollX + dx / w * extent * d.pps)
                        } else if abs(dx) > 0.5 {
                            view.needsInitialFit = false
                            if d.playheadOnScreen {
                                let grow = d.part == 2 ? dx : -dx
                                let startLen = view.viewWidth / d.pps / extent * w
                                let minLen = view.viewWidth / TimelineViewState.maxPPS / extent * w
                                let newLen = max(minLen, min(w, startLen + grow * d.zoomScale))
                                let pps = view.viewWidth / (newLen / w * extent)
                                model.setView(pps: pps, scrollX: CGFloat(model.playhead) * pps - d.playheadAnchor)
                            } else {
                                // Per-edge handle drag: dragged grip follows the mouse 1:1, opposite edge stays fixed.
                                let a0 = d.scrollX / d.pps / extent * w
                                let e = gripDrag(part: d.part, start: a0, end: a0 + view.viewWidth / d.pps / extent * w, move: dx, bar: w,
                                                 minLength: view.viewWidth / TimelineViewState.maxPPS / extent * w, maxLength: w,
                                                 mirror: 0)
                                let pps = view.viewWidth / ((e.end - e.start) / w * extent)
                                model.setView(pps: pps, scrollX: e.start / w * extent * pps)
                            }
                        }
                    }
                    .onEnded { _ in
                        drag = nil
                        hot = nil
                    }
            )
        }
        .overlay(Hairline(), alignment: .top)
    }
}

/// Vertical bar beside the timeline. The thumb's length is the row zoom (full bar at the smallest
/// rows) and its position is the scroll. Drag it to scroll; drag either grip to scale rows from both
/// ends, keeping whatever is in the middle of the timeline in the middle.
struct RowScaleBar: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var view: TimelineViewState
    @State private var drag: BarDrag?
    @State private var hot: Int?

    var body: some View {
        GeometryReader { geo in
            let top = TimelineLayout.ruler
            let h = max(1, geo.size.height - top)
            let minLen = RangeBarStyle.handle * 2 + 6
            let world = model.rowsWorld
            let len = max(minLen, model.rowWindow * h)
            let y = min(max(0, (view.scrollY - model.minScrollY) / world * h), h - len)
            ZStack(alignment: .topLeading) {
                Theme.panel
                RangeThumb(vertical: true, hot: hot, active: drag != nil)
                    .frame(width: RangeBarStyle.handle, height: len)
                    .offset(x: (geo.size.width - RangeBarStyle.handle) / 2, y: top + y)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard drag == nil else { return }
                if case .active(let p) = phase { hot = barPart(at: p.y - top, thumb: y, length: len) } else { hot = nil }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        let d: BarDrag
                        if let existing = drag {
                            d = existing
                        } else {
                            d = BarDrag()
                            if let part = barPart(at: v.startLocation.y - top, thumb: y, length: len) {
                                d.part = part
                            } else {
                                model.setView(scrollY: model.minScrollY + (v.startLocation.y - top - len / 2) / h * world)
                                d.part = 1
                            }
                            d.scrollY = view.scrollY
                            d.rowHeight = view.rowHeight
                            d.length = model.rowWindow * h
                            d.content = world
                            d.start = (view.scrollY - model.minScrollY) / world * h
                            d.anchor = model.rowAnchor(at: view.scrollY + model.rowsVisible / 2)
                            drag = d
                            hot = d.part
                        }
                        let dy = v.translation.height
                        if d.part == 1 {
                            model.setView(scrollY: d.scrollY + dy / h * d.content)
                        } else {
                            // A shorter thumb means taller rows. The grip stays under the mouse and the other end mirrors it.
                            let rows = TimelineViewState.rowRange
                            let e = gripDrag(part: d.part, start: d.start, end: d.start + d.length, move: dy, bar: h,
                                             minLength: model.rowWindow(rowHeight: rows.upperBound) * h,
                                             maxLength: model.rowWindow(rowHeight: rows.lowerBound) * h)
                            // Rows are whole points tall, so take the height whose thumb is closest to the one asked for.
                            var best = view.rowHeight, miss = CGFloat.infinity
                            for r in stride(from: rows.lowerBound, through: rows.upperBound, by: 1) {
                                let off = abs(model.rowWindow(rowHeight: r) * h - (e.end - e.start))
                                if off < miss { miss = off; best = r }
                            }
                            // Whatever was in the middle of the timeline stays there, so rows grow and shrink
                            // around it instead of the view hopping as the thumb is re-fitted each step.
                            let centre = d.anchor.fixed + d.anchor.rows * best
                            model.setView(scrollY: centre - model.rowsVisible / 2, rowHeight: best)
                        }
                    }
                    .onEnded { _ in
                        drag = nil
                        hot = nil
                    }
            )
        }
        .overlay(Hairline(vertical: true), alignment: .leading)
    }
}

// MARK: - Track headers

struct TrackHeaders: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var view: TimelineViewState

    var body: some View {
        let layout = TimelineLayout(project: model.project, rowHeight: view.rowHeight)
        let ruler = TimelineLayout.ruler
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(layout.rows, id: \.track.id) { row in
                    TrackHeader(model: model, track: row.track,
                                label: (row.track.kind == .video ? "V" : "A") + "\(row.index + 1)",
                                canDelete: model.project.tracks(row.track.kind).count > 1)
                        .frame(width: TimelineLayout.headerWidth(model), height: row.height)
                        .offset(y: ruler + row.y - view.scrollY)
                }
                if let cy = layout.captionY, let track = model.project.captions {
                    CaptionHeader(model: model, track: track)
                        .frame(width: TimelineLayout.headerWidth(model), height: TimelineLayout.captionRow)
                        .offset(y: ruler + cy - view.scrollY)
                }
                AddTrackButton(label: "Video") { model.addTrack(.video) }
                    .frame(width: TimelineLayout.headerWidth(model), height: TimelineLayout.zone)
                    .offset(y: ruler + layout.videoZoneY - view.scrollY)
                AddTrackButton(label: "Audio") { model.addTrack(.audio) }
                    .frame(width: TimelineLayout.headerWidth(model), height: TimelineLayout.zone)
                    .offset(y: ruler + layout.audioZoneY - view.scrollY)

                // Corner above the headers, level with the ruler.
                Theme.panel
                    .frame(width: TimelineLayout.headerWidth(model), height: ruler)
                    .overlay(Hairline(), alignment: .bottom)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .clipped()
            // Clipping only hides headers scrolled off the top. Without a content shape they'd still take clicks meant for the toolbar above.
            .contentShape(Rectangle())
        }
        .background(Theme.bg)
    }
}

/// The caption track's header: C1, its eye, and a click shows the caption style in the inspector.
struct CaptionHeader: View {
    @ObservedObject var model: EditorModel
    let track: CaptionTrack

    var body: some View {
        let focused = model.captionsFocused || !model.captionSelection.isEmpty
        HStack(spacing: 3) {
            Text("C1")
                .font(Theme.mono(11.5, .semibold))
                .foregroundStyle(track.hidden ? Theme.textFaint : Theme.text)
                .frame(width: 24, alignment: .leading)
            MiniKey(symbol: track.hidden ? "eye.slash" : "eye", on: track.hidden, help: track.hidden ? "Show Captions" : "Hide Captions") {
                model.setCaptionsHidden(!track.hidden)
            }
            Text("Captions")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(focused ? Theme.text : Theme.textDim)
                .padding(.leading, 4)
            Spacer(minLength: 0)
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.panel)
        .overlay(Hairline(), alignment: .bottom)
        .contentShape(Rectangle())
        .onTapGesture { model.focusCaptions() }
        .help("Captions: click for their style")
        .contextMenu {
            Button(track.hidden ? "Show Captions" : "Hide Captions") { model.setCaptionsHidden(!track.hidden) }
            Divider()
            Button("Delete Caption Track") { model.removeCaptionTrack() }
        }
    }
}

struct AddTrackButton: View {
    let label: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "plus").font(.system(size: 9, weight: .bold))
                Text(label).font(.system(size: 10, weight: .medium))
                Spacer()
            }
            .foregroundStyle(hovering ? Theme.text : Theme.textFaint)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(hovering ? Theme.hover : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help("Add \(label) Track")
    }
}

struct TrackHeader: View {
    @ObservedObject var model: EditorModel
    let track: Track
    let label: String
    let canDelete: Bool
    @State private var draft = ""
    @FocusState private var typing: Bool

    private func update(_ body: @escaping (inout Track) -> Void) {
        model.mutate { $0.updateTrack(track.id, body) }
    }

    /// Starts typing the track's name in its header (the column widens for it).
    private func rename() {
        draft = track.name ?? ""
        model.namingTrack = track.id
        DispatchQueue.main.async { typing = true }
    }

    /// Return or clicking away keeps the name (empty takes it off); Esc leaves it as it was.
    private func finishNaming(keep: Bool) {
        guard model.namingTrack == track.id else { return }
        model.namingTrack = nil
        var renamed = track
        renamed.rename(draft)
        let name = renamed.name
        if keep, name != track.name { update { $0.name = name } }
    }

    var body: some View {
        let off = track.locked || (track.kind == .video ? track.hidden : !model.project.isAudible(track))
        let name = track.name ?? ""
        HStack(spacing: 3) {
            // The number, then the name if the track has one ("A1 · Voice"). Double-click to name it.
            HStack(spacing: 1) {
                Text(label)
                    .font(Theme.mono(11.5, .semibold))
                    .foregroundStyle(off ? Theme.textFaint : Theme.text)
                if track.duckUnder != nil {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 7, weight: .heavy))
                        .foregroundStyle(Theme.accent)
                        .help("Ducks under another track")
                }
                if model.namingTrack == track.id {
                    TextField("Name", text: $draft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 4)
                        .frame(height: 20)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Theme.field))
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Theme.text.opacity(typing ? 0.85 : 0)))
                        .focused($typing)
                        .onSubmit { finishNaming(keep: true) }
                        .onExitCommand { finishNaming(keep: false) }
                        .onChange(of: typing) { _, now in if !now { finishNaming(keep: true) } }
                        .padding(.leading, 3)
                } else if !name.isEmpty {
                    Text("· " + name)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(off ? Theme.textFaint : Theme.textDim)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, 3)
                        .help(name)
                }
            }
            .frame(width: TimelineLayout.headerWidth(model) - 152, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { rename() }
            if track.kind == .audio {
                LetterToggle(letter: "M", on: track.muted, color: Theme.text, help: "Mute") { update { $0.muted.toggle() } }
                LetterToggle(letter: "S", on: track.solo, color: Theme.text, help: "Solo") { update { $0.solo.toggle() } }
            } else {
                MiniKey(symbol: track.hidden ? "eye.slash" : "eye", on: track.hidden, help: track.hidden ? "Show" : "Hide") {
                    update { $0.hidden.toggle() }
                }
            }
            MiniKey(symbol: "lock", on: track.locked, help: track.locked ? "Unlock" : "Lock") {
                update { $0.locked.toggle() }
            }
            Spacer(minLength: 0)
            if track.kind == .audio {
                GainPill(db: track.gainDB) { value in
                    model.live(autoCommit: false) { $0.updateTrack(track.id) { $0.gainDB = value } }
                } onEnd: {
                    model.commitLive()
                }
                LevelMeter(meters: model.meters, track: track.id)
                    .frame(width: 6)
                    .padding(.vertical, 8)
                    .padding(.leading, 3)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.panel)
        .overlay(Hairline(), alignment: .bottom)
        .contextMenu {
            Button(name.isEmpty ? "Name Track…" : "Rename Track…") { rename() }
            if !name.isEmpty { Button("Clear Name") { update { $0.name = nil } } }
            Divider()
            if track.kind == .audio {
                let others = model.project.audioTracks.enumerated().filter { $0.element.id != track.id }
                Menu("Duck Under") {
                    Toggle("None", isOn: Binding(get: { track.duckUnder == nil }, set: { _ in model.duck(track.id, under: nil) }))
                    Divider()
                    ForEach(others, id: \.element.id) { item in
                        Toggle("A\(item.offset + 1)" + (item.element.name.map { "  \($0)" } ?? ""),
                               isOn: Binding(get: { track.duckUnder == item.element.id },
                                             set: { _ in model.duck(track.id, under: item.element.id) }))
                    }
                    Divider()
                    ForEach([-6.0, -12, -18, -24], id: \.self) { db in
                        Toggle("Down \(Int(-db)) dB", isOn: Binding(get: { abs(track.duckDB - db) < 0.01 },
                                                                    set: { _ in model.duck(track.id, under: track.duckUnder, amount: db) }))
                    }
                }
                Divider()
            }
            Button("Add Video Track") { model.addTrack(.video) }
            Button("Add Audio Track") { model.addTrack(.audio) }
            if canDelete {
                Divider()
                Button("Delete Track") { model.removeTrack(track.id) }
            }
        }
    }
}

/// A small square key with an icon, for hide and lock: white when on.
struct MiniKey: View {
    let symbol: String
    let on: Bool
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Glyph(symbol: symbol, size: 9.5, weight: .semibold)
                .foregroundStyle(on ? Theme.onText.opacity(0.85) : (hovering ? Theme.text : Theme.textDim))
                .frame(width: 20, height: 20)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(on ? Theme.text : (hovering ? Theme.hover : Theme.field)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(help)
    }
}

/// A one-letter toggle, for mute and solo.
struct LetterToggle: View {
    let letter: String
    let on: Bool
    let color: Color
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(letter)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(on ? Color.black.opacity(0.85) : (hovering ? Theme.text : Theme.textDim))
                .frame(width: 20, height: 20)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(on ? color : (hovering ? Theme.hover : Theme.field)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(help)
    }
}

/// A vertical segmented level meter. Lit segments are light grey, yellow from -12 dB and red from
/// -3 dB; one segment briefly holds the recent peak; the top segment is red while the signal is at
/// full scale. Everything empties the moment playback stops. Pass no track for the output.
struct LevelMeter: View {
    enum Side { case both, left, right }
    @ObservedObject var meters: MeterState
    var track: UUID?
    /// For the output: one side, or both together.
    var side = Side.both

    private static let segment: CGFloat = 2
    private static let gap: CGFloat = 1

    private static func color(_ db: Double) -> Color {
        db > -3 ? Theme.alert : db > -12 ? Color(nsColor: Theme.NS.snap) : Theme.meterLow
    }

    var body: some View {
        let r = track.map { meters.tracks[$0] ?? MeterReading() }
            ?? (side == .left ? meters.masterLeft : side == .right ? meters.masterRight : meters.master)
        Canvas { ctx, size in
            let seg = Self.segment, gap = Self.gap
            let count = max(4, Int((size.height + gap) / (seg + gap)))
            let span = count - 1
            let lit = Int((Double(span) * ((r.level - MeterState.floor) / -MeterState.floor)).clamped(to: 0...Double(span)))
            let peak = Int((Double(span) * ((r.peak - MeterState.floor) / -MeterState.floor)).clamped(to: 0...Double(span))) - 1
            let totalH = CGFloat(count) * seg + CGFloat(count - 1) * gap
            let topY = size.height - totalH
            // Top segment: clip light.
            ctx.fill(Path(CGRect(x: 0, y: topY, width: size.width, height: seg)),
                     with: .color(r.clipped ? Theme.alert : Theme.well))
            // Remaining segments from top (span - 1) down to bottom (0).
            for step in 0..<span {
                let i = span - 1 - step
                let y = topY + CGFloat(step + 1) * (seg + gap)
                let on = i < lit || (i == peak && r.peak > MeterState.floor + 0.5)
                let col = on ? Self.color(MeterState.floor * (1 - Double(i + 1) / Double(span))) : Theme.well
                ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: seg)), with: .color(col))
            }
        }
        .help(r.clipped ? "Clipping" : "Level")
    }
}

/// Track level: drag sideways to change, or click to type a value (Return/click away confirms, Esc cancels).
struct GainPill: View {
    let db: Double
    let onChange: (Double) -> Void
    let onEnd: () -> Void
    @State private var hovering = false
    @State private var startDB: Double?
    @State private var editing = false
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if editing {
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.center)
                    .focused($focused)
                    .onSubmit(commit)
                    .onExitCommand { editing = false }
                    .onChange(of: focused) { _, isFocused in
                        if !isFocused, editing { commit() }
                    }
            } else {
                Text(formatDB(db).replacingOccurrences(of: " dB", with: ""))
            }
        }
        .font(Theme.mono(10))
        .foregroundStyle(editing || abs(db) > 0.05 ? Theme.text : Theme.textDim)
        .frame(width: 46, height: 22)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hovering || startDB != nil || editing ? Theme.hover : Theme.field))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Theme.text.opacity(editing ? 0.85 : 0)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .gesture(
            DragGesture(minimumDistance: 3)
                .onChanged { v in
                    guard !editing else { return }
                    if startDB == nil { startDB = db }
                    let raw = (startDB ?? 0) + Double(v.translation.width) * 0.15
                    onChange(min(12, max(-60, (raw * 10).rounded() / 10)))
                }
                .onEnded { _ in
                    guard startDB != nil else { return }
                    startDB = nil
                    onEnd()
                }
        )
        .simultaneousGesture(TapGesture().onEnded {
            guard !editing else { return }
            text = db <= -59.5 ? "-60" : String(format: "%.1f", db)
            editing = true
            focused = true
        })
        .help("Track level — drag, or click to type")
    }

    private func commit() {
        let cleaned = text.replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: "−", with: "-")
            .filter { "0123456789.-".contains($0) }
        if let v = Double(cleaned) {
            onChange(min(12, max(-60, (v * 10).rounded() / 10)))
            onEnd()
        }
        editing = false
    }
}
