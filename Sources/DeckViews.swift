import SwiftUI
import Darwin

// MARK: - Root

struct DeckRootView: View {
    @ObservedObject var deck: DeckModel
    unowned let controller: DeckController
    @ObservedObject var store = NoteStore.shared

    private var onRight: Bool { !deck.onLeftEdge }
    private var pillHeight: CGFloat { DeckGeom.pillHeight(noteCount: max(1, store.active.count)) }

    private func layout(_ panelHeight: CGFloat, notes: [Note]) -> DeckLayout {
        // Size tabs from the first page so the scroll area stays stable.
        let longestLabel = notes.prefix(Settings.fanLimit)
            .map { DeckGeom.verticalLabelHeight($0.displayTitle) }.max() ?? 0
        return DeckGeom.layout(panelHeight: panelHeight, count: notes.count, style: deck.style,
                               longestLabel: longestLabel,
                               showsActions: !(deck.alwaysShown && deck.hideActions))
    }

    var body: some View {
        // The height comes from the live layout pass, not from a value cached on
        // the model. When the panel resizes, AppKit relays out the existing view
        // tree at the new size *before* SwiftUI re-evaluates this body; anything
        // computed from a stored height is stale for that frame, and the pill
        // drew with zero padding at the top corner of the screen.
        GeometryReader { geo in
            let h = max(1, geo.size.height)
            let notes = store.active
            let lay = layout(h, notes: notes)

            ZStack(alignment: onRight ? .topTrailing : .topLeading) {

                if deck.fanVisible || h > lay.visibleStackHeight {
                    FanColumn(deck: deck, controller: controller,
                              notes: notes, layout: lay, onRight: onRight, pillHeight: pillHeight)
                        .padding(.top, lay.clampedFanTop(fanTop(lay) + (deck.fanDragOffset ?? 0)))
                }

                PillView(notes: notes)
                    .padding(.top, pillTop(panelHeight: h))
                    .padding(onRight ? .trailing : .leading, 1)
                    .transaction { $0.animation = nil }
                    .opacity(deck.state == .rest && !deck.pillHidden ? 1 : 0)
                    .animation(.easeInOut(duration: 0.20).delay(deck.state == .rest ? 0.12 : 0), value: deck.state)

                // Declared last so it covers the deck, flush to the screen edge.
                if let id = deck.state.expandedID, let note = store.note(id: id) {
                    NoteEditorView(note: note, deck: deck, controller: controller, onRight: onRight)
                        .padding(.top, editorTop(lay, id: id, notes: notes))
                        .transition(.asymmetric(insertion: .identity, removal: .modifier(
                            active: NotePull(hidden: true, onRight: onRight),
                            identity: NotePull(hidden: false, onRight: onRight))))
                        .id(id)
                }
            }
            // A ZStack is only as wide as its widest child, so it has to be told to fill
            // the panel — otherwise the deck sits at the panel's left edge with a dead
            // gap against the screen. Filling from the parent's proposal (rather than a
            // measured width) keeps it pinned to the edge through a resize.
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: onRight ? .topTrailing : .topLeading)
        }
        .animation(.spring(response: 0.30, dampingFraction: 0.9), value: deck.fanVisible)
        .animation(.easeInOut(duration: 0.22), value: deck.style)
    }

    /// Where the pill sits, for any panel height. At rest the panel is exactly the
    /// pill's height and this is zero; in a full-height panel it lands on the same
    /// screen position the resting panel occupies, so the pill does not move as the
    /// panel grows around it or shrinks back to it.
    private func pillTop(panelHeight h: CGFloat) -> CGFloat {
        let span = max(0, h - pillHeight)
        // Complement of the rounded offset the resting panel origin uses, so
        // the pill occupies the very pixels the shrunk panel will occupy.
        return span - (span * deck.yPosition).rounded()
    }

    private func fanTop(_ lay: DeckLayout) -> CGFloat {
        return lay.fanTop(position: deck.yPosition, pillHeight: pillHeight)
    }

    /// Keep the open note level with its own tab, without letting it run off-screen.
    private func editorTop(_ lay: DeckLayout, id: String, notes: [Note]) -> CGFloat {
        if let top = deck.openedTop { return top }
        let idx = notes.firstIndex { $0.id == id } ?? 0
        let h = deck.openedHeight
        let fTop = fanTop(lay)
        let strip = idx == lay.count - 1 ? lay.itemHeight : lay.pitch
        let offset = lay.overflows ? deck.fanScrollOffset : 0
        let stripCenter = fTop + min(max(0, CGFloat(idx) * lay.pitch + strip / 2 - offset), lay.visibleNotesHeight)
        let ideal = stripCenter - h / 2
        let lowest = max(10, lay.panelHeight - h - 10)
        let resolved = min(max(10, ideal), lowest)
        DispatchQueue.main.async {
            if deck.state.expandedID == id && deck.openedTop == nil {
                deck.openedTop = resolved
            }
        }
        return resolved
    }
}

// MARK: - Pill (at rest)

struct PillView: View {
    let notes: [Note]

    private var shown: [Note] { Array(notes.prefix(DeckGeom.maxDashes)) }
    private var overflow: Int { max(0, notes.count - DeckGeom.maxDashes) }

    var body: some View {
        VStack(spacing: DeckGeom.dashGap) {
            if notes.isEmpty { dash(Color.secondary.opacity(0.4)) }
            ForEach(shown) { dash($0.palette.dash) }
            if overflow > 0 { dash(Color.secondary.opacity(0.5)) }
        }
        .padding(.vertical, DeckGeom.pillPad)
        .frame(width: DeckGeom.pillWidth)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.black.opacity(0.55))
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.ultraThinMaterial)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .shadow(color: .black.opacity(0.22), radius: 6, x: -2, y: 1)
        )
    }

    private func dash(_ color: Color) -> some View {
        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .fill(color)
            .frame(width: DeckGeom.dashWidth, height: DeckGeom.dashHeight)
    }
}

// MARK: - Fan

struct FanColumn: View {
    @ObservedObject var deck: DeckModel
    unowned let controller: DeckController
    let notes: [Note]
    let layout: DeckLayout
    let onRight: Bool
    let pillHeight: CGFloat

    @State private var appeared = false
    @State private var hoveredNoteID: String?
    @State private var hoverWork: DispatchWorkItem?
    @State private var previewWork: DispatchWorkItem?
    @State private var previewNoteID: String?
    @State private var dragID: String?
    @State private var dragTarget: Int = 0

    private var isRevealed: Bool {
        deck.state != .rest && appeared
    }

    private var gripWidth: CGFloat {
        guard !notes.isEmpty else { return DeckGeom.tabWidth }
        return DeckGeom.visibleTabWidth(style: deck.style, height: layout.itemHeight)
    }

    private var activePreviewNote: Note? {
        guard let id = previewNoteID, dragID == nil, deck.state.expandedID == nil else { return nil }
        guard previewTop < layout.visibleNotesHeight, previewTop + layout.itemHeight > 0 else { return nil }
        return notes.first { $0.id == id }
    }

    private var previewIndex: Int {
        guard let id = previewNoteID, let idx = notes.firstIndex(where: { $0.id == id }) else { return 0 }
        return idx
    }

    private var previewTop: CGFloat {
        CGFloat(previewIndex) * layout.pitch - (layout.overflows ? deck.fanScrollOffset : 0)
    }

    private var dockAlignment: HorizontalAlignment { onRight ? .trailing : .leading }

    private var scrollEdgeMask: some View {
        let fadeHeight = min(DeckGeom.scrollEdgeFade, layout.visibleNotesHeight / 4)
        let top = min(fadeHeight, deck.fanScrollOffset)
        let remaining = layout.overflowHeight + DeckGeom.scrollTailPadding - deck.fanScrollOffset
        let bottom = min(layout.nextTabPeekHeight, layout.visibleNotesHeight, remaining)
        return VStack(spacing: 0) {
            if top > 1 {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: top)
            }
            Color.black
            if bottom > 1 {
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: bottom)
            }
        }
    }

    var body: some View {
        ZStack(alignment: onRight ? .topTrailing : .topLeading) {
            VStack(alignment: dockAlignment, spacing: 0) {
                VStack(alignment: dockAlignment, spacing: 0) {
                    if layout.overflows {
                        ScrollView(.vertical, showsIndicators: false) {
                            stack.frame(width: DeckGeom.fanWidth, alignment: onRight ? .trailing : .leading)
                                .padding(.bottom, DeckGeom.scrollTailPadding)
                        }
                        .frame(width: DeckGeom.fanWidth, height: layout.visibleNotesHeight)
                        .mask { scrollEdgeMask }
                        // Keep wheel events inside the deck across gaps between tabs.
                        .background(Color.black.opacity(1.0 / 255.0))
                        .onScrollGeometryChange(for: CGFloat.self) { geometry in
                            max(0, geometry.contentOffset.y + geometry.contentInsets.top)
                        } action: { _, offset in
                            deck.fanScrollOffset = offset
                        }
                    } else {
                        stack
                    }
                    if layout.showsActions {
                        PlusButton { (NSApp.delegate as? AppDelegate)?.newNote() }
                            .padding(.top, DeckGeom.plusGap)
                            .staged(index: actionIndex, total: stagedCount, revealed: isRevealed, onRight: onRight)
                        CogButton { (NSApp.delegate as? AppDelegate)?.openSettings() }
                            .padding(.top, DeckGeom.cogGap)
                            .staged(index: actionIndex + 1, total: stagedCount, revealed: isRevealed, onRight: onRight)
                    }
                }
                .overlay(alignment: onRight ? .trailing : .leading) { spine }

                DeckMoveGrip(width: gripWidth, onRight: onRight, isVisible: isRevealed && deck.state == .fan,
                             onMove: moveFan, onDrop: finishFanMove, onCancel: controller.cancelFanMove)
                    .opacity(isRevealed && deck.state == .fan ? 1 : 0)
                    .allowsHitTesting(isRevealed && deck.state == .fan)
            }

            if let previewNote = activePreviewNote {
                NotePreviewCard(note: previewNote, onRight: onRight, onHoverChanged: { inside in
                    if inside {
                        previewWork?.cancel()
                    } else {
                        cancelHoverPreview(for: previewNote.id)
                    }
                }) {
                    previewNoteID = nil
                    open(previewNote)
                }
                .padding(.top, max(0, previewTop))
                .padding(onRight ? .trailing : .leading, DeckGeom.tabWidth + 10)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .offset(x: onRight ? 10 : -10)),
                    removal: .opacity
                ))
            }
        }
        .onAppear {
            DispatchQueue.main.async { appeared = true }
        }
        .onChange(of: deck.revealTick) { _, _ in
            appeared = false
            hoveredNoteID = nil
            previewNoteID = nil
            DispatchQueue.main.async { appeared = true }
        }
        .onChange(of: deck.state) { _, newState in
            if newState != .fan {
                hoveredNoteID = nil
                controller.cancelFanMove()
            }
            if newState == .rest {
                appeared = false
                previewNoteID = nil
                cancelHoverOpen()
                cancelHoverPreview()
            }
        }
    }

    private func moveFan(_ offset: CGFloat) {
        if deck.fanDragOffset == nil {
            hoveredNoteID = nil
            previewNoteID = nil
            cancelHoverOpen()
            cancelHoverPreview()
        }
        controller.moveFan(by: offset)
    }

    private func finishFanMove(_ offset: CGFloat) {
        let start = layout.fanTop(position: deck.yPosition, pillHeight: pillHeight)
        let position = layout.deckPosition(fanTop: start + offset, pillHeight: pillHeight)
        controller.finishFanMove(position: position)
    }

    private var actionIndex: Int { max(1, min(notes.count, Settings.fanLimit)) }
    private var stagedCount: Int { actionIndex + (layout.showsActions ? 2 : 0) }

    /// The lap comes from negative stack spacing — real layout, so hit areas follow
    /// the tabs. (`.offset` would draw them in the right place but leave their taps
    /// behind at the top of the stack.) Paint order is left to declaration order: a
    /// stack draws later children on top, which is exactly the lap we want. An
    /// explicit `zIndex` per tab is *not* equivalent — it reorders neighbours and
    /// breaks the shingle.
    private var stack: some View {
        VStack(spacing: layout.spacing) {
            if notes.isEmpty {
                EmptyTab(height: layout.itemHeight, strip: layout.pitch, onRight: onRight) {
                    (NSApp.delegate as? AppDelegate)?.newNote()
                }
                .staged(index: 0, total: stagedCount, revealed: isRevealed, onRight: onRight)
            }
            ForEach(Array(notes.enumerated()), id: \.element.id) { idx, note in
                Group {
                    if deck.style == .compact {
                        ChipTab(note: note,
                                isOpen: deck.state.expandedID == note.id,
                                hovering: hoveredNoteID == note.id,
                                onRight: onRight,
                                action: { open(note) },
                                onHoverChanged: { inside in
                                    handleHover(note: note, inside: inside)
                                })
                    } else {
                        VerticalTab(note: note,
                                    isOpen: deck.state.expandedID == note.id,
                                    hovering: hoveredNoteID == note.id,
                                    height: layout.itemHeight,
                                    strip: layout.pitch,
                                    onRight: onRight,
                                    lifted: dragID == note.id,
                                    action: { open(note) },
                                    onDragChanged: { dy in
                                        if dragID != note.id {
                                            dragID = note.id
                                            dragTarget = idx
                                            deck.isDragging = true
                                            hoveredNoteID = nil
                                            cancelHoverOpen()
                                            cancelHoverPreview()
                                        }
                                        // Assign only on a real slot change, so the
                                        // column redraws a handful of times per drag
                                        // rather than on every pointer move.
                                        let next = target(from: idx, dy: dy)
                                        if next != dragTarget { dragTarget = next }
                                    },
                                    onHoverChanged: { inside in
                                        handleHover(note: note, inside: inside)
                                    },
                                    onDragEnded: { dy in
                                        let to = target(from: idx, dy: dy)
                                        dragID = nil
                                        deck.isDragging = false
                                        if to != idx { NoteStore.shared.reorder(id: note.id, by: to - idx) }
                                    })
                    }
                }
                // Only the tabs stepping aside animate; the dragged one carries its
                // own un-animated offset.
                .offset(y: shift(idx))
                .animation(dragID == note.id ? nil
                           : .spring(response: 0.26, dampingFraction: 0.86), value: dragTarget)
                // Only the tab being dragged is raised. Giving *every* tab a
                // zIndex reorders neighbours and breaks the shingle; leaving the
                // rest at the default keeps their declaration order intact.
                .zIndex(dragID == note.id ? 900 : 0)
                .staged(index: min(idx, actionIndex - 1), total: stagedCount,
                        revealed: isRevealed, onRight: onRight)
            }
        }
        .frame(width: DeckGeom.tabWidth)
        // Create, archive, delete or reorder: the surviving tabs glide to
        // their new slots instead of snapping (issue #34). Keyed on the ids so
        // a drag in progress — same ids — is never slowed down by it.
        .animation(.easeInOut(duration: 0.18), value: notes.map(\.id))
    }

    private func handleHover(note: Note, inside: Bool) {
        guard !deck.isDragging, deck.state.expandedID == nil else {
            cancelHoverOpen()
            cancelHoverPreview()
            return
        }
        if inside {
            hoveredNoteID = note.id
            // Hover-to-open makes the preview pointless — the note itself is
            // about to appear — so it wins and the card is skipped entirely.
            if deck.openOnHover { scheduleHoverOpen(note.id) }
            else if deck.tabPreview { scheduleHoverPreview(note) }
        } else if hoveredNoteID == note.id {
            hoveredNoteID = nil
            cancelHoverOpen()
            cancelHoverPreview(for: note.id)
        }
    }

    /// The pointer has to rest on a tab before it opens, or sweeping across the
    /// deck opens every note on the way past.
    private func scheduleHoverOpen(_ id: String) {
        hoverWork?.cancel()
        let work = DispatchWorkItem {
            guard deck.openOnHover, dragID == nil, deck.state.expandedID != id else { return }
            previewNoteID = nil
            controller.expand(id)
        }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Settings.openOnHoverDelay, execute: work)
    }

    private func cancelHoverOpen() { hoverWork?.cancel(); hoverWork = nil }

    private func scheduleHoverPreview(_ note: Note) {
        previewWork?.cancel()
        if previewNoteID != nil, previewNoteID != note.id {
            withAnimation(.easeOut(duration: 0.10)) {
                previewNoteID = nil
            }
        }
        let work = DispatchWorkItem {
            guard dragID == nil, deck.state.expandedID == nil, deck.tabPreview,
                  !deck.openOnHover else { return }
            withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                previewNoteID = note.id
            }
        }
        previewWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Settings.tabPreviewDelay, execute: work)
    }

    private func cancelHoverPreview(for id: String? = nil) {
        previewWork?.cancel()
        let work = DispatchWorkItem {
            if id == nil || previewNoteID == id {
                withAnimation(.easeOut(duration: 0.12)) {
                    previewNoteID = nil
                }
            }
        }
        previewWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private var dragFrom: Int? { notes.firstIndex { $0.id == dragID } }

    /// Which slot the tab would drop into. A tab has to travel 60% of a slot
    /// before the target moves, not 50% — at the halfway mark the smallest
    /// pointer jitter flips the answer back and forth every frame, and each flip
    /// animates a whole row of tabs. That oscillation is the flashing.
    private func target(from: Int, dy: CGFloat) -> Int {
        let pitch = max(1, layout.pitch)
        let raw = dy / pitch
        let slots = raw > 0 ? Int(floor(raw + 0.4)) : Int(ceil(raw - 0.4))
        return min(max(0, from + slots), notes.count - 1)
    }

    /// The other tabs step aside as the dragged one passes, so the gap you are
    /// dropping into is always visible.
    private func shift(_ index: Int) -> CGFloat {
        guard let from = dragFrom, index != from else { return 0 }
        let to = dragTarget
        if from < to, index > from, index <= to { return -layout.pitch }
        if from > to, index < from, index >= to { return layout.pitch }
        return 0
    }

    private func open(_ note: Note) {
        if deck.state.expandedID == note.id { controller.collapse() }
        else { controller.expand(note.id) }
    }

    /// The dashed rule the deck hangs from, right at the screen edge.
    private var spine: some View {
        EdgeLine()
            .stroke(style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
            .foregroundStyle(Color.white.opacity(0.35))
            .frame(width: 1, height: min(layout.visibleStackHeight + 26, layout.cap))
            .padding(onRight ? .trailing : .leading, 3)
            .allowsHitTesting(false)
    }
}

private struct DeckGripDots: View {
    @Environment(\.displayScale) private var displayScale
    let width: CGFloat

    var body: some View {
        let baseDiameter = DeckGeom.tabWidth * 0.12
        let diameter = Int(baseDiameter.rounded(.up))
        let minimumStep = diameter + 1
        let columnStep = max(minimumStep, Int((width - 3.25 * baseDiameter).rounded()))
        let rowStep = max(minimumStep, Int((1.45 * baseDiameter).rounded()))
        let scale = max(1, Int(displayScale.rounded()))
        if let image = Self.raster(diameter: scale * diameter,
                                   columnStep: scale * columnStep, rowStep: scale * rowStep) {
            Image(decorative: image, scale: CGFloat(scale))
                .interpolation(.none)
                .frame(width: width)
        }
    }

    private static func raster(diameter: Int, columnStep: Int, rowStep: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let alpha = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let dot = CGContext(data: nil, width: diameter, height: diameter, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: colorSpace, bitmapInfo: alpha),
              let grid = CGContext(data: nil, width: columnStep + diameter, height: rowStep + diameter,
                                   bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: alpha)
        else { return nil }

        // Stamp the same antialiased dot into all four positions. Drawing the
        // circles separately can give them different pixel coverage.
        dot.setFillColor(gray: 1, alpha: 0.68)
        dot.fillEllipse(in: CGRect(x: 0, y: 0, width: diameter, height: diameter))
        guard let stamp = dot.makeImage() else { return nil }
        grid.interpolationQuality = .none
        for row in 0..<2 {
            for column in 0..<2 {
                grid.draw(stamp, in: CGRect(x: column * columnStep, y: row * rowStep,
                                            width: diameter, height: diameter))
            }
        }
        return grid.makeImage()
    }
}

private struct DeckMoveGrip: View {
    let width: CGFloat
    let onRight: Bool
    let isVisible: Bool
    let onMove: (CGFloat) -> Void
    let onDrop: (CGFloat) -> Void
    let onCancel: () -> Void

    @State private var hovering = false
    @GestureState private var dragging = false

    var body: some View {
        DeckGripDots(width: width)
        .opacity(hovering || dragging ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: hovering)
        .frame(width: DeckGeom.tabWidth, height: DeckGeom.gripHeight,
               alignment: onRight ? .trailing : .leading)
        .padding(.top, DeckGeom.gripGap)
        .frame(width: DeckGeom.gripHitWidth, alignment: onRight ? .trailing : .leading)
        // The window server sends clicks through pixels with zero alpha,
        // even when SwiftUI's content shape covers them.
        .background(Color.black.opacity(1.0 / 255.0))
        .background {
            if isVisible { DeckGripCursorRegion() }
        }
        .contentShape(Rectangle())
        .pointerStyle(dragging ? .grabActive : .grabIdle)
        .onHover { hovering = $0 }
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($dragging) { _, value, _ in value = true }
            .onChanged { value in
                NSCursor.closedHand.set()
                onMove(value.translation.height)
            }
            .onEnded { value in onDrop(value.translation.height) })
        .onChange(of: dragging) { _, active in
            if !active {
                (hovering ? NSCursor.openHand : NSCursor.arrow).set()
                // A cancelled gesture resets its state without calling onEnded.
                DispatchQueue.main.async { onCancel() }
            }
        }
        .help(L10n.text("help.move_deck"))
        .accessibilityLabel(L10n.text("help.move_deck"))
    }
}

private struct DeckGripCursorRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> TrackingView { TrackingView() }
    func updateNSView(_ view: TrackingView, context: Context) {}

    final class TrackingView: NSView {
        private static weak var cursorOwner: TrackingView?

        // An inactive NSPanel can receive hover events, but AppKit's NSCursor
        // only updates the app's cursor until WindowServer permits it to show
        // a cursor in the background. Resolve the optional SPI at runtime.
        private static let setBackgroundCursor: ((Bool) -> Void)? = {
            typealias ConnectionID = @convention(c) () -> Int32
            typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
            let loadedImages = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
            guard let connectionSymbol = dlsym(loadedImages, "CGSMainConnectionID"),
                  let propertySymbol = dlsym(loadedImages, "CGSSetConnectionProperty") else { return nil }
            let connectionID = unsafeBitCast(connectionSymbol, to: ConnectionID.self)
            let setProperty = unsafeBitCast(propertySymbol, to: SetProperty.self)
            return { enabled in
                let connection = connectionID()
                _ = setProperty(connection, connection, "SetsCursorInBackground" as CFString,
                                enabled ? kCFBooleanTrue : kCFBooleanFalse)
            }
        }()

        // The SwiftUI view still handles the actual mouse press and drag.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            // The deck can be used while another app is active.
            addTrackingArea(NSTrackingArea(rect: .zero,
                options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { showHand() }
        override func mouseMoved(with event: NSEvent) { showHand() }
        override func mouseExited(with event: NSEvent) { releaseCursor() }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { releaseCursor() }
            super.viewWillMove(toWindow: newWindow)
        }

        private func showHand() {
            guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
            if Self.cursorOwner == nil { Self.setBackgroundCursor?(true) }
            Self.cursorOwner = self
            NSCursor.openHand.set()
        }

        private func releaseCursor() {
            guard Self.cursorOwner === self else { return }
            if NSEvent.pressedMouseButtons & 1 == 0 && NSCursor.current == .openHand {
                NSCursor.arrow.set()
            }
            Self.setBackgroundCursor?(false)
            Self.cursorOwner = nil
        }
    }
}

/// A short slide and fade back into the tab when the note closes.
struct NotePull: ViewModifier {
    let hidden: Bool
    let onRight: Bool

    func body(content: Content) -> some View {
        content
            .offset(x: hidden ? (onRight ? 40 : -40) : 0)
            .scaleEffect(hidden ? 0.965 : 1, anchor: onRight ? .trailing : .leading)
            .opacity(hidden ? 0 : 1)
    }
}

struct EdgeLine: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.midX, y: r.minY))
        p.addLine(to: CGPoint(x: r.midX, y: r.maxY))
        return p
    }
}

/// Rounded on the outward-facing side only, so the tab reads as docked to the edge.
func edgeTabShape(onRight: Bool, radius r: CGFloat = DeckGeom.tabCornerRadius) -> UnevenRoundedRectangle {
    UnevenRoundedRectangle(
        topLeadingRadius: onRight ? r : 0,
        bottomLeadingRadius: onRight ? r : 0,
        bottomTrailingRadius: onRight ? 0 : r,
        topTrailingRadius: onRight ? 0 : r,
        style: .continuous)
}

// MARK: - Tabs

/// Draws a title down the tab while respecting Unicode's usual vertical
/// presentation. CJK characters and emoji stay upright; Latin, numbers and
/// other scripts remain a rotated run so words do not become a stack of
/// disconnected letters.
struct VerticalTabLabel: View {
    let title: String
    let strip: CGFloat
    let onRight: Bool
    let ink: Color
    var inkOpacity = 0.85

    private var text: String { title.uppercased() }
    private var runs: [VerticalLabelRun] { VerticalLabelLayout.runs(for: text) }
    private var usesUprightGlyphs: Bool {
        runs.contains { $0.orientation == .upright }
    }
    private var availableAdvance: CGFloat {
        max(20, strip - DeckGeom.labelInset)
    }

    var body: some View {
        if usesUprightGlyphs {
            let fitted = VerticalLabelLayout.fittingRuns(for: text,
                                                         maxAdvance: availableAdvance)
            // A vertical title reads from top to bottom on either edge.
            VStack(spacing: 0) {
                ForEach(Array(fitted.enumerated()), id: \.offset) { _, run in
                    runView(run, availableWidth: availableAdvance)
                }
            }
            // Keep short upright titles centred in the exposed strip just like
            // the rotated Text path. A top anchor makes a four-character CJK
            // title look stranded at the edge of a tall tab.
            .frame(width: DeckGeom.tabWidth, height: strip, alignment: .center)
        } else {
            // Keep the established treatment for titles with no upright
            // characters: one rotated Text preserves normal word shaping and
            // SwiftUI's native tail ellipsis.
            Text(text)
                .font(Ink.tabFont)
                .tracking(Ink.tabTracking)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(ink.opacity(inkOpacity))
                .frame(width: availableAdvance, height: DeckGeom.tabWidth)
                .rotationEffect(.degrees(onRight ? 90 : -90))
                .frame(width: DeckGeom.tabWidth, height: strip)
        }
    }

    @ViewBuilder
    private func runView(_ run: VerticalLabelRun, availableWidth: CGFloat) -> some View {
        switch run.orientation {
        case .upright:
            Text(run.text)
                .font(Ink.tabFont)
                .foregroundStyle(ink.opacity(inkOpacity))
                .frame(width: max(20, DeckGeom.tabWidth - DeckGeom.labelInset),
                       height: run.advance)
        case .rotated:
            Text(run.text)
                .font(Ink.tabFont)
                .tracking(Ink.tabTracking)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(ink.opacity(inkOpacity))
                .frame(width: availableWidth, height: DeckGeom.tabWidth)
                .rotationEffect(.degrees(90))
                .frame(width: DeckGeom.tabWidth, height: run.advance)
        }
    }
}

/// A tab keeps its colour and carries its label turned on its side.
///
/// Tabs overlap, so the label is pinned to the top of the tab — the part that
/// stays uncovered. Hovering pulls the tab inward without moving its slot.
struct VerticalTab: View {
    let note: Note
    let isOpen: Bool
    let hovering: Bool
    let height: CGFloat
    let strip: CGFloat          // the part of this tab the next one does not cover
    let onRight: Bool
    var lifted: Bool = false
    let action: () -> Void
    var onDragChanged: (CGFloat) -> Void = { _ in }
    var onHoverChanged: (Bool) -> Void = { _ in }
    var onDragEnded: (CGFloat) -> Void = { _ in }

    @State private var dragging = false
    /// Held here rather than on the column: the dragged tab has to follow the
    /// pointer every frame, and keeping that state local means one small view
    /// redraws instead of every tab, its shadow and its material.
    @State private var dy: CGFloat = 0

    /// Past this much vertical travel it is a reorder, not a tap.
    private static let slop: CGFloat = 5

    /// One gesture, not a tap competing with a long-press. A press that never
    /// travels is a tap; anything that travels is a drag — and once it is a drag
    /// the tap can no longer fire, so dragging a tab cannot also open its note.
    private var press: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                if !dragging, abs(v.translation.height) > Self.slop { dragging = true }
                guard dragging else { return }
                dy = v.translation.height
                onDragChanged(dy)          // the column only reacts if the slot changed
            }
            .onEnded { v in
                if dragging {
                    onDragEnded(v.translation.height)
                } else if abs(v.translation.height) <= Self.slop {
                    action()
                }
                dragging = false
                dy = 0
            }
    }

    var body: some View {
        ZStack(alignment: .top) {
            edgeTabShape(onRight: onRight)
                .fill(note.palette.paper)
                .shadow(color: .black.opacity(lifted ? 0.42 : (isOpen || hovering ? 0.32 : 0.22)),
                        radius: lifted ? 16 : (isOpen || hovering ? 9 : 6),
                        x: onRight ? -3 : 3, y: lifted ? 6 : 2)
            VerticalTabLabel(title: note.displayTitle,
                             strip: strip,
                             onRight: onRight,
                             ink: note.palette.ink)
                .offset(x: onRight ? -DeckGeom.bleed / 2 : DeckGeom.bleed / 2)
        }
        .frame(width: DeckGeom.tabWidth + DeckGeom.bleed, height: height, alignment: .top)
        .scaleEffect(lifted ? 1.04 : 1, anchor: onRight ? .trailing : .leading)
        .rotationEffect(.degrees(DeckGeom.lean(onRight: onRight)), anchor: onRight ? .trailing : .leading)
        .offset(x: onRight ? DeckGeom.bleed : -DeckGeom.bleed)
        .frame(width: DeckGeom.tabWidth)
        .overlay(alignment: onRight ? .topTrailing : .topLeading) {
            if note.pinned {
                Circle()
                    .fill(note.palette.dash)
                    .frame(width: 5, height: 5)
                    .padding(.top, 7)
                    .padding(onRight ? .trailing : .leading, 9)
            }
        }
        .modifier(TabHoverLift(active: hovering && !lifted, onRight: onRight))
        // Keep the pointer target in the tab's slot while the paper moves.
        .frame(width: DeckGeom.tabWidth, height: height)
        // Dragging tracks the pointer directly; the hover animation stays inside the frame.
        .offset(y: dy)
        .contentShape(Rectangle())
        .gesture(press)
        // A tab in the floating deck must receive the press that makes the window key.
        .allowsWindowActivationEvents()
        .onHover(perform: onHoverChanged)
        .animation(.spring(response: 0.28, dampingFraction: 0.8), value: isOpen)
        .animation(.spring(response: 0.26, dampingFraction: 0.75), value: lifted)
        .noteContextMenu(note)
        .help(note.displayTitle)
    }
}

/// Compact style — colour only, so the deck barely touches the screen.
struct ChipTab: View {
    let note: Note
    let isOpen: Bool
    let hovering: Bool
    let onRight: Bool
    let action: () -> Void
    var onHoverChanged: (Bool) -> Void = { _ in }

    var body: some View {
        Button(action: action) {
            edgeTabShape(onRight: onRight, radius: DeckGeom.chipCornerRadius)
                .fill(note.palette.dash)
                .frame(width: DeckGeom.chipWidth, height: DeckGeom.chipHeight)
                .shadow(color: .black.opacity(isOpen || hovering ? 0.34 : 0.22), radius: isOpen || hovering ? 8 : 5,
                        x: onRight ? -2 : 2, y: 1)
                .rotationEffect(.degrees(DeckGeom.lean(onRight: onRight) * DeckGeom.compactLeanFactor),
                                anchor: onRight ? .trailing : .leading)
                .offset(x: onRight ? DeckGeom.bleed / 2 : -DeckGeom.bleed / 2)
                .modifier(TabHoverLift(active: hovering, onRight: onRight))
                .frame(width: DeckGeom.chipWidth, height: DeckGeom.chipHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(TabPressStyle())
        .animation(.spring(response: 0.26, dampingFraction: 0.8), value: isOpen)
        .onHover { onHoverChanged($0) }
        .noteContextMenu(note)
        .help(note.displayTitle)
    }
}

private struct TabHoverLift: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let active: Bool
    let onRight: Bool

    func body(content: Content) -> some View {
        content
            .rotationEffect(.degrees(active && !reduceMotion ? DeckGeom.lean(onRight: onRight) * 1.5 : 0),
                            anchor: onRight ? .trailing : .leading)
            .offset(x: active && !reduceMotion ? (onRight ? -DeckGeom.hoverLift : DeckGeom.hoverLift) : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: active)
    }
}

/// Flyout preview card showing a note's title, checklist progress, and body snippet on tab hover.
struct NotePreviewCard: View {
    let note: Note
    let onRight: Bool
    var onHoverChanged: ((Bool) -> Void)? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(note.palette.dash)
                        .frame(width: 7, height: 7)
                    Text(note.displayTitle)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(note.palette.ink)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let prog = note.taskProgress {
                        Text("\(prog.done)/\(prog.total)")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundStyle(note.palette.ink.opacity(0.65))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(note.palette.ink.opacity(0.12)))
                    }
                    if note.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8.5))
                            .foregroundStyle(note.palette.ink.opacity(0.7))
                    }
                }

                let lines = note.body.split(whereSeparator: \.isNewline).map(String.init)
                    .map(Note.strippingImageTokens)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                let previewLines = Array((note.hasCustomTitle ? lines : Array(lines.dropFirst())).prefix(4))
                if !previewLines.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(previewLines.enumerated()), id: \.offset) { _, line in
                            if Tasks.isTask(line) {
                                let isDone = Tasks.marker(of: line) == Tasks.done
                                HStack(spacing: 4) {
                                    // Done tasks dim in the note's own ink, exactly as the
                                    // editor draws them. Color.secondary follows the system
                                    // appearance, not the paper — near-white in dark mode.
                                    Image(systemName: isDone ? "checkmark.square.fill" : "square")
                                        .font(.system(size: 8.5))
                                        .foregroundStyle(note.palette.ink.opacity(isDone ? 0.45 : 0.75))
                                    Text(Tasks.stripped(line))
                                        .font(.system(size: 10.5))
                                        .strikethrough(isDone, color: note.palette.ink.opacity(0.45))
                                        .foregroundStyle(note.palette.ink.opacity(isDone ? 0.45 : 0.85))
                                        .lineLimit(1)
                                }
                            } else {
                                Text(line)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(note.palette.ink.opacity(0.8))
                                    .lineLimit(1)
                            }
                        }
                    }
                } else {
                    Text(L10n.text("note.empty"))
                        .font(.system(size: 10).italic())
                        .foregroundStyle(note.palette.ink.opacity(0.45))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(width: 210, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(note.palette.paper)
                    .shadow(color: .black.opacity(0.26), radius: 9, x: onRight ? -3 : 3, y: 2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(note.palette.ink.opacity(0.12), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { onHoverChanged?($0) }
    }
}

struct EmptyTab: View {
    let height: CGFloat
    let strip: CGFloat
    let onRight: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .top) {
                edgeTabShape(onRight: onRight).fill(.ultraThinMaterial)
                VerticalTabLabel(title: L10n.text("note.new_tab"), strip: strip,
                                 onRight: onRight, ink: .secondary, inkOpacity: 1)
            }
            .frame(width: DeckGeom.tabWidth, height: height, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(TabPressStyle())
    }
}

struct PlusButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.75))
                .frame(width: DeckGeom.plusSize, height: DeckGeom.plusSize)
                .background(Circle().fill(.regularMaterial)
                    .shadow(color: .black.opacity(0.22), radius: 5, y: 1))
                .scaleEffect(hovering ? 1.08 : 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .help(L10n.text("help.new_note"))
    }
}

/// Settings, one step below the new-note button. The pill's context menu still
/// has everything; this is just the door people can find.
struct CogButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "gearshape")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary.opacity(hovering ? 0.8 : 0.5))
                .frame(width: DeckGeom.cogSize, height: DeckGeom.cogSize)
                .background(Circle().fill(.regularMaterial)
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 1))
                .scaleEffect(hovering ? 1.08 : 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .help(L10n.text("help.settings"))
    }
}

// MARK: - Shared bits

extension View {
    func noteContextMenu(_ note: Note) -> some View {
        contextMenu {
            Button(note.pinned ? L10n.text("action.unpin") : L10n.text("action.pin")) { NoteStore.shared.togglePin(id: note.id) }
            Button(L10n.text("action.archive")) { NoteStore.shared.setArchived(id: note.id, true) }
            Button(L10n.text("help.cycle_colour")) { NoteStore.shared.cycleColor(id: note.id) }
            Divider()
            Button(L10n.text("action.delete")) { NoteStore.shared.delete(id: note.id) }
            // With the deck's + and cog buttons hidden (issue #36 toggle), a
            // tab's menu is the only pointer-reachable door to these two.
            if Settings.deckAlwaysShown && Settings.deckHideActions {
                Divider()
                Button(L10n.text("menu.new_note")) { (NSApp.delegate as? AppDelegate)?.newNote() }
                Button(L10n.text("menu.settings")) { (NSApp.delegate as? AppDelegate)?.openSettings() }
            }
        }
    }
}

// MARK: - Staging (the 45 ms shingle)

private struct Staged: ViewModifier {
    let index: Int
    let totalCount: Int
    let revealed: Bool
    let onRight: Bool

    func body(content: Content) -> some View {
        let delay = revealed
            ? Double(index) * 0.042
            : Double(max(0, totalCount - 1 - index)) * 0.030
        content
            .offset(x: revealed ? 0 : (onRight ? DeckGeom.tabWidth + 24 : -(DeckGeom.tabWidth + 24)))
            .opacity(revealed ? 1 : 0)
            .animation(.spring(response: 0.34, dampingFraction: 0.84)
                        .delay(delay), value: revealed)
    }
}

private extension View {
    func staged(index: Int, total: Int = 1, revealed: Bool, onRight: Bool) -> some View {
        modifier(Staged(index: index, totalCount: total, revealed: revealed, onRight: onRight))
    }
}

struct TabPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
