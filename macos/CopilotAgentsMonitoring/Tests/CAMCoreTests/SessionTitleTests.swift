import Darwin
import Foundation
import XCTest
@testable import CAMCore

final class SessionTitleTests: XCTestCase {
    private let workspace = ".copilot/session-state/session-a/workspace.yaml"

    func testSupportedNameScalarsReadOnlyTheRootName() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        let cases: [(yaml: String, expected: String)] = [
            ("name: Session-first UI\n", "Session-first UI"),
            ("# metadata\n---\nname: UI work # comment\n...\n", "UI work"),
            ("name: issue#123\n", "issue#123"),
            ("name: 'It''s a test'\n", "It's a test"),
            (#"name: "A \"quote\" and \\path""# + "\n", #"A "quote" and \path"#),
            (#"name: "Hello \u00E9 \U0001F680""# + "\n", "Hello é 🚀"),
            ("name:\tTabbed separator\r\n", "Tabbed separator"),
            ("name: 'null' # a literal, not a null value\n", "null"),
            ("summary: ignored summary\nname: Intended title\ntitle: ignored title\nnested:\n  name: ignored\n",
             "Intended title")
        ]
        for item in cases {
            try home.write(workspace, item.yaml)
            let title = try XCTUnwrap(SessionTitleReader.read(sessionKey: "session-a", root: root),
                                      item.yaml.debugDescription)
            XCTAssertEqual(title.text, item.expected, item.yaml.debugDescription)
            XCTAssertFalse(title.truncated)
        }
    }

    func testBlankNullUnsupportedAndMalformedNamesFallBackToID() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        let cases = [
            "", "name:\n", "name:   \n", "name: # only a comment\n",
            "name: ''\n", "name: \"\"\n", "name: '   '\n",
            "name: null\n", "name: NULL\n", "name: ~\n",
            "title: not a name\nnested:\n  name: not a root name\n",
            "name: |\n  multiline\n", "name: >\n  folded\n",
            "name: [one, two]\n", "name: {one: two}\n",
            "name: *alias\n", "name: &anchor text\n", "name: !tag text\n",
            "name:'missing separator'\n", "\"name\": quoted key\n",
            "name: first\nname: second\n", "name: first\n  continuation\n",
            "name: one: two\n", "name: 'unterminated\n", "name: \"line\nbreak\"\n",
            "name: 'closed'junk\n", "name: \"closed\"#missing separator\n",
            "name: \"bad\\qescape\"\n", "name: \"bad\\uD800\"\n",
            "name: valid\nthis is not a mapping\n",
            "name: first\n---\nname: second\n", "name: valid\n...\nother: content\n",
            "name: raw\u{1B}control\n"
        ]
        for yaml in cases {
            try home.write(workspace, yaml)
            XCTAssertNil(SessionTitleReader.read(sessionKey: "session-a", root: root),
                         yaml.debugDescription)
        }
    }

    func testCRLFSeparatesRootKeysAndDoesNotIncludeTrailingCommentsInName() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        let cases: [(yaml: String, expected: String)] = [
            ("---\r\nid: synthetic-id\r\nname: Windows session\r\nsummary: Not part of the name\r\n...\r\n",
             "Windows session"),
            ("name: Kept title\r\n# trailing comment must not become title text\r\n", "Kept title"),
            ("name: Plain title # inline comment\r\nsummary: Ignored\r\n", "Plain title"),
            ("summary: Ignored\r\nname: 'Quoted title' # inline comment\r\n", "Quoted title")
        ]
        for item in cases {
            try home.write(workspace, item.yaml)
            XCTAssertEqual(SessionTitleReader.parseName(item.yaml), item.expected, item.yaml.debugDescription)
            XCTAssertEqual(SessionTitleReader.read(sessionKey: "session-a", root: root)?.text,
                           item.expected, item.yaml.debugDescription)
        }
    }

    func testSummaryFallbackDoesNotChangeTheNameOnlyParser() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        let cases: [(name: String, parsed: String?)] = [
            ("", nil), ("name:\n", nil), ("name: null\n", nil), ("name: ~\n", nil),
            ("name: '   '\n", nil), ("name: '\u{2060}'\n", nil),
            ("name: exit\n", "exit"), ("name: q\n", "q")
        ]
        for item in cases {
            let yaml = item.name + "summary: Fallback summary\ncwd: /not-approved/cwd\n"
            try home.write(workspace, yaml)
            XCTAssertEqual(SessionTitleReader.parseName(yaml), item.parsed, yaml.debugDescription)
            let title = try XCTUnwrap(SessionTitleReader.read(sessionKey: "session-a", root: root))
            XCTAssertEqual(title.text, "Fallback summary")
            XCTAssertEqual(title.source, .workspaceSummary)
        }
        XCTAssertNil(SessionTitleReader.parseName("summary: Summary only\n"))
    }

    func testWorkspaceNamePrecedesSummaryAndSkipValuesAreCaseSensitive() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        for name in ["Preferred name", "Exit", "Q", "quit", "/exit"] {
            let yaml = "summary: Fallback summary\nname: \(name)\n"
            try home.write(workspace, yaml)
            let title = try XCTUnwrap(SessionTitleReader.read(sessionKey: "session-a", root: root))
            XCTAssertEqual(title.text, name)
            XCTAssertEqual(title.source, .workspaceName)
            XCTAssertEqual(SessionTitleReader.parseTitle(yaml)?.source, .workspaceName)
        }
        for summary in ["exit", "q"] {
            try home.write(workspace, "summary: \(summary)\n")
            XCTAssertNil(SessionTitleReader.read(sessionKey: "session-a", root: root))
        }
    }

    func testDuplicateRootNameDeclinesWholeDocumentDespiteUsableSummary() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        let summary = "summary: Otherwise usable summary\n"
        XCTAssertEqual(SessionTitleReader.parseTitle(summary)?.source, .workspaceSummary)
        let yaml = "name: First name\nname: Second name\n" + summary
        try home.write(workspace, yaml)
        XCTAssertNil(SessionTitleReader.parseName(yaml))
        XCTAssertNil(SessionTitleReader.parseTitle(yaml),
                     "A duplicate name is fatal, not permission to guess a summary fallback")
        XCTAssertNil(SessionTitleReader.read(sessionKey: "session-a", root: root))
    }

    func testUnsupportedDuplicateAndMultilineSummaryDeclineOnlySummary() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        let summaries = [
            "summary: [one, two]\n", "summary: {one: two}\n",
            "summary: *alias\n", "summary: |\n  block\n", "summary: >\n  folded\n",
            "summary: first\nsummary: second\n", "summary: first\n  continuation\n",
            #"summary: "first\nsecond""# + "\n"
        ]
        for summary in summaries {
            for yaml in [summary + "name: Kept name\n", "name: Kept name\n" + summary] {
                try home.write(workspace, yaml)
                XCTAssertEqual(SessionTitleReader.parseName(yaml), "Kept name")
                let title = try XCTUnwrap(SessionTitleReader.read(sessionKey: "session-a", root: root),
                                          yaml.debugDescription)
                XCTAssertEqual(title.text, "Kept name")
                XCTAssertEqual(title.source, .workspaceName)
            }
            try home.write(workspace, summary)
            XCTAssertNil(SessionTitleReader.read(sessionKey: "session-a", root: root),
                         summary.debugDescription)
        }
    }

    func testInvisibleBoundedNameFallsThroughAndUnapprovedFieldsNeverSupplyATitle() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        let invisiblePrefix = String(repeating: "\u{2060}", count: 180)
        try home.write(workspace,
                       "name: \(invisiblePrefix)Visible outside bound\nsummary: Visible fallback\n")
        let title = try XCTUnwrap(SessionTitleReader.read(sessionKey: "session-a", root: root))
        XCTAssertEqual(title.text, "Visible fallback")
        XCTAssertEqual(title.source, .workspaceSummary)
        for yaml in [
            "cwd: /synthetic/should-not-be-a-title\ntitle: Not approved\n",
            "nested:\n  name: Not a root name\n  summary: Not a root summary\n",
            "name: exit\nsummary: q\ncwd: /synthetic/basename\n",
            "summary: '\u{2060}'\ncwd: /synthetic/basename\n"
        ] {
            try home.write(workspace, yaml)
            XCTAssertNil(SessionTitleReader.read(sessionKey: "session-a", root: root),
                         yaml.debugDescription)
        }
    }

    func testLoneCRAndDecodedScalarNewlinesAreRejected() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        let cases = [
            "name: First\rsummary: Other\n", "name: First\r",
            "summary: Ignored\r\nname: First\r",
            #"name: "First\nSecond""# + "\n",
            #"name: "First\rSecond""# + "\n",
            #"name: "First\x0ASecond""# + "\n",
            #"name: "First\u000DSecond""# + "\n",
            #"name: "First\NSecond""# + "\n",
            #"name: "First\LSecond""# + "\n",
            #"name: "First\PSecond""# + "\n"
        ]
        for yaml in cases {
            try home.write(workspace, yaml)
            XCTAssertNil(SessionTitleReader.parseName(yaml), yaml.debugDescription)
            XCTAssertNil(SessionTitleReader.read(sessionKey: "session-a", root: root), yaml.debugDescription)
        }
    }

    func testIndentedMarkersInUnrelatedBlocksAreNotRootDocumentMarkers() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        for yaml in [
            "summary: |\n  ---\n  ...\nname: Valid root name\n",
            "name: Valid root name\nsummary: |\n  ---\n  ...\n"
        ] {
            try home.write(workspace, yaml)
            XCTAssertEqual(SessionTitleReader.parseName(yaml), "Valid root name")
            XCTAssertEqual(SessionTitleReader.read(sessionKey: "session-a", root: root)?.text,
                           "Valid root name", yaml.debugDescription)
        }
        for yaml in [
            "name: First\n---\nname: Second\n",
            "name: First\n...\n---\nname: Second\n"
        ] {
            try home.write(workspace, yaml)
            XCTAssertNil(SessionTitleReader.parseName(yaml), yaml.debugDescription)
            XCTAssertNil(SessionTitleReader.read(sessionKey: "session-a", root: root), yaml.debugDescription)
        }
    }

    func testInvisibleOnlyNamesFallBackToID() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        let invisibleNames = ["\u{200B}", "\u{2060}", "\u{2800}", "\u{3164}", "\u{200B}\u{2060}\u{2800}\u{3164}"]
        for name in invisibleNames {
            for yaml in ["name: \(name)\n", "name: ' \(name) '\n"] {
                try home.write(workspace, yaml)
                XCTAssertNil(SessionTitleReader.parseName(yaml), yaml.debugDescription)
                XCTAssertNil(SessionTitleReader.read(sessionKey: "session-a", root: root), yaml.debugDescription)
            }
        }
    }

    func testTruncationCannotLeaveAnInvisibleOnlyTitleButKeepsVisibleContentWithinBound() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        for invisible in ["\u{200B}", "\u{2060}", "\u{2800}", "\u{3164}"] {
            // Foundation treats U+200B as trimmable whitespace. A leading
            // word joiner keeps the prefix intact until the byte-bound check.
            let prefix = "\u{2060}" + String(repeating: invisible, count: 512 / invisible.utf8.count + 1)
            let yaml = "name: \(prefix)Visible beyond bound\n"
            try home.write(workspace, yaml)
            XCTAssertTrue(try XCTUnwrap(SessionTitleReader.parseName(yaml)).hasSuffix("Visible beyond bound"),
                          "The unbounded scalar is meaningful; the bounded prefix is not")
            XCTAssertNil(SessionTitleReader.read(sessionKey: "session-a", root: root),
                         "Invisible prefix \(invisible.debugDescription) must not fill a blank header")
        }
        let prefix = String(repeating: "\u{2060}", count: 170)
        try home.write(workspace, "name: \(prefix)OK truncated suffix\n")
        let title = try XCTUnwrap(SessionTitleReader.read(sessionKey: "session-a", root: root))
        XCTAssertEqual(title.text, prefix + "OK")
        XCTAssertEqual(title.text.utf8.count, 512)
        XCTAssertTrue(title.truncated, "Meaningful content inside the bound remains eligible")
    }

    func testMeaningfulUnicodeAndEmojiIncludingJoinersAreRetained() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        for name in ["Résumé", "日本語の調査", "نرم\u{200C}افزار", "e\u{301}", "👩‍💻 🧪"] {
            try home.write(workspace, "name: \(name)\n")
            let title = try XCTUnwrap(SessionTitleReader.read(sessionKey: "session-a", root: root),
                                      name.debugDescription)
            XCTAssertEqual(title.text, name)
            XCTAssertFalse(title.truncated)
        }
    }

    func testTitleSanitizesTabsControlsAndBidiAndBlankAfterSanitizingIsAbsent() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        // Decoded newlines are now rejected, not collapsed; that contract is
        // covered separately above. Non-newline controls still sanitize.
        try home.write(workspace,
                       #"name: "  Visible\tjoined\u001B\u0080\u202Eok\u2066  ""# + "\n")
        let title = try XCTUnwrap(SessionTitleReader.read(sessionKey: "session-a", root: root))
        XCTAssertEqual(title.text, "Visible joinedok")
        XCTAssertFalse(title.text.unicodeScalars.contains {
            $0.value < 0x20 || (0x7F...0x9F).contains($0.value)
                || (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value)
        })
        try home.write(workspace, #"name: "\t\u001B\u202E""# + "\n")
        XCTAssertNil(SessionTitleReader.read(sessionKey: "session-a", root: root))
    }

    func testTitleBoundIs512UTF8BytesWithoutSplittingCharacters() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        let cases: [(name: String, expected: String, truncated: Bool)] = [
            (String(repeating: "a", count: 512), String(repeating: "a", count: 512), false),
            (String(repeating: "a", count: 513), String(repeating: "a", count: 512), true),
            (String(repeating: "é", count: 255) + "🧪", String(repeating: "é", count: 255), true),
            (String(repeating: "a", count: 511) + "e\u{301}", String(repeating: "a", count: 511), true)
        ]
        for item in cases {
            try home.write(workspace, "name: \(item.name)\n")
            let title = try XCTUnwrap(SessionTitleReader.read(sessionKey: "session-a", root: root))
            XCTAssertEqual(title.text, item.expected)
            XCTAssertEqual(title.truncated, item.truncated)
            XCTAssertEqual(title.originalBytes, item.name.utf8.count)
            XCTAssertLessThanOrEqual(title.text.utf8.count, 512)
        }
    }

    func testFileSizeBoundaryAndInvalidOrIncompleteUTF8AreRejected() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        let prefix = "name: At file bound\n#"
        let atBound = prefix + String(repeating: "x", count: 16 * 1_024 - prefix.utf8.count)
        try home.write(workspace, atBound)
        XCTAssertEqual(SessionTitleReader.read(sessionKey: "session-a", root: root)?.text, "At file bound")
        try home.write(workspace, atBound + "x")
        XCTAssertNil(SessionTitleReader.read(sessionKey: "session-a", root: root))
        let invalidSequences: [[UInt8]] = [[0xF0, 0x9F, 0x92], [0xFF]]
        for invalidBytes in invalidSequences {
            var data = Data("name: Must not use a valid prefix\n#".utf8)
            data.append(contentsOf: invalidBytes)
            try home.write(workspace, data)
            XCTAssertNil(SessionTitleReader.read(sessionKey: "session-a", root: root))
        }
    }

    func testReaderRefusesLinkedDirectoriesLinkedFilesAndNonRegularMetadata() throws {
        let home = try SyntheticHome()
        let root = try home.roots.open(.sessionEvents).get()
        let outside = try home.write("outside/workspace.yaml", "name: Must not follow\n")
        let original = try Data(contentsOf: outside)
        try FileManager.default.createSymbolicLink(
            at: home.path(".copilot/session-state/linked-dir"),
            withDestinationURL: outside.deletingLastPathComponent()
        )
        try home.directory(".copilot/session-state/linked-file")
        try FileManager.default.createSymbolicLink(
            at: home.path(".copilot/session-state/linked-file/workspace.yaml"), withDestinationURL: outside
        )
        try home.directory(".copilot/session-state/hard-file")
        try FileManager.default.linkItem(
            at: outside, to: home.path(".copilot/session-state/hard-file/workspace.yaml")
        )
        try home.write(".copilot/session-state/not-directory", "name: Not a directory\n")
        try home.directory(".copilot/session-state/directory-file/workspace.yaml")
        try home.directory(".copilot/session-state/fifo-file")
        XCTAssertEqual(mkfifo(home.path(".copilot/session-state/fifo-file/workspace.yaml").path, 0o600), 0)
        for key in ["linked-dir", "linked-file", "hard-file", "not-directory", "directory-file", "fifo-file",
                    "../outside", "..", ".hidden", "a/b"] {
            XCTAssertNil(SessionTitleReader.read(sessionKey: key, root: root), key)
        }
        XCTAssertEqual(try Data(contentsOf: outside), original)
    }

    func testMetadataWithoutEventsDoesNotCreateSessionOrUsage() throws {
        let home = try SyntheticHome()
        try home.write(workspace, "name: Metadata alone\n")
        let result = home.collector().runPass(now: home.now)
        XCTAssertTrue(result.snapshot.sessions.isEmpty)
        XCTAssertTrue(result.snapshot.todayPerCall.isEmpty)
        XCTAssertFalse(result.committedNewData)
    }

    func testRestartHydratesCurrentTitleAtEOFCursorsWithoutReplayPersistenceOrAccountingChanges() throws {
        let home = try SyntheticHome()
        let initialTitle = "SYNTHETIC_MEMORY_ONLY_NAME_INITIAL_4729"
        let currentTitle = "SYNTHETIC_MEMORY_ONLY_NAME_RESTART_4729"
        let ignoredSummary = "SYNTHETIC_IGNORED_WORKSPACE_SUMMARY_4729"
        let ignoredTitle = "SYNTHETIC_IGNORED_WORKSPACE_TITLE_4729"
        let source = try home.events("session-a", [
            event("session.start", ["selectedModel": "selected-model"]),
            event("tool.execution_start", ["toolCallId": "done",
                "arguments": ["description": "transient task", "prompt": "transient assignment"]]),
            event("subagent.started", ["toolCallId": "done", "agentName": "tester"]),
            event("subagent.completed", ["toolCallId": "done", "totalTokens": 70, "duration": 12]),
            event("subagent.started", ["toolCallId": "still-open"]),
            event("assistant.usage", ["inputTokens": 11, "outputTokens": 5, "model": "event-model"]),
            event("session.shutdown", ["modelMetrics": ["summary-model": ["inputTokens": 1_000, "outputTokens": 200]]])
        ])
        let telemetry = try home.otel("titles", [
            chatSpan("matched", session: "session-a"), chatSpan("unmatched", session: "unknown-session")
        ])
        let eventBytes = try Data(contentsOf: source)
        let telemetryBytes = try Data(contentsOf: telemetry)
        let store = try AggregateStore(location: .directory(home.storeURL))
        let db = try SQLiteDatabase(path: home.storeURL.appendingPathComponent(AggregateStore.fileName).path)
        let schemaBefore = try schema(db)
        try home.write(workspace, "name: \(initialTitle)\nsummary: \(ignoredSummary)\ntitle: \(ignoredTitle)\n")
        var collector: Collector? = home.collector(persistent: true)
        let initial = collector!.runPass(now: home.now)
        XCTAssertEqual(initial.snapshot.store, .persistent)
        XCTAssertTrue(initial.committedNewData)
        XCTAssertEqual(initial.snapshot.sessions.first?.observedTitle?.text, initialTitle)
        let cursors = try store.loadCursors()
        XCTAssertEqual(cursors[syntheticCursorKey]?.offset, Int64(eventBytes.count))
        XCTAssertEqual(cursors[CursorKey(kind: .otel, relativePath: "copilot-otel-titles.jsonl")]?.offset,
                       Int64(telemetryBytes.count))
        XCTAssertEqual(initial.snapshot.sessions.first?.perCallUsage.count, 2)
        XCTAssertEqual(initial.snapshot.sessions.first?.summaryUsage.first?.totals.inputPlusOutputIfComplete, 1_200)
        XCTAssertEqual(initial.snapshot.sessions.first?.subagentSelfReportedTotal, TokenStat(sum: 70, known: 1))
        collector = nil

        try home.write(workspace, "name: \(currentTitle)\nsummary: \(ignoredSummary)\ntitle: \(ignoredTitle)\n")
        collector = home.collector(persistent: true)
        let restarted = collector!.runPass(now: home.now.addingTimeInterval(1))
        XCTAssertEqual(restarted.snapshot.store, .persistent)
        XCTAssertEqual(restarted.snapshot.sessions.first?.observedTitle?.text, currentTitle,
                       "Title hydration must be independent of unchanged event/OTel cursors")
        assertNoNewData(restarted, comparedTo: initial.snapshot)
        XCTAssertEqual(try store.loadCursors(), cursors)
        XCTAssertFalse(try XCTUnwrap(restarted.snapshot.sessions.first?.invocations.first {
            $0.state == .completed
        }).spawningToolStartObserved, "Hydrating metadata must not replay transient lifecycle evidence")
        XCTAssertEqual(initial.snapshot.sessions.first?.observedTitle?.text, initialTitle)
        collector = nil

        try FileManager.default.removeItem(at: home.path(workspace))
        let withoutMetadata = home.collector(persistent: true).runPass(now: home.now.addingTimeInterval(2))
        XCTAssertNil(withoutMetadata.snapshot.sessions.first?.observedTitle)
        XCTAssertEqual(withoutMetadata.snapshot.sessions.first?.key, "session-a")
        assertNoNewData(withoutMetadata, comparedTo: initial.snapshot)
        XCTAssertEqual(try store.loadCursors(), cursors)
        XCTAssertEqual(try schema(db), schemaBefore, "Title support must not change the stored schema")
        for file in try FileManager.default.contentsOfDirectory(at: home.storeURL, includingPropertiesForKeys: nil) {
            let bytes = try Data(contentsOf: file)
            for forbidden in [initialTitle, currentTitle, ignoredSummary, ignoredTitle] {
                XCTAssertNil(bytes.range(of: Data(forbidden.utf8)),
                             "Metadata persisted in \(file.lastPathComponent)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: source), eventBytes)
        XCTAssertEqual(try Data(contentsOf: telemetry), telemetryBytes)
    }

    func testRenameInvalidationAndRemovalRefreshWithoutChangingEvents() throws {
        let home = try SyntheticHome()
        let source = try home.events("session-a", [event("session.start")])
        try home.write(workspace, "name: Original\n")
        let collector = home.collector()
        let initial = collector.runPass(now: home.now)
        XCTAssertEqual(initial.snapshot.sessions.first?.observedTitle?.text, "Original")
        for (yaml, expected) in [
            ("name: Replaced\n", "Replaced" as String?),
            ("name: [unsupported]\n", nil),
            ("name: Restored\n", "Restored")
        ] {
            try home.write(workspace, yaml)
            let result = collector.runPass(now: home.now.addingTimeInterval(1))
            XCTAssertEqual(result.snapshot.sessions.first?.observedTitle?.text, expected)
            assertNoNewData(result, comparedTo: initial.snapshot)
        }
        try FileManager.default.removeItem(at: home.path(workspace))
        let removed = collector.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertNil(removed.snapshot.sessions.first?.observedTitle)
        assertNoNewData(removed, comparedTo: initial.snapshot)
        try home.write(workspace, "name: Before event removal\n")
        XCTAssertNotNil(collector.runPass(now: home.now.addingTimeInterval(3)).snapshot.sessions.first?.observedTitle)
        try FileManager.default.removeItem(at: source)
        let historyOnly = collector.runPass(now: home.now.addingTimeInterval(4))
        XCTAssertNil(historyOnly.snapshot.sessions.first?.observedTitle)
        XCTAssertEqual(historyOnly.snapshot.sessions.first?.readState, .sourceNotPresent)
        assertNoNewData(historyOnly, comparedTo: initial.snapshot)
    }

    func test64FilePassBoundRotatesFairlyForHydrationRenameAndRemoval() throws {
        let home = try SyntheticHome()
        let keys = (0..<70).map { String(format: "session-%03d", $0) }
        for key in keys {
            try home.events(key, [event("session.start")])
            try home.write(".copilot/session-state/\(key)/workspace.yaml", "name: Initial \(key)\n")
        }
        let collector = home.collector()
        let initial = collector.runPass(now: home.now)
        XCTAssertEqual(initial.snapshot.sessions.count, keys.count)
        XCTAssertEqual(Set(initial.snapshot.sessions.filter { $0.observedTitle != nil }.map(\.key)),
                       Set(keys.prefix(64)))
        for key in keys {
            try home.write(".copilot/session-state/\(key)/workspace.yaml", "name: Updated \(key)\n")
        }
        let second = collector.runPass(now: home.now.addingTimeInterval(1))
        let expectedUpdated = Set(keys.suffix(6) + keys.prefix(58))
        XCTAssertEqual(Set(second.snapshot.sessions.filter { $0.observedTitle?.text == "Updated \($0.key)" }.map(\.key)),
                       expectedUpdated)
        XCTAssertTrue(second.snapshot.sessions.allSatisfy { $0.observedTitle != nil })
        assertNoNewData(second, comparedTo: initial.snapshot)
        let third = collector.runPass(now: home.now.addingTimeInterval(2))
        XCTAssertTrue(third.snapshot.sessions.allSatisfy { $0.observedTitle?.text == "Updated \($0.key)" })
        assertNoNewData(third, comparedTo: initial.snapshot)
        for key in keys {
            try FileManager.default.removeItem(at: home.path(".copilot/session-state/\(key)/workspace.yaml"))
        }
        let fourth = collector.runPass(now: home.now.addingTimeInterval(3))
        XCTAssertEqual(fourth.snapshot.sessions.filter { $0.observedTitle != nil }.count, 6)
        assertNoNewData(fourth, comparedTo: initial.snapshot)
        let fifth = collector.runPass(now: home.now.addingTimeInterval(4))
        XCTAssertTrue(fifth.snapshot.sessions.allSatisfy { $0.observedTitle == nil })
        assertNoNewData(fifth, comparedTo: initial.snapshot)
    }

    private func schema(_ db: SQLiteDatabase) throws -> [String] {
        var rows: [String] = []
        try db.prepare("SELECT sql FROM sqlite_master WHERE type = 'table' ORDER BY name").query {
            rows.append($0.text(0))
        }
        try db.prepare("SELECT value FROM meta WHERE key = 'schema_version'").query {
            rows.append($0.text(0))
        }
        return rows
    }

    private func assertNoNewData(
        _ result: PassResult, comparedTo before: MonitorSnapshot,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let after = result.snapshot
        XCTAssertFalse(result.committedNewData, file: file, line: line)
        XCTAssertFalse(result.moreWorkPending, file: file, line: line)
        XCTAssertEqual(after.sessions.map(\.key), before.sessions.map(\.key), file: file, line: line)
        for (new, old) in zip(after.sessions, before.sessions) {
            XCTAssertEqual(new.records, old.records, file: file, line: line)
            XCTAssertEqual(new.firstEventAt, old.firstEventAt, file: file, line: line)
            XCTAssertEqual(new.lastEventAt, old.lastEventAt, file: file, line: line)
            XCTAssertEqual(new.shutdownRecords, old.shutdownRecords, file: file, line: line)
            XCTAssertEqual(new.lastShutdownAt, old.lastShutdownAt, file: file, line: line)
            XCTAssertEqual(new.latestSelectedModel, old.latestSelectedModel, file: file, line: line)
            XCTAssertEqual(new.models, old.models, file: file, line: line)
            XCTAssertEqual(new.invocations.map(\.id), old.invocations.map(\.id), file: file, line: line)
            XCTAssertEqual(new.invocations.map(\.ordinal), old.invocations.map(\.ordinal), file: file, line: line)
            XCTAssertEqual(new.invocations.map(\.state), old.invocations.map(\.state), file: file, line: line)
            XCTAssertEqual(new.invocations.map(\.startedAt), old.invocations.map(\.startedAt), file: file, line: line)
            XCTAssertEqual(new.invocations.map(\.endedAt), old.invocations.map(\.endedAt), file: file, line: line)
            XCTAssertEqual(new.invocations.map(\.shutdownRecordedAfterStart),
                           old.invocations.map(\.shutdownRecordedAfterStart), file: file, line: line)
            XCTAssertEqual(new.invocations.map(\.repeatedLifecycleRecords),
                           old.invocations.map(\.repeatedLifecycleRecords), file: file, line: line)
            XCTAssertEqual(new.invocations.map(\.selfReportedTotalTokens),
                           old.invocations.map(\.selfReportedTotalTokens), file: file, line: line)
            XCTAssertEqual(new.subagentSelfReportedTotal, old.subagentSelfReportedTotal, file: file, line: line)
            XCTAssertEqual(totals(new.perCallUsage), totals(old.perCallUsage), file: file, line: line)
            XCTAssertEqual(totals(new.summaryUsage), totals(old.summaryUsage), file: file, line: line)
        }
        XCTAssertEqual(totals(after.unmatchedMeasuredUsage), totals(before.unmatchedMeasuredUsage), file: file, line: line)
        XCTAssertEqual(totals(after.todayPerCall), totals(before.todayPerCall), file: file, line: line)
        XCTAssertEqual(after.todaySubagentSelfReported, before.todaySubagentSelfReported, file: file, line: line)
        XCTAssertEqual(after.daily.map(\.day), before.daily.map(\.day), file: file, line: line)
        XCTAssertEqual(after.daily.map(\.measured), before.daily.map(\.measured), file: file, line: line)
        XCTAssertEqual(after.daily.map(\.eventCalls), before.daily.map(\.eventCalls), file: file, line: line)
    }

    private func totals(_ lines: [UsageLine]) -> [String: UsageTotals] {
        Dictionary(uniqueKeysWithValues: lines.map { ($0.id, $0.totals) })
    }
}
