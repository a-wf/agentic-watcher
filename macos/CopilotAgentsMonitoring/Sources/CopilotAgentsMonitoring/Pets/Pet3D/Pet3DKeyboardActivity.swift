import CoreGraphics
import Foundation

// Optional, session-only, off-by-default coarse keyboard activity for the
// experimental 3D pet: "a key went down somewhere since the last check".
//
// Source: the documented Quartz call
// `CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)`,
// which returns the elapsed time since the last key-down event of the login
// session. Apple's documentation does not describe a permission or Secure
// Input behaviour for it, so it is treated as untrusted and fail-closed:
// - No event tap, NSEvent monitor, Accessibility or Input Monitoring API is
//   used or requested (no prompt is triggered by this code).
// - The elapsed value is compared inside this component
//   (`Pet3DKeyboardPulseReducer`) with the previous sample's value, which is
//   held only there, in memory, until the next sample (cleared on stop):
//   a pulse needs a meaningful decrease consistent with the monotonic clock
//   (a new key-down after the previous sample). No key code, character,
//   text, count, elapsed value or timestamp is logged, stored, published,
//   sent or passed to the page. Only a boolean pulse leaves, at most once
//   per 5 s.
// - A non-finite or negative value means "unavailable": polling stops and
//   the option turns itself off (status "unavailable") until the user turns
//   it on again; nothing retries on its own. A non-decreasing value (frozen,
//   noisy or withheld by the system) never pulses.
// - Sampled at most once per second, only while enabled and the 3D pet is
//   shown, visible, awake and not in Reduce Motion; the first sample after
//   opting in or resuming is a baseline only; never catches up.

/// Reads the elapsed seconds since the last key-down (nil: unavailable).
/// Injectable for headless checks.
typealias Pet3DKeyboardElapsedSource = @MainActor () -> Double?

/// The documented Quartz query, fail-closed.
enum Pet3DSystemKeyboard {
    /// Nil unless the value is finite and non-negative.
    static func secondsSinceLastKeyDown() -> Double? {
        let elapsed = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        return elapsed.isFinite && elapsed >= 0 ? elapsed : nil
    }
}

/// Native keyboard-activity component: the raw elapsed value never leaves it.
@MainActor
final class Pet3DKeyboardActivityMonitor {
    private let source: Pet3DKeyboardElapsedSource
    private var reducer = Pet3DKeyboardPulseReducer()

    init(source: @escaping Pet3DKeyboardElapsedSource = { Pet3DSystemKeyboard.secondsSinceLastKeyDown() }) {
        self.source = source
    }

    /// One sample at monotonic time `now`: pulse, quiet or unavailable.
    func sample(at now: TimeInterval) -> Pet3DKeyboardPulseReducer.Outcome {
        reducer.observe(secondsSinceLastKeyDown: source(), at: now)
    }

    /// The next sample is a baseline (no pulse from earlier input).
    func rebaseline() {
        reducer.rebaseline()
    }
}

/// What the Pets page shows for the keyboard option (localized labels).
enum Pet3DKeyboardStatus: Equatable, Sendable {
    /// Not enabled (default; not saved).
    case off
    /// Enabled and sampling.
    case listening
    /// Enabled, but the 3D pet is hidden, covered, asleep, failed or Reduce
    /// Motion is on: no sampling.
    case paused
    /// macOS gave no usable value: stopped and turned off until the user
    /// turns it on again.
    case unavailable

    /// English source text; views translate it with `L`.
    var message: String {
        switch self {
        case .off:
            return "Off. When on, the 3D pet only notices that some key was pressed — never which key or any text. Nothing is saved."
        case .listening:
            return "On for this session: the 3D pet perks up after a new key press, at most once every 5 seconds. Keys and text are never read, kept or sent. After you turn this off, a reaction already on its way can still show for up to 0.8 seconds."
        case .paused:
            return "On, paused while the 3D pet is hidden, covered, asleep or Reduce Motion is on."
        case .unavailable:
            return "macOS did not report keyboard activity, so this was turned off. Turn it on again to retry."
        }
    }
}
