import Foundation
import XCTest
@testable import CAMCore

final class MainTaskExcerptTests: XCTestCase {
    func test49ScalarsRemainAnd50Or51ScalarsUse47PlusEllipsis() throws {
        for scalar in ["a", "é", "🧪"] {
            for length in [49, 50, 51] {
                let text = String(repeating: scalar, count: length)
                let expected = length == 49 ? text : String(repeating: scalar, count: 47) + "..."
                let excerpt = try XCTUnwrap(MainTaskExcerpt.derive(from: text))
                XCTAssertEqual(excerpt.text, expected, "\(scalar) × \(length)")
                XCTAssertEqual(excerpt.text.unicodeScalars.count, length == 49 ? 49 : 50)
                XCTAssertLessThanOrEqual(excerpt.text.utf8.count, 512)
            }
        }
    }

    func testScalarBoundCanSplitCombiningSequencesAndMultiScalarEmoji() throws {
        let cases: [(String, String)] = [
            (String(repeating: "e\u{301}", count: 24) + "XY",
             String(repeating: "e\u{301}", count: 23) + "e..."),
            (String(repeating: "a", count: 46) + "👩‍💻xyz",
             String(repeating: "a", count: 46) + "👩..."),
            (String(repeating: "a", count: 46) + "🇩🇪xyz",
             String(repeating: "a", count: 46) + "🇩...")
        ]
        for (content, expected) in cases {
            let excerpt = try XCTUnwrap(MainTaskExcerpt.derive(from: content))
            XCTAssertEqual(Array(excerpt.text.unicodeScalars), Array(expected.unicodeScalars))
            XCTAssertEqual(excerpt.text.unicodeScalars.count, 50)
        }
        XCTAssertEqual(MainTaskExcerpt.derive(from: "👩‍💻 e\u{301}")?.text, "👩‍💻 e\u{301}")
    }

    func testFirstLFLineAfterStrippingWholeContentIncludingCRLF() {
        let cases = [
            (" \r\n  First line\r\nSYNTHETIC_HIDDEN_REMAINDER \r\n", "First line"),
            ("First\rline\nSecond", "Firstline"),
            ("exit\nReal task", "exit"),
            ("  /QUIT\nReal task  ", "/QUIT"),
            ("q extra", "q extra"),
            ("exit now", "exit now")
        ]
        for (content, expected) in cases {
            XCTAssertEqual(MainTaskExcerpt.derive(from: content)?.text, expected, content.debugDescription)
        }
    }

    func testEmptyWhitespaceAndEveryCaseInsensitiveWholeExitCommandAreIneligible() {
        for content in ["", " \t\r\n ", "\u{2060}", "\u{2800}", "\u{3164}", "\u{1B}\u{202E}\u{2066}"] {
            XCTAssertNil(MainTaskExcerpt.derive(from: content), content.debugDescription)
        }
        for command in ["exit", "quit", "q", "/exit", "/quit"] {
            for content in [command, command.uppercased(), " \t\(command.capitalized)\r\n "] {
                XCTAssertNil(MainTaskExcerpt.derive(from: content), content.debugDescription)
            }
        }
    }

    func testTabsControlsAndBidiAreSanitizedBeforeCounting() {
        XCTAssertEqual(MainTaskExcerpt.derive(from: " A\tB\u{00}\u{1B}\u{7F}\u{85}\u{202E}\u{2066}C ")?.text,
                       "A BC")
        let controls = String(repeating: "\u{1B}\u{202E}", count: 60)
        let visible = String(repeating: "x", count: 49)
        XCTAssertEqual(MainTaskExcerpt.derive(from: controls + visible)?.text, visible)
        XCTAssertEqual(MainTaskExcerpt.derive(from: String(repeating: "a", count: 48) + "\tZ")?.text,
                       String(repeating: "a", count: 47) + "...")
    }

    func testInvisibleBoundedPrefixCannotBecomeAnEllipsisOnlyExcerpt() {
        for invisible in ["\u{2060}", "\u{2800}", "\u{3164}"] {
            XCTAssertNil(MainTaskExcerpt.derive(from: String(repeating: invisible, count: 50) + "Visible later"))
            XCTAssertNil(MainTaskExcerpt.derive(from: String(repeating: invisible, count: 47) + "XYZ"),
                         "Visible scalars discarded by the ellipsis must not rescue an invisible prefix")
        }
    }

    func testAdapterOnlyCapturesExactCandidateTypeAndStringDataContent() throws {
        var details = TransientDetailCache()
        details.beginMainExcerptFromLogStart(sessionKey: "session-a")
        var delta = IngestDelta()
        var counters = SourceCounters()
        let ignored: [[String: Any]] = [
            event("USER.MESSAGE", ["content": "Wrong case"]),
            event("assistant.message", ["content": "Wrong type"]),
            ["type": "user.message", "content": "Wrong envelope"],
            event("user.message", ["content": ["text": "Wrong content type"]]),
            event("user.message", ["content": NSNull()]),
            event("user.message", ["content": 42]),
            event("user.message", ["content": " /QUIT "]),
            event("user.message", ["content": "\u{2060}"])
        ]
        for object in ignored {
            SessionEventAdapter.apply(object, sessionKey: "session-a", delta: &delta,
                                      details: &details, counters: &counters)
            XCTAssertEqual(details.mainExcerpt(for: "session-a", recordsRead: 1), .notCaptured)
        }
        for content in ["First eligible\nDo not retain this suffix", "Later message", "First eligible replayed"] {
            SessionEventAdapter.apply(event("user.message", ["content": content]),
                                      sessionKey: "session-a", delta: &delta,
                                      details: &details, counters: &counters)
        }
        XCTAssertEqual(details.mainExcerpt(for: "session-a", recordsRead: 11),
                       .observed(try XCTUnwrap(BoundedText("First eligible"))))
        XCTAssertEqual(delta.sessions["session-a"]?.records, ignored.count + 3)
        XCTAssertTrue(delta.usage.isEmpty)
        XCTAssertTrue(delta.invocations.isEmpty)
        XCTAssertTrue(delta.sessionSummaries.isEmpty)
        XCTAssertEqual(counters.usageFacts, 0)
        XCTAssertEqual(counters.lifecycle, 0)
    }

    func testExcerptNeverEntersIngestDeltaAndDoesNotChangeAccounting() throws {
        let secret = "SYNTHETIC_MEMORY_EXCERPT_5932"
        var captured = TransientDetailCache()
        captured.beginMainExcerptFromLogStart(sessionKey: "session-a")
        var historical = TransientDetailCache()
        var withExcerpt = IngestDelta()
        var withoutExcerpt = IngestDelta()
        var capturedCounters = SourceCounters()
        var historicalCounters = SourceCounters()
        let record = event("user.message", ["content": secret + "\nSYNTHETIC_FULL_PROMPT_5932"])
        SessionEventAdapter.apply(record, sessionKey: "session-a", delta: &withExcerpt,
                                  details: &captured, counters: &capturedCounters)
        SessionEventAdapter.apply(record, sessionKey: "session-a", delta: &withoutExcerpt,
                                  details: &historical, counters: &historicalCounters)
        XCTAssertEqual(captured.mainExcerpt(for: "session-a", recordsRead: 1),
                       .observed(try XCTUnwrap(BoundedText(secret))))
        XCTAssertEqual(historical.mainExcerpt(for: "session-a", recordsRead: 1), .notRetained)
        XCTAssertFalse(String(reflecting: withExcerpt).contains(secret))
        XCTAssertFalse(String(reflecting: withExcerpt).contains("SYNTHETIC_FULL_PROMPT"))
        XCTAssertEqual(String(reflecting: withExcerpt), String(reflecting: withoutExcerpt))
        XCTAssertEqual(capturedCounters, historicalCounters)
    }

    func testCacheIsSessionScopedFirstWinsAndNewGenerationResetsOnlyThatSession() throws {
        var cache = TransientDetailCache()
        let first = try XCTUnwrap(BoundedText("First"))
        let second = try XCTUnwrap(BoundedText("Second"))
        cache.recordMainExcerpt(sessionKey: "historical", excerpt: first)
        XCTAssertEqual(cache.mainExcerpt(for: "historical", recordsRead: 1), .notRetained)
        for key in ["session-a", "session-b"] {
            cache.beginMainExcerptFromLogStart(sessionKey: key)
            cache.recordMainExcerpt(sessionKey: key, excerpt: first)
            cache.recordMainExcerpt(sessionKey: key, excerpt: second)
        }
        XCTAssertEqual(cache.mainExcerpt(for: "session-a", recordsRead: 1), .observed(first))
        cache.beginMainExcerptFromLogStart(sessionKey: "session-a")
        XCTAssertEqual(cache.mainExcerpt(for: "session-a", recordsRead: 1), .notCaptured)
        cache.recordMainExcerpt(sessionKey: "session-a", excerpt: second)
        XCTAssertEqual(cache.mainExcerpt(for: "session-a", recordsRead: 1), .observed(second))
        XCTAssertEqual(cache.mainExcerpt(for: "session-b", recordsRead: 1), .observed(first))
        cache.retainMainExcerpts(for: ["session-a"])
        XCTAssertEqual(cache.mainExcerpt(for: "session-b", recordsRead: 1), .notRetained)
        cache.removeAll()
        XCTAssertEqual(cache.mainExcerpt(for: "session-a", recordsRead: 1), .notRetained)
        XCTAssertEqual(cache.mainExcerpt(for: "empty", recordsRead: 0), .notCaptured)
    }

    func testMainExcerptMemoryBoundReportsUncertaintyAndClearRemovesIt() throws {
        var cache = TransientDetailCache()
        let text = try XCTUnwrap(BoundedText("Bounded memory"))
        cache.beginMainExcerptFromLogStart(sessionKey: "oldest")
        cache.recordMainExcerpt(sessionKey: "oldest", excerpt: text)
        for index in 0..<MonitorSettings.maxSessionDirectories {
            cache.beginMainExcerptFromLogStart(sessionKey: "session-\(index)")
        }
        XCTAssertEqual(cache.mainExcerpt(for: "oldest", recordsRead: 1), .notRetainedOrDropped)
        XCTAssertEqual(cache.mainExcerpt(for: "session-0", recordsRead: 1), .notCaptured)
        cache.removeAllMainExcerpts()
        XCTAssertEqual(cache.mainExcerpt(for: "oldest", recordsRead: 1), .notRetained)
    }
}
