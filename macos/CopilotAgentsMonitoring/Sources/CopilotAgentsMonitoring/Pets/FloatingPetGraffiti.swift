import CAMCore
import SwiftUI

// Small original drawings ("graffiti") that restate the context a desktop
// pet cue already carries. They are drawn here with SwiftUI paths only (no
// emoji, system symbols, fonts, images or external resources) and never
// create a claim of their own:
// - Work: a small gear — a Running event cue (work started/added, a
//   sub-agent start of another/unknown type) or a local-model `work` pose.
// - Review: a magnifier with two strokes — a `review`-type sub-agent start
//   (exact local list) or a local-model `review` pose.
// - Wait: a speech bubble with three dots — a `plan_test`-type sub-agent
//   start or a local-model `wait` pose; a posture, never "someone waits".
// - Jump: small stars left and right — on every jump actually shown (a
//   verified completion, the local-model `jump` pose, the spontaneous hop,
//   the Actions preview). Stars mean "a jump", never "a completion"; the
//   log still tells events and gestures apart.
// - Wave: three short coloured strokes radiating beside the pet, like a
//   greeting — the spontaneous wave and the Actions preview of Wave only.
//   Never an exclamation mark, never an alert.
// - Oops: a water drop and a small flame — the Oops for rapid clicks.
// - Attention: a drawn exclamation mark, reserved exclusively for a verified
//   request for the user's action. No source provides one yet, so nothing
//   produces it today: never with Wave (a spontaneous gesture, live or
//   previewed), never as a false alert.
// None for walks, rest, an Idle life or health rows; the factual
// scope accent of the local-model `focus` expression is separate and
// unchanged. Drawn inside the panel bounds (so the transparent panel never
// clips them), never hit-tested (the pointer mask stays the sprite's own),
// shown and hidden with their cue, static (no extra animation, so Reduce
// Motion — which hides cues — adds nothing either).

/// One small drawing for a cue (see file comment).
enum PetCueMark: String, Equatable, CaseIterable {
    case work
    case review
    case wait
    case celebrate
    case greeting
    case oops
    case attention

    /// Drawing for an event cue or local-model pose row (no Wave or Oops:
    /// neither is ever a live Copilot reaction).
    static func forReaction(_ row: PetAnimationState) -> PetCueMark? {
        switch row {
        case .running: return .work
        case .review: return .review
        case .waiting: return .wait
        case .jumping: return .celebrate
        default: return nil
        }
    }

    /// Drawing for an Actions preview of `row` (Rest and Run: none; Wave
    /// shows the greeting, never the attention mark).
    static func forPreview(_ row: PetAnimationState) -> PetCueMark? {
        switch row {
        case .failed: return .oops
        case .waving: return .greeting
        default: return forReaction(row)
        }
    }

    /// Drawing for a spontaneous ambient gesture row (an Idle life: none).
    static func forGesture(_ row: PetAnimationState) -> PetCueMark? {
        switch row {
        case .jumping: return .celebrate
        case .waving: return .greeting
        default: return nil
        }
    }

    /// Plain description (help text and VoiceOver).
    var accessibilityDescription: String {
        switch self {
        case .work: return "a small gear (work)"
        case .review: return "a small magnifier (review)"
        case .wait: return "a speech bubble with three dots (a calm waiting posture, not a request)"
        case .celebrate: return "small stars on both sides (a jump)"
        case .greeting: return "three short coloured strokes beside the pet (a friendly wave, not an alert)"
        case .oops: return "a water drop and a small flame (oops)"
        case .attention: return "an exclamation mark (attention)"
        }
    }
}

/// Shows the mark of the cue visible now (the event/preview cue, else a
/// held pose once it starts), redrawn only at those cues' start/end dates.
struct FloatingPetGraffitiLayer: View {
    let cue: PetVisualAcknowledgment?
    let mark: PetCueMark?
    let resuming: PetVisualAcknowledgment?
    let resumingMark: PetCueMark?

    var body: some View {
        TimelineView(.explicit(dates)) { context in
            if let shown = visibleMark(at: context.date) {
                PetGraffitiDrawing(mark: shown)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var dates: [Date] {
        [cue, resuming].compactMap { $0 }
            .flatMap { [$0.startedAt, $0.startedAt.addingTimeInterval($0.duration)] }
            .sorted()
    }

    private func visibleMark(at date: Date) -> PetCueMark? {
        if let cue, cue.state(at: date) != nil { return mark }
        if let resuming, resuming.state(at: date) != nil { return resumingMark }
        return nil
    }
}

/// The drawings themselves, laid out in the panel's own bounds: the stars
/// at mid-height on both sides, everything else in the top-leading corner
/// (the optional model accent symbol uses the top-trailing one).
struct PetGraffitiDrawing: View {
    let mark: PetCueMark

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let unit = max(min(size.width, size.height) * 0.22, 10)
            Canvas { context, _ in
                switch mark {
                case .celebrate:
                    Self.star(&context, center: CGPoint(x: unit * 0.55, y: size.height * 0.42), radius: unit * 0.38)
                    Self.star(&context, center: CGPoint(x: unit * 0.9, y: size.height * 0.62), radius: unit * 0.24)
                    Self.star(&context, center: CGPoint(x: size.width - unit * 0.55, y: size.height * 0.42), radius: unit * 0.38)
                    Self.star(&context, center: CGPoint(x: size.width - unit * 0.9, y: size.height * 0.62), radius: unit * 0.24)
                case .greeting:
                    Self.greeting(&context, origin: CGPoint(x: unit * 1.05, y: size.height * 0.36), length: unit * 0.62)
                default:
                    let box = CGRect(x: 2, y: 2, width: unit, height: unit)
                    Self.draw(mark, in: box, context: &context)
                }
            }
        }
    }

    private static let ink = Color(red: 0.12, green: 0.12, blue: 0.14)
    private static let paper = Color(red: 0.98, green: 0.97, blue: 0.93)

    private static func outlined(_ context: inout GraphicsContext, _ path: Path, fill: Color, line: CGFloat) {
        context.fill(path, with: .color(fill))
        context.stroke(path, with: .color(ink), style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
    }

    private static func draw(_ mark: PetCueMark, in box: CGRect, context: inout GraphicsContext) {
        let line = max(box.width * 0.08, 1)
        let c = CGPoint(x: box.midX, y: box.midY)
        let r = box.width / 2
        switch mark {
        case .work:
            // Eight square teeth around a ring, with a hole.
            var gear = Path()
            for index in 0..<8 {
                let angle = Double(index) * .pi / 4
                let tooth = CGRect(x: -r * 0.16, y: -r * 0.98, width: r * 0.32, height: r * 0.4)
                let transform = CGAffineTransform(translationX: c.x, y: c.y).rotated(by: angle)
                gear.addPath(Path(roundedRect: tooth, cornerRadius: r * 0.05).applying(transform))
            }
            gear.addEllipse(in: CGRect(x: c.x - r * 0.7, y: c.y - r * 0.7, width: r * 1.4, height: r * 1.4))
            context.fill(gear, with: .color(Color(red: 0.72, green: 0.75, blue: 0.8)))
            context.stroke(gear, with: .color(ink), lineWidth: line)
            let hole = Path(ellipseIn: CGRect(x: c.x - r * 0.28, y: c.y - r * 0.28, width: r * 0.56, height: r * 0.56))
            outlined(&context, hole, fill: paper, line: line)
        case .review:
            // A lens, its handle and two short strokes it is "reading".
            let lens = Path(ellipseIn: CGRect(x: box.minX + r * 0.15, y: box.minY + r * 0.15, width: r * 1.1, height: r * 1.1))
            var handle = Path()
            handle.move(to: CGPoint(x: box.minX + r * 1.1, y: box.minY + r * 1.1))
            handle.addLine(to: CGPoint(x: box.maxX - r * 0.1, y: box.maxY - r * 0.1))
            context.stroke(handle, with: .color(ink), style: StrokeStyle(lineWidth: line * 2.2, lineCap: .round))
            outlined(&context, lens, fill: Color(red: 0.78, green: 0.9, blue: 1.0), line: line)
            var strokes = Path()
            strokes.move(to: CGPoint(x: box.minX + r * 0.42, y: box.minY + r * 0.58))
            strokes.addLine(to: CGPoint(x: box.minX + r * 0.98, y: box.minY + r * 0.58))
            strokes.move(to: CGPoint(x: box.minX + r * 0.42, y: box.minY + r * 0.86))
            strokes.addLine(to: CGPoint(x: box.minX + r * 0.82, y: box.minY + r * 0.86))
            context.stroke(strokes, with: .color(ink), style: StrokeStyle(lineWidth: line * 0.8, lineCap: .round))
        case .wait:
            // A rounded bubble with a tail and three dots.
            let body = CGRect(x: box.minX, y: box.minY + r * 0.1, width: box.width, height: r * 1.3)
            var bubble = Path(roundedRect: body, cornerRadius: r * 0.45)
            bubble.move(to: CGPoint(x: body.minX + r * 0.5, y: body.maxY - line))
            bubble.addLine(to: CGPoint(x: body.minX + r * 0.35, y: body.maxY + r * 0.45))
            bubble.addLine(to: CGPoint(x: body.minX + r * 0.95, y: body.maxY - line))
            outlined(&context, bubble, fill: paper, line: line)
            for index in 0..<3 {
                let x = body.minX + r * (0.5 + 0.5 * CGFloat(index))
                let dot = Path(ellipseIn: CGRect(x: x - r * 0.11, y: body.midY - r * 0.11, width: r * 0.22, height: r * 0.22))
                context.fill(dot, with: .color(ink))
            }
        case .oops:
            // A water drop (left) and a small flame (right).
            var drop = Path()
            let dropTop = CGPoint(x: box.minX + r * 0.5, y: box.minY + r * 0.1)
            drop.move(to: dropTop)
            drop.addCurve(
                to: CGPoint(x: box.minX + r * 0.5, y: box.minY + r * 1.3),
                control1: CGPoint(x: box.minX + r * 0.05, y: box.minY + r * 0.8),
                control2: CGPoint(x: box.minX + r * 0.05, y: box.minY + r * 1.3)
            )
            drop.addCurve(
                to: dropTop,
                control1: CGPoint(x: box.minX + r * 0.95, y: box.minY + r * 1.3),
                control2: CGPoint(x: box.minX + r * 0.95, y: box.minY + r * 0.8)
            )
            outlined(&context, drop, fill: Color(red: 0.45, green: 0.72, blue: 1.0), line: line * 0.8)
            var flame = Path()
            let base = CGPoint(x: box.minX + r * 1.45, y: box.maxY - r * 0.05)
            flame.move(to: base)
            flame.addCurve(
                to: CGPoint(x: box.minX + r * 1.5, y: box.minY + r * 0.6),
                control1: CGPoint(x: box.minX + r * 0.95, y: box.maxY - r * 0.1),
                control2: CGPoint(x: box.minX + r * 1.0, y: box.minY + r * 1.0)
            )
            flame.addCurve(
                to: base,
                control1: CGPoint(x: box.minX + r * 2.0, y: box.minY + r * 1.0),
                control2: CGPoint(x: box.minX + r * 1.95, y: box.maxY - r * 0.1)
            )
            outlined(&context, flame, fill: Color(red: 1.0, green: 0.55, blue: 0.15), line: line * 0.8)
        case .attention:
            // A drawn exclamation mark on a small round badge.
            let badge = Path(ellipseIn: box.insetBy(dx: line, dy: line))
            outlined(&context, badge, fill: Color(red: 1.0, green: 0.84, blue: 0.2), line: line)
            let bar = Path(roundedRect: CGRect(x: c.x - r * 0.13, y: box.minY + r * 0.38, width: r * 0.26, height: r * 0.8),
                           cornerRadius: r * 0.13)
            context.fill(bar, with: .color(ink))
            let dot = Path(ellipseIn: CGRect(x: c.x - r * 0.15, y: box.minY + r * 1.36, width: r * 0.3, height: r * 0.3))
            context.fill(dot, with: .color(ink))
        case .celebrate, .greeting:
            break
        }
    }

    /// Three short coloured strokes fanning out to the leading side of
    /// `origin` (beside a raised paw), each outlined so it shows on any
    /// background.
    private static func greeting(_ context: inout GraphicsContext, origin: CGPoint, length: CGFloat) {
        let colors = [
            Color(red: 1.0, green: 0.45, blue: 0.6),
            Color(red: 1.0, green: 0.82, blue: 0.25),
            Color(red: 0.35, green: 0.8, blue: 1.0)
        ]
        let width = max(length * 0.2, 1.5)
        for (index, angle) in [Double.pi * 0.8, Double.pi, Double.pi * 1.2].enumerated() {
            let ux = CGFloat(cos(angle)), uy = CGFloat(sin(angle))
            var stroke = Path()
            stroke.move(to: CGPoint(x: origin.x + ux * length * 0.35, y: origin.y + uy * length * 0.35))
            stroke.addLine(to: CGPoint(x: origin.x + ux * length, y: origin.y + uy * length))
            context.stroke(stroke, with: .color(ink), style: StrokeStyle(lineWidth: width + 1.5, lineCap: .round))
            context.stroke(stroke, with: .color(colors[index]), style: StrokeStyle(lineWidth: width, lineCap: .round))
        }
    }

    /// A small four-pointed star with an outline.
    private static func star(_ context: inout GraphicsContext, center: CGPoint, radius: CGFloat) {
        var path = Path()
        for index in 0..<8 {
            let angle = Double(index) * .pi / 4 - .pi / 2
            let length = index % 2 == 0 ? radius : radius * 0.38
            let point = CGPoint(x: center.x + CGFloat(cos(angle)) * length, y: center.y + CGFloat(sin(angle)) * length)
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        outlined(&context, path, fill: Color(red: 1.0, green: 0.86, blue: 0.3), line: max(radius * 0.14, 0.8))
    }
}
