import CAMCore
import Foundation
import SwiftUI
import XCTest
@testable import CopilotAgentsMonitoring

final class GettingStartedHelpTests: XCTestCase {
    func testNativeSettingsAndPetsWireTheHelpSurfaces() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CopilotAgentsMonitoring")
        // Inspect only the two wiring points; instantiating the actual app or
        // Pets model here would involve AppKit lifecycle or real preferences.
        let app = try String(contentsOf: sources.appendingPathComponent("CopilotAgentsMonitoringApp.swift"), encoding: .utf8)
        XCTAssertNotNil(app.range(of: #"\bSettings\s*\{\s*GettingStartedHelpView\(\)\s*\}"#,
                                options: .regularExpression))
        let pets = try String(contentsOf: sources.appendingPathComponent("Pets/PetObserverSection.swift"), encoding: .utf8)
        XCTAssertNotNil(pets.range(of: #"ObserverSupportSetupView\(liveStatus:\s*status,\s*showsPlacement:\s*false\)"#,
                                 options: .regularExpression))
    }

    @MainActor
    func testHelpBodyAndSharedChecklistRespondToInterfaceLanguageWithoutClaimingLiveFeed() throws {
        let language = InterfaceLanguage.shared
        let previous = language.language
        let previousLookup = Localization.language
        defer {
            language.apply(previous)
            Localization.language = previousLookup
        }
        let help = GettingStartedHelpView()

        for (locale, title, sections, settings, loading, feed, direction, connected) in [
            (UILanguage.english, "Getting Started & Help",
             ["Observer setup", "Using the panel", "Tokens and cost", "Privacy", "Troubleshooting"],
             "Copilot settings", "Load in Copilot", "Live feed", "The Observer line on the Pets page", "Live feed: Connected"),
            (.simplifiedChinese, "入门与帮助",
             ["观察器设置", "使用面板", "Token 与费用", "隐私", "疑难解答"],
             "Copilot 设置", "在 Copilot 中加载", "实时数据流", "宠物页面上的“观察器”一行", "实时数据流：已连接"),
        ] {
            language.apply(locale)
            let scroll = try XCTUnwrap(values(of: HelpScrollContent.self, in: help.body).first)
            let content = scroll.helpContent
            let text = texts(in: content)
            XCTAssertTrue(text.contains(title))
            let actualSections = values(of: SectionTitle.self, in: content).map(\.text)
            for section in sections { XCTAssertTrue(actualSections.contains(section), "Missing section: \(section)") }

            let paragraphs = values(of: [(offset: Int, element: String)].self, in: content).flatMap { $0.map(\.element) }
            let guidance = locale == .english
                ? ["gear at the bottom of Agents or Tokens to open Agents settings", "not whether all logs were read",
                   "No telemetry is uploaded.", "only when you ask it to",
                   "not proof of historical configuration or Fusion participation",
                   "Auto alone does not identify a concrete model; configuration match is unavailable",
                   "OpenTelemetry chat spans, recorded per-token prices and checkpoints; coverage can differ"]
                : ["底部的齿轮打开“代理”页设置", "并不表示所有日志都已读取", "不会上传任何遥测数据", "只在你要求时使用网络",
                   "不能证明历史配置或 Fusion 是否参与", "仅凭 Auto 无法确定具体模型；无法判断配置是否匹配",
                   "OpenTelemetry 聊天跨度、记录的每 token 价格和检查点进行估算；覆盖范围可能不同"]
            for phrase in guidance {
                XCTAssertTrue(paragraphs.contains { $0.contains(phrase) }, "Missing Help guidance: \(phrase)")
            }
            let placementDisclaimer = locale == .english
                ? "do not prove that a feed is connected or that writes have stopped"
                : "都不能证明数据流已连接或已停止写入"
            XCTAssertTrue(text.contains { $0.contains(placementDisclaimer) })

            let checklist = try XCTUnwrap(values(of: ObserverSupportSetupView.self, in: content).first)
            let helpSteps = texts(in: checklist.body)
            XCTAssertTrue(helpSteps.contains { $0.hasPrefix(settings) })
            XCTAssertTrue(helpSteps.contains(loading))
            XCTAssertTrue(helpSteps.contains(feed))
            XCTAssertTrue(helpSteps.contains { $0.contains(direction) })
            XCTAssertFalse(helpSteps.contains(connected))

            let pets = ObserverSupportSetupView(liveStatus: .connected(live: 1, logOnly: 0), showsPlacement: false)
            let petSteps = texts(in: pets.body)
            XCTAssertTrue(petSteps.contains(connected))
            XCTAssertFalse(petSteps.contains { $0.contains(direction) })

            let frame = PetActivityFrame(sessions: [], ingestionPaused: false, native: .init(directory: .available))
            let status = PetObserverStatus.resolve(desired: true, frame: frame, now: Date())
            XCTAssertEqual(status, .waiting)
            let waiting = texts(in: ObserverSupportSetupView(liveStatus: status, showsPlacement: false).body)
            let waitingDetail = locale == .english
                ? "No live observer feed confirmed. The pet uses session logs when available."
                : "尚未确认有实时观察器数据流。会话日志可用时，宠物会使用这些日志。"
            XCTAssertTrue(waiting.contains(waitingDetail))
            XCTAssertFalse(waiting.contains(connected))
        }
    }

    private func texts(in value: Any) -> [String] {
        values(of: Text.self, in: value).flatMap { values(of: String.self, in: $0) }
    }

    // Visit stored view-builder values, not the AppKit host, dynamic view
    // graph, or private SwiftUI field names. Depth cap bounds traversal.
    private func values<T>(of type: T.Type, in value: Any, depth: Int = 24) -> [T] {
        if let match = value as? T { return [match] }
        guard depth > 0 else { return [] }
        return Mirror(reflecting: value).children.flatMap { values(of: type, in: $0.value, depth: depth - 1) }
    }
}

private protocol HelpScrollContent {
    var helpContent: Any { get }
}

extension ScrollView: HelpScrollContent {
    fileprivate var helpContent: Any { content }
}
