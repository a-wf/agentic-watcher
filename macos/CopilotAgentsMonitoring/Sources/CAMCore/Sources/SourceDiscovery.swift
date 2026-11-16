import Foundation

/// One accepted source file, identified relative to its root.
struct DiscoveredFile: Sendable, Equatable {
    let kind: SourceKind
    /// Session directory name for session event logs; `nil` for OTel files.
    let containerName: String?
    let fileName: String
    let stat: FileStat

    /// Stable cursor key relative to the root, e.g. `<session>/events.jsonl`.
    var relativePath: String {
        if let containerName { return containerName + "/" + fileName }
        return fileName
    }

    /// Session key for session event logs: the session directory name.
    var sessionKey: String? { kind == .sessionEvents ? containerName : nil }
}

struct DiscoveryResult: Sendable {
    let kind: SourceKind
    var rootStatus: RootStatus
    var files: [DiscoveredFile] = []
    var rejected: [SourceRejection: Int] = [:]
    var enumerationTruncated = false
    var enumerationFailed = false
    /// Session directories that currently have no `events.jsonl`.
    var directoriesWithoutEventsFile = 0
    /// Entries that are not candidates for this root (other file names).
    var ignoredEntries = 0

    init(kind: SourceKind, rootStatus: RootStatus) {
        self.kind = kind
        self.rootStatus = rootStatus
    }

    mutating func reject(_ reason: SourceRejection) {
        rejected[reason, default: 0] += 1
    }
}

/// Enumerates only the immediate children of an approved root. Never
/// recurses, never follows symlinks, never reads file contents.
enum SourceDiscovery {
    static let eventsFileName = "events.jsonl"
    static let otelPrefix = "copilot-otel-"
    static let otelSuffix = ".jsonl"

    static func discover(kind: SourceKind, root: FileDescriptor) -> DiscoveryResult {
        var result = DiscoveryResult(kind: kind, rootStatus: .available)
        let limit = kind == .sessionEvents ? MonitorSettings.maxSessionDirectories : MonitorSettings.maxOTelFiles
        // Read a few more names than the cap so ignored entries do not hide
        // candidates; the candidate cap is still enforced below.
        let listing = SecureFS.listNames(in: root, limit: limit * 2)
        result.enumerationTruncated = listing.truncated
        result.enumerationFailed = listing.failed

        for name in listing.names {
            if result.files.count >= limit {
                result.enumerationTruncated = true
                break
            }
            switch kind {
            case .sessionEvents: discoverSession(name: name, root: root, into: &result)
            case .otel: discoverOTel(name: name, root: root, into: &result)
            }
        }
        return result
    }

    static func isOTelFileName(_ name: String) -> Bool {
        name.hasPrefix(otelPrefix)
            && name.hasSuffix(otelSuffix)
            && name.utf8.count > otelPrefix.utf8.count + otelSuffix.utf8.count
    }

    private static func discoverSession(name: String, root: FileDescriptor, into result: inout DiscoveryResult) {
        // Hidden entries (leading dot) are not session directories.
        if name.hasPrefix(".") {
            result.ignoredEntries += 1
            return
        }
        let entry: FileStat
        switch SecureFS.statEntry(in: root, name: name) {
        case .failure(.notFound): return
        case .failure(let reason):
            result.reject(reason)
            return
        case .success(let info): entry = info
        }
        if entry.isSymlink {
            result.reject(.symbolicLink)
            return
        }
        guard entry.isDirectory else {
            result.ignoredEntries += 1
            return
        }
        let directory: FileDescriptor
        switch SecureFS.openDirectory(in: root, name: name) {
        case .success(let fd): directory = fd
        case .failure(.notFound): return
        case .failure(let reason):
            result.reject(reason)
            return
        }
        switch SecureFS.statEntry(in: directory, name: eventsFileName) {
        case .failure(.notFound):
            result.directoriesWithoutEventsFile += 1
        case .failure(let reason):
            result.reject(reason)
        case .success(let info):
            if let reason = SecureFS.validateRegular(info) {
                result.reject(reason)
            } else {
                result.files.append(DiscoveredFile(kind: .sessionEvents, containerName: name, fileName: eventsFileName, stat: info))
            }
        }
    }

    private static func discoverOTel(name: String, root: FileDescriptor, into result: inout DiscoveryResult) {
        guard isOTelFileName(name) else {
            result.ignoredEntries += 1
            return
        }
        switch SecureFS.statEntry(in: root, name: name) {
        case .failure(.notFound): return
        case .failure(let reason): result.reject(reason)
        case .success(let info):
            if let reason = SecureFS.validateRegular(info) {
                result.reject(reason)
            } else {
                result.files.append(DiscoveredFile(kind: .otel, containerName: nil, fileName: name, stat: info))
            }
        }
    }

    /// Re-opens a discovered file through a fresh no-follow `openat` chain and
    /// requires the same device/inode that discovery saw.
    static func openForRead(_ file: DiscoveredFile, root: FileDescriptor) -> Result<(FileDescriptor, FileStat), SourceRejection> {
        if let container = file.containerName {
            switch SecureFS.openDirectory(in: root, name: container) {
            case .failure(let reason): return .failure(reason)
            case .success(let directory):
                return SecureFS.openRegularFile(in: directory, name: file.fileName, expected: file.stat.identity)
            }
        }
        return SecureFS.openRegularFile(in: root, name: file.fileName, expected: file.stat.identity)
    }
}
