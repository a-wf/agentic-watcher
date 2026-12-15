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

        let cases: [(String?, String)] = [
            ("child-model", "Observed model: child-model"),
            ("  child-model \n", "Observed model: child-model"),
            ("**literal-model**", "Observed model: **literal-model**"),
            ("auto", "Observed model: auto"),
            (nil, "model not reported"),
            ("", "model not reported"),
            (" \n\t ", "model not reported"),
            ("\0\u{1b}", "model not reported")
        ]
        for state in InvocationState.allCases {
            for (model, expected) in cases {
                let row = invocationRow(state: state, model: model)
                assert(row.checkedModelLabel() == expected,
                       "\(state): the chip must use only this invocation's model, or report its absence")
                assert(row.checkedModelHelp().contains("Auto alone does not identify a concrete model."))
                assert(row.checkedModelHelp().contains("Historical configuration match is unavailable."))
            }
        }

        let origins: [(ModelSelectionOrigin, String, String)] = [
            (.sessionInheritance, "Session inheritance", "继承会话"),
            (.explicitOverride, "Explicit override", "显式覆盖"),
            (.configuredRequired, "Configured requirement", "配置的必选项"),
            (.configuredPreference, "Configured preference", "配置的偏好项"),
            (.agentDefinitionDefault, "Agent definition default", "代理定义默认值"),
            (.unknown, "Unknown", "未知")
        ]
        for (locale, isEnglish) in [(UILanguage.english, true), (.simplifiedChinese, false)] {
            Localization.language = locale
            for (origin, en, zh) in origins {
                let row = invocationRow(state: .completed, model: "terminal-model", startObserved: true,
                                        startModel: " auto\n", origin: origin)
                assert(row.checkedModelLabel() == (isEnglish
                       ? "Observed model: terminal-model" : "运行模型：terminal-model"))
                assert(row.checkedSelectionOriginLabel() == (isEnglish
                       ? "Start event observed · selection origin for auto: \(en)"
                       : "已观察到开始事件 · auto 的选择来源：\(zh)"),
                       "Origin and literal auto must be attached to the start, not the terminal model")
                assert(row.checkedSelectionOriginHelp().contains(isEnglish
                       ? "does not prove the historical configuration or Fusion participation"
                       : "不能证明历史配置或 Fusion 是否参与"))
                assert(row.checkedSelectionOriginHelp().contains(isEnglish
                       ? "a different terminal model may be shown above" : "上方可能显示不同的结束事件模型"))
                assert(row.checkedModelHelp().contains(isEnglish
                       ? "terminal model takes precedence" : "结束事件模型优先"))
                assert(row.checkedModelHelp().contains(isEnglish
                       ? "Historical configuration match is unavailable" : "无法判断与历史配置是否匹配"))
            }
            for state in [InvocationState.completed, .unmatchedCompleted] {
                let uncaptured = invocationRow(state: state, model: "legacy-terminal")
                assert(uncaptured.checkedSelectionOriginLabel() == (isEnglish
                       ? "Start-event details not observed · selection origin unknown"
                       : "未观察到开始事件详情 · 选择来源未知"))
                assert(uncaptured.checkedSelectionOriginHelp().contains(isEnglish
                       ? "does not establish whether a start event occurred" : "不能确定是否发生过开始事件"))
            }
            let emptyStart = invocationRow(state: .completed, model: "legacy-terminal", startObserved: true)
            assert(emptyStart.checkedSelectionOriginLabel() == (isEnglish
                   ? "Start event observed · selection origin: Not recorded" : "已观察到开始事件 · 选择来源：未记录"),
                   "With the same lifecycle and nil fields, only the captured flag distinguishes these cases")
            assert(emptyStart.checkedSelectionOriginHelp().contains(isEnglish
                   ? "The start event was observed." : "已观察到开始事件。"))
            let originWithoutModel = invocationRow(state: .open, model: nil, startObserved: true,
                                                   startModel: "\0\n", origin: .explicitOverride)
            assert(originWithoutModel.checkedModelLabel() == (isEnglish ? "model not reported" : "未报告模型"))
            assert(originWithoutModel.checkedSelectionOriginLabel() == (isEnglish
                   ? "Start event observed · selection origin: Explicit override" : "已观察到开始事件 · 选择来源：显式覆盖"))
            let modelWithoutOrigin = invocationRow(state: .open, model: "auto", startObserved: true, startModel: "auto")
            assert(modelWithoutOrigin.checkedModelLabel() == (isEnglish ? "Observed model: auto" : "运行模型：auto"))
            assert(modelWithoutOrigin.checkedSelectionOriginLabel() == (isEnglish
                   ? "Start event observed · selection origin for auto: Not recorded" : "已观察到开始事件 · auto 的选择来源：未记录"))
        }

        let observedModel = "gpt-5.3"
        assert(
            L("Selected model (observed): {0}", observedModel) == "已观察到所选模型：\(observedModel)"
        )
        assert(
            L("Observed from session.start or session.model_change selected-model records; this is not evidence of Fusion participation.")
                == "观察到的 session.start 或 session.model_change 所选模型记录；这不能作为 Fusion 参与情况的证据。"
        )
        assert(L("Cost unavailable · unattributed") == "费用不可用 · 未归属")
        assert(
            L("Watcher cannot attribute cost to this sub-agent because no proven usage-call-to-invocation association is available.")
                == "由于没有经过验证的用量调用与子代理运行关联，Watcher 无法将费用归属到此子代理。"
        )
        print("PASS invocation-model")
    }

    private static func invocationRow(
        state: InvocationState, model: String?, startObserved: Bool = false,
        startModel: String? = nil, origin: ModelSelectionOrigin? = nil
    ) -> InvocationRow {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let invocation = InvocationSnapshot(
            id: "synthetic-child", ordinal: 1, agentName: "tester", agentDisplayName: nil, model: model,
            state: state, shutdownRecordedAfterStart: false, repeatedLifecycleRecords: false,
            startedAt: now, endedAt: state == .open ? nil : now,
            selfReportedDurationMs: nil, selfReportedTotalTokens: nil, spawningToolStartObserved: false,
            agentDescription: .notCaptured, taskTitle: .notCaptured, assignment: .notCaptured,
            startRecordModel: startModel, startSelectionOrigin: origin, startMetadataObserved: startObserved
        )
        return InvocationRow(invocation: invocation, isLast: true, now: now)
    }
}
