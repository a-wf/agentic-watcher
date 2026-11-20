import XCTest
@testable import CAMCore

final class PetLocalExpressionC1Tests: XCTestCase {
    func testRawLocalModelTextUsesSameStrictEventSpecificExpressionValidation() {
        for event in PetExpressionEvent.allCases {
            for expression in PetExpression.allCases {
                let text = " \n{\"expression\":\"\(expression.rawValue)\"}\t"
                XCTAssertEqual(PetExpressionResponse.expression(fromModelText: text, event: event),
                               event.allowedExpressions.contains(expression) ? expression : nil)
            }
        }
        for text in ["```json\n{\"expression\":\"focus\"}\n```", "focus", "{\"expression\":true}",
                     "{\"expression\":\"focus\",\"extra\":1}", "{\"expression\":\"unknown\"}",
                     String(repeating: " ", count: 257) + "{\"expression\":\"focus\"}"] {
            XCTAssertNil(PetExpressionResponse.expression(fromModelText: text, event: .workStarted))
        }
    }

    func testQwenChatMLWrapsOnlyBoundedPromptAndRejectsControlMarkersAndUTF8Overflow() throws {
        let prompt = try XCTUnwrap(PetExpressionPrompt.make(event: .workStarted, status: .working, sequence: [.workStarted], recent: []))
        let chat = try XCTUnwrap(PetExpressionLocalPrompt.qwenChatML(prompt))
        XCTAssertEqual(chat, "<|im_start|>system\nYou are a helpful assistant.<|im_end|>\n<|im_start|>user\n\(prompt)<|im_end|>\n<|im_start|>assistant\n")
        XCTAssertNotNil(PetExpressionLocalPrompt.qwenChatML(String(repeating: "a", count: 1_024)))
        for invalid in ["", "<|im_start|>", "synthetic|>end", String(repeating: "a", count: 1_025),
                        String(repeating: "é", count: 513)] {
            XCTAssertNil(PetExpressionLocalPrompt.qwenChatML(invalid))
        }
    }
}
