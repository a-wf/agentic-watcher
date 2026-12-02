import CoreServices
import Foundation

/// Owns the collector on one serial queue and decides when passes run:
/// FSEvents change signals on the approved roots and, while it exists, the
/// dedicated native observer feed directory (`Collector.watchPaths()`;
/// sub-second latency after the source flushes; the app never writes there,
/// so no feedback loop), a bounded polling fallback timer, and immediate
/// follow-up passes while backfill is pending. Requests are coalesced, so at
/// most one pass is queued at a time.
public final class CollectorService: @unchecked Sendable {
    public enum WatchMode: Sendable, Equatable {
        case starting
        /// FSEvents active for this many roots, plus the polling fallback.
        case fileEvents(roots: Int)
        /// No root could be watched; polling fallback only.
        case pollingOnly
    }

    public struct Update: Sendable {
        public let snapshot: MonitorSnapshot
        public let watchMode: WatchMode
    }

    public enum ScanCompletion: Sendable {
        case completed(scannedAt: Date)
        case notRunning
        case cancelled
    }

    private let queue = DispatchQueue(label: "copilot-agents-monitoring.collector", qos: .utility)
    private let storeLocation: StoreLocation
    private let onUpdate: @Sendable (Update) -> Void
    private let collectorFactory: @Sendable (MonitorSettings, StoreLocation) -> Collector

    // Queue-confined state.
    private var settings: MonitorSettings
    private var collector: Collector?
    private var passQueued = false
    private var timer: DispatchSourceTimer?
    private var stream: FSEventStreamRef?
    private var watchedPaths: [String] = []
    private var watchMode: WatchMode = .starting
    private var started = false
    private var scanCompletions: [@Sendable (ScanCompletion) -> Void] = []
    /// The app's native observer choice, applied to every collector.
    private var nativeFeedEnabled = true

    public convenience init(
        settings: MonitorSettings,
        storeLocation: StoreLocation = .applicationSupport,
        onUpdate: @escaping @Sendable (Update) -> Void
    ) {
        self.init(settings: settings, storeLocation: storeLocation, collectorFactory: {
            Collector(settings: $0, storeLocation: $1)
        }, onUpdate: onUpdate)
    }

    /// Internal seam: supply a collector rooted only in a disposable home.
    init(
        settings: MonitorSettings,
        storeLocation: StoreLocation,
        collectorFactory: @escaping @Sendable (MonitorSettings, StoreLocation) -> Collector,
        onUpdate: @escaping @Sendable (Update) -> Void
    ) {
        self.settings = settings
        self.storeLocation = storeLocation
        self.collectorFactory = collectorFactory
        self.onUpdate = onUpdate
    }

    deinit {
        // Only reached after `stop()` in normal use; the stream holds an
        // unretained pointer to `self`.
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        timer?.cancel()
    }

    public func start() {
        queue.async { [self] in
            guard !started else { return }
            started = true
            collector = collectorFactory(settings, storeLocation)
            collector?.setNativeFeedEnabled(nativeFeedEnabled)
            scheduleTimer()
            enqueuePass()
        }
    }

    public func stop() {
        queue.sync { [self] in
            stopStream()
            timer?.cancel()
            timer = nil
            started = false
            completeScans(.cancelled)
        }
    }

    /// Completion runs on the collector queue after a pass accepted after this
    /// request publishes its update, even if it found no new data. An in-flight
    /// pass cannot satisfy a request waiting behind it on the serial queue.
    public func requestScan(completion: @escaping @Sendable (ScanCompletion) -> Void = { _ in }) {
        queue.async { [self] in
            guard started else {
                completion(.notRunning)
                return
            }
            scanCompletions.append(completion)
            enqueuePass()
        }
    }

    public func update(settings newSettings: MonitorSettings) {
        queue.async { [self] in
            let intervalChanged = newSettings.pollIntervalSeconds != settings.pollIntervalSeconds
            settings = newSettings
            collector?.update(settings: newSettings)
            if intervalChanged { scheduleTimer() }
            enqueuePass()
        }
    }

    /// Uses (or ignores) the optional native observer feed from the next
    /// pass on; a pass follows at once. Never installs, starts or contacts
    /// the observer.
    public func setNativeFeedEnabled(_ enabled: Bool) {
        queue.async { [self] in
            guard enabled != nativeFeedEnabled else { return }
            nativeFeedEnabled = enabled
            collector?.setNativeFeedEnabled(enabled)
            enqueuePass()
        }
    }

    /// Builds a Tokens-tab snapshot for `period` on the collector queue
    /// (serialized with passes, so it never observes a half-applied commit).
    /// `nil` when the service is not running. Callers discard responses that
    /// no longer match their latest request. `pricing` is the one fallback
    /// snapshot used for this response (`TokenUsageSnapshot.pricingRevision`
    /// echoes it).
    public func requestTokenUsage(
        period: TokenPeriod,
        pricing: ModelPricingSnapshot = .bundled,
        completion: @escaping @Sendable (TokenUsageSnapshot?) -> Void
    ) {
        queue.async { [self] in
            guard started, let collector else {
                completion(nil)
                return
            }
            completion(collector.tokenUsage(period: period, now: Date(), pricing: pricing))
        }
    }

    /// Builds the shared `AccountingFrame` on the collector queue (serialized
    /// with passes, so every projection comes from one consistent read).
    /// `periods` are always built (`.day` is implied); `selected` is the
    /// Tokens-tab period, `nil` when that tab is hidden. `nil` result: the
    /// service is not running or stored aggregates could not be read.
    /// `calendar` fixes the local day/month bounds and time zone of every
    /// projection; `pricing` is echoed as `AccountingFrame.pricingRevision`.
    public func requestAccountingFrame(
        periods: Set<TokenPeriod>,
        selected: TokenPeriod?,
        calendar: Calendar = .autoupdatingCurrent,
        pricing: ModelPricingSnapshot = .bundled,
        completion: @escaping @Sendable (AccountingFrame?) -> Void
    ) {
        queue.async { [self] in
            guard started, let collector else {
                completion(nil)
                return
            }
            completion(collector.accountingFrame(
                periods: periods, selected: selected, now: Date(), calendar: calendar, pricing: pricing
            ))
        }
    }

    /// Deletes stored aggregates/cursors and transient details, then re-scans.
    public func resetHistory() {
        queue.async { [self] in
            collector?.resetHistory()
            enqueuePass()
        }
    }

    // MARK: - Queue-confined

    private func enqueuePass(after delay: TimeInterval = 0) {
        guard started, !passQueued else { return }
        passQueued = true
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            passQueued = false
            runPass()
        }
    }

    private func runPass() {
        guard started, let collector else { return }
        let result = collector.runPass()
        refreshWatcher(collector: collector)
        onUpdate(Update(snapshot: result.snapshot, watchMode: watchMode))
        completeScans(.completed(scannedAt: result.snapshot.generatedAt))
        if result.moreWorkPending {
            // Yield briefly between bounded backfill slices.
            enqueuePass(after: 0.05)
        }
    }

    private func completeScans(_ result: ScanCompletion) {
        let completions = scanCompletions
        scanCompletions.removeAll()
        for completion in completions { completion(result) }
    }

    private func scheduleTimer() {
        timer?.cancel()
        let interval = DispatchTimeInterval.seconds(settings.pollIntervalSeconds)
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(1))
        source.setEventHandler { [weak self] in self?.enqueuePass() }
        source.resume()
        timer = source
    }

    fileprivate func handleFileSystemEvent() {
        // Called on `queue` (the stream is scheduled on it). Event paths are
        // ignored: an event is only a signal to run a normal guarded pass.
        enqueuePass()
    }

    private func refreshWatcher(collector: Collector) {
        let paths = collector.watchPaths()
        guard paths != watchedPaths || stream == nil else { return }
        stopStream()
        watchedPaths = paths
        guard !paths.isEmpty else {
            watchMode = .pollingOnly
            return
        }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<CollectorService>.fromOpaque(info).takeUnretainedValue().handleFileSystemEvent()
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.5,
            flags
        ) else {
            watchMode = .pollingOnly
            return
        }
        FSEventStreamSetDispatchQueue(created, queue)
        if FSEventStreamStart(created) {
            stream = created
            watchMode = .fileEvents(roots: paths.count)
        } else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            watchMode = .pollingOnly
        }
    }

    private func stopStream() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}
