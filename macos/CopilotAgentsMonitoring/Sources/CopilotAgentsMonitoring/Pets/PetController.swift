import AppKit
import CAMCore
import Foundation
import UniformTypeIdentifiers

/// Main-actor state for the optional pet: the local library, the decoded
/// sheet of the selected pet, and the one explicit import flow.
///
/// - Network: only `lookUp()` (one manifest GET) and `approveDownload()`
///   (one archive GET), each after an explicit button press. Nothing is
///   requested at startup, on a timer, or when the popover opens.
/// - Every import is fully validated before the library is touched; the
///   user confirms local use (license unknown) before anything is stored.
/// - Each validation/lookup/download runs under an operation number and a
///   UI timeout. Cancel, timeout or a newer import bumps the number, so a
///   late completion publishes nothing. Publishing itself (milliseconds,
///   atomic) cannot be cancelled and blocks a new import until done.
/// - Local batches retain only selected URLs and progress between files.
///   Cancel or timeout stops the remaining files, keeping atomic additions
///   already saved. A cancelled worker must unwind before a new import.
/// - Pet failures never affect the collector.
@MainActor
final class PetController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case enteringURL
        case working(String)
        case reviewLocal(ValidatedPetPackage)
        case reviewLocalBatch([URL])
        case reviewPetdex(PetdexListing)
        case failed(String)
        case added(String)
        case batchFinished(String, failures: [String])
    }

    static let validationTimeout: TimeInterval = 30
    static let maxLocalSelection = PetLibraryStore.maxPets
    static let lookUpTimeout: TimeInterval = PetdexClient.manifestTimeout + 15
    static let downloadTimeout: TimeInterval = PetdexClient.archiveTimeout + validationTimeout + 10

    @Published private(set) var library: PetLibrarySnapshot = .empty
    @Published private(set) var libraryLoaded = false
    /// Decoded sheet of the selected pet, kept only while a surface wants
    /// it: the header ("Show pet in the header") or the floating pet.
    @Published private(set) var sheet: PetSpriteSheet?
    /// The floating desktop pet wants the selected sheet (set only by
    /// `FloatingPetCoordinator`); independent of the header's `showsPet`.
    @Published private(set) var floatingSheetDemand = false
    @Published private(set) var sheetError: String?
    @Published private(set) var libraryError: String?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var isPublishing = false
    /// A cancelled detached worker must unwind before another can start.
    @Published private var hasActiveWorker = false
    /// The menu-bar popover is open (animation runs only then).
    @Published private(set) var popoverVisible = false
    @Published var urlText = ""
    /// Offline validation message for `urlText` (nothing was requested).
    @Published private(set) var urlError: String?
    /// Explicit acknowledgement for the pending review (reset per review).
    @Published var acknowledgesUnknownLicense = false

    private let store: PetLibraryStore
    private let client: PetdexClient
    private var operation: UInt64 = 0
    private var resultTask: Task<Void, Never>?
    private var cancelWorker: (() -> Void)?
    private var timeoutTask: Task<Void, Never>?
    private var sheetRequest: UInt64 = 0
    private var loadedSheetID: String?
    private var librarySequence: UInt64 = 0
    /// Only URLs and bounded progress text; never a collection of sheets.
    private struct LocalBatch {
        let urls: [URL]
        let confirmedAt: Date
        var nextIndex = 0
        var added = 0
        var failures: [String] = []
    }
    private var localBatch: LocalBatch?

    init(store: PetLibraryStore = PetLibraryStore(), client: PetdexClient = PetdexClient()) {
        self.store = store
        self.client = client
        // Offline: reads the local list only.
        Task { [weak self] in
            guard let snapshot = await self?.store.load() else { return }
            self?.libraryLoaded = true
            self?.applyLibrary(snapshot)
        }
    }

    var canStartImport: Bool {
        guard !isPublishing, !hasActiveWorker, libraryLoaded, !library.isFull else { return false }
        if case .working = phase { return false }
        return true
    }

    var isBusy: Bool {
        if case .working = phase { return true }
        return isPublishing || hasActiveWorker
    }

    /// Sheet for the header (nil when hidden or none selected).
    var displaySheet: PetSpriteSheet? { library.showsPet ? sheet : nil }

    /// Same shared sheet for the floating pet (nil without its demand).
    var floatingSheet: PetSpriteSheet? { floatingSheetDemand ? sheet : nil }

    /// Adds or drops the floating pet's demand for the selected sheet. No
    /// network; at most one local sheet read, superseded reads are ignored.
    func setFloatingSheetDemand(_ demanded: Bool) {
        guard floatingSheetDemand != demanded else { return }
        floatingSheetDemand = demanded
        reloadSheetIfNeeded()
    }

    /// A review or error is waiting on the Pets page.
    var needsAttention: Bool {
        switch phase {
        case .reviewLocal, .reviewLocalBatch, .reviewPetdex, .failed, .batchFinished: return true
        default: return false
        }
    }

    func setPopoverVisible(_ visible: Bool) {
        guard popoverVisible != visible else { return }
        popoverVisible = visible
    }

    // MARK: - Import: local ZIP

    func chooseZipFile() {
        guard canStartImport else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.allowedContentTypes = [.zip]
        // Shown at once by AppKit: built in the interface language. Every
        // import status, summary and error below is kept in English and
        // translated for display (`LD` on the Pets page), so a finished
        // report follows later language switches in both directions.
        panel.message = L("Choose up to {0} pet ZIPs containing pet.json and a PNG or WebP spritesheet. Each is checked before it is added.", Self.maxLocalSelection)
        panel.prompt = L("Check")
        NSApp.activate(ignoringOtherApps: true)
        let response = panel.runModal()
        guard response == .OK, canStartImport else { return }
        checkLocalZipFiles(panel.urls)
    }

    /// Shared local selection entry, also usable without presenting a panel.
    /// Both single and batch paths keep the same guards and explicit review.
    func checkLocalZipFiles(_ urls: [URL]) {
        guard canStartImport, !urls.isEmpty else { return }
        cancelOperation()
        acknowledgesUnknownLicense = false
        guard urls.count <= Self.maxLocalSelection, urls.allSatisfy(\.isFileURL) else {
            phase = .failed("Choose at most \(Self.maxLocalSelection) local ZIP files at a time. Nothing was added.")
            return
        }
        if urls.count > 1 {
            // Preserve panel order. No file is read until the batch is approved.
            phase = .reviewLocalBatch(urls)
            return
        }
        let url = urls[0]
        run(status: "Checking the ZIP file…", timeout: Self.validationTimeout, work: {
            try Self.validateLocalArchive(url)
        }, completion: { [weak self] package in
            self?.acknowledgesUnknownLicense = false
            self?.phase = .reviewLocal(package)
        })
    }

    func confirmLocal() {
        guard case .reviewLocal(let package) = phase, acknowledgesUnknownLicense, !isPublishing else { return }
        publish(package, source: .localArchive, confirmedAt: Date())
    }

    func confirmLocalBatch() {
        guard case .reviewLocalBatch(let urls) = phase, acknowledgesUnknownLicense, canStartImport else { return }
        // Each file registers at most two display lines (status, failure);
        // the registry keeps the newest `presentationCapacity`, so the whole
        // current report stays localizable.
        assert(2 * Self.maxLocalSelection <= Localization.presentationCapacity)
        localBatch = LocalBatch(urls: urls, confirmedAt: Date())
        addNextLocalZip()
    }

    private func addNextLocalZip() {
        guard let batch = localBatch else { return }
        guard batch.nextIndex < batch.urls.count else {
            finishLocalBatch()
            return
        }
        if library.isFull {
            for index in batch.nextIndex..<batch.urls.count {
                localBatch?.failures.append(Self.failureLine(
                    ordinal: index + 1, url: batch.urls[index], reason: PetLibraryError.limitReached.message
                ))
            }
            localBatch?.nextIndex = batch.urls.count
            finishLocalBatch()
            return
        }
        let url = batch.urls[batch.nextIndex]
        let ordinal = batch.nextIndex + 1
        run(
            status: Self.checkingStatus(ordinal: ordinal, of: batch.urls.count, url: url),
            timeout: Self.validationTimeout,
            work: { try Self.validateLocalArchive(url) },
            failure: { [weak self] error in
                guard let self, self.localBatch != nil else { return }
                self.localBatch?.failures.append(Self.failureLine(ordinal: ordinal, url: url, reason: Self.message(for: error)))
                self.localBatch?.nextIndex += 1
                self.addNextLocalZip()
            },
            timedOut: { [weak self] in
                guard let self, self.localBatch != nil else { return }
                self.localBatch?.failures.append(Self.failureLine(
                    ordinal: ordinal, url: url,
                    reason: "Checking timed out after \(Int(Self.validationTimeout)) seconds."
                ))
                self.localBatch?.nextIndex += 1
                self.finishLocalBatch(stopped: "Import stopped after a timeout.")
            },
            completion: { [weak self] package in
                guard let self, let current = self.localBatch else { return }
                self.publish(
                    package, source: .localArchive, confirmedAt: current.confirmedAt,
                    select: current.added == 0,
                    completion: { [weak self] result in
                        guard let self, self.localBatch != nil else { return }
                        switch result {
                        case .success: self.localBatch?.added += 1
                        case .failure(let error):
                            self.localBatch?.failures.append(
                                Self.failureLine(ordinal: ordinal, url: url, reason: Self.message(for: error))
                            )
                        }
                        self.localBatch?.nextIndex += 1
                        self.addNextLocalZip()
                    }
                )
            }
        )
    }

    private func finishLocalBatch(stopped: String? = nil) {
        guard let batch = localBatch else { return }
        localBatch = nil
        acknowledgesUnknownLicense = false
        let remaining = batch.urls.count - batch.nextIndex
        // Kept in English like every import message; the Pets page shows it
        // through `LD`, so it follows later language switches.
        var summary = "Added \(batch.added) of \(batch.urls.count) pets."
        summary += batch.added > 0 ? " The first added pet was selected; saved additions are kept." : " No pets were added; your previous selection is unchanged."
        if let stopped { summary += " \(stopped)" }
        if remaining > 0 { summary += " \(remaining) ZIPs were not imported." }
        phase = .batchFinished(summary, failures: batch.failures)
    }

    /// One batch failure as stored in the report: English
    /// "N. <file label>: <reason>" (unchanged format). Its presentation is
    /// registered with the parts kept separately, so in another interface
    /// language the file name is shown verbatim (never parsed back out of
    /// the line or translated), only the generated "ZIP file" fallback and
    /// the fixed reason are translated, and an already finished report
    /// follows later language switches.
    static func failureLine(ordinal: Int, url: URL, reason: String) -> String {
        let name = localFileName(url)
        let fallback = generatedFileLabel
        let line = "\(ordinal). \(name ?? fallback): \(reason)"
        Localization.registerPresentation(of: line) {
            "\(ordinal). \(name ?? L(fallback)): \(LD(reason))"
        }
        return line
    }

    /// "Checking ZIP i of n: <file label>…" in English, registered like
    /// `failureLine` (verbatim name, translated fallback and wording).
    static func checkingStatus(ordinal: Int, of count: Int, url: URL) -> String {
        let name = localFileName(url)
        let fallback = generatedFileLabel
        let status = "Checking ZIP \(ordinal) of \(count): \(name ?? fallback)…"
        Localization.registerPresentation(of: status) {
            L("Checking ZIP {0} of {1}: {2}…", ordinal, count, name ?? L(fallback))
        }
        return status
    }

    /// The label used when a file name has nothing visible.
    static let generatedFileLabel = "ZIP file"

    /// `localFileLabel` for display: the file name verbatim, or the
    /// generated fallback in the interface language.
    static func localFileDisplayLabel(_ url: URL) -> String {
        localFileName(url) ?? L(generatedFileLabel)
    }

    /// Filenames are transient, display-safe and byte-bounded; no paths
    /// enter the report or the library. The ordinal disambiguates duplicates.
    static func localFileLabel(_ url: URL) -> String {
        localFileName(url) ?? generatedFileLabel
    }

    /// The display-safe file name, or nil when it has nothing visible.
    static func localFileName(_ url: URL) -> String? {
        let cleaned = TextSanitizer.singleLine(url.lastPathComponent)
        let label = TextSanitizer.truncate(cleaned, maxBytes: 160).text
        let hasVisibleContent = label.unicodeScalars.contains { scalar in
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return false }
            switch scalar.properties.generalCategory {
            case .control, .format: return false
            default: break
            }
            switch scalar.value {
            case 0x034F, 0x115F...0x1160, 0x17B4...0x17B5,
                 0x180B...0x180D, 0x180F, 0x2800, 0x3164,
                 0xFE00...0xFE0F, 0xFFA0, 0xE0100...0xE01EF:
                return false
            default:
                return true
            }
        }
        return hasVisibleContent ? label : nil
    }

    nonisolated private static func validateLocalArchive(_ url: URL) throws -> ValidatedPetPackage {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try autoreleasepool {
            try Task.checkCancellation()
            let data = try PetPackageValidator.readArchiveFile(at: url)
            try Task.checkCancellation()
            let package = try PetPackageValidator.validate(zipData: data)
            try Task.checkCancellation()
            return package
        }
    }

    // MARK: - Import: Petdex page URL

    func beginURLEntry() {
        guard canStartImport else { return }
        cancelOperation()
        urlError = nil
        phase = .enteringURL
    }

    /// Offline parse, then one manifest request.
    func lookUp() {
        guard canStartImport else { return }
        guard let slug = PetdexURLPolicy.slug(fromPageURL: urlText) else {
            urlError = PetdexError.invalidPageURL.message
            return
        }
        urlError = nil
        let client = client
        run(status: "Looking up “\(slug)” in the Petdex manifest…", timeout: Self.lookUpTimeout, work: {
            try await client.lookUp(slug: slug)
        }, completion: { [weak self] listing in
            self?.acknowledgesUnknownLicense = false
            self?.phase = .reviewPetdex(listing)
        })
    }

    /// After explicit approval: one archive request, the same validator,
    /// then publish (the approval is the local-use confirmation).
    func approveDownload() {
        guard case .reviewPetdex(let listing) = phase, acknowledgesUnknownLicense, canStartImport else { return }
        let approvedAt = Date()
        let client = client
        run(status: "Downloading “\(listing.displayName)” from Petdex…", timeout: Self.downloadTimeout, work: {
            let data = try await client.downloadArchive(listing)
            try Task.checkCancellation()
            let package = try PetPackageValidator.validate(zipData: data, declaredVersion: listing.declaredVersion)
            return PetdexDownload(package: package, attribution: PetdexAttribution(listing: listing, downloadedAt: Date()))
        }, completion: { [weak self] download in
            self?.publish(download.package, source: .fromPetdex(download.attribution), confirmedAt: approvedAt)
        })
    }

    /// Cancel / Done. Ignored while publishing.
    func dismissImport() {
        guard !isPublishing else { return }
        cancelOperation()
        if localBatch != nil {
            finishLocalBatch(stopped: "Import cancelled.")
            return
        }
        phase = .idle
        acknowledgesUnknownLicense = false
    }

    // MARK: - Library

    func select(_ id: String?) {
        mutateLibrary { store in try await store.select(id) }
    }

    func setShowsPet(_ value: Bool) {
        mutateLibrary { store in try await store.setShowsPet(value) }
    }

    func remove(_ id: String) {
        mutateLibrary { store in try await store.remove(id) }
    }

    func shutdown() {
        cancelOperation()
        localBatch = nil
        sheetRequest &+= 1
        floatingSheetDemand = false
        popoverVisible = false
    }

    // MARK: - Internals

    private func mutateLibrary(_ change: @escaping @Sendable (PetLibraryStore) async throws -> PetLibrarySnapshot) {
        guard !isBusy else { return }
        librarySequence &+= 1
        let sequence = librarySequence
        let store = store
        Task { [weak self] in
            let result: Result<PetLibrarySnapshot, Error>
            do {
                result = .success(try await change(store))
            } catch {
                result = .failure(error)
            }
            // The store's current state is the truth; an older completion
            // only re-applies it.
            let current = await store.snapshot
            guard let self else { return }
            self.applyLibrary(current)
            guard sequence == self.librarySequence else { return }
            switch result {
            case .success: self.libraryError = nil
            case .failure(let error): self.libraryError = Self.message(for: error)
            }
        }
    }

    private func applyLibrary(_ snapshot: PetLibrarySnapshot) {
        library = snapshot
        reloadSheetIfNeeded()
    }

    private func reloadSheetIfNeeded() {
        guard library.showsPet || floatingSheetDemand, let id = library.selectedID else {
            sheetRequest &+= 1
            sheet = nil
            sheetError = nil
            loadedSheetID = nil
            return
        }
        guard id != loadedSheetID else { return }
        sheetRequest &+= 1
        let request = sheetRequest
        loadedSheetID = id
        sheet = nil
        sheetError = nil
        let store = store
        Task { [weak self] in
            let result: Result<PetSpriteSheet, Error>
            do {
                result = .success(try await store.spriteSheet(for: id))
            } catch {
                result = .failure(error)
            }
            guard let self, request == self.sheetRequest else { return }
            switch result {
            case .success(let sheet): self.sheet = sheet
            case .failure(let error): self.sheetError = Self.message(for: error)
            }
        }
    }

    private func publish(
        _ package: ValidatedPetPackage, source: PetSourceRecord, confirmedAt: Date,
        select: Bool = true, completion: ((Result<PetRecord, Error>) -> Void)? = nil
    ) {
        cancelOperation()
        let op = operation
        isPublishing = true
        phase = .working("Adding “\(package.displayName)”…")
        let store = store
        resultTask = Task { [weak self] in
            let result: Result<PetRecord, Error>
            do {
                result = .success(try await store.publish(package, source: source, usageConfirmedAt: confirmedAt, select: select))
            } catch {
                result = .failure(error)
            }
            let current = await store.snapshot
            guard let self else { return }
            self.isPublishing = false
            self.applyLibrary(current)
            guard op == self.operation else { return }
            if let completion {
                completion(result)
                return
            }
            self.acknowledgesUnknownLicense = false
            switch result {
            case .success(let record): self.phase = .added(record.displayName)
            case .failure(let error): self.phase = .failed(Self.message(for: error))
            }
        }
    }

    /// Runs `work` off the main actor under the current operation number
    /// and a UI timeout; only the still-current completion is applied.
    private func run<T: Sendable>(
        status: String, timeout: TimeInterval,
        work: @escaping @Sendable () async throws -> T,
        failure: ((Error) -> Void)? = nil,
        timedOut: (() -> Void)? = nil,
        completion: @escaping (T) -> Void
    ) {
        guard !hasActiveWorker else { return }
        cancelOperation()
        let op = operation
        hasActiveWorker = true
        phase = .working(status)
        let worker = Task.detached(priority: .userInitiated) { try await work() }
        cancelWorker = { worker.cancel() }
        resultTask = Task { [weak self] in
            let result: Result<T, Error>
            do {
                result = .success(try await worker.value)
            } catch {
                result = .failure(error)
            }
            guard let self else { return }
            self.hasActiveWorker = false
            guard op == self.operation else { return }
            self.timeoutTask?.cancel()
            self.timeoutTask = nil
            self.cancelWorker = nil
            switch result {
            case .success(let value): completion(value)
            case .failure(let error):
                if let failure { failure(error) }
                else { self.phase = .failed(Self.message(for: error)) }
            }
        }
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let self, op == self.operation else { return }
            self.cancelOperation()
            if let timedOut { timedOut() }
            else { self.phase = .failed("Timed out after \(Int(timeout)) seconds. Nothing was added.") }
        }
    }

    /// Invalidates the running operation (its completion is ignored).
    private func cancelOperation() {
        operation &+= 1
        cancelWorker?()
        cancelWorker = nil
        resultTask?.cancel()
        resultTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
    }

    private struct PetdexDownload: Sendable {
        let package: ValidatedPetPackage
        let attribution: PetdexAttribution
    }

    static func message(for error: Error) -> String {
        switch error {
        case let error as PetPackageError: return error.message
        case let error as PetArchiveError: return error.message
        case let error as PetdexError: return error.message
        case let error as PetLibraryError: return error.message
        case is CancellationError: return PetdexError.cancelled.message
        default: return "The pet could not be loaded."
        }
    }
}
