import CAMCore
import SwiftUI

struct SessionMapButton: View {
    @Binding var isShowing: Bool

    var body: some View {
        let label = isShowing ? L("Show session list") : L("Open Session Map")
        Button { isShowing.toggle() } label: {
            Path { path in
                path.addRect(CGRect(x: 1, y: 5, width: 6, height: 6))
                for y in [CGFloat(3), 13] {
                    path.move(to: CGPoint(x: 7, y: 8))
                    path.addLine(to: CGPoint(x: 12, y: y))
                    path.addRect(CGRect(x: 12, y: y - 2, width: 4, height: 4))
                }
            }
            .stroke(style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
            .frame(width: 17, height: 16)
            .foregroundStyle(isShowing ? Theme.measured : Theme.textSecondary)
            .frame(width: 24, height: 20)
            .background(RoundedRectangle(cornerRadius: 5).fill(isShowing ? Theme.measured.opacity(0.15) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}

struct SessionMapControls: View {
    @Binding var dimension: SessionMapDimension
    @Binding var color: SessionMapColor

    var body: some View {
        HStack(spacing: 8) {
            Text(L("Session Map"))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
            Spacer()
            Picker(L("Color by"), selection: $color) {
                Text(L("Role")).tag(SessionMapColor.role)
                Text(L("Session")).tag(SessionMapColor.session)
            }
            .fixedSize()
            .help(L("Connections keep the session color. Choose the color of the agent centers."))
            Picker(L("Map dimension"), selection: $dimension) {
                ForEach(SessionMapDimension.allCases, id: \.self) { mode in
                    Text(verbatim: mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 86)
            .accessibilityLabel(L("Map dimension"))
        }
        .controlSize(.small)
    }
}

struct SessionMapView: View {
    let sessions: [SessionSnapshot]
    let now: Date
    let generatedAt: Date
    let visibleHeight: CGFloat
    let backfilling: Bool
    let dimension: SessionMapDimension
    let color: SessionMapColor
    let completedSort: CompletedSubagentSort
    let readFailures: Set<ReadFailureIdentity>
    let observerFreshness: TimeInterval

    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    @State private var selection = SessionMapSelection()

    var body: some View {
        if let map = SessionMapContent(
            sessions: sessions, selection: selection, completedSort: completedSort, readFailures: readFailures, now: now
        ) {
            VStack(spacing: 0) {
                SessionMapBoard(
                    map: map, selection: $selection, now: now, livePass: backfilling ? nil : generatedAt,
                    visibleHeight: visibleHeight, dimension: dimension, color: color,
                    observerFreshness: observerFreshness
                )
                if let id = map.selection.detailID {
                    Divider().overlay(Theme.stroke)
                    HStack(alignment: .top, spacing: 4) {
                        if id == map.focused.id {
                            MainSessionRow(session: map.focused.session, isLast: true, now: now, observerFreshness: observerFreshness)
                        } else if let agent = map.focused.agents.first(where: { $0.id == id }) {
                            InvocationRow(invocation: agent, isLast: true, now: now)
                        }
                        Button { selection.detailID = nil } label: {
                            Image(systemName: "xmark.circle")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("Close details"))
                        .help(L("Close details"))
                    }
                    .id(SessionMapNode(sessionID: map.focused.id, agentID: id))
                    .padding(10)
                }
            }
            .background(LinearGradient(colors: [Color(red: 0.045, green: 0.077, blue: 0.15), Theme.background],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
            .clipShape(RoundedRectangle(cornerRadius: Theme.corner))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner).stroke(Theme.stroke))
            .onAppear { selection = map.selection }
            .onChange(of: map.selection) { latest in
                if latest != selection { selection = latest }
            }
        }
    }
}

private struct SessionMapBoard: View {
    let map: SessionMapContent
    @Binding var selection: SessionMapSelection
    let now: Date
    let livePass: Date?
    let visibleHeight: CGFloat
    let dimension: SessionMapDimension
    let color: SessionMapColor
    let observerFreshness: TimeInterval

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover: SessionMapNode?
    @State private var viewport = SessionMapViewport()
    @State private var pointer: CGPoint?
    @State private var placements = SessionMapPlacements()
    private var moved: [SessionMapNode: CGSize] { placements.offsets }
    /// Node or camera, decided once per click-drag after its threshold.
    @State private var dragLock: DragLock?
    @GestureState private var magnification: CGFloat = 1
    @GestureState private var drag: DragGesture.Value?

    private struct DragLock {
        let start: CGPoint
        /// nil: the drag began on the background and moves the camera.
        let node: SessionMapNodeDrag?
        var cancelled = false
    }

    /// What the camera and moved nodes belong to: the drawn sessions, and
    /// the isolated one (nil: the overview).
    private struct CameraScope: Equatable {
        let sessions: [String]
        let isolated: String?
    }

    /// The overview's camera and moved nodes, kept while one network is
    /// isolated so that returning restores the overview as it was left.
    private struct SavedOverview {
        var viewport: SessionMapViewport
        let placements: SessionMapPlacements
        let sessions: [String]
    }

    @State private var overview: SavedOverview?

    private var scope: CameraScope {
        CameraScope(sessions: map.selection.sessionSlots, isolated: map.selection.isolatedID)
    }

    private var limit: CGFloat { SessionMapLayout.zoomLimit(for: map.shownIndices.count) }
    /// Parallax and the orbit are motion; Reduce Motion keeps the plane.
    private var depth: Bool { dimension == .spatial && !reduceMotion }

    /// The lock of the drag in progress; a stale lock (cancelled gesture)
    /// never matches the next gesture's start.
    private var live: (lock: DragLock, translation: CGSize)? {
        guard let drag, let lock = dragLock, !lock.cancelled, lock.start == drag.startLocation else { return nil }
        return (lock, drag.translation)
    }

    var body: some View {
        let height = SessionMapLayout.height(for: map.networks.count)
        GeometryReader { proxy in
            let size = CGSize(width: proxy.size.width, height: height)
            let frame = proxy.frame(in: .named(PanelView.agentsViewport))
            let visible = visibleHeight > 0 && frame.minY + height > 0 && frame.minY < visibleHeight
            let animate = !reduceMotion && visible
            let active = live
            let pan = active?.lock.node == nil ? active?.translation ?? .zero : .zero
            let camera = magnification != 1
                ? zoomed(magnification, in: size) : viewport.panned(by: pan, in: size, depth: depth)
            let layout = SessionMapLayout(map: map, size: size, viewport: camera, depth: depth,
                                          moved: offsets(active, in: size))
            let tension: SessionMapTension? = reduceMotion ? nil : active.flatMap { active in
                active.lock.node.map { SessionMapTension(node: $0.node, pull: active.translation) }
            }
            VStack(spacing: 0) {
                graph(layout, animate: animate, tension: tension)
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .contentShape(Rectangle())
                    .background(trackpad(size, enabled: visible))
                    .onContinuousHover { phase in
                        guard magnification == 1 else { return }
                        if case .active(let point) = phase { pointer = point } else { pointer = nil; hover = nil }
                    }
                    .simultaneousGesture(pinchGesture(size))
                    .highPriorityGesture(dragGesture(size, layout: layout))
                Divider().overlay(Theme.stroke)
                HStack(spacing: 6) {
                    if map.isIsolated {
                        Button {
                            selection.showAll()
                        } label: {
                            Label(L("All sessions"), systemImage: "chevron.backward")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                        .help(L("Show every session's network again"))
                        .accessibilityHint(L("Show every session's network again"))
                    }
                    readout
                        .accessibilityElement(children: .combine)
                        .accessibilityAdjustableAction { direction in
                            let anchor = layout.clusters.first { $0.id == map.focused.id }?.hub.center
                            let center = CGPoint(x: size.width / 2, y: size.height / 2)
                            let point = anchor.flatMap { layout.bounds.contains($0) ? $0 : nil } ?? center
                            viewport = viewport.zoomed(by: direction == .increment ? 1.5 : 1 / 1.5,
                                                      around: point, in: size, limit: limit)
                        }
                    Spacer(minLength: 0)
                    if !camera.isFitted || !moved.isEmpty {
                        Button {
                            viewport = SessionMapViewport()
                            placements = SessionMapPlacements()
                            dragLock = nil
                        } label: {
                            Label(map.isIsolated ? L("Fit network") : L("Fit all networks"), systemImage: "viewfinder")
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 53)
            }
            .onChange(of: animate) { enabled in
                if !enabled { hover = nil }
            }
            .onChange(of: map.focusedIndex) { [old = map.focusedIndex] index in
                // Isolation keeps its own camera, which always turns around the
                // isolated network; the saved overview camera stays as it was.
                guard !map.isIsolated else { return }
                rebaseOrbit(from: old, to: index, in: size)
            }
            .onChange(of: scope) { [old = scope] new in
                rescope(from: old, to: new, in: size)
            }
            .onChange(of: map.selection.agentSlots) { [old = map.selection.agentSlots] slots in
                if let id = dragLock?.node?.node.sessionID, old[id] != slots[id] {
                    // Do not re-grab a different node under the original press.
                    dragLock?.cancelled = true
                }
                if let hover, let id = hover.agentID, slots[hover.sessionID]?.contains(id) != true {
                    self.hover = nil
                }
                guard !moved.isEmpty else { return }
                placements.reconcile(in: SessionMapLayout(map: map, size: size, viewport: SessionMapViewport()))
                rebaseOrbit(from: map.focusedIndex, to: map.focusedIndex, in: size)
            }
        }
        .frame(height: height + 54)
        .onChange(of: depth) { _ in
            viewport = viewport.flattened()
            overview?.viewport = overview?.viewport.flattened() ?? SessionMapViewport()
        }
        .onDisappear { hover = nil; pointer = nil; dragLock = nil }
        .onChange(of: visibleHeight > 0) { visible in
            if !visible {
                viewport = SessionMapViewport(); pointer = nil; placements = SessionMapPlacements(); dragLock = nil
                overview = nil
            }
        }
    }

    /// Entering isolation saves the overview's camera and moved nodes and
    /// starts the isolated network fitted; returning restores them (fitted
    /// instead if the drawn sessions changed meanwhile). A change of the
    /// drawn sessions resets the overview as before; an isolated network's
    /// own placement does not depend on the others, so it keeps its camera.
    private func rescope(from old: CameraScope, to new: CameraScope, in size: CGSize) {
        dragLock?.cancelled = true
        hover = nil
        if old.isolated != new.isolated {
            if new.isolated != nil {
                if old.isolated == nil {
                    overview = old.sessions == new.sessions
                        ? SavedOverview(viewport: viewport, placements: placements, sessions: new.sessions) : nil
                } else if old.sessions != new.sessions {
                    overview = nil
                }
                viewport = SessionMapViewport()
                placements = SessionMapPlacements()
            } else {
                if let saved = overview, saved.sessions == new.sessions {
                    viewport = saved.viewport
                    placements = saved.placements
                    // Agents may have joined or left the hidden networks while
                    // isolated: replay the saved drops against the overview as
                    // it is now (obstructed or missing ones fall back), exactly
                    // as a membership change does. `map` is this update's
                    // overview, so the same-update agent-slot handler, before or
                    // after, reconciles the same state to the same result.
                    if !moved.isEmpty {
                        placements.reconcile(in: SessionMapLayout(map: map, size: size, viewport: SessionMapViewport()))
                    }
                    // Turn later twists around the focused network, without moving anything.
                    rebaseOrbit(from: map.focusedIndex, to: map.focusedIndex, in: size)
                } else {
                    viewport = SessionMapViewport()
                    placements = SessionMapPlacements()
                }
                overview = nil
            }
        } else if old.sessions != new.sessions {
            if new.isolated == nil {
                viewport = SessionMapViewport()
                placements = SessionMapPlacements()
            } else {
                overview = nil
            }
        }
    }

    private func graph(_ layout: SessionMapLayout, animate: Bool, tension: SessionMapTension?) -> some View {
        ZStack(alignment: .topLeading) {
            SessionMapDrawing(
                map: map, layout: layout, dimension: dimension, color: color, hover: hover,
                animate: animate, livePass: animate ? livePass : nil, tension: tension
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            ForEach(layout.clusters) { cluster in
                let network = map.networks[cluster.hub.index]
                sessionTarget(network, slot: cluster.hub, bounds: layout.bounds)
                ForEach(cluster.agents) { slot in
                    if slot.hit.intersects(layout.bounds) || slot.label != nil {
                        agentTarget(network.agents[slot.index], slot: slot, bounds: layout.bounds)
                    }
                }
            }
        }
    }

    private func sessionTarget(
        _ network: SessionMapNetwork, slot: SessionMapLayout.Slot, bounds: CGRect
    ) -> some View {
        let session = network.session
        let focused = session.key == map.focused.id
        let title = session.resolvedTitle?.text ?? Format.shortKey(session.key)
        let evidence = SessionMapEvidence(session: session, now: now, freshness: observerFreshness)
        let count = Format.counted(network.agents.count, "sub-agent")
        let summary = network.agents.count == session.invocations.count ? count : L("{0} shown", count)
        let issues = network.issueCount > 0 ? Format.counted(network.issueCount, "issue") : nil
        let selectedModel = session.latestSelectedModel.map { L("Selected model (observed): {0}", $0) }
        let help = [title, session.key, evidence.description, selectedModel, summary, issues]
            .compactMap { $0 }.joined(separator: "\n")
        // In the overview a session shows only its own network; isolated,
        // only that network is drawn and its session toggles details.
        let isolated = map.isIsolated
        let hint = isolated ? L("Toggle session details") : L("Show only this session's network")
        return target(slot, bounds: bounds, help: help, hint: hint) {
            if isolated {
                selection.inspect(slot.id)
            } else {
                selection.isolate(session.key)
            }
        } caption: { rect in
            VStack(spacing: 1) {
                HStack(spacing: 4) {
                    Image(systemName: focused ? "scope" : "square.fill")
                        .foregroundStyle(SessionMapDrawing.tint(for: session.key))
                        .imageScale(.small)
                    Text(verbatim: title)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textPrimary)
                        .truncationMode(.middle)
                    if rect.height < 52 || rect.width < 142 {
                        if evidence.observer == .inputRequested {
                            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.reported)
                        }
                        if let note = evidence.readNote {
                            Image(systemName: note.symbol).foregroundStyle(note.tint)
                        }
                    }
                }
                if rect.height >= 28 {
                    HStack(spacing: 3) {
                        Text(verbatim: summary)
                        if let issues {
                            Label(issues, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.failure)
                        } else if session.followUpActiveInvocations > 0 {
                            Text(verbatim: L("· {0} active (follow-up)", session.followUpActiveInvocations))
                                .foregroundStyle(Theme.reported)
                        } else if session.openInvocations > 0 {
                            Text(verbatim: L("· {0} open", session.openInvocations)).foregroundStyle(Theme.open)
                        }
                    }
                }
                if rect.height >= 52 && rect.width >= 142 {
                    evidence
                }
            }
            .font(.system(size: 10, design: .rounded))
            .foregroundStyle(Theme.textSecondary)
            .lineLimit(1)
        }
    }

    private func agentTarget(_ agent: InvocationSnapshot, slot: SessionMapLayout.Slot, bounds: CGRect) -> some View {
        let name = agent.agentName ?? agent.agentDisplayName ?? L("Unnamed agent")
        let model = agent.model.map { L("Observed model: {0}", $0) } ?? L("Model not reported")
        let help = ["\(name) #\(agent.ordinal)", agent.isFollowUpActive ? InvocationRow.followUpLabel : nil,
                    LD(agent.state.displayName), model].compactMap { $0 }.joined(separator: "\n")
        return target(slot, bounds: bounds, help: help, hint: L("Toggle sub-agent details")) {
            selection.inspect(slot.id)
        } caption: { rect in
            agentCaption(agent, compact: rect.width < 140)
        }
    }

    @ViewBuilder
    private func target<Caption: View>(
        _ slot: SessionMapLayout.Slot, bounds: CGRect, help: String, hint: String,
        action: @escaping () -> Void, @ViewBuilder caption: (CGRect) -> Caption
    ) -> some View {
        let hit = slot.hit.intersection(bounds)
        if !hit.isEmpty {
            Button(action: action) {
                Color.clear.frame(width: hit.width, height: hit.height).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityLabel(help)
            .accessibilityHint(hint)
            .onHover { setHover(slot.id, inside: $0) }
            .position(x: hit.midX, y: hit.midY)
        }
        if let rect = slot.label {
            caption(rect)
                .frame(width: rect.width, height: rect.height)
                .contentShape(Rectangle())
                .onTapGesture(perform: action)
                .help(help)
                .onHover { setHover(slot.id, inside: $0) }
                .accessibilityHidden(!hit.isEmpty)
                .position(x: rect.midX, y: rect.midY)
        }
    }

    private func setHover(_ node: SessionMapNode, inside: Bool) {
        if inside { hover = node } else if hover == node { hover = nil }
    }

    private func agentCaption(_ agent: InvocationSnapshot, compact: Bool = false) -> some View {
        let name = agent.agentName ?? agent.agentDisplayName ?? L("Unnamed agent")
        let status = agent.isFollowUpActive ? L("Follow-up") : LD(agent.state.shortName)
        let symbol = agent.isFollowUpActive ? Theme.followUpSymbol : Theme.symbol(for: agent.state)
        let tint = agent.isFollowUpActive ? Theme.reported : Theme.color(for: agent.state)
        return VStack(spacing: 1) {
            HStack(spacing: 3) {
                Text(verbatim: name).fontWeight(.semibold).truncationMode(.middle)
                Text(verbatim: "#\(agent.ordinal)").foregroundStyle(Theme.textTertiary)
                Image(systemName: symbol).foregroundStyle(tint)
                if !compact { Text(verbatim: status).foregroundStyle(tint).fixedSize() }
            }
            .font(.system(size: 10.5, design: .rounded))
            if compact {
                Text(verbatim: status).font(.system(size: 10, design: .rounded)).foregroundStyle(tint)
            } else {
                SessionMapModelBadge(model: agent.model)
            }
        }
        .lineLimit(1)
    }

    @ViewBuilder
    private var readout: some View {
        let network = map.networks.first(where: { $0.id == hover?.sessionID }) ?? map.focused
        let session = network.session
        let agentID = hover == nil ? map.selection.detailID : hover?.agentID
        if let agentID, let agent = network.agents.first(where: { $0.id == agentID }) {
            agentCaption(agent)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(verbatim: session.resolvedTitle?.text ?? Format.shortKey(session.key))
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .truncationMode(.middle)
                    if let model = session.latestSelectedModel {
                        SessionMapModelBadge(model: model)
                            .help(L("Selected model (observed): {0}", model))
                    }
                }
                SessionMapEvidence(session: session, now: now, freshness: observerFreshness)
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
            }
            .lineLimit(1)
        }
    }

    private func zoomed(_ factor: CGFloat, in size: CGSize) -> SessionMapViewport {
        let anchor = pointer ?? CGPoint(x: size.width / 2, y: size.height / 2)
        return viewport.zoomed(by: factor, around: anchor, in: size, limit: limit)
    }

    // MagnificationGesture supports the macOS 13 minimum. Its value is
    // cumulative for the gesture, not a delta from the previous frame.
    private func pinchGesture(_ size: CGSize) -> some Gesture {
        MagnificationGesture(minimumScaleDelta: 0.005)
            .updating($magnification) { value, state, _ in state = value }
            .onEnded { factor in viewport = zoomed(factor, in: size) }
    }

    // One click-drag gesture. Past its threshold it locks once, on the
    // frontmost node target or caption under its start (that node moves) or
    // on the background (the camera pans). A click under the threshold still
    // reaches the node targets.
    private func dragGesture(_ size: CGSize, layout: SessionMapLayout) -> some Gesture {
        DragGesture(minimumDistance: 5)
            .updating($drag) { value, state, _ in state = value }
            .onChanged { value in
                guard dragLock?.start != value.startLocation else { return }
                dragLock = DragLock(start: value.startLocation, node: grab(at: value.startLocation, in: layout))
            }
            .onEnded { value in
                defer { dragLock = nil }
                guard let lock = dragLock, !lock.cancelled, lock.start == value.startLocation else { return }
                if let node = lock.node {
                    release(node, translation: value.translation, in: size)
                } else {
                    viewport = viewport.panned(by: value.translation, in: size, depth: depth)
                }
            }
    }

    private func grab(at point: CGPoint, in layout: SessionMapLayout) -> SessionMapNodeDrag? {
        guard magnification == 1, let slot = layout.node(at: point) else { return nil }
        let start = moved[slot.id] ?? .zero
        let overview = SessionMapLayout(map: map, size: layout.bounds.size, viewport: SessionMapViewport(), moved: moved)
        guard let here = overview.slot(slot.id) else { return nil }
        return SessionMapNodeDrag(
            node: slot.id, start: start,
            rest: CGPoint(x: here.center.x - start.width, y: here.center.y - start.height),
            gain: CGSize(width: viewport.scale * slot.gain.width, height: viewport.scale * slot.gain.height),
            target: here.hit.size
        )
    }

    /// Committed offsets plus the live drag: the dragged node under the
    /// pointer and, with motion allowed, a slight lean of its direct
    /// neighbors (a hub's own agents, or an agent's hub).
    private func offsets(_ live: (lock: DragLock, translation: CGSize)?, in size: CGSize) -> [SessionMapNode: CGSize] {
        guard let live, let node = live.lock.node else { return moved }
        var result = moved
        let offset = node.offset(for: live.translation, in: size)
        result[node.node] = offset
        let lean = node.lean(for: offset)
        guard !reduceMotion, lean != .zero,
              let network = map.networks.first(where: { $0.id == node.node.sessionID }) else { return result }
        let neighbors = node.node.agentID == nil
            ? network.agents.map { SessionMapNode(sessionID: network.id, agentID: $0.id) }
            : [SessionMapNode(sessionID: network.id)]
        for neighbor in neighbors {
            let base = result[neighbor] ?? .zero
            result[neighbor] = CGSize(width: base.width + lean.width, height: base.height + lean.height)
        }
        return result
    }

    /// Release: keep the node where it was dropped, with its whole overview
    /// target inside the map. If it would cover another node's target or an
    /// existing caption in the overview, it stays at its previous place.
    /// Neighbors' lean ends. Moving the orbit's hub rebases the orbit there,
    /// so nothing jumps.
    private func release(_ drag: SessionMapNodeDrag, translation: CGSize, in size: CGSize) {
        let offset = drag.settled(drag.offset(for: translation, in: size), in: size)
        var candidate = moved
        candidate[drag.node] = offset == .zero ? nil : offset
        let before = SessionMapLayout(map: map, size: size, viewport: SessionMapViewport(), moved: moved)
        let overview = SessionMapLayout(map: map, size: size, viewport: SessionMapViewport(), moved: candidate)
        guard let slot = overview.slot(drag.node), overview.isClear(drag.node, captionsFrom: before) else { return }
        placements.record(slot, offset: offset)
        if drag.node.agentID == nil && slot.index == map.focusedIndex {
            rebaseOrbit(from: slot.index, to: slot.index, in: size)
        }
    }

    /// Indices are into `map.networks`; hub points follow what the map
    /// shows (the layout's pivot falls back the same way when hidden).
    private func rebaseOrbit(from old: Int, to index: Int, in size: CGSize) {
        let from = viewport.pivot.flatMap { map.shows($0) ? $0 : nil } ?? old
        let offset = moved[SessionMapNode(sessionID: map.networks[index].id)] ?? .zero
        guard from != index || viewport.pivotOffset != offset else { return }
        viewport = viewport.rebased(
            pivot: index, offset: offset,
            from: SessionMapLayout.hubPoint(network: from, in: map, size: size, viewport: viewport,
                                            moved: viewport.pivotOffset),
            to: SessionMapLayout.hubPoint(network: index, in: map, size: size, viewport: viewport, moved: offset)
        )
    }

    /// Two-finger slides (with the system's own momentum) and, in 3D,
    /// two-finger twists that begin on the map, even over a node. The
    /// pointer never leaves the surrounding panel's scrolling elsewhere.
    /// Neither moves the camera while a click-drag is in progress.
    private func trackpad(_ size: CGSize, enabled: Bool) -> SessionMapTrackpadAnchor {
        let depth = depth, reduceMotion = reduceMotion
        return SessionMapTrackpadAnchor(enabled: enabled, orbit: depth, actions: .init(
            pan: { delta, momentum in
                // Reduce Motion keeps direct movement only; coasting is absorbed.
                guard magnification == 1, drag == nil, !(momentum && reduceMotion) else { return }
                viewport = viewport.panned(by: delta, in: size, depth: depth)
            },
            rotate: { angle in
                guard depth, drag == nil else { return }
                if viewport.orbit == 0 {
                    // Start each orbit around the selected hub where it now is.
                    let index = map.focusedIndex
                    let offset = moved[SessionMapNode(sessionID: map.focused.id)] ?? .zero
                    viewport = viewport.rebased(pivot: index, offset: offset, from: nil, to: nil)
                }
                viewport = viewport.rotated(by: angle)
            }
        ))
    }

}

struct SessionMapEvidence: View {
    let status: MainSessionStatus
    let readNote: SessionReadNote?
    let observer: SessionObserverActivity?

    init(session: SessionSnapshot, now: Date, freshness: TimeInterval) {
        status = session.mainStatus
        readNote = SessionReadNote(session.readState)
        observer = session.observer.flatMap {
            $0.isCurrent(now: now) ? $0.activity(now: now, freshness: freshness) : nil
        }
    }

    var description: String {
        [LD(status.displayName), readNote?.text, readNote?.help, observer.map(ObserverOverlayText.line)]
            .compactMap { $0 }.joined(separator: "\n")
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(verbatim: LD(status.shortName)).fixedSize()
            if let readNote {
                Image(systemName: readNote.symbol).foregroundStyle(readNote.tint).fixedSize()
                Text(verbatim: readNote.text).foregroundStyle(readNote.tint)
            }
        }
        if let observer {
            HStack(spacing: 3) {
                Image(systemName: "dot.radiowaves.left.and.right")
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: ObserverOverlayText.line(observer)).fixedSize()
                    Text(verbatim: LD(observer.label))
                }
            }
            .foregroundStyle(observer == .inputRequested ? Theme.reported : Theme.open)
        }
    }
}

struct SessionMapModelBadge: View {
    let model: String?

    static func familyLabel(for model: String) -> String? {
        switch TokenFormat.family(of: model) {
        case .anthropic: return "Claude"
        case .openai: return model.lowercased().hasPrefix("gpt") ? "GPT" : "OpenAI"
        case .google: return "Gemini"
        case .xai: return "Grok"
        case .other: return nil
        }
    }

    var body: some View {
        let name = model.map(TextSanitizer.singleLine) ?? ""
        HStack(spacing: 4) {
            if let family = Self.familyLabel(for: name) {
                Text(verbatim: family)
                    .font(.system(size: 8, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 4)
                    .overlay(Capsule().stroke(Theme.textTertiary, lineWidth: 0.5))
                    .fixedSize()
            }
            Text(verbatim: TokenFormat.modelName(name))
                .font(.system(size: 10, design: .rounded))
                .truncationMode(.middle)
        }
        .foregroundStyle(Theme.textSecondary)
    }
}
