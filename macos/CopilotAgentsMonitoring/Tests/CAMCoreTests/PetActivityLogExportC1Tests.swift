import Foundation
import XCTest
@testable import CAMCore

final class PetActivityLogExportC1Tests: XCTestCase {
    private let columns = ["sequence", "at", "surface", "origin", "stage", "title", "detail", "links", "unlinked_sources"]

    func testExplicitJSONAndCSVExportRoundTripsAnonymizedCollectorHistory() throws {
        let home = try SyntheticHome()
        let base = try XCTUnwrap(ISO8601DateFormatter().date(from: syntheticTimestamp))
        let canaries = [
            "SYN_SESSION_A91", "SYN_AGENT_B72", "SYN_CALL_C33", "SYN_REQUEST_D64",
            "SYN_MESSAGE_E55", "SYN_PROMPT_F86", "SYN_RESULT_G47", "SYN_COMMAND_H28",
            "SYN_NAME_I39", "SYN_CREDENTIAL_J40", "SYN_FILE_K51", "SYN_ANSWER_L62"
        ]
        let source = try home.events(canaries[0], [event("session.start")])
        let collector = home.collector()
        _ = collector.runPass(now: base)
        func record(_ type: String, _ body: [String: Any], child: Bool = false) -> [String: Any] {
            var value = event(type, body, timestamp: "2026-11-10T12:00:01Z")
            if child { value["agentId"] = canaries[1] }
            return value
        }
        try home.append(source, jsonLines([
            record("assistant.turn_start", [:]),
            record("subagent.started", [
                "toolCallId": canaries[2], "agentName": "reviewer", "agentDisplayName": canaries[8],
                "prompt": canaries[5], "workingDirectory": "/synthetic/" + canaries[10]
            ], child: true),
            record("assistant.message", ["content": canaries[4]]),
            record("tool.execution_start", [
                "toolName": "synthetic_shell", "toolCallId": canaries[2],
                "arguments": ["command": canaries[7], "credential": canaries[9]]
            ]),
            record("tool.execution_complete", ["toolCallId": canaries[2], "result": canaries[6]]),
            record("human_response.recorded", ["requestId": canaries[3], "response": canaries[11]]),
            record("subagent.completed", ["toolCallId": canaries[2]], child: true)
        ]))
        let pass = collector.runPass(now: base.addingTimeInterval(1))
        var log = PetActivityLog()
        log.record(.manualStarted(.review), surface: .desktop, at: base)
        log.observeLiveEvents(pass.snapshot.petActivity.liveEvents)
        let completion = try XCTUnwrap(pass.snapshot.petActivity.liveEvents.first { $0.kind == .subagentCompleted })
        let observed = try XCTUnwrap(log.entries.first { $0.event == .observed(.subagentCompleted) })
        XCTAssertTrue(log.entries.contains { $0.event == .observedSubagent(.review) })
        XCTAssertNotEqual(completion.token, observed.sequence, "Private collector tokens must not stand in for public log links")
        let decision = log.record(.reactionStarted(.jumping), surface: .header, at: base.addingTimeInterval(1.125),
                                  liveTokens: [completion.token, 991_122_334, completion.token])
        log.record(.pointerCueStarted(.waving), surface: .desktop, at: base.addingTimeInterval(-1))
        XCTAssertEqual(decision.links, [observed.sequence])
        XCTAssertEqual(decision.unlinkedSources, 1)
        let active = PetActivityResolver.resolve(
            frame: pass.snapshot.petActivity, generatedAt: pass.snapshot.generatedAt,
            pollIntervalSeconds: 5, now: pass.snapshot.generatedAt, evidenceWindow: 180
        )
        XCTAssertTrue(active.isActivity)
        XCTAssertEqual(active.state, .running)
        log.record(.poseShown(active.state, .sessionLog), surface: .desktop, at: base.addingTimeInterval(2))
        log.record(.poseShown(active.state, .sessionLog), surface: .header, at: base.addingTimeInterval(2))
        log.record(.poseInterrupted(active.state, by: .mouse), surface: .desktop, at: base.addingTimeInterval(3))
        log.record(.poseResumed(active.state), surface: .desktop, at: base.addingTimeInterval(4))
        log.record(.poseEnded(active.state, .hidden), surface: .header, at: base.addingTimeInterval(5))
        log.record(.poseEnded(active.state, .evidenceStale), surface: .desktop, at: base.addingTimeInterval(181))

        let exportDate = base.addingTimeInterval(183.125)
        let entries = log.entries
        let json = try PetActivityLogExport.json(entries, exportedAt: exportDate)
        let csv = PetActivityLogExport.csv(entries)
        let jsonURL = try home.write("manual-export/history.json", json)
        let csvURL = try home.write("manual-export/history.csv", Data(csv.utf8))
        let jsonBytes = try Data(contentsOf: jsonURL)
        let csvText = try String(contentsOf: csvURL, encoding: .utf8)
        for representation in [String(decoding: jsonBytes, as: UTF8.self), csvText] {
            for canary in canaries { XCTAssertFalse(representation.contains(canary), "Unexpected export of synthetic input") }
            XCTAssertFalse(representation.contains("991122334"), "An unknown private token is a count, not a value")
        }

        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonBytes) as? [String: Any])
        XCTAssertEqual(Set(jsonObject.keys), ["format", "version", "exported_at", "capacity", "entry_count", "entries"])
        XCTAssertEqual(jsonObject["format"] as? String, "agentic-watcher-pet-activity-history")
        XCTAssertEqual(jsonObject["version"] as? Int, 1)
        XCTAssertEqual(jsonObject["exported_at"] as? String, "2026-11-10T12:03:03.125Z")
        XCTAssertEqual(jsonObject["capacity"] as? Int, 500)
        XCTAssertEqual(jsonObject["entry_count"] as? Int, entries.count)
        let jsonRows = try XCTUnwrap(jsonObject["entries"] as? [[String: Any]])
        XCTAssertEqual(jsonRows.count, entries.count)
        XCTAssertEqual(jsonRows.compactMap { $0["sequence"] as? UInt64 }, entries.map(\.sequence))
        let csvRows = try parseCSV(csvText)
        XCTAssertEqual(csvRows.first, columns)
        XCTAssertEqual(csvRows.count, entries.count + 1)
        for ((entry, row), csvRow) in zip(zip(entries, jsonRows), csvRows.dropFirst()) {
            XCTAssertEqual(Set(row.keys), Set(columns))
            let at = try XCTUnwrap(row["at"] as? String)
            let dateParser = ISO8601DateFormatter()
            dateParser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            XCTAssertEqual(dateParser.date(from: at), entry.at)
            XCTAssertEqual(row["surface"] as? String, entry.surface.rawValue)
            XCTAssertEqual(row["origin"] as? String, entry.origin.rawValue)
            XCTAssertEqual(row["stage"] as? String, entry.stage.rawValue)
            XCTAssertEqual(row["title"] as? String, entry.event.title)
            XCTAssertEqual(row["detail"] as? String, entry.event.detail)
            XCTAssertEqual(row["links"] as? [UInt64], entry.links)
            XCTAssertEqual(row["unlinked_sources"] as? Int, entry.unlinkedSources)
            XCTAssertEqual(csvRow, [
                String(entry.sequence), at, entry.surface.rawValue, entry.origin.rawValue,
                entry.stage.rawValue, entry.event.title, entry.event.detail,
                entry.links.map(String.init).joined(separator: " "), String(entry.unlinkedSources)
            ])
        }
        XCTAssertEqual(log.entries, entries, "Serializing does not clear or modify the memory-only history")
    }

    func testLocalizedDisplayOfExistingHistoryLeavesCSVAndJSONByteIdentical() throws {
        let original = Localization.language
        defer { Localization.language = original }
        Localization.language = .english

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var log = PetActivityLog()
        let row = log.record(.observationGap(omitted: 12), surface: .desktop, at: now)
        let csv = PetActivityLogExport.csv(log.entries)
        let json = try PetActivityLogExport.json(log.entries, exportedAt: now)
        let provenance = PetShownProvenance.copilot(.sessionLog)
        XCTAssertEqual(LD(row.event.title), "12 live events not seen")
        XCTAssertEqual(LD(provenance.label), "Copilot sessions · Session log")

        Localization.language = .simplifiedChinese
        XCTAssertEqual(LD(row.event.title), "12 个实时事件未被看到")
        XCTAssertEqual(LD(provenance.label), "Copilot 会话 · 会话日志")
        XCTAssertEqual(L(provenance.badge(showingOrigins: true)), "Copilot · 日志")
        XCTAssertEqual(PetActivityLogExport.csv(log.entries), csv)
        XCTAssertEqual(try PetActivityLogExport.json(log.entries, exportedAt: now), json)
        XCTAssertEqual(log.entries, [row], "A presentation change must not rewrite a recorded event")

        Localization.language = .english
        XCTAssertEqual(LD(row.event.title), "12 live events not seen", "Do not retain a stale dynamic translation")
        XCTAssertEqual(LD(provenance.label), "Copilot sessions · Session log")
    }

    func testPoseTransitionsShareTheBoundedManualExportHistory() throws {
        var log = PetActivityLog()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<510 {
            log.record(index.isMultiple(of: 2) ? .poseShown(.review, .nativeLive) : .poseEnded(.review, .copilotIdle),
                       surface: index < 255 ? .header : .desktop, at: base.addingTimeInterval(Double(index)))
        }
        let entries = log.entries
        XCTAssertEqual(entries.count, 500)
        XCTAssertEqual(entries.map(\.sequence), Array(UInt64(11)...510))
        XCTAssertTrue(entries.allSatisfy { $0.links.isEmpty && $0.unlinkedSources == 0 })
        let json = try PetActivityLogExport.json(entries, exportedAt: base.addingTimeInterval(511))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let rows = try XCTUnwrap(object["entries"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["sequence"] as? UInt64 }, entries.map(\.sequence))
        XCTAssertEqual(rows.filter { $0["surface"] as? String == "header" }.count, 245)
        XCTAssertEqual(rows.filter { $0["surface"] as? String == "desktop" }.count, 255)
        XCTAssertEqual(try parseCSV(PetActivityLogExport.csv(entries)).count, 501)
        XCTAssertEqual(log.entries, entries, "Explicit export does not alter retention or consume history")
    }

    func testCSVDelimitersAndFormulaEscapingRoundTripAsText() throws {
        let payloads = ["=1+1", "+2+2", "-3+3", "@SUM(1,2)", "\t=1", "\r=1", "quotes \"and, commas\"\r\nnext", ""]
        let row = payloads.map(PetActivityLogExport.quoted).joined(separator: ",") + "\r\n"
        XCTAssertEqual(try parseCSV(row), [payloads.enumerated().map { $0.offset < 6 ? "'" + $0.element : $0.element }])
        XCTAssertTrue(row.contains("\"quotes \"\"and, commas\"\"\r\nnext\""))
        XCTAssertEqual(try parseCSV(PetActivityLogExport.csv([])), [columns])
        XCTAssertTrue(row.hasSuffix("\r\n"))
    }

    // Independent reader for RFC 4180 fields; preserves embedded CRLF,
    // empty fields, and a quoted comma instead of splitting rows naively.
    private func parseCSV(_ source: String) throws -> [[String]] {
        enum Malformed: Error { case csv }
        let bytes = Array(source.utf8)
        var i = 0
        var rows: [[String]] = []
        var row: [String] = []
        while i < bytes.count {
            var field: [UInt8] = []
            if bytes[i] == 34 {
                i += 1
                var closed = false
                while i < bytes.count {
                    if bytes[i] != 34 {
                        field.append(bytes[i]); i += 1
                    } else if i + 1 < bytes.count && bytes[i + 1] == 34 {
                        field.append(34); i += 2
                    } else {
                        i += 1
                        closed = true
                        break
                    }
                }
                guard closed else { throw Malformed.csv }
            } else {
                while i < bytes.count && bytes[i] != 44 && bytes[i] != 13 {
                    guard bytes[i] != 34 && bytes[i] != 10 else { throw Malformed.csv }
                    field.append(bytes[i]); i += 1
                }
            }
            row.append(String(decoding: field, as: UTF8.self))
            guard i < bytes.count else { throw Malformed.csv }
            if bytes[i] == 44 {
                i += 1
            } else {
                guard bytes[i] == 13 && i + 1 < bytes.count && bytes[i + 1] == 10 else { throw Malformed.csv }
                rows.append(row)
                row = []
                i += 2
            }
        }
        guard row.isEmpty else { throw Malformed.csv }
        return rows
    }
}
