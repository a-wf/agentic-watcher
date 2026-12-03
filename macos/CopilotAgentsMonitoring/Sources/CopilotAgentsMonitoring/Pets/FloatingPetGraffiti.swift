import CAMCore
import SwiftUI

// Small original drawings ("graffiti") that restate the context a desktop
// pet cue already carries. They use SwiftUI paths, except Oops' Apple
// emoji, and never
// create a claim of their own:
// - Work: a small drawn laptop — a Running event cue (work started/added, a
//   sub-agent start of another/unknown type) or a local-model `work` pose.
// - Review: a magnifier with two strokes — a `review`-type sub-agent start
//   (exact local list) or a local-model `review` pose.
// - Wait: a speech bubble with three dots — a `plan_test`-type sub-agent
//   start or a local-model `wait` pose; a posture, never "someone waits".
// - Jump: small stars left and right — on every jump actually shown (a
//   verified completion, the local-model `jump` pose, the spontaneous hop,
//   the Actions preview). Stars mean "a jump", never "a completion"; the
//   log still tells events and gestures apart.
// - Wave: three short warm-yellow strokes radiating beside the pet, like a
//   greeting — the spontaneous wave and the Actions preview of Wave only.
//   Never an exclamation mark, never an alert.
// - Oops: 💦 and 🔥 on opposite sides, swapping every 0.6 s during the
//   existing finite cue, splashes always higher and fire always lower —
//   the Oops for rapid clicks.
// - Attention: a drawn exclamation mark, reserved exclusively for a verified
//   request for the user's action. No source provides one yet, so nothing
//   produces it today: never with Wave (a spontaneous gesture, live or
//   previewed), never as a false alert.
// One map for every origin (`PetCueMark.forRow`): the drawing follows the
// row actually shown, whether a Copilot reaction, the ongoing Copilot pose
// (Work, Review, Plan/Test or Input requested loop with their laptop,
// magnifier or bubble while no cue covers them), the user's Actions or
// mouse, a local-model pose or free pet life. One drawing at a time: a
// cue's drawing replaces the pose's while the cue shows, and the pose's
// returns only with the pose (never stale, never duplicated).
// None for walks, rest, an Idle life or health rows; the factual
// scope accent of the local-model `focus` expression is separate and
// unchanged. Drawn inside the panel bounds (so the transparent panel never
// clips them), never hit-tested (the pointer mask stays the sprite's own),
// shown and hidden with their cue. Only Oops changes within its cue;
// Reduce Motion hides all cues and marks as before.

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

    /// Drawing for any row actually shown, whatever its origin (Copilot
    /// reaction or ongoing pose, Actions, mouse, local model, free pet life):
    /// Running → laptop, Review → magnifier, Waiting → bubble (a posture),
    /// Jumping → stars, Waving → greeting strokes, Failed → Oops splashes;
    /// none for Idle and the run rows. The same as `forReaction`,
    /// `forPreview` and `forGesture` wherever those apply; never the
    /// attention mark.
    static func forRow(_ row: PetAnimationState) -> PetCueMark? {
        switch row {
        case .running: return .work
        case .review: return .review
        case .waiting: return .wait
        case .jumping: return .celebrate
        case .waving: return .greeting
        case .failed: return .oops
        case .idle, .runningLeft, .runningRight: return nil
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
        case .work: return L("a small drawn laptop (work)")
        case .review: return L("a small magnifier (review)")
        case .wait: return L("a speech bubble with three dots (a calm waiting posture, not a request)")
        case .celebrate: return L("small stars on both sides (a jump)")
        case .greeting: return L("three short yellow strokes beside the pet (a friendly wave, not an alert)")
        case .oops: return L("water splashes and fire emoji on opposite sides of the pet (oops)")
        case .attention: return L("an exclamation mark (attention)")
        }
    }
}

/// Shows the mark of the cue visible now (the event/preview cue, else a
/// held pose once it starts), else the drawing of the looping row itself
/// (`base`, the ongoing Copilot pose) while no cue shows. Oops adds only
/// finite swap dates, not a timer.
struct FloatingPetGraffitiLayer: View {
    let cue: PetVisualAcknowledgment?
    let mark: PetCueMark?
    let resuming: PetVisualAcknowledgment?
    let resumingMark: PetCueMark?
    /// Drawing of the looping row under the cues (nil: none).
    var base: PetCueMark? = nil

    var body: some View {
        TimelineView(.explicit(Self.dates(cue: cue, mark: mark, resuming: resuming, resumingMark: resumingMark))) { context in
            if let shown = Self.visibleCue(cue: cue, mark: mark, resuming: resuming, resumingMark: resumingMark, at: context.date) {
                PetGraffitiDrawing(
                    mark: shown.mark,
                    oopsSwapped: Int((max(0, context.date.timeIntervalSince(shown.cue.startedAt)) + 0.000001) / Self.swapInterval) % 2 == 1
                )
            } else if let base, !Self.cueShows(cue: cue, resuming: resuming, at: context.date) {
                // The looping row shows (no cue covers it): its own drawing.
                PetGraffitiDrawing(mark: base)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static let swapInterval: TimeInterval = 0.6

    static func dates(
        cue: PetVisualAcknowledgment?, mark: PetCueMark?,
        resuming: PetVisualAcknowledgment?, resumingMark: PetCueMark?
    ) -> [Date] {
        [(cue, mark), (resuming, resumingMark)].flatMap { cue, mark -> [Date] in
            guard let cue else { return [] }
            var dates = [cue.startedAt, cue.startedAt.addingTimeInterval(cue.duration)]
            if mark == .oops {
                var elapsed = swapInterval
                while elapsed < cue.duration {
                    dates.append(cue.startedAt.addingTimeInterval(elapsed))
                    elapsed += swapInterval
                }
            }
            return dates
        }.sorted()
    }

    /// A cue (with or without a drawing) covers the looping row at `date`.
    static func cueShows(cue: PetVisualAcknowledgment?, resuming: PetVisualAcknowledgment?, at date: Date) -> Bool {
        (cue?.state(at: date) != nil) || (resuming?.state(at: date) != nil)
    }

    static func visibleCue(
        cue: PetVisualAcknowledgment?, mark: PetCueMark?,
        resuming: PetVisualAcknowledgment?, resumingMark: PetCueMark?, at date: Date
    ) -> (cue: PetVisualAcknowledgment, mark: PetCueMark)? {
        if let cue, cue.state(at: date) != nil {
            return mark.map { (cue, $0) }
        }
        if let resuming, resuming.state(at: date) != nil {
            return resumingMark.map { (resuming, $0) }
        }
        return nil
    }
}

/// Pure overlays inside the unchanged panel, just like the stars; overlap
/// with the sprite is intentional. Work sits left and Review and Wait right, below
/// the optional top-trailing model accent. Oops swaps only horizontal
/// positions: splashes always higher, fire always lower.
struct PetGraffitiDrawing: View {
    let mark: PetCueMark
    var oopsSwapped = false

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let unit = max(min(size.width, size.height) * 0.22, 10)
            if mark == .oops {
                let diameter = size.width * 0.28
                let fontSize = size.width * 0.22
                Text("💦")
                    .font(.custom("Apple Color Emoji", size: fontSize))
                    // Apple's drops lean down-right. A modest clockwise
                    // turn makes them more vertical, identically on both
                    // sides; the glyph remains splashes, not falling rain.
                    .rotationEffect(.degrees(25))
                    .frame(width: diameter, height: diameter)
                    .position(x: size.width * (oopsSwapped ? 0.82 : 0.18), y: size.height * 0.46)
                Text("🔥")
                    .font(.custom("Apple Color Emoji", size: fontSize))
                    .frame(width: diameter, height: diameter)
                    .position(x: size.width * (oopsSwapped ? 0.18 : 0.82), y: size.height * 0.76)
            } else {
                Canvas { context, _ in
                    switch mark {
                    case .celebrate:
                        Self.star(&context, center: CGPoint(x: unit * 0.55, y: size.height * 0.42), radius: unit * 0.38)
                        Self.star(&context, center: CGPoint(x: unit * 0.9, y: size.height * 0.62), radius: unit * 0.24)
                        Self.star(&context, center: CGPoint(x: size.width - unit * 0.55, y: size.height * 0.42), radius: unit * 0.38)
                        Self.star(&context, center: CGPoint(x: size.width - unit * 0.9, y: size.height * 0.62), radius: unit * 0.24)
                    case .greeting:
                        Self.greeting(&context, origin: CGPoint(x: unit * 1.05, y: size.height * 0.36), length: unit * 0.62)
                    case .work:
                        let side = size.width * 0.24
                        Self.draw(mark, in: CGRect(x: size.width * 0.02, y: size.height * 0.30, width: side, height: side), context: &context)
                    case .review, .wait:
                        let side = size.width * 0.28
                        Self.draw(mark, in: CGRect(x: size.width * 0.70, y: size.height * 0.30, width: side, height: side), context: &context)
                    default:
                        let box = CGRect(x: 2, y: 2, width: unit, height: unit)
                        Self.draw(mark, in: box, context: &context)
                    }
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
            // A blue screen in a dark-outlined lid, silver keyboard/base.
            let lid = CGRect(x: box.minX + r * 0.22, y: box.minY + r * 0.18, width: r * 1.56, height: r * 1.12)
            outlined(&context, Path(roundedRect: lid, cornerRadius: r * 0.12),
                     fill: Color(red: 0.72, green: 0.75, blue: 0.8), line: line)
            let screen = lid.insetBy(dx: line * 1.1, dy: line * 1.1)
            context.fill(Path(roundedRect: screen, cornerRadius: r * 0.04),
                         with: .color(Color(red: 0.55, green: 0.8, blue: 0.94)))
            var base = Path()
            base.move(to: CGPoint(x: lid.minX, y: lid.maxY))
            base.addLine(to: CGPoint(x: lid.maxX, y: lid.maxY))
            base.addLine(to: CGPoint(x: box.maxX - line, y: box.minY + r * 1.72))
            base.addLine(to: CGPoint(x: box.minX + line, y: box.minY + r * 1.72))
            base.closeSubpath()
            outlined(&context, base, fill: paper, line: line)
            var keyboard = Path()
            keyboard.move(to: CGPoint(x: box.minX + r * 0.48, y: box.minY + r * 1.46))
            keyboard.addLine(to: CGPoint(x: box.minX + r * 1.52, y: box.minY + r * 1.46))
            keyboard.move(to: CGPoint(x: box.minX + r * 0.82, y: box.minY + r * 1.60))
            keyboard.addLine(to: CGPoint(x: box.minX + r * 1.18, y: box.minY + r * 1.60))
            context.stroke(keyboard, with: .color(ink), style: StrokeStyle(lineWidth: line * 0.65, lineCap: .round))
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
            // One continuous outline, with the lower-left tail pointing
            // back toward the pet instead of crossing the body border.
            let body = CGRect(x: box.minX + line / 2, y: box.minY + r * 0.1,
                              width: box.width - line, height: r * 1.3)
            let corner = r * 0.45
            var bubble = Path()
            bubble.move(to: CGPoint(x: body.minX + corner, y: body.minY))
            bubble.addLine(to: CGPoint(x: body.maxX - corner, y: body.minY))
            bubble.addQuadCurve(to: CGPoint(x: body.maxX, y: body.minY + corner), control: CGPoint(x: body.maxX, y: body.minY))
            bubble.addLine(to: CGPoint(x: body.maxX, y: body.maxY - corner))
            bubble.addQuadCurve(to: CGPoint(x: body.maxX - corner, y: body.maxY), control: CGPoint(x: body.maxX, y: body.maxY))
            bubble.addLine(to: CGPoint(x: body.minX + r * 0.85, y: body.maxY))
            bubble.addQuadCurve(to: CGPoint(x: body.minX + r * 0.08, y: body.maxY + r * 0.35),
                                control: CGPoint(x: body.minX + r * 0.48, y: body.maxY + r * 0.31))
            bubble.addQuadCurve(to: CGPoint(x: body.minX, y: body.maxY - corner),
                                control: CGPoint(x: body.minX + r * 0.25, y: body.maxY))
            bubble.addLine(to: CGPoint(x: body.minX, y: body.minY + corner))
            bubble.addQuadCurve(to: CGPoint(x: body.minX + corner, y: body.minY), control: CGPoint(x: body.minX, y: body.minY))
            bubble.closeSubpath()
            outlined(&context, bubble, fill: paper, line: line)
            for index in 0..<3 {
                let x = body.minX + r * (0.5 + 0.5 * CGFloat(index))
                let dot = Path(ellipseIn: CGRect(x: x - r * 0.11, y: body.midY - r * 0.11, width: r * 0.22, height: r * 0.22))
                context.fill(dot, with: .color(ink))
            }
        case .attention:
            // A drawn exclamation mark on a small round badge.
            let badge = Path(ellipseIn: box.insetBy(dx: line, dy: line))
            outlined(&context, badge, fill: Color(red: 1.0, green: 0.84, blue: 0.2), line: line)
            let bar = Path(roundedRect: CGRect(x: c.x - r * 0.13, y: box.minY + r * 0.38, width: r * 0.26, height: r * 0.8),
                           cornerRadius: r * 0.13)
            context.fill(bar, with: .color(ink))
            let dot = Path(ellipseIn: CGRect(x: c.x - r * 0.15, y: box.minY + r * 1.36, width: r * 0.3, height: r * 0.3))
            context.fill(dot, with: .color(ink))
        case .celebrate, .greeting, .oops:
            break
        }
    }

    /// Three short warm-yellow strokes fanning out to the leading side of
    /// `origin` (beside a raised paw), each outlined so it shows on any
    /// background.
    private static func greeting(_ context: inout GraphicsContext, origin: CGPoint, length: CGFloat) {
        let yellow = Color(red: 1.0, green: 0.82, blue: 0.25)
        let width = max(length * 0.2, 1.5)
        for angle in [Double.pi * 0.8, Double.pi, Double.pi * 1.2] {
            let ux = CGFloat(cos(angle)), uy = CGFloat(sin(angle))
            var stroke = Path()
            stroke.move(to: CGPoint(x: origin.x + ux * length * 0.35, y: origin.y + uy * length * 0.35))
            stroke.addLine(to: CGPoint(x: origin.x + ux * length, y: origin.y + uy * length))
            context.stroke(stroke, with: .color(ink), style: StrokeStyle(lineWidth: width + 1.5, lineCap: .round))
            context.stroke(stroke, with: .color(yellow), style: StrokeStyle(lineWidth: width, lineCap: .round))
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
