import Foundation
@testable import CAMCore

/// Value-only checks against the complete production InvocationRow compiled by
/// PresentationHelpersTests. No AppModel, real source discovery, or window.
@main
enum InvocationModelChecks {
    static func main() {
        let previousLanguage = Localization.language
        defer { Localization.language = previousLanguage }
        Localization.language = .english

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cases: [(String?, String)] = [
            ("child-model", "Self-reported model: child-model"),
            ("  child-model \n", "Self-reported model: child-model"),
            ("**literal-model**", "Self-reported model: **literal-model**"),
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
                if expected == "model not reported" {
                    assert(row.checkedModelHelp() == "No sub-agent model was reported.")
                } else {
                    assert(row.checkedModelHelp() == "Self-reported model; not a Fusion-selected model.")
                }
            }
        }

        Localization.language = .simplifiedChinese
        let observedModel = "gpt-5.3"
        assert(
            L("Fusion: Not recorded · Unverified") == "Fusion：未记录 · 未验证"
        )
        assert(
            L("Unverified: Workbench v3.0–v3.3 persistent run/task reports do not record actual Fusion participation; Auto, model name, and advisory pool/profile cannot establish it.")
                == "未验证：Workbench v3.0–v3.3 的持久化运行/任务报告未记录实际的 Fusion 参与情况；Auto、模型名称和建议性池/配置文件无法证明是否使用了 Fusion。"
        )
        assert(
            L("Selected model (observed): {0}", observedModel) == "已观察到所选模型：\(observedModel)"
        )
        assert(
            L("Observed from session.start or session.model_change selected-model records; this is not evidence of Fusion participation.")
                == "观察到的 session.start 或 session.model_change 所选模型记录；这不能作为 Fusion 参与情况的证据。"
        )

        let localizedInvocation = InvocationSnapshot(
            id: "localized-child", ordinal: 1, agentName: "tester", agentDisplayName: nil, model: observedModel,
            state: .completed, shutdownRecordedAfterStart: false, repeatedLifecycleRecords: false,
            startedAt: now, endedAt: now, selfReportedDurationMs: nil, selfReportedTotalTokens: nil,
            spawningToolStartObserved: false, agentDescription: .notCaptured, taskTitle: .notCaptured,
            assignment: .notCaptured
        )
        let localizedRow = InvocationRow(invocation: localizedInvocation, isLast: true, now: now)
        assert(localizedRow.checkedModelLabel() == "自报模型：\(observedModel)")
        assert(localizedRow.checkedModelHelp() == "子代理自报的模型；不是由 Fusion 选择的模型。")

        let missingModel = InvocationSnapshot(
            id: "missing-model", ordinal: 2, agentName: "tester", agentDisplayName: nil, model: nil,
            state: .open, shutdownRecordedAfterStart: false, repeatedLifecycleRecords: false,
            startedAt: nil, endedAt: nil, selfReportedDurationMs: nil, selfReportedTotalTokens: nil,
            spawningToolStartObserved: false, agentDescription: .notCaptured, taskTitle: .notCaptured,
            assignment: .notCaptured
        )
        let missingRow = InvocationRow(invocation: missingModel, isLast: true, now: now)
        assert(missingRow.checkedModelLabel() == "未报告模型")
        assert(missingRow.checkedModelHelp() == "未报告子代理模型。")
        assert(L("Cost unavailable · unattributed") == "费用不可用 · 未归属")
        assert(
            L("Watcher cannot attribute cost to this sub-agent because no proven usage-call-to-invocation association is available.")
                == "由于没有经过验证的用量调用与子代理运行关联，Watcher 无法将费用归属到此子代理。"
        )
        print("PASS invocation-model")
    }
}
