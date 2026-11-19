import Foundation
@testable import CAMCore

/// Value-only checks against the complete production InvocationRow compiled by
/// PresentationHelpersTests. No AppModel, real source discovery, or window.
@main
enum InvocationModelChecks {
    static func main() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // A proven RTK parent link must never leak into any child lifecycle.
        // Decode the real producer's fixture, then execute the complete
        // production InvocationRow's pure accessibility/model properties.
        let export = try! CopilotSRTKExportDecoder.decode(Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        let linkedParent = CopilotSRTKSessionBadges.links(
            snapshot: CopilotSRTKExportSnapshot(publications: [export], checkedAt: now, folderPresent: true),
            latestRefreshSucceeded: true, now: export.publishedAt
        )
        assert(linkedParent["aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"]?.runs.count == 1)
        let cases: [(String?, String)] = [
            ("child-model", "child-model"),
            ("  child-model \n", "child-model"),
            ("**literal-model**", "**literal-model**"),
            (nil, "model not reported"),
            ("", "model not reported"),
            (" \n\t ", "model not reported"),
            ("\0\u{1b}", "model not reported")
        ]
        for state in InvocationState.allCases {
            for (model, expected) in cases {
                let invocation = InvocationSnapshot(
                    id: "synthetic-child", ordinal: 1, agentName: "tester", agentDisplayName: nil, model: model,
                    state: state, shutdownRecordedAfterStart: false, repeatedLifecycleRecords: false,
                    startedAt: now, endedAt: state == .open ? nil : now,
                    selfReportedDurationMs: nil, selfReportedTotalTokens: nil, spawningToolStartObserved: false,
                    agentDescription: .notCaptured, taskTitle: .notCaptured, assignment: .notCaptured
                )
                let row = InvocationRow(invocation: invocation, isLast: true, now: now)
                assert(row.checkedModelLabel() == expected,
                       "\(state): the chip must use only this invocation's model, or report its absence")
                assert(!row.checkedTitleAccessibility().localizedCaseInsensitiveContains("rtk"),
                       "\(state): a parent's proven RTK link must never mark this child")
            }
        }
        print("PASS invocation-model")
    }
}
