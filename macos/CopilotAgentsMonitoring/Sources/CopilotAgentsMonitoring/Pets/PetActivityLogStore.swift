import CAMCore
import Combine
import Foundation
import SwiftUI

/// The app's single, memory-only pet activity log (`PetActivityLog`, at most
/// 500 entries), observed by the Pets page list. One instance per app run,
/// created by the app delegate and shared by the header pet, the desktop pet
/// and the local-model accents; gone when the app quits.
///
/// - Live Copilot categories are taken from each published snapshot
///   synchronously while `AppModel.snapshot` is being set (`$snapshot`
///   emits in willSet). Their observation entries precede the surfaces'
///   decisions because those consumers are asynchronous or read the stored
///   value later (see the app delegate), not because of Combine subscriber
///   order, which is undefined. A decision recorded before its observation
///   would only be unlinked, never mislinked.
/// - Surfaces record only actual transitions, from their existing event
///   handlers (never from a view body, a timer or a tick of their own).
/// - Publishes only when an entry was added or removed.
/// - `clearEntries()` clears the history only: the live cursor and sequence
///   numbers stay, so cleared events never come back, and nothing else (the
///   collector, the pets, settings or any user data) is touched.
@MainActor
final class PetActivityLogStore: ObservableObject {
    @Published private(set) var log = PetActivityLog()
    private var liveEvents: AnyCancellable?
    private var notices: AnyCancellable?

    init() {}

    /// Logs new live events from every snapshot published by `snapshots`
    /// (synchronously; no scheduling, timer or extra request).
    func observeLiveEvents(from snapshots: AnyPublisher<[PetLiveEvent], Never>) {
        liveEvents = snapshots.sink { [weak self] in self?.observeLiveEvents($0) }
    }

    /// Logs the collector's overflow notices from every snapshot published
    /// by `snapshots` (synchronously; each once, never invented counts).
    func observeNotices(from snapshots: AnyPublisher<[PetObservationNotice], Never>) {
        notices = snapshots.sink { [weak self] in self?.observeNotices($0) }
    }

    /// Logs the notices above the notice cursor (each once).
    func observeNotices(_ notices: [PetObservationNotice]) {
        guard notices.contains(where: { $0.sequence > log.noticeCursor }) else { return }
        log.observeNotices(notices)
    }

    /// Logs the live events above the cursor (each once, gaps counted).
    func observeLiveEvents(_ events: [PetLiveEvent]) {
        guard log.hasNewLiveEvents(events) else { return }
        log.observeLiveEvents(events)
    }

    /// One actual transition on `surface`.
    func record(
        _ event: PetActivityLogEvent, surface: PetActivityLogSurface, at date: Date, liveTokens: [UInt64] = []
    ) {
        log.record(event, surface: surface, at: date, liveTokens: liveTokens)
    }

    /// A rhythm's reports, in the order its decisions were taken.
    func record(_ reports: [PetVisualRhythmReport], surface: PetActivityLogSurface) {
        guard !reports.isEmpty else { return }
        var next = log
        for report in reports {
            next.record(report.event, surface: surface, at: report.at, liveTokens: report.liveTokens)
        }
        log = next
    }

    /// Clears the history only (see the type comment).
    func clearEntries() {
        guard !log.entries.isEmpty else { return }
        log.removeAllEntries()
    }

    func shutdown() {
        liveEvents?.cancel()
        liveEvents = nil
        notices?.cancel()
        notices = nil
    }
}

/// Header access without observing the log (recording must not re-render it).
private struct PetActivityLogKey: EnvironmentKey {
    static let defaultValue: PetActivityLogStore? = nil
}

extension EnvironmentValues {
    var petActivityLog: PetActivityLogStore? {
        get { self[PetActivityLogKey.self] }
        set { self[PetActivityLogKey.self] = newValue }
    }
}
