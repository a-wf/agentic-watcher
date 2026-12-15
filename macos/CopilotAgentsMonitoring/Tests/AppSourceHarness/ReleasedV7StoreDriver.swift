import Foundation

/// Compiled beside unmodified released CAMCore sources, not linked to the
/// current test runner. No AppModel, service startup or current-user roots.
@main
enum ReleasedV7StoreDriver {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 4, let seconds = TimeInterval(args[3]), seconds.isFinite else {
            throw DriverError.badArguments
        }
        // The parent passed SyntheticHome's POSIX-canonical path. Foundation
        // standardization can turn /private/var back into symlinked /var,
        // which SQLite NOFOLLOW rightly refuses.
        let root = URL(fileURLWithPath: args[2], isDirectory: true)
        let prefix = "CAMCoreTests-"
        let name = root.lastPathComponent
        guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
              root.deletingLastPathComponent().resolvingSymlinksInPath()
                == FileManager.default.temporaryDirectory.resolvingSymlinksInPath() else {
            throw DriverError.badArguments
        }
        let location = StoreLocation.directory(root.appendingPathComponent("aggregate-store", isDirectory: true))
        let now = Date(timeIntervalSince1970: seconds)
        guard AggregateStore.schemaVersion == "7" else { throw DriverError.notReleasedV7 }
        if args[1] == "scan" {
            // Report the underlying SQLite error instead of testing a
            // silently substituted in-memory store.
            _ = try AggregateStore(location: location)
            let collector = Collector(roots: SourceRoots(homeDirectory: root.path), settings: .default, storeLocation: location)
            var result = collector.runPass(now: now)
            for _ in 0..<8 where result.moreWorkPending { result = collector.runPass(now: now) }
            guard result.snapshot.store == .persistent, !result.moreWorkPending else {
                throw DriverError.incompleteScan(store: result.snapshot.store, pending: result.moreWorkPending)
            }
            return
        }

        let store = try AggregateStore(location: location)
        switch args[1] {
        case "open":
            _ = try store.invocations()
        case "prune":
            try store.prune(retentionDays: 30, now: now)
        case "reset":
            try store.resetAll()
        default: throw DriverError.badArguments
        }
    }

    private enum DriverError: Error {
        case badArguments, notReleasedV7
        case incompleteScan(store: StoreStatus, pending: Bool)
    }
}
