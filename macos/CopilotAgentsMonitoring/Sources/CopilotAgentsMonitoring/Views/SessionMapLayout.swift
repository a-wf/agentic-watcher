import SwiftUI

/// Scale 1 fits the entire group. Offset is in panel points, relative to
/// the middle of the map, so drag distance is independent of magnification.
/// At every scale the map can be moved a little past its edges, so that a
/// gentle two-finger slide never feels stuck, even at the overview.
///
/// The depth fields only matter in 3D, when motion is allowed. `parallax`
/// accumulates panning in content points, so nearer cubes slide further
/// than distant ones. `orbit` turns the scene around `pivot` (a network
/// index; nil means the focused network). `shift` keeps the scene still
/// when the pivot moves to another network mid-orbit.
struct SessionMapViewport: Equatable {
    struct Shift: Equatable {
        var x: CGFloat = 0, y: CGFloat = 0, z: CGFloat = 0
        var isZero: Bool { x == 0 && y == 0 && z == 0 }
    }

    /// Fraction of the panel the overview can be moved past its edges.
    static let slack: CGFloat = 0.2
    /// The orbit stays shallow, so the cubes never turn edge-on.
    static let orbitLimit: CGFloat = 0.6
    /// Pinching this far below scale 1 completes the return to fit.
    static let fitSqueeze: CGFloat = 0.25

    private(set) var scale: CGFloat = 1
    private(set) var offset: CGSize = .zero
    private(set) var parallax: CGSize = .zero
    private(set) var orbit: CGFloat = 0
    private(set) var pivot: Int?
    /// The dragged offset of the pivot hub the orbit is based on, in
    /// overview points (see `SessionMapLayout(moved:)`).
    private(set) var pivotOffset: CGSize = .zero
    private(set) var shift = Shift()

    /// The default, which no Fit control is needed to restore.
    var isFitted: Bool { scale == 1 && offset == .zero && !hasDepth }
    var hasDepth: Bool { parallax != .zero || orbit != 0 || !shift.isZero }

    static func panLimit(in size: CGSize, scale: CGFloat) -> CGSize {
        CGSize(width: max(0, size.width * ((scale - 1) / 2 + slack)),
               height: max(0, size.height * ((scale - 1) / 2 + slack)))
    }

    /// Zooming out below scale 1 eases the pan and depth back to the
    /// fitted overview in proportion to the pinch, then snaps to it, so
    /// there is no jump at any point in the gesture.
    func zoomed(by factor: CGFloat, around anchor: CGPoint, in size: CGSize, limit: CGFloat) -> Self {
        guard factor.isFinite, factor > 0, anchor.x.isFinite, anchor.y.isFinite else { return self }
        let wanted = scale * factor
        let squeeze = wanted < 1 ? min(1, (1 - wanted) / Self.fitSqueeze) : 0
        if squeeze >= 1 { return Self() }
        var result = self
        result.scale = min(limit, max(1, wanted))
        let ratio = result.scale / scale
        let keep = 1 - squeeze
        result.offset = CGSize(
            width: (offset.width * ratio + (anchor.x - size.width / 2) * (1 - ratio)) * keep,
            height: (offset.height * ratio + (anchor.y - size.height / 2) * (1 - ratio)) * keep
        )
        if squeeze > 0 {
            result.parallax = CGSize(width: parallax.width * keep, height: parallax.height * keep)
            result.orbit = orbit * keep
            result.shift = Shift(x: shift.x * keep, y: shift.y * keep, z: shift.z * keep)
        }
        return result.panned(by: .zero, in: size)
    }

    /// `depth` records the move for the 3D parallax; only the distance the
    /// map actually travelled (after the edge limit) is recorded.
    func panned(by distance: CGSize, in size: CGSize, depth: Bool = false) -> Self {
        guard distance.width.isFinite, distance.height.isFinite else { return self }
        let bound = Self.panLimit(in: size, scale: scale)
        var result = self
        result.offset.width = min(bound.width, max(-bound.width, offset.width + distance.width))
        result.offset.height = min(bound.height, max(-bound.height, offset.height + distance.height))
        if depth {
            result.parallax.width += (result.offset.width - offset.width) / scale
            result.parallax.height += (result.offset.height - offset.height) / scale
        }
        return result
    }

    /// Positive angles turn the near side of the scene to the right.
    func rotated(by angle: CGFloat) -> Self {
        guard angle.isFinite else { return self }
        var result = self
        result.orbit = min(Self.orbitLimit, max(-Self.orbitLimit, orbit + angle))
        return result
    }

    /// Moves the orbit to another network, or to where its hub was dragged
    /// (`offset`), without moving anything on screen. Both points are in
    /// the content space of `SessionMapLayout`.
    func rebased(
        pivot index: Int, offset: CGSize = .zero, from old: SessionMapLayout.Point3?, to new: SessionMapLayout.Point3?
    ) -> Self {
        var result = self
        result.pivot = index
        result.pivotOffset = offset
        guard let old, let new, orbit != 0 else { return result }
        // R(w - Q) + Q = R(w - P) + P + (I - R)(Q - P)
        let dx = new.x - old.x, dz = new.z - old.z
        let c = cos(orbit), s = sin(orbit)
        // The orbit turns about the vertical axis, so heights need no shift.
        result.shift.x -= dx - (dx * c + dz * s)
        result.shift.z -= dz - (-dx * s + dz * c)
        return result
    }

    /// Leaves the planar camera alone; used when depth effects turn off.
    func flattened() -> Self {
        var result = self
        result.parallax = .zero
        result.orbit = 0
        result.shift = Shift()
        result.pivot = nil
        result.pivotOffset = .zero
        return result
    }
}

/// One node drag, locked when the gesture passes its threshold. Offsets are
/// in overview points, so a moved node follows zoom, parallax and orbit.
struct SessionMapNodeDrag: Equatable {
    let node: SessionMapNode
    /// The node's committed offset when the drag began.
    let start: CGSize
    /// The node's overview position with no offset.
    let rest: CGPoint
    /// Screen points per overview point at the node (zoom included).
    let gain: CGSize
    /// Half the node's overview (fit) hit target plus a small gap: the
    /// whole target stays inside the map and reachable at rest.
    let margin: CGFloat

    /// Past the map's edge the node follows the pointer at this fraction,
    /// up to `stretch` points, then stops.
    static let resistance: CGFloat = 0.3
    static let stretch: CGFloat = 36
    /// Direct neighbors lean this fraction of the move, up to `leanLimit`.
    static let leanShare: CGFloat = 0.06
    static let leanLimit: CGFloat = 6
    static let edgeGap: CGFloat = 2

    /// `target` is the node's hit rectangle in the fitted overview.
    init(node: SessionMapNode, start: CGSize, rest: CGPoint, gain: CGSize, target: CGSize) {
        self.node = node
        self.start = start
        self.rest = rest
        self.gain = CGSize(width: max(0.05, abs(gain.width)), height: max(0.05, abs(gain.height)))
        margin = max(target.width, target.height, 0) / 2 + Self.edgeGap
    }

    /// Where the node's center may rest in a map of `size` overview points
    /// (just the middle on an axis too small for the target).
    func area(in size: CGSize) -> CGRect {
        let width = max(0, size.width - 2 * margin), height = max(0, size.height - 2 * margin)
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }

    /// The live offset for a pointer translation: under the pointer inside
    /// the map, with bounded resistance past it.
    func offset(for translation: CGSize, in size: CGSize) -> CGSize {
        guard translation.width.isFinite, translation.height.isFinite else { return start }
        let area = area(in: size)
        let x = rest.x + start.width + translation.width / gain.width
        let y = rest.y + start.height + translation.height / gain.height
        return CGSize(width: Self.resist(x, area.minX, area.maxX) - rest.x,
                      height: Self.resist(y, area.minY, area.maxY) - rest.y)
    }

    /// The offset a release settles to: the whole target inside the map.
    func settled(_ offset: CGSize, in size: CGSize) -> CGSize {
        let area = area(in: size)
        return CGSize(width: min(area.maxX, max(area.minX, rest.x + offset.width)) - rest.x,
                      height: min(area.maxY, max(area.minY, rest.y + offset.height)) - rest.y)
    }

    /// How far each direct neighbor leans for this node's live offset.
    func lean(for offset: CGSize) -> CGSize {
        func part(_ value: CGFloat) -> CGFloat {
            min(Self.leanLimit, max(-Self.leanLimit, value * Self.leanShare))
        }
        return CGSize(width: part(offset.width - start.width), height: part(offset.height - start.height))
    }

    private static func resist(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
        guard low <= high else { return (low + high) / 2 }
        if value < low { return low - min(stretch, (low - value) * resistance) }
        if value > high { return high + min(stretch, (value - high) * resistance) }
        return value
    }
}

/// A drop belongs to a point in the fitted map, not to a position relative
/// to a ring that can change when another agent starts or expires.
struct SessionMapPlacements {
    private var centers: [SessionMapNode: CGPoint] = [:]
    private(set) var offsets: [SessionMapNode: CGSize] = [:]

    mutating func record(_ slot: SessionMapLayout.Slot, offset: CGSize) {
        centers[slot.id] = offset == .zero ? nil : slot.center
        offsets[slot.id] = offset == .zero ? nil : offset
    }

    mutating func reconcile(in fit: SessionMapLayout) {
        let previous = centers
        self = Self()
        var slots = fit.clusters.flatMap { [$0.hub] + $0.agents }
        // Replay against the new resting targets and already accepted drops.
        // A missing or obstructed drop falls back to the new layout.
        for i in slots.indices {
            var slot = slots[i]
            guard let center = previous[slot.id] else { continue }
            let offset = CGSize(width: center.x - slot.center.x, height: center.y - slot.center.y)
            slot.shift(by: offset, scale: 1)
            guard fit.bounds.contains(slot.hit), !slots.contains(where: {
                $0.id != slot.id && ($0.hit.intersects(slot.hit) || $0.label?.intersects(slot.hit) == true)
            }) else { continue }
            slots[i] = slot
            record(slot, offset: offset)
        }
    }
}

/// A single geometry pass supplies both Canvas and the stationary input
/// targets. Selection and the 2D/3D switch do not affect node placement in
/// the fitted overview. In 3D, the camera's parallax and orbit are applied
/// to that same pass (never to Canvas or the targets separately).
struct SessionMapLayout {
    struct Slot: Identifiable {
        let id: SessionMapNode
        /// Stable index into `map.networks` (hubs) or `network.agents`.
        let index: Int
        var center: CGPoint
        var size: CGFloat
        var hit: CGRect
        var label: CGRect?
        /// Distance towards the viewer after the 3D camera; 0 when flat.
        var depth: CGFloat = 0
        /// Overview points below the hub before any drag; sets 3D depth.
        var rise: CGFloat = 0
        /// Screen movement per overview point at this slot, before zoom
        /// (1 when flat; the orbit and perspective change it in 3D).
        var gain = CGSize(width: 1, height: 1)

        mutating func shift(by offset: CGSize?, scale: CGFloat) {
            guard let offset, offset != .zero else { return }
            let dx = offset.width * scale, dy = offset.height * scale
            center.x += dx
            center.y += dy
            hit = hit.offsetBy(dx: dx, dy: dy)
            label = label?.offsetBy(dx: dx, dy: dy)
        }
    }

    struct Cluster: Identifiable {
        var id: String { hub.id.sessionID }
        var hub: Slot
        var agents: [Slot]
    }

    /// Content space: fitted-overview points, plus depth towards the viewer.
    struct Point3: Equatable {
        var x: CGFloat, y: CGFloat, z: CGFloat
    }

    /// How much further the nearest cubes slide than the plane being moved.
    static let parallaxGain: CGFloat = 0.3

    let bounds: CGRect
    /// Drawn back to front; hit targets are layered in the same order.
    let clusters: [Cluster]

    static func height(for sessions: Int) -> CGFloat { sessions <= 2 ? 256 : 320 }

    static func zoomLimit(for sessions: Int) -> CGFloat {
        min(256, max(6, sqrt(CGFloat(sessions)) * 3))
    }

    /// `depth` enables the 3D parallax and orbit carried by the viewport.
    /// Without it, or with a viewport that has none, slots are the planar
    /// layout exactly. `moved` holds nodes the user dragged, in overview
    /// points; they move with zoom, parallax and the orbit like any node.
    init(
        map: SessionMapContent, size: CGSize, viewport: SessionMapViewport, depth: Bool = false,
        moved: [SessionMapNode: CGSize] = [:]
    ) {
        let bounds = CGRect(origin: .zero, size: size)
        self.bounds = bounds
        // Only the shown networks take cells (one, filling the map, when
        // isolated); each slot keeps its stable index into `map.networks`.
        let shown = map.shownIndices
        let count = shown.count
        let positions = Dictionary(uniqueKeysWithValues: shown.enumerated().map { ($1, $0) })
        let projecting = depth && viewport.hasDepth
        let movedSessions = Set(moved.keys.map(\.sessionID))
        var visible = [Cluster]()
        for (position, index) in shown.enumerated() {
            let network = map.networks[index]
            let (frame, header) = Self.cell(position, count: count, size: size, viewport: viewport)
            // Cull after projecting: a network beside the panel may turn into view.
            guard projecting || frame.intersects(bounds) || movedSessions.contains(network.id) else { continue }
            var cluster = Self.cluster(network, index: index, frame: frame, header: header, bounds: bounds,
                                       scale: viewport.scale)
            if movedSessions.contains(network.id) {
                cluster.hub.shift(by: moved[cluster.hub.id], scale: viewport.scale)
                for i in cluster.agents.indices {
                    cluster.agents[i].shift(by: moved[cluster.agents[i].id], scale: viewport.scale)
                }
            }
            visible.append(cluster)
        }
        guard projecting else {
            if !moved.isEmpty {
                visible.removeAll { cluster in
                    !cluster.hub.hit.intersects(bounds) && !cluster.agents.contains { $0.hit.intersects(bounds) }
                }
                Self.clearCaptions(&visible, bounds: bounds)
            }
            clusters = visible
            return
        }
        let pivot = viewport.pivot.flatMap { positions[$0] } ?? positions[map.focusedIndex] ?? 0
        // The pivot follows a dragged hub only when the board rebases the
        // viewport (on release), so the scene never swims during a drag.
        clusters = Self.project(visible, count: count, positions: positions, pivot: pivot, size: size,
                                viewport: viewport, pivotShift: viewport.pivotOffset)
    }

    /// `hubPoint` for a network by its index into `map.networks`, placed as
    /// the map currently shows it (nil when isolation hides it).
    static func hubPoint(
        network index: Int, in map: SessionMapContent, size: CGSize, viewport: SessionMapViewport,
        moved: CGSize? = nil
    ) -> Point3? {
        let shown = map.shownIndices
        guard let position = shown.firstIndex(of: index) else { return nil }
        return hubPoint(position, count: shown.count, size: size, viewport: viewport, moved: moved)
    }

    /// The frontmost node target or caption at a point, in drawing order.
    func node(at point: CGPoint) -> Slot? {
        for cluster in clusters.reversed() {
            if let agent = cluster.agents.last(where: { $0.hit.contains(point) || $0.label?.contains(point) == true }) {
                return agent
            }
            if cluster.hub.hit.contains(point) || cluster.hub.label?.contains(point) == true { return cluster.hub }
        }
        return nil
    }

    func slot(_ node: SessionMapNode) -> Slot? {
        guard let cluster = clusters.first(where: { $0.id == node.sessionID }) else { return nil }
        return node.agentID == nil ? cluster.hub : cluster.agents.first { $0.id == node }
    }

    /// True when the node's target overlaps no other target here and, if
    /// given, no caption of another node in `earlier` (the map before the
    /// node was dropped; a caption that the drop would cover counts).
    func isClear(_ node: SessionMapNode, captionsFrom earlier: SessionMapLayout? = nil) -> Bool {
        guard let slot = slot(node) else { return true }
        let hitsClear = !clusters.contains { cluster in
            ([cluster.hub] + cluster.agents).contains { $0.id != node && $0.hit.intersects(slot.hit) }
        }
        guard hitsClear, let earlier else { return hitsClear }
        return !earlier.clusters.contains { cluster in
            ([cluster.hub] + cluster.agents).contains { other in
                other.id != node && other.label?.intersects(slot.hit) == true
            }
        }
    }

    private static func cell(
        _ index: Int, count: Int, size: CGSize, viewport: SessionMapViewport
    ) -> (frame: CGRect, header: CGFloat) {
        let columns = Int(ceil(sqrt(Double(count))))
        let rows = (count + columns - 1) / columns
        let width = size.width * viewport.scale / CGFloat(columns)
        let height = size.height * viewport.scale / CGFloat(rows)
        let row = index / columns
        let inRow = min(columns, count - row * columns)
        let x = CGFloat(index % columns) - CGFloat(inRow) / 2
        let y = CGFloat(row) - CGFloat(rows) / 2
        let frame = CGRect(x: size.width / 2 + viewport.offset.width + x * width,
                           y: size.height / 2 + viewport.offset.height + y * height, width: width, height: height)
        return (frame, min(58 * viewport.scale, height * 0.36))
    }

    // MARK: - Depth

    private static func depthUnit(_ size: CGSize) -> CGFloat { min(size.width, size.height) * 0.3 }

    /// A fixed, well-spread depth per network slot in -1...1 (a lone
    /// network sits on the moving plane).
    static func networkDepth(_ index: Int, count: Int) -> CGFloat {
        guard count > 1 else { return 0 }
        return (CGFloat(index) * 0.618034 + 0.5).truncatingRemainder(dividingBy: 1) * 2 - 1
    }

    /// Sub-agents lie on a disc tilted towards the viewer below their hub.
    private static func agentDepth(hub: CGFloat, rise: CGFloat, unit: CGFloat) -> CGFloat {
        min(1.6, max(-1.6, hub + rise / max(1, unit) * 0.6))
    }

    /// The content-space position of a network's hub (including any
    /// `moved` offset) under the camera's parallax, before the orbit. Used
    /// to move the orbit pivot. `index` is the position among the `count`
    /// shown networks (the network index in the overview).
    static func hubPoint(
        _ index: Int, count: Int, size: CGSize, viewport: SessionMapViewport, moved: CGSize? = nil
    ) -> Point3? {
        guard (0..<count).contains(index), size.width > 0, size.height > 0 else { return nil }
        let (frame, header) = cell(index, count: count, size: size, viewport: SessionMapViewport())
        let q = CGPoint(x: frame.midX + (moved?.width ?? 0),
                        y: frame.minY + (frame.height + header) / 2 + (moved?.height ?? 0))
        return world(q, depth: networkDepth(index, count: count), size: size, viewport: viewport)
    }

    private static func world(_ q: CGPoint, depth: CGFloat, size: CGSize, viewport: SessionMapViewport) -> Point3 {
        Point3(x: q.x + depth * parallaxGain * viewport.parallax.width,
               y: q.y + depth * parallaxGain * viewport.parallax.height,
               z: depth * depthUnit(size))
    }

    /// Content -> parallax -> orbit about the pivot -> perspective -> the
    /// planar zoom and pan. Each slot keeps its stable index; only the
    /// screen geometry and drawing order change. `pivot` and the values of
    /// `positions` (keyed by network index) are positions among the shown.
    private static func project(
        _ clusters: [Cluster], count: Int, positions: [Int: Int], pivot: Int, size: CGSize,
        viewport v: SessionMapViewport, pivotShift: CGSize?
    ) -> [Cluster] {
        let bounds = CGRect(origin: .zero, size: size)
        let mid = CGPoint(x: size.width / 2, y: size.height / 2)
        let unit = depthUnit(size)
        let focal = max(size.width, size.height) * 2.4
        let p = hubPoint(pivot, count: count, size: size, viewport: v, moved: pivotShift)
            ?? Point3(x: mid.x, y: mid.y, z: 0)
        let c = cos(v.orbit), s = sin(v.orbit)

        func content(_ point: CGPoint) -> CGPoint {
            CGPoint(x: mid.x + (point.x - mid.x - v.offset.width) / v.scale,
                    y: mid.y + (point.y - mid.y - v.offset.height) / v.scale)
        }
        func place(_ slot: Slot, depth: CGFloat) -> Slot {
            let w = world(content(slot.center), depth: depth, size: size, viewport: v)
            let dx = w.x - p.x, dz = w.z - p.z
            let x = p.x + dx * c + dz * s + v.shift.x
            let y = w.y + v.shift.y
            let z = p.z - dx * s + dz * c + v.shift.z
            let lift = min(focal * 0.6, max(-focal * 0.6, z - w.z))
            let k = focal / (focal - lift)
            let center = CGPoint(x: mid.x + v.offset.width + v.scale * (x - mid.x) * k,
                                 y: mid.y + v.offset.height + v.scale * (y - mid.y) * k)
            var result = slot
            result.center = center
            result.size = slot.size * k
            result.hit = CGRect(x: center.x - slot.hit.width * k / 2, y: center.y - slot.hit.height * k / 2,
                                width: slot.hit.width * k, height: slot.hit.height * k)
            result.label = slot.label?.offsetBy(dx: center.x - slot.center.x, dy: center.y - slot.center.y)
            result.depth = z
            // Movement per overview point here, before zoom, ignoring the small
            // perspective cross-terms (used to keep a dragged node under the pointer).
            result.gain = CGSize(width: k * c, height: k)
            return result
        }

        var projected = [Cluster]()
        for cluster in clusters {
            let hubDepth = networkDepth(positions[cluster.hub.index] ?? 0, count: count)
            let hub = place(cluster.hub, depth: hubDepth)
            let agents = cluster.agents.map { agent in
                place(agent, depth: agentDepth(hub: hubDepth, rise: agent.rise, unit: unit))
            }
            guard hub.hit.intersects(bounds) || agents.contains(where: { $0.hit.intersects(bounds) }) else { continue }
            projected.append(Cluster(hub: hub, agents: agents.sorted { $0.depth < $1.depth }))
        }
        projected.sort { $0.hub.depth < $1.hub.depth }
        clearCaptions(&projected, bounds: bounds)
        return projected
    }

    /// Captions stay upright and unscaled. After nodes moved or turned, a
    /// caption is kept only where it covers no other target (node targets
    /// stay clickable) and no caption kept before it. A heading may still
    /// sit under its own network's nodes, whose targets are layered above it.
    /// In the untouched overview this keeps every caption.
    private static func clearCaptions(_ clusters: inout [Cluster], bounds: CGRect) {
        let hits = clusters.map { [$0.hub.hit] + $0.agents.map(\.hit) }
        var kept: [CGRect] = []
        for i in clusters.indices {
            guard let heading = clusters[i].hub.label else { continue }
            let blocked = !heading.intersects(bounds)
                || hits.indices.contains { k in k != i && hits[k].contains { $0.intersects(heading) } }
                || kept.contains { $0.intersects(heading) }
            clusters[i].hub.label = blocked ? nil : heading
            if !blocked { kept.append(heading) }
        }
        let targets = hits.flatMap { $0 }
        for i in clusters.indices {
            for j in clusters[i].agents.indices {
                guard let label = clusters[i].agents[j].label else { continue }
                if bounds.contains(label), !targets.contains(where: { $0.intersects(label) }),
                   !kept.contains(where: { $0.intersects(label) }) {
                    kept.append(label)
                } else {
                    clusters[i].agents[j].label = nil
                }
            }
        }
    }

    private static func cluster(
        _ network: SessionMapNetwork, index: Int, frame: CGRect, header: CGFloat, bounds: CGRect, scale: CGFloat
    ) -> Cluster {
        let area = CGRect(x: frame.minX, y: frame.minY + header, width: frame.width, height: frame.height - header)
        let center = CGPoint(x: area.midX, y: area.midY)
        let rx = min(area.width * 0.37, area.height * 0.58)
        let ry = min(area.height * 0.35, area.width * 0.40)
        let radius = min(rx, ry)
        let count = network.agents.count
        let rings = max(1, Int(ceil((sqrt(Double(count) + 1) - 1) / 2)))
        let spacing = radius / CGFloat(rings)
        // Square targets must also clear diagonally adjacent rings.
        let hubWidth = min(72, radius * 0.82, 0.51 * radius + 0.42 * spacing)
        let heading = CGRect(x: frame.minX + 4, y: area.minY - min(header, 60),
                             width: max(0, frame.width - 8), height: min(header, 60))
        let hub = Slot(id: SessionMapNode(sessionID: network.id), index: index, center: center,
                       size: hubWidth * 0.88, hit: target(center, hubWidth),
                       label: heading.width >= 56 && header >= 14 && heading.intersects(bounds) ? heading : nil)

        // Distribute agents over successively larger rings (8, 16, 24…
        // places) rather than dropping the older agents in a busy session.
        let diameter = min(40, spacing * (rings == 1 ? 0.48 : 0.41))
        let hitSize = min(spacing * (rings == 1 ? 0.53 : 0.43), max(22, diameter + 6))
        let fitSpacing = spacing / scale
        let fitHit = min(fitSpacing * (rings == 1 ? 0.53 : 0.43),
                         max(22, min(40, fitSpacing * (rings == 1 ? 0.48 : 0.41)) + 6))
        let fitHub = min(72, radius / scale * 0.82, 0.51 * radius / scale + 0.42 * fitSpacing)
        var rest: [CGPoint] = []
        var ringOf: [Int] = []
        var ringFirst: [Int] = []
        var ringStart: [CGFloat] = []
        rest.reserveCapacity(count)
        ringOf.reserveCapacity(count)
        for ring in 1...rings {
            let first = rest.count
            let limit = count * ring * (ring + 1) / (rings * (rings + 1))
            let distance = 0.38 + 0.62 * CGFloat(ring) / CGFloat(rings)
            let start = -CGFloat.pi * 0.75 + CGFloat(ring - 1) * 0.39
            ringFirst.append(first)
            ringStart.append(start)
            for i in first..<limit {
                let angle = start + 2 * CGFloat.pi * CGFloat(i - first) / CGFloat(limit - first)
                rest.append(CGPoint(x: center.x + cos(angle) * rx * distance,
                                    y: center.y + sin(angle) * ry * distance))
                ringOf.append(ring - 1)
            }
        }
        ringFirst.append(count)

        // Organic placement: a stable angular and radial offset keyed on the
        // agent's identity (never per process, redraw or focus). Each node
        // moves at most half its clearance to the hub and to its nearest
        // neighbors in its own and the adjacent rings, so two neighbors can
        // never meet; a crowded node keeps its ring position. O(1) per node.
        func cheb(_ a: CGPoint, _ b: CGPoint) -> CGFloat { max(abs(a.x - b.x), abs(a.y - b.y)) }
        var agents: [Slot] = []
        agents.reserveCapacity(count)
        for i in 0..<count {
            let ring = ringOf[i], first = ringFirst[ring], places = ringFirst[ring + 1] - first
            // Clearances use the overview's target size, so the placement
            // scales exactly with zoom (anchored pinch, shared projection).
            var gap = cheb(rest[i], center) - (fitHit + fitHub) * scale / 2
            if places > 1 {
                let j = i - first
                gap = min(gap, cheb(rest[i], rest[first + (j + 1) % places]) - fitHit * scale,
                          cheb(rest[i], rest[first + (j + places - 1) % places]) - fitHit * scale)
            }
            let angle = ringStart[ring] + 2 * CGFloat.pi * CGFloat(i - first) / CGFloat(places)
            for other in [ring - 1, ring + 1] where other >= 0 && other < rings {
                let start = ringFirst[other], n = ringFirst[other + 1] - start
                guard n > 0 else { continue }
                let turn = (angle - ringStart[other]) / (2 * CGFloat.pi)
                let nearest = Int((turn - floor(turn)) * CGFloat(n)) % n
                for k in [nearest - 1, nearest, nearest + 1, nearest + 2] {
                    gap = min(gap, cheb(rest[i], rest[start + (k % n + n) % n]) - fitHit * scale)
                }
            }
            let key = network.id + "\u{1F}" + network.agents[i].id
            let distance = 0.38 + 0.62 * CGFloat(ring + 1) / CGFloat(rings)
            let turned = angle + noise(key, 1) * 0.32 * 2 * CGFloat.pi / CGFloat(max(1, places))
            // Outer rings may not grow past the network's area.
            let radial = noise(key, 2) * (ring + 1 == rings ? 0.18 : 0.32)
            let reach = distance + min(ring + 1 == rings ? 0.04 : 1, radial) * 0.62 / CGFloat(rings)
            var dx = center.x + cos(turned) * rx * reach - rest[i].x
            var dy = center.y + sin(turned) * ry * reach - rest[i].y
            let allowed = max(0, gap / 2), extent = max(abs(dx), abs(dy))
            if extent > allowed {
                dx *= allowed / extent
                dy *= allowed / extent
            }
            let point = CGPoint(x: rest[i].x + dx, y: rest[i].y + dy)
            let node = SessionMapNode(sessionID: network.id, agentID: network.agents[i].id)
            agents.append(Slot(id: node, index: i, center: point, size: diameter, hit: target(point, hitSize),
                               rise: (point.y - center.y) / scale))
        }

        // Reveal captions only where they fit, never over another target.
        // At small scales the fixed readout still exposes every hovered node.
        if spacing >= 52 {
            let labelWidth = min(144, (area.width - 12) / 2)
            var occupied = agents.map(\.hit) + [hub.hit]
            for i in agents.indices where agents[i].hit.intersects(bounds) {
                let node = agents[i]
                let y = node.center.y < center.y ? node.hit.minY - 28 : node.hit.maxY + 2
                let label = CGRect(x: node.center.x - labelWidth / 2, y: y, width: labelWidth, height: 26)
                guard area.contains(label), bounds.contains(label),
                      !occupied.contains(where: { $0.intersects(label) }) else { continue }
                agents[i].label = label
                occupied.append(label)
            }
        }
        return Cluster(hub: hub, agents: agents)
    }

    private static func target(_ center: CGPoint, _ width: CGFloat) -> CGRect {
        CGRect(x: center.x - width / 2, y: center.y - width / 2, width: width, height: width)
    }

    /// A stable value in -1...1 for an identity (FNV-1a, then mixed), the
    /// same in every process and on every redraw.
    static func noise(_ key: String, _ salt: UInt64) -> CGFloat {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325 ^ (salt &* 0x9e37_79b9_7f4a_7c15)
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        hash ^= hash >> 33
        hash = hash &* 0xff51_afd7_ed55_8ccd
        hash ^= hash >> 33
        return CGFloat(hash % 20_001) / 10_000 - 1
    }

}
