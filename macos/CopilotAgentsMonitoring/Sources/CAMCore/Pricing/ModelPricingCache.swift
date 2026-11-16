import Darwin
import Foundation

/// Versioned, normalized on-disk copy of the last successfully fetched
/// models.dev rates: `model-pricing.json` next to the history store
/// (`~/Library/Application Support/CopilotAgentsMonitoring/`, directory
/// `0700`, file `0600`).
///
/// - Contents: format/parser versions, source name, endpoint, license
///   notice, currency (USD) and unit (per 1M tokens), the download time,
///   filtering counts, and per accepted (namespace, normalized model ID) the
///   rates plus the catalog's model-metadata date (labelled separately; not
///   a price date). No usage, session, path or account data.
/// - Load: offline only (no HTTP), bounded (`maxFileBytes`), no symlinks,
///   fully validated (versions, endpoint, units, IDs, rates, counts,
///   duplicates, date); anything unexpected is ignored as a whole (bundled
///   rates are used), never partially applied. The file is not deleted.
/// - Save: written to a new `0600` temporary file in the same directory,
///   `fsync`ed, then `rename`d over the old file, so a failure or crash
///   leaves the previous cache intact.
/// - Independent of history: **Reset history** never deletes it.
struct ModelPricingCache: Sendable {
    static let fileName = "model-pricing.json"
    static let format = "agentic-watcher.model-pricing"
    static let formatVersion = 1
    static let currency = "USD"
    static let unit = "per-1M-tokens"
    static let maxFileBytes = 4 << 20
    static let maxModels = ModelsDevCatalog.namespaces.count * ModelsDevCatalog.maxModelsPerProvider
    /// Earliest plausible download time (2024-01-01T00:00:00Z).
    static let earliestFetch = Date(timeIntervalSince1970: 1_704_067_200)

    enum Loaded {
        case missing
        case invalid
        case snapshot(ModelPricingSnapshot)
    }

    enum SaveError: Error {
        case encodingFailed
        case tooLarge
        case writeFailed(Int32)
    }

    let directory: URL

    var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

    init(directory: URL) {
        self.directory = directory
    }

    /// `nil` for `.inMemory` (nothing persisted) or when Application Support
    /// cannot be resolved.
    init?(location: StoreLocation) {
        switch location {
        case .inMemory:
            return nil
        case .directory(let url):
            directory = url
        case .applicationSupport:
            guard let base = try? FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
            ) else { return nil }
            directory = base.appendingPathComponent(AggregateStore.directoryName, isDirectory: true)
        }
    }

    // MARK: - File format

    private struct File: Codable {
        var format: String
        var version: Int
        var parserVersion: Int
        var source: String
        var endpoint: String
        var license: String
        var currency: String
        var unit: String
        var fetchedAt: Date
        var coverage: ModelsDevCatalog.Coverage
        var models: [Model]
    }

    private struct Model: Codable {
        var provider: String
        var model: String
        var input: Double
        var output: Double
        var cacheRead: Double?
        var cacheWrite: Double?
        /// Catalog `last_updated` (model metadata, not a price date).
        var metadataUpdated: String?
    }

    // MARK: - Load (offline)

    func load(now: Date) -> Loaded {
        var directoryInfo = stat()
        guard lstat(directory.path, &directoryInfo) == 0 else { return errno == ENOENT ? .missing : .invalid }
        guard (directoryInfo.st_mode & S_IFMT) == S_IFDIR else { return .invalid }
        let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return errno == ENOENT ? .missing : .invalid }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= Int64(Self.maxFileBytes) else { return .invalid }
        var data = Data()
        let chunk = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        while data.count <= Self.maxFileBytes {
            let count = read(fd, &buffer, chunk)
            if count < 0 {
                if errno == EINTR { continue }
                return .invalid
            }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        guard data.count <= Self.maxFileBytes else { return .invalid }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(File.self, from: data),
              let snapshot = Self.validated(file, now: now) else { return .invalid }
        return .snapshot(snapshot)
    }

    /// Snapshot (revision 0; the service assigns the real one) when every
    /// field passes the same rules as a fresh download.
    private static func validated(_ file: File, now: Date) -> ModelPricingSnapshot? {
        guard file.format == format, file.version == formatVersion,
              file.parserVersion == ModelsDevCatalog.parserVersion,
              file.source == ModelsDevCatalog.sourceName,
              file.endpoint == ModelsDevCatalog.endpoint.absoluteString,
              file.currency == currency, file.unit == unit,
              file.fetchedAt >= earliestFetch, file.fetchedAt <= now.addingTimeInterval(86_400),
              (1...maxModels).contains(file.models.count) else { return nil }
        let coverage = file.coverage
        let counts = [coverage.usable, coverage.noCost, coverage.contextTiers, coverage.conditionalRates,
                      coverage.invalid, coverage.ambiguous, coverage.cacheWriteWithheld, coverage.alternateModesIgnored]
        guard counts.allSatisfy({ $0 >= 0 }), coverage.usable == file.models.count else { return nil }
        var entries: [String: ModelPricingSnapshot.Entry] = [:]
        for model in file.models {
            guard ModelsDevCatalog.namespaces.contains(model.provider),
                  ModelsDevCatalog.isValidIdentifier(model.model),
                  ModelsDevCatalog.normalize(model.model) == model.model,
                  ModelsDevCatalog.isValidRate(model.input), ModelsDevCatalog.isValidRate(model.output),
                  model.cacheRead.map(ModelsDevCatalog.isValidRate) ?? true,
                  model.cacheWrite.map(ModelsDevCatalog.isValidRate) ?? true,
                  model.cacheWrite == nil || !ModelsDevCatalog.ttlAmbiguousCacheWrite.contains(model.provider),
                  model.metadataUpdated.map({ ModelsDevCatalog.metadataDate($0) == $0 }) ?? true else { return nil }
            let key = ModelsDevCatalog.key(namespace: model.provider, model: model.model)
            guard entries[key] == nil else { return nil }
            entries[key] = ModelPricingSnapshot.Entry(
                price: ModelPrice(input: model.input, output: model.output,
                                  cacheRead: model.cacheRead, cacheWrite: model.cacheWrite),
                metadataUpdated: model.metadataUpdated
            )
        }
        return ModelPricingSnapshot(
            revision: 0, source: .modelsDev, fetchedAt: file.fetchedAt, coverage: coverage, entries: entries
        )
    }

    // MARK: - Save (atomic)

    func save(_ snapshot: ModelPricingSnapshot) throws {
        guard snapshot.source == .modelsDev, let fetchedAt = snapshot.fetchedAt,
              let coverage = snapshot.coverage else { throw SaveError.encodingFailed }
        let models: [Model] = snapshot.entries.sorted { $0.key < $1.key }.compactMap { key, entry in
            guard let slash = key.firstIndex(of: "/") else { return nil }
            return Model(
                provider: String(key[..<slash]), model: String(key[key.index(after: slash)...]),
                input: entry.price.input, output: entry.price.output,
                cacheRead: entry.price.cacheRead, cacheWrite: entry.price.cacheWrite,
                metadataUpdated: entry.metadataUpdated
            )
        }
        let file = File(
            format: Self.format, version: Self.formatVersion, parserVersion: ModelsDevCatalog.parserVersion,
            source: ModelsDevCatalog.sourceName, endpoint: ModelsDevCatalog.endpoint.absoluteString,
            license: ModelsDevCatalog.attribution + " " + ModelsDevCatalog.licenseURL,
            currency: Self.currency, unit: Self.unit, fetchedAt: fetchedAt, coverage: coverage, models: models
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(file) else { throw SaveError.encodingFailed }
        guard data.count <= Self.maxFileBytes else { throw SaveError.tooLarge }

        try AggregateStore.prepareDirectory(directory)
        let temporary = directory.appendingPathComponent(".\(Self.fileName).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SaveError.writeFailed(errno) }
        var failure: Int32?
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                offset += written
            }
        }
        if failure == nil, fsync(fd) != 0 { failure = errno }
        if close(fd) != 0, failure == nil { failure = errno }
        if failure == nil, rename(temporary.path, fileURL.path) != 0 { failure = errno }
        if let failure {
            unlink(temporary.path)
            throw SaveError.writeFailed(failure)
        }
    }
}
