import CAMCore
import SwiftUI

struct SessionMapRole {
    let symbol: String
    let tint: Color

    init(_ name: String?) {
        switch name {
        case "coder", "intermediate-coder", "senior-coder", "advanced-fixer":
            symbol = "chevron.left.forwardslash.chevron.right"
            tint = Theme.measured
        case "tester":
            symbol = "testtube.2"
            tint = Color(red: 0.75, green: 0.94, blue: 0.26)
        case "reviewer", "test-reviewer", "code-review", "security-review":
            symbol = "magnifyingglass"
            tint = Color(red: 0.89, green: 0.57, blue: 1)
        case "discovery", "explore", "research":
            symbol = "binoculars"
            tint = .cyan
        case "planner":
            symbol = "list.bullet"
            tint = Theme.open
        case "3d-artist":
            symbol = "cube"
            tint = .pink
        default:
            symbol = "person.fill"
            tint = Theme.textSecondary
        }
    }
}

enum SessionMapCubeStyle: Equatable {
    case normal, completed, failed

    init(for agent: InvocationSnapshot, dimension: SessionMapDimension) {
        guard dimension == .spatial, !agent.isFollowUpActive else {
            self = .normal
            return
        }
        switch agent.state {
        case .completed, .unmatchedCompleted: self = .completed
        case .failed, .unmatchedFailed: self = .failed
        case .open, .conflicting: self = .normal
        }
    }
}

/// The pull of a node being dragged, in screen points. Only the lines that
/// end at that node bend, lagging slightly behind it, within a bound.
struct SessionMapTension: Equatable {
    let node: SessionMapNode
    let pull: CGSize

    static let share: CGFloat = 0.18
    static let limit: CGFloat = 14

    /// Offset of a line's middle away from straight (zero for other lines).
    func bend(hub: SessionMapNode, child: SessionMapNode) -> CGSize {
        guard node == hub || node == child else { return .zero }
        func part(_ value: CGFloat) -> CGFloat { min(Self.limit, max(-Self.limit, value * Self.share)) }
        return CGSize(width: part(pull.width), height: part(pull.height))
    }
}

/// The gradient always runs from tail to head, including on the return trip.
struct SessionMapBeam {
    let trail: Path
    let head: CGPoint
    let tail: CGPoint
    let radius: CGFloat
    let opacity: Double

    init?(
        from hub: CGPoint, control: CGPoint, to agent: CGPoint, hubSize: CGFloat, agentSize: CGFloat,
        pulse: SessionMapSignals.Pulse, at now: Date
    ) {
        guard let position = pulse.position(at: now), position > 0, position < 1 else { return nil }
        let length = hypot(agent.x - hub.x, agent.y - hub.y)
        guard length.isFinite, length > 1 else { return nil }
        // Spend the sweep on the exposed part, not behind a large session cube.
        let lower = min(0.45, 0.40 * hubSize / length)
        let upper = 1 - min(0.45, 0.40 * agentSize / length)
        let front = lower + position * (upper - lower)
        let distance = min((upper - lower) * 0.48, 56 / length)
        let back = pulse.direction == .outbound ? max(lower, front - distance) : min(upper, front + distance)
        var path = Path()
        path.move(to: hub)
        path.addQuadCurve(to: agent, control: control)
        guard let head = path.trimmedPath(from: 0, to: front).currentPoint,
              let tail = path.trimmedPath(from: 0, to: back).currentPoint, head != tail else { return nil }
        self.head = head
        self.tail = tail
        trail = path.trimmedPath(from: min(front, back), to: max(front, back))
        radius = min(3.2, max(1.4, (upper - lower) * length * 0.07))
        opacity = Double(min(1, min(position, 1 - position) * 8))
    }
}

struct SessionMapDrawing: View {
    let map: SessionMapContent
    let layout: SessionMapLayout
    let dimension: SessionMapDimension
    let color: SessionMapColor
    let hover: SessionMapNode?
    let animate: Bool
    let livePass: Date?
    /// A node being dragged; only its own lines bend (never with Reduce Motion).
    var tension: SessionMapTension?
    @State private var signals: [String: SessionMapSignals] = [:]

    private struct Shell {
        let tint: Color
        let glass: Color
        var dark = Color(red: 0.025, green: 0.045, blue: 0.16)
        var light: Color = .white
        var accent: Color = .cyan
        var luminous = true

        static let completed = Shell(
            tint: Color(white: 0.39), glass: Color(white: 0.21), dark: Color(white: 0.075),
            light: Color(white: 0.61), accent: Color(white: 0.48), luminous: false
        )
        static let failed = Shell(
            tint: Color(red: 1, green: 0.12, blue: 0.18), glass: Color(red: 1, green: 0.01, blue: 0.055),
            dark: Color(red: 0.19, green: 0.01, blue: 0.035), light: Color(red: 1, green: 0.65, blue: 0.68),
            accent: Color(red: 1, green: 0.29, blue: 0.32)
        )
    }

    private static let palette: [Shell] = [
        Shell(tint: Color(red: 0.70, green: 0.58, blue: 1), glass: Color(red: 0.43, green: 0.08, blue: 1)),
        Shell(tint: Color(red: 0.35, green: 0.90, blue: 0.73), glass: Color(red: 0, green: 0.84, blue: 0.72)),
        Shell(tint: Color(red: 0.34, green: 0.74, blue: 1), glass: Color(red: 0.02, green: 0.38, blue: 1)),
        Shell(tint: Color(red: 0.97, green: 0.59, blue: 0.84), glass: Color(red: 0.83, green: 0.17, blue: 0.67)),
        Shell(tint: Color(red: 0.76, green: 0.88, blue: 0.42), glass: Color(red: 0.36, green: 0.74, blue: 0.11))
    ]

    /// A session's palette entry, from its key alone (the session directory
    /// name): never its position, so ordering, isolation, refreshes, reopening
    /// and restarts keep its color. FNV-1a with a final mix, the same in every
    /// process (unlike `Hasher`). A fixed mapping, not an allocation: any two
    /// sessions can share a color, whatever the number shown.
    static func paletteIndex(for sessionKey: String) -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in sessionKey.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        hash ^= hash >> 33
        hash = hash &* 0xff51_afd7_ed55_8ccd
        hash ^= hash >> 33
        return Int(hash % UInt64(palette.count))
    }

    static func tint(for sessionKey: String) -> Color {
        palette[paletteIndex(for: sessionKey)].tint
    }

    var body: some View {
        if animate {
            TimelineView(.animation(minimumInterval: 1.0 / 20)) { tick in
                canvas(at: tick.date, signals: signals)
            }
            .onAppear {
                signals = [:]
                observe(livePass)
            }
            .onChange(of: livePass) { observe($0) }
            .onDisappear { signals = [:] }
        } else {
            canvas(at: nil, signals: [:])
        }
    }

    private func observe(_ pass: Date?) {
        guard let pass else { signals = [:]; return }
        var updated: [String: SessionMapSignals] = [:]
        let now = Date()
        for network in map.networks where network.session.readState == .caughtUp {
            var state = signals[network.id] ?? SessionMapSignals()
            state.observe(network.agents, pass: pass, now: now)
            updated[network.id] = state
        }
        signals = updated
    }

    func canvas(at now: Date?, signals: [String: SessionMapSignals]) -> some View {
        Canvas { context, _ in
            let time = CGFloat(now?.timeIntervalSinceReferenceDate ?? 0)
            for cluster in layout.clusters {
                let slot = cluster.hub
                let network = map.networks[slot.index]
                let hubColor = Self.palette[Self.paletteIndex(for: network.id)]
                let hub = mark(slot, time: time)
                let activity = animate && livePass != nil && network.session.readState == .caughtUp
                    ? signals[cluster.id] : nil
                let dense = cluster.agents.count > 12 || slot.size < 20
                let marks = cluster.agents.map { mark($0, time: time) }
                var bonds = Path()
                var beams: [SessionMapBeam] = []
                for (child, mark) in zip(cluster.agents, marks) {
                    let end = mark.center
                    // Straight at rest; a dragged end bends its own lines slightly.
                    let bend = tension.map { $0.bend(hub: slot.id, child: child.id) } ?? .zero
                    let control = CGPoint(x: (hub.center.x + end.x) / 2 - bend.width,
                                          y: (hub.center.y + end.y) / 2 - bend.height)
                    bonds.move(to: hub.center)
                    bonds.addQuadCurve(to: end, control: control)
                    let agent = network.agents[child.index]
                    if let now, let pulse = activity?.pulses[agent.id],
                       (pulse.direction == .outbound) == agent.isInActiveArea,
                       let beam = SessionMapBeam(
                           from: hub.center, control: control, to: end, hubSize: slot.size,
                           agentSize: child.size, pulse: pulse, at: now
                       ) {
                        beams.append(beam)
                    }
                }
                if !dense {
                    context.stroke(bonds, with: .color(hubColor.tint.opacity(0.12)), lineWidth: 3)
                }
                context.stroke(bonds, with: .color(hubColor.tint.opacity(dense ? 0.35 : 0.55)),
                               lineWidth: dense ? 0.6 : 1.1)
                for beam in beams { drawBeam(context, beam: beam, shell: hubColor) }
                for (child, mark) in zip(cluster.agents, marks) where layout.bounds.intersects(child.hit) {
                    let agent = network.agents[child.index]
                    let role = SessionMapRole(agent.agentName)
                    let style = SessionMapCubeStyle(for: agent, dimension: dimension)
                    let shell: Shell
                    switch style {
                    case .normal: shell = hubColor
                    case .completed: shell = .completed
                    case .failed: shell = .failed
                    }
                    draw(&context, mark: mark, size: child.size, shell: shell,
                         core: style == .normal && color == .role ? role.tint : shell.tint, symbol: role.symbol)
                }
                if layout.bounds.intersects(slot.hit) {
                    draw(&context, mark: hub, size: slot.size, shell: hubColor, core: hubColor.tint)
                }
            }
        }
    }

    /// The complete motion input to both renderers, including 3D rotation.
    struct Mark: Equatable {
        let center: CGPoint
        let phase: CGFloat
        let highlighted: Bool
    }

    func mark(_ slot: SessionMapLayout.Slot, time: CGFloat) -> Mark {
        let id = slot.id
        let selected = map.focused.id == id.sessionID && map.selection.detailID == (id.agentID ?? id.sessionID)
        let highlighted = hover == id || selected
        let phase = CGFloat(slot.index + (id.agentID == nil ? 0 : 1))
        guard animate, !highlighted, slot.size >= 9 else {
            return Mark(center: slot.center, phase: phase, highlighted: highlighted)
        }
        let angle = time * 0.72 + phase * 2.4
        let drift = min(2.5, slot.size * 0.05)
        let point = CGPoint(x: slot.center.x + drift * sin(angle), y: slot.center.y + drift * cos(angle * 1.13))
        return Mark(center: point, phase: angle, highlighted: false)
    }

    private func drawBeam(_ context: GraphicsContext, beam: SessionMapBeam, shell: Shell) {
        var light = context
        light.opacity = beam.opacity
        let radius = beam.radius
        light.stroke(beam.trail, with: .linearGradient(
            Gradient(colors: [shell.glass.opacity(0), shell.glass.opacity(0.55)]),
            startPoint: beam.tail, endPoint: beam.head
        ), style: StrokeStyle(lineWidth: radius * 2.6, lineCap: .round))
        light.stroke(beam.trail, with: .linearGradient(
            Gradient(colors: [shell.tint.opacity(0), shell.tint, shell.tint]),
            startPoint: beam.tail, endPoint: beam.head
        ), style: StrokeStyle(lineWidth: radius, lineCap: .round))
        glow(&light, at: beam.head, tint: shell.tint, radius: radius * 3.8)
        light.fill(Path(ellipseIn: CGRect(x: beam.head.x - radius, y: beam.head.y - radius,
                                          width: 2 * radius, height: 2 * radius)), with: .color(shell.tint))
        glow(&light, at: beam.head, tint: .white, radius: radius * 0.95)
    }

    private func glow(_ context: inout GraphicsContext, at point: CGPoint, tint: Color, radius: CGFloat) {
        context.fill(square(at: point, size: radius * 2), with: .radialGradient(
            Gradient(colors: [tint.opacity(0.55), .clear]), center: point, startRadius: 0, endRadius: radius
        ))
    }

    private func square(at point: CGPoint, size: CGFloat) -> Path {
        Path(roundedRect: CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size),
             cornerRadius: size * 0.12)
    }

    private func draw(
        _ context: inout GraphicsContext, mark: Mark, size: CGFloat,
        shell: Shell, core: Color, symbol: String? = nil
    ) {
        let point = mark.center
        if size < 9 {
            context.fill(square(at: point, size: max(1, size * 0.84)), with: .color(core))
        } else if dimension == .flat {
            glow(&context, at: point, tint: shell.tint, radius: size * (mark.highlighted ? 1.1 : 0.76))
            let outline = square(at: point, size: size * 0.78)
            context.fill(outline, with: .color(Theme.background.opacity(0.92)))
            context.stroke(outline, with: .color(shell.tint), lineWidth: 1.65)
            if symbol == nil {
                context.stroke(square(at: point, size: size * 0.56), with: .color(shell.tint), lineWidth: 1)
            }
            context.fill(square(at: point, size: size * (symbol == nil ? 0.34 : 0.56)), with: .color(core))
        } else {
            cube(&context, mark: mark, size: size, shell: shell, core: core, hasGlyph: symbol != nil)
        }
        if let symbol, size >= 16 {
            var icon = context.resolve(Image(systemName: symbol))
            let factor = min(14, size * 0.41) / max(1, max(icon.size.width, icon.size.height))
            let w = icon.size.width * factor, h = icon.size.height * factor
            let rect = CGRect(x: point.x - w / 2, y: point.y - h / 2, width: w, height: h)
            if dimension == .spatial {
                icon.shading = .color(.black.opacity(0.65))
                context.draw(icon, in: rect.offsetBy(dx: 0, dy: 0.7))
                icon.shading = .color(.white)
            } else {
                icon.shading = .color(Theme.background)
            }
            context.draw(icon, in: rect)
        }
        if mark.highlighted {
            context.stroke(square(at: point, size: size + 3), with: .color(.white.opacity(0.75)), lineWidth: 1)
        }
    }

    // Project concentric cubes. The bounded yaw and pitch keep the
    // same three faces near the viewer, so the glass can be drawn in order.
    private func cube(
        _ context: inout GraphicsContext, mark: Mark, size: CGFloat, shell: Shell, core: Color, hasGlyph: Bool
    ) {
        let yaw = 0.72 + 0.20 * sin(mark.phase * 0.71)
        let pitch = 0.49 + 0.13 * cos(mark.phase * 0.83)
        let cy = cos(yaw), sy = sin(yaw), cp = cos(pitch), sp = sin(pitch)
        func vertices(_ radius: CGFloat) -> [CGPoint] {
            (0..<8).map { i in
                let x = i & 1 == 0 ? -radius : radius
                let y = i & 2 == 0 ? -radius : radius
                let z = i & 4 == 0 ? -radius : radius
                let rotatedZ = z * cy - x * sy
                let depth = rotatedZ * cp - y * sp
                let scale = size * 0.27 / (1 - depth * 0.08)
                return CGPoint(x: mark.center.x + (x * cy + z * sy) * scale,
                               y: mark.center.y + (y * cp + rotatedZ * sp) * scale)
            }
        }
        let outer = vertices(1), inner = vertices(hasGlyph ? 0.69 : 0.64)
        let rim = [0, 1, 5, 7, 6, 2]
        let faces = [[0, 4, 6, 2], [4, 5, 7, 6], [0, 1, 5, 4]]
        func polygon(_ points: [CGPoint], _ indices: [Int]) -> Path {
            var path = Path()
            path.addLines(indices.map { points[$0] })
            path.closeSubpath()
            return path
        }
        func facet(_ points: [CGPoint], _ indices: [Int], _ colors: [Color], from: Int, to: Int) {
            context.fill(polygon(points, indices), with: .linearGradient(
                Gradient(colors: colors), startPoint: points[from], endPoint: points[to]
            ))
        }

        // A soft falloff beyond the silhouette, with most light close to the glass.
        if shell.luminous {
            let radius = size * (mark.highlighted ? 1.05 : 0.81)
            context.fill(square(at: mark.center, size: radius * 2), with: .radialGradient(
                Gradient(colors: [shell.glass.opacity(0.62), shell.glass.opacity(0.52),
                                  shell.glass.opacity(0.32), shell.glass.opacity(0.055), .clear]),
                center: mark.center, startRadius: 0, endRadius: radius
            ))
        }
        let outline = polygon(outer, rim)
        let dark = shell.dark, light = shell.light
        context.fill(outline, with: .color(dark.opacity(0.88)))
        let backing = [shell.tint, shell.glass.opacity(0.78), dark.opacity(0.72), shell.glass.opacity(0.92)]
        facet(outer, [0, 1, 3, 2], backing, from: 0, to: 3)
        facet(outer, [1, 5, 7, 3], backing, from: 5, to: 3)
        facet(outer, [2, 3, 7, 6], backing, from: 6, to: 3)

        // Session cores have a second, brighter volume visible through the first.
        facet(inner, faces[0], [core, core.opacity(0.62), core, light.opacity(0.85)], from: 2, to: 4)
        facet(inner, faces[1], [core.opacity(0.55), core, core.opacity(0.65)], from: 7, to: 4)
        facet(inner, faces[2], [core, core.opacity(0.8), light], from: 1, to: 4)
        if !hasGlyph {
            let heart = vertices(0.42)
            facet(heart, faces[0], [core, .white.opacity(0.85)], from: 2, to: 4)
            facet(heart, faces[1], [shell.glass, core, .white.opacity(0.9)], from: 7, to: 4)
            facet(heart, faces[2], [core, .white], from: 1, to: 4)
            context.stroke(polygon(heart, rim), with: .color(.white.opacity(0.66)), lineWidth: 0.48)
        }
        context.stroke(polygon(inner, rim), with: .color(light.opacity(0.82)), lineWidth: 0.62)

        // Thin front panes reflect the edges and let the inner light through.
        let pane = [shell.tint.opacity(0.82), shell.glass.opacity(0.28), .clear,
                    dark.opacity(0.17), shell.tint.opacity(0.48)]
        facet(outer, faces[0], pane, from: 0, to: 6)
        facet(outer, faces[1], pane, from: 7, to: 4)
        facet(outer, faces[2], [light.opacity(0.56), shell.tint.opacity(0.44), .clear, light.opacity(0.36)],
              from: 1, to: 4)
        if !hasGlyph {
            var seams = Path()
            func split(_ a: Int, _ b: Int, _ t: CGFloat) -> CGPoint {
                CGPoint(x: outer[a].x + (outer[b].x - outer[a].x) * t,
                        y: outer[a].y + (outer[b].y - outer[a].y) * t)
            }
            for face in faces {
                for t: CGFloat in [0.32, 0.68] {
                    seams.move(to: split(face[0], face[1], t))
                    seams.addLine(to: split(face[3], face[2], t))
                    seams.move(to: split(face[0], face[3], t))
                    seams.addLine(to: split(face[1], face[2], t))
                }
            }
            context.stroke(seams, with: .color(.white.opacity(0.29)), lineWidth: 0.38)
        }
        var edges = Path()
        for corner in [0, 5, 6] {
            edges.move(to: outer[corner])
            edges.addLine(to: hasGlyph ? inner[corner] : outer[4])
        }
        if shell.luminous {
            context.stroke(outline, with: .color(shell.glass.opacity(0.52)), lineWidth: 2.1)
        }
        context.stroke(outline, with: .linearGradient(
            Gradient(colors: [light, shell.tint, light, shell.tint, shell.accent, light]),
            startPoint: outer[0], endPoint: outer[7]
        ), lineWidth: 0.78)
        context.stroke(edges, with: .color(light.opacity(0.85)), lineWidth: 0.65)
        for corner in [0, 5, 6] where shell.luminous {
            glow(&context, at: outer[corner], tint: light, radius: size * 0.09)
        }
        if hasGlyph {
            context.fill(polygon(inner, rim), with: .radialGradient(
                Gradient(colors: [dark.opacity(0.67), dark.opacity(0.46), .clear]),
                center: mark.center, startRadius: 0, endRadius: size * 0.28
            ))
        } else {
            glow(&context, at: outer[4], tint: .white, radius: size * 0.17)
        }
    }
}
