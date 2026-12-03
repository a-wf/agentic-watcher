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
            XCTAssertTrue(texts(in: content).contains(title))
            let actualSections = values(of: SectionTitle.self, in: content).map(\.text)
            for section in sections { XCTAssertTrue(actualSections.contains(section), "Missing section: \(section)") }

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
