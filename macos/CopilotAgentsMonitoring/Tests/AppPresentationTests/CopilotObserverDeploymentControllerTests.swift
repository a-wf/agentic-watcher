import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import CAMCore
@testable import CopilotAgentsMonitoring

// Headless: no app launch, shared controller, system defaults or folder panel.
final class CopilotObserverDeploymentControllerTests: XCTestCase {
    @MainActor
    func testStartupPlacesOnceWithoutConnectingAndExplicitRestoreStillWorks() async throws {
        let root = try localRoot()
        let cli = root.appendingPathComponent("cli-home")
        let payload = root.appendingPathComponent("CopilotObserver")
        try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false)
        try writePayload(in: payload)
        let data = root.appendingPathComponent("watcher-data")
        let target = cli.appendingPathComponent("extensions/agentic-watcher-observer")
        let settings = cli.appendingPathComponent("settings.json")
        let initial = Data(#"{"experimental":false,"extensions":{"enabled":false}}"#.utf8)
        try initial.write(to: settings)
        let settingsInode = try inode(at: settings)
        let controller = makeController(root: root, data: data, payload: payload, cli: cli) { _ in
            XCTFail("Startup, recheck, and placement must not prompt to update settings")
            return .cancelled
        }

        XCTAssertEqual(controller.status.state, .checking)
        controller.start()
        try await finish(controller)
        let placed = controller.status
        XCTAssertEqual(placed.state, .installed)
        XCTAssertEqual(placed.homeSource, .environment)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("extension.mjs").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: data.appendingPathComponent("NativeFeed").path))
        XCTAssertEqual(controller.settingsReport?.readiness, .needsChange(experimental: true, extensions: true))
        XCTAssertEqual(try Data(contentsOf: settings), initial)
        XCTAssertEqual(try inode(at: settings), settingsInode)
        let observer = PetObserverStatus.resolve(desired: true, frame: .empty, now: Date())
        XCTAssertEqual(observer, .setupNeeded, "Placement is not feed evidence")
        let placementTitle = placed.title
        let placementDetail = placed.detail
        let separateFeed = PetActivityFrame(sessions: [], ingestionPaused: false,
                                            native: .init(directory: .available, liveSessions: 1))
        XCTAssertEqual(PetObserverStatus.resolve(desired: true, frame: separateFeed, now: Date()),
                       .connected(live: 1, logOnly: 0))
        XCTAssertEqual(controller.status.title, placementTitle)
        XCTAssertEqual(controller.status.detail, placementDetail)
        assertLocalized(placed)

        let edited = Data(#"{"experimental":true,"extensions":{"enabled":false}}"#.utf8)
        try edited.write(to: settings)
        controller.recheckSettings()
        try await finish(controller)
        XCTAssertEqual(controller.status, placed)
        XCTAssertEqual(controller.settingsReport?.readiness, .needsChange(experimental: false, extensions: true))
        XCTAssertNil(controller.settingsAction)
        XCTAssertEqual(try inode(at: settings), settingsInode)
        XCTAssertEqual(try Data(contentsOf: settings), edited)

        try FileManager.default.removeItem(at: target)
        controller.start()
        XCTAssertFalse(controller.isWorking, "start() must not schedule another automatic run")
        XCTAssertEqual(controller.status, placed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        controller.perform(.automatic)
        try await finish(controller)
        XCTAssertEqual(controller.status.state, .deletedByUser)
        controller.perform(.install)
        try await finish(controller)
        XCTAssertEqual(controller.status.state, .installed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
    }

    @MainActor
    func testAdoptionConsentAndPauseSelectionSurviveAppUpdatesWithoutTouchingUserFiles() async throws {
        let root = try localRoot()
        let cli = root.appendingPathComponent("cli-home")
        let data = root.appendingPathComponent("watcher-data")
        let payload = root.appendingPathComponent("revision-1")
        let upgrade = root.appendingPathComponent("revision-2")
        let target = cli.appendingPathComponent("extensions/agentic-watcher-observer")
        let entry = target.appendingPathComponent("extension.mjs")
        let selection = data.appendingPathComponent("CopilotObserver/selection.json")
        let staging = data.appendingPathComponent("CopilotObserver/staging")
        for folder in [cli, payload, upgrade, target.deletingLastPathComponent(), target] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        try writePayload(in: payload)
        try writePayload(in: upgrade, revision: 2, entryRevision: 3)
        let original = try Data(contentsOf: payload.appendingPathComponent("extension.mjs"))
        try original.write(to: entry)
        let extras = ["feed-writer.test.mjs", "observer-core.test.mjs"].map { target.appendingPathComponent($0) }
        for file in extras { try Data(file.lastPathComponent.utf8).write(to: file) }
        let extraInodes = try extras.map(inode(at:))
        var offers: [CopilotObserverAdoptionOffer] = []
        let controller = makeController(root: root, data: data, payload: payload, cli: cli, confirmAdoption: {
            offers.append($0)
            if offers.count == 1 { return false }
            if offers.count == 2 {
                do {
                    try FileManager.default.moveItem(at: entry, to: root.appendingPathComponent("old-entry"))
                    try original.write(to: entry)
                } catch {
                    XCTFail("Could not replace the entry in the temporary fixture: \(error)")
                    return false
                }
            }
            return true
        })
        controller.start()
        try await finish(controller)
        let announced = try XCTUnwrap(controller.status.adoptionOffer)
        XCTAssertEqual(controller.status.state, .userManaged)
        XCTAssertEqual(offers, [])
        controller.adoptCopy()
        XCTAssertFalse(controller.isWorking)
        XCTAssertEqual(offers, [announced])
        controller.adoptCopy()
        try await finish(controller)
        XCTAssertEqual(offers, [announced, announced])
        XCTAssertEqual(controller.status.state, .userManaged)
        XCTAssertEqual(controller.status.notice, .adoptionOutdated)
        XCTAssertEqual(try Data(contentsOf: entry), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])

        let refreshed = try XCTUnwrap(controller.status.adoptionOffer)
        XCTAssertNotEqual(refreshed, announced)
        controller.adoptCopy()
        try await finish(controller)
        XCTAssertEqual(offers, [announced, announced, refreshed])
        XCTAssertEqual(controller.status.notice, .adopted)
        XCTAssertTrue(controller.status.adopted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("LICENSE").path))
        let fixed = try inode(at: entry)
        let kept = try FileManager.default.contentsOfDirectory(atPath: staging.path)
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(try Data(contentsOf: staging.appendingPathComponent(try XCTUnwrap(kept.first))), original)
        controller.adoptCopy()
        XCTAssertEqual(offers.count, 3, "Already-managed copies do not prompt again")
        controller.perform(.automatic)
        try await finish(controller)
        XCTAssertEqual(controller.status.notice, .adopted, "Rechecking must not hide new-session advice")

        let previous = Localization.language
        defer { Localization.language = previous }
        Localization.language = .english
        let consent = refreshed.confirmationMessage
        for disclosure in [target.path + "/extension.mjs", "feed-writer.test.mjs", "observer-core.test.mjs",
                           "Missing files (LICENSE) are not added", "will attempt to replace extension.mjs",
                           "keep the replaced file", "does not edit Copilot settings", "requests a pause, not a confirmed stop",
                           "start a new session", "approve the extension again"] {
            XCTAssertTrue(consent.contains(disclosure), disclosure)
        }
        Localization.language = .simplifiedChinese
        let chineseConsent = refreshed.confirmationMessage
        for disclosure in [target.path + "/extension.mjs", "将尝试", "此操作不会编辑 Copilot 设置", "并不代表已停止"] {
            XCTAssertTrue(chineseConsent.contains(disclosure), disclosure)
        }
        Localization.language = .english
        XCTAssertTrue(try XCTUnwrap(controller.status.noticeText).contains("Running Copilot sessions keep what they loaded"))
        controller.perform(.setAutomaticSetup(false))
        try await finish(controller)
        XCTAssertEqual(controller.status.selection, .paused)
        let paused = try Data(contentsOf: selection)
        let nextLaunch = makeController(root: root, data: data, payload: upgrade, cli: cli)
        nextLaunch.start()
        try await finish(nextLaunch)
        XCTAssertEqual(nextLaunch.status.selection, .paused)
        XCTAssertEqual(try Data(contentsOf: selection), paused)
        let english = try XCTUnwrap(nextLaunch.status.selectionLine)
        for text in ["pause requested", "not proof that a running observer has stopped writing",
                     "does not affect standalone or user-managed copies"] {
            XCTAssertTrue(english.contains(text), text)
        }
        XCTAssertFalse(english.contains("within about 5 seconds"))
        Localization.language = .simplifiedChinese
        let chinese = try XCTUnwrap(nextLaunch.status.selectionLine)
        XCTAssertTrue(chinese.contains("已请求暂停"))
        XCTAssertTrue(chinese.contains("并不证明正在运行的观察器已停止写入"))
        XCTAssertTrue(chinese.contains("独立版或自行管理的副本不受影响"))

        nextLaunch.perform(.setAutomaticSetup(true))
        try await finish(nextLaunch)
        XCTAssertEqual(nextLaunch.status.selection, .active)
        XCTAssertEqual(nextLaunch.status.observerRevision, 2)
        XCTAssertEqual(nextLaunch.status.installedRevision, 3)
        XCTAssertNil(nextLaunch.status.notice, "An app-only upgrade does not replace the Copilot entry")
        XCTAssertEqual(try inode(at: entry), fixed)
        XCTAssertEqual(try extras.map(inode(at:)), extraInodes)
        for file in extras { XCTAssertEqual(try Data(contentsOf: file), Data(file.lastPathComponent.utf8)) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), kept)
        XCTAssertFalse(FileManager.default.fileExists(atPath: data.appendingPathComponent("NativeFeed").path))
    }

    @MainActor
    func testEnablingRequiresConsentAndQuitConfirmationAndDoesNotConnect() async throws {
        let root = try localRoot()
        let cli = root.appendingPathComponent("cli-home")
        let payload = root.appendingPathComponent("CopilotObserver")
        let data = root.appendingPathComponent("watcher-data")
        for folder in [cli, payload] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        try writePayload(in: payload)
        let target = cli.appendingPathComponent("settings.json")
        let original = Data(#"{"experimental":false,"extensions":{"enabled":false,"disabledExtensions":["keep-off"]}}"#.utf8)
        try original.write(to: target)
        let oldInode = try inode(at: target)
        var answer = CopilotObserverSettingsConfirmationAnswer.cancelled
        var requests: [CopilotObserverSettingsConfirmation] = []
        let controller = makeController(root: root, data: data, payload: payload, cli: cli) {
            requests.append($0)
            return answer
        }
        controller.start()
        try await finish(controller)
        let placement = controller.status
        XCTAssertTrue(requests.isEmpty)

        controller.enableObserverSupport()
        XCTAssertFalse(controller.isWorking)
        XCTAssertNil(controller.settingsAction)
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(try inode(at: target), oldInode)

        answer = .confirmedWithoutQuitting
        controller.enableObserverSupport()
        XCTAssertFalse(controller.isWorking)
        XCTAssertEqual(controller.settingsAction, .notConfirmed)
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(try inode(at: target), oldInode)

        answer = .confirmed
        controller.enableObserverSupport()
        XCTAssertTrue(controller.isWorking)
        controller.perform(.remove)
        controller.recheckSettings()
        controller.enableObserverSupport()
        try await finish(controller)
        XCTAssertEqual(controller.status, placement, "Placement actions cannot run during a settings write")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cli.appendingPathComponent(
            "extensions/agentic-watcher-observer/extension.mjs"
        ).path))
        XCTAssertEqual(controller.settingsAction, .outcome(.updated))
        XCTAssertEqual(controller.settingsReport?.readiness, .enabled)
        XCTAssertTrue(controller.settingsReport?.hasIndividuallyDisabledExtensions == true)
        XCTAssertEqual(try Data(contentsOf: target),
                       Data(#"{"experimental":true,"extensions":{"enabled":true,"disabledExtensions":["keep-off"]}}"#.utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: data.appendingPathComponent("NativeFeed").path))
        XCTAssertEqual(PetObserverStatus.resolve(desired: true, frame: .empty, now: Date()), .setupNeeded)

        let request = CopilotObserverSettingsConfirmation(
            settingsPath: target.path, changesExperimental: true, changesExtensions: true
        )
        XCTAssertEqual(requests, [request, request, request], "A second enable cannot prompt during the first write")
        let previous = Localization.language
        defer { Localization.language = previous }
        Localization.language = .english
        XCTAssertTrue(request.message.contains(target.path))
        XCTAssertTrue(request.message.contains("every Copilot session"))
        XCTAssertTrue(request.message.contains("Every other installed extension"))
        XCTAssertTrue(request.message.contains("quit Copilot Desktop and every Copilot CLI session"))
        XCTAssertTrue(request.message.contains("Agentic Watcher does not restart, launch or approve anything."))
        XCTAssertTrue(request.message.contains("Check the result before reopening Copilot."))
        XCTAssertTrue(controller.settingsAction?.text.contains("configured, not running") == true)
        Localization.language = .simplifiedChinese
        XCTAssertTrue(request.message.contains(target.path))
        XCTAssertTrue(request.message.contains("其他所有已安装的扩展"))
        XCTAssertTrue(request.message.contains("请在重新打开 Copilot 之前检查结果。"))
        XCTAssertTrue(controller.settingsAction?.text.contains("已配置，但尚未运行") == true)
    }

    @MainActor
    func testConfirmationCannotAuthorizeNewlyRequiredEditsToTheSameSettingsFile() async throws {
        let root = try localRoot()
        let cli = root.appendingPathComponent("cli-home")
        let payload = root.appendingPathComponent("CopilotObserver")
        for folder in [cli, payload] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        try writePayload(in: payload)
        let target = cli.appendingPathComponent("settings.json")
        let original = Data(#"{"experimental":false,"extensions":{"enabled":true}}"#.utf8)
        let concurrent = Data(#"{"experimental":false,"extensions":{"enabled":false,"disabledExtensions":["keep-off"]}}"#.utf8)
        try original.write(to: target)
        let originalInode = try inode(at: target)
        var requests: [CopilotObserverSettingsConfirmation] = []
        let controller = makeController(
            root: root, data: root.appendingPathComponent("watcher-data"), payload: payload, cli: cli
        ) { request in
            requests.append(request)
            do { try concurrent.write(to: target) }
            catch {
                XCTFail("Could not simulate a settings edit during confirmation: \(error)")
                return .cancelled
            }
            return .confirmed
        }
        controller.start()
        try await finish(controller)

        controller.enableObserverSupport()
        try await finish(controller)

        XCTAssertEqual(requests, [.init(settingsPath: target.path, changesExperimental: true, changesExtensions: false)])
        XCTAssertEqual(controller.status.homePath, cli.path)
        XCTAssertEqual(controller.settingsReport?.readiness, .needsChange(experimental: true, extensions: true))
        XCTAssertEqual(controller.settingsAction, .outcome(.refused(.changed)))
        XCTAssertEqual(try Data(contentsOf: target), concurrent)
        XCTAssertEqual(try inode(at: target), originalInode)

        let previous = Localization.language
        defer { Localization.language = previous }
        Localization.language = .english
        XCTAssertTrue(controller.settingsAction?.text.contains("Press Check Again, then confirm") == true)
        Localization.language = .simplifiedChinese
        XCTAssertTrue(controller.settingsAction?.text.contains("请按“再次检查”，然后确认") == true)
    }

    @MainActor
    func testConfirmationForOldFolderCannotWriteWhenAnotherFolderWasChosenInTheDialog() async throws {
        let root = try localRoot()
        let cli = root.appendingPathComponent("old-home")
        let chosen = root.appendingPathComponent("chosen-home")
        let payload = root.appendingPathComponent("CopilotObserver")
        for folder in [cli, chosen, payload] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        try writePayload(in: payload)
        let paths = [cli, chosen].map { $0.appendingPathComponent("settings.json") }
        let originals = [Data(#"{"experimental":false,"note":"old"}"#.utf8),
                         Data(#"{"experimental":false,"note":"chosen"}"#.utf8)]
        for (file, bytes) in zip(paths, originals) { try bytes.write(to: file) }
        let inodes = try paths.map { try inode(at: $0) }
        var chooseAnotherFolder: (@MainActor () -> Void)?
        let controller = makeController(
            root: root, data: root.appendingPathComponent("watcher-data"), payload: payload, cli: cli
        ) { request in
            XCTAssertEqual(request.settingsPath, paths[0].path)
            XCTAssertTrue(request.changesExperimental)
            XCTAssertFalse(request.changesExtensions)
            chooseAnotherFolder?()
            return .confirmed
        }
        chooseAnotherFolder = { [weak controller] in controller?.perform(.chooseHome(chosen.path)) }
        controller.start()
        try await finish(controller)

        controller.enableObserverSupport()

        XCTAssertEqual(controller.settingsAction, .folderChanged)
        try await finish(controller)
        XCTAssertEqual(controller.status.homePath, chosen.path)
        XCTAssertEqual(controller.settingsReport?.settingsPath, paths[1].path)
        XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, originals)
        XCTAssertEqual(try paths.map { try inode(at: $0) }, inodes)
    }

    @MainActor
    func testUnbundledStartupDoesNotCreateDeploymentState() async throws {
        XCTAssertNil(CopilotObserverDeploymentController.bundledPayload, "An unbundled executable must not use a checkout payload")
        let root = try localRoot()
        let cli = root.appendingPathComponent(".copilot")
        let data = root.appendingPathComponent("watcher-data")
        try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: false)
        let controller = makeController(
            root: root, data: data, payload: CopilotObserverDeploymentController.bundledPayload, cli: nil
        )
        controller.start()
        try await finish(controller)
        XCTAssertEqual(controller.status.state, .notBundled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: data.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cli.path), [])
    }

    @MainActor
    func testInvalidRecordsLeaveFilesAndKeptCopiesIntactAndNeverAdviseDeletion() async throws {
        let root = try localRoot()
        let cli = root.appendingPathComponent("cli-home")
        let data = root.appendingPathComponent("watcher-data")
        let payload = root.appendingPathComponent("CopilotObserver")
        try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false)
        try writePayload(in: payload)
        let controller = makeController(root: root, data: data, payload: payload, cli: cli)
        controller.start()
        try await finish(controller)
        XCTAssertEqual(controller.status.state, .installed)

        let store = data.appendingPathComponent("CopilotObserver")
        let state = store.appendingPathComponent("state.json")
        let staging = store.appendingPathComponent("staging")
        let kept = staging.appendingPathComponent("kept-fixture")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: false)
        let saved = kept.appendingPathComponent("extension.mjs")
        try Data("previous extension with local edits".utf8).write(to: saved)
        try Data("broken state".utf8).write(to: state)
        let installed = cli.appendingPathComponent("extensions/agentic-watcher-observer/extension.mjs")
        let files = [state, saved, installed]
        let original = try files.map { try Data(contentsOf: $0) }
        let inodes = try files.map { try FileManager.default.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? NSNumber }
        XCTAssertTrue(inodes.allSatisfy { $0 != nil })

        controller.perform(.remove)
        try await finish(controller)
        let failure = controller.status
        XCTAssertEqual(failure.state, .failed(.records))
        XCTAssertEqual(failure.keptCopies, 1)
        XCTAssertTrue(failure.canRetry)
        XCTAssertFalse(failure.canInstall || failure.canRemove || failure.canUpdate)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), ["kept-fixture"])
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, original)
        XCTAssertEqual(try files.map {
            try FileManager.default.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? NSNumber
        }, inodes)

        assertRecordsGuidance(failure, store: store)
    }

    @MainActor
    func testRealRecoverySaveFailureAfterPublicationLeavesInstalledAndKeptCopiesIntact() async throws {
        let root = try localRoot()
        let cli = root.appendingPathComponent("cli-home")
        let payload = root.appendingPathComponent("CopilotObserver")
        let data = root.appendingPathComponent("watcher-data")
        for folder in [cli, payload] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        try writePayload(in: payload)
        let controller = makeController(root: root, data: data, payload: payload, cli: cli)
        controller.start()
        try await finish(controller)
        XCTAssertEqual(controller.status.state, .installed)

        let store = data.appendingPathComponent("CopilotObserver")
        let state = store.appendingPathComponent("state.json")
        let staging = store.appendingPathComponent("staging")
        let installed = cli.appendingPathComponent("extensions/agentic-watcher-observer")
        let installedInode = try inode(at: installed)
        let kept = staging.appendingPathComponent("kept-fixture")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: false)
        let saved = kept.appendingPathComponent("extension.mjs")
        try Data("previous extension with local edits".utf8).write(to: saved)

        // Recreate the durable checkpoint just after the real publication above.
        // A directory at the temporary records filename makes the recovery save
        // genuinely fail on disk, without racing the app or mocking its result.
        var records = try JSONDecoder().decode(CopilotObserverDeployer.Records.self, from: Data(contentsOf: state))
        let published = try XCTUnwrap(records.receipts.removeValue(forKey: cli.path)?.copy)
        records.pending = .init(operation: .install, destination: cli.path, stage: "stage-" + String(repeating: "5", count: 32),
                                stageIdentity: published.identity, new: published, old: nil)
        try JSONEncoder().encode(records).write(to: state, options: .atomic)
        let blocker = store.appendingPathComponent("state.json.tmp")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        let marker = blocker.appendingPathComponent("untouched.txt")
        try Data("real filesystem obstruction".utf8).write(to: marker)
        let installedNames = try Set(FileManager.default.contentsOfDirectory(atPath: installed.path))
        let copies = installedNames.sorted().map { installed.appendingPathComponent($0) } + [saved, marker, state]
        let original = try copies.map { try Data(contentsOf: $0) }
        let inodes = try copies.map { try inode(at: $0) }

        controller.perform(.automatic)
        try await finish(controller)
        let failed = controller.status
        XCTAssertEqual(failed.state, .failed(.records))
        XCTAssertEqual(failed.keptCopies, 1)
        XCTAssertTrue(failed.canRetry)
        XCTAssertFalse(failed.canInstall || failed.canUpdate || failed.canRemove)
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: installed.path)), installedNames)
        XCTAssertEqual(try inode(at: installed), installedInode)
        XCTAssertEqual(try copies.map { try Data(contentsOf: $0) }, original)
        XCTAssertEqual(try copies.map { try inode(at: $0) }, inodes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), ["kept-fixture"])
        assertRecordsGuidance(failed, store: store)

        try FileManager.default.removeItem(at: blocker)
        controller.perform(.automatic)
        try await finish(controller)
        XCTAssertEqual(controller.status.state, .installed)
        XCTAssertEqual(controller.status.keptCopies, 1)
        XCTAssertEqual(try inode(at: installed), installedInode)
        let recovered = try JSONDecoder().decode(CopilotObserverDeployer.Records.self, from: Data(contentsOf: state))
        XCTAssertNil(recovered.pending)
        XCTAssertEqual(recovered.receipts[cli.path]?.copy, published)
    }

    @MainActor
    func testKeptFolderCapReportsReviewAndPreservationInBothLanguages() async throws {
        let root = try localRoot()
        let cli = root.appendingPathComponent("cli-home")
        let payload = root.appendingPathComponent("CopilotObserver")
        let data = root.appendingPathComponent("watcher-data")
        let store = data.appendingPathComponent("CopilotObserver")
        let staging = store.appendingPathComponent("staging")
        for folder in [cli, payload, data, store, staging] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        try writePayload(in: payload)
        for index in 0..<16 {
            let folder = staging.appendingPathComponent("removed-\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data("retired fixture \(index)".utf8).write(to: folder.appendingPathComponent("LICENSE"))
        }

        let controller = makeController(root: root, data: data, payload: payload, cli: cli)
        controller.start()
        try await finish(controller)
        let status = controller.status
        XCTAssertEqual(status.state, .failed(.tooManyKept))
        XCTAssertTrue(status.canRetry)
        XCTAssertEqual(status.keptCopies, 16)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cli.path), [])

        let previous = Localization.language
        defer { Localization.language = previous }
        Localization.language = .english
        XCTAssertTrue(status.detail.contains("too many kept folders"))
        XCTAssertNotNil(status.detail.range(of: "[Rr]eview them with Show Kept Copies", options: .regularExpression))
        let english = try XCTUnwrap(status.keptLine)
        XCTAssertTrue(english.contains("16 items are kept whole"))
        XCTAssertTrue(english.contains("copies or entries replaced once"))
        XCTAssertTrue(english.contains("never deletes them"))
        XCTAssertTrue(english.contains("left unfinished"))

        Localization.language = .simplifiedChinese
        XCTAssertTrue(status.detail.contains("请使用“显示保留的副本”查看它们"))
        let chinese = try XCTUnwrap(status.keptLine)
        XCTAssertTrue(chinese.contains("16 项被完整保留"))
        XCTAssertTrue(chinese.contains("一次性替换的较旧副本或入口"))
        XCTAssertTrue(chinese.contains("从不删除"))
        XCTAssertTrue(chinese.contains("未完成的内容"))

        // Make room for a first placement, then put the reviewed fixture
        // back and test the other branch of the message on a real update.
        let staged = staging.appendingPathComponent("removed-0")
        let reviewed = root.appendingPathComponent("reviewed")
        try FileManager.default.moveItem(at: staged, to: reviewed)
        controller.perform(.automatic)
        try await finish(controller)
        XCTAssertEqual(controller.status.state, .installed)
        try FileManager.default.moveItem(at: reviewed, to: staged)
        let upgrade = root.appendingPathComponent("revision-2")
        try FileManager.default.createDirectory(at: upgrade, withIntermediateDirectories: false)
        try writePayload(in: upgrade, revision: 2)
        let nextLaunch = makeController(root: root, data: data, payload: upgrade, cli: cli)
        nextLaunch.start()
        try await finish(nextLaunch)
        let blocked = nextLaunch.status
        XCTAssertEqual(blocked.state, .failed(.tooManyKept))
        XCTAssertEqual(blocked.keptCopies, 16)
        XCTAssertEqual(blocked.installedRevision, 3)
        XCTAssertTrue(blocked.canRetry && blocked.canRemove)
        XCTAssertTrue(blocked.detail.contains("修订版 3"))
        XCTAssertTrue(blocked.detail.contains("包括自动更新"))
        XCTAssertTrue(blocked.detail.contains("“重试”"))
        Localization.language = .english
        for guidance in ["Revision 3 stays installed", "automatic ones included", "limit is 16",
                         "Review them with Show Kept Copies", "press Try Again", "never deletes them", "Remove still works"] {
            XCTAssertTrue(blocked.detail.contains(guidance), guidance)
        }

        try FileManager.default.moveItem(at: staged, to: reviewed)
        nextLaunch.perform(.automatic)
        try await finish(nextLaunch)
        XCTAssertEqual(nextLaunch.status.installedRevision, 4)
        XCTAssertEqual(nextLaunch.status.notice, .updated(from: 3))
        XCTAssertEqual(nextLaunch.status.keptCopies, 16)
    }

    private func inode(at url: URL) throws -> NSNumber {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)
    }

    private func assertRecordsGuidance(
        _ failure: CopilotObserverDeploymentStatus, store: URL,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let previous = Localization.language
        defer { Localization.language = previous }
        Localization.language = .english
        let english = failure.detail
        XCTAssertTrue(english.contains(store.path), file: file, line: line)
        XCTAssertTrue(english.contains("may have been carried out partly or completely"), file: file, line: line)
        XCTAssertTrue(english.contains("Install, Update and Remove stay unavailable"), file: file, line: line)
        XCTAssertTrue(english.contains("Do not delete that folder"), file: file, line: line)
        XCTAssertTrue(english.contains("press Try Again"), file: file, line: line)
        XCTAssertFalse(english.contains("nothing is changed"), file: file, line: line)
        XCTAssertFalse(english.contains("Removing that folder resets"), file: file, line: line)

        Localization.language = .simplifiedChinese
        let chinese = failure.detail
        XCTAssertTrue(chinese.contains(store.path), file: file, line: line)
        XCTAssertTrue(chinese.contains("可能已在 Copilot 文件夹中部分或全部完成"), file: file, line: line)
        XCTAssertTrue(chinese.contains("“安装”“更新”和“移除”不可用"), file: file, line: line)
        XCTAssertTrue(chinese.contains("请勿删除该文件夹"), file: file, line: line)
        XCTAssertTrue(chinese.contains("重试"), file: file, line: line)
        XCTAssertFalse(chinese.contains("不会更改 Copilot 文件夹中的任何内容"), file: file, line: line)
    }

    private func assertLocalized(_ placed: CopilotObserverDeploymentStatus) {
        let previous = Localization.language
        defer { Localization.language = previous }
        let display = "~/cli-home/extensions/agentic-watcher-observer"
        Localization.language = .english
        XCTAssertEqual(placed.title, "Installed")
        let english = placed.detail
        XCTAssertTrue(english.contains("Installed files are not a connection"))
        XCTAssertTrue(english.contains("cannot tell which copy of the observer sent them"))
        XCTAssertTrue(english.contains("never runs the extension"))
        XCTAssertTrue(english.contains(display))
        XCTAssertEqual(placed.sourceLine, "Copilot folder: ~/cli-home (from COPILOT_HOME)")

        Localization.language = .simplifiedChinese
        XCTAssertEqual(placed.title, "已安装")
        let chinese = placed.detail
        XCTAssertTrue(chinese.contains(display), "Paths interpolate unchanged in Chinese")
        XCTAssertTrue(chinese.contains("已安装的文件并不表示已连接"))
        XCTAssertTrue(chinese.contains("无法分辨是哪一份观察器副本发送的"))
        XCTAssertNotEqual(chinese, english)
        XCTAssertEqual(placed.sourceLine, "Copilot 文件夹：~/cli-home（来自 COPILOT_HOME）")
    }

    @MainActor
    private func makeController(
        root: URL, data: URL, payload: URL?, cli: URL?,
        confirmAdoption: @escaping @MainActor (CopilotObserverAdoptionOffer) -> Bool = { _ in
            XCTFail("Unexpected use of adoption confirmation")
            return false
        },
        confirm: @escaping @MainActor (CopilotObserverSettingsConfirmation) -> CopilotObserverSettingsConfirmationAnswer = { _ in
            XCTFail("Unexpected use of settings confirmation")
            return .cancelled
        }
    ) -> CopilotObserverDeploymentController {
        CopilotObserverDeploymentController(deployer: .init(
            payloadDirectory: payload, appDataDirectory: data, accountHome: root.path, environmentHome: cli?.path
        ), confirm: confirm, confirmAdoption: confirmAdoption)
    }

    @MainActor
    private func finish(_ controller: CopilotObserverDeploymentController) async throws {
        for _ in 0..<300 {
            if !controller.isWorking { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Deployment controller did not settle within 3 seconds")
        throw URLError(.timedOut)
    }

    private func localRoot() throws -> URL {
        // Use the canonical spelling that deployment reports for the temp account.
        guard let temp = realpath(FileManager.default.temporaryDirectory.path, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(temp) }
        let root = URL(fileURLWithPath: String(cString: temp), isDirectory: true)
            .appendingPathComponent("observer-controller-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func writePayload(in payload: URL, revision: Int = 1, entryRevision: Int? = nil) throws {
        let fixed = entryRevision ?? revision + 2
        var hashes: [String: String] = [:]
        for name in ["extension.mjs", "observer-core.mjs", "feed-writer.mjs", "LICENSE", "loader.mjs"] {
            let bytes = Data("synthetic revision \(name == "loader.mjs" ? fixed : revision): \(name)".utf8)
            hashes[name] = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            try bytes.write(to: payload.appendingPathComponent(name))
        }
        try JSONSerialization.data(withJSONObject: [
            "format": "agentic-watcher-observer-payload", "version": 2, "revision": revision, "entryRevision": fixed,
            "files": hashes, "modules": ["observer-core.mjs", "feed-writer.mjs", "extension.mjs"],
            "adoptable": [try XCTUnwrap(hashes["extension.mjs"])],
        ], options: [.sortedKeys]).write(to: payload.appendingPathComponent("manifest.json"))
    }
}
