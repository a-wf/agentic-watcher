import Foundation
import XCTest
@testable import CAMCore

final class RTKGainDecoderTests: XCTestCase {
    private let valid: [String: Any] = [
        "total_commands": 7, "total_input": 4001, "total_output": 1000,
        "total_saved": 3001, "avg_savings_pct": 75.00625
    ]

    private func payload(_ summary: [String: Any], extras: [String: Any] = [:]) throws -> Data {
        var root = extras
        root["summary"] = summary
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    private func rejected(_ data: Data, _ expected: RTKGainDecodeError,
                          file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try RTKGainDecoder.decode(data), file: file, line: line) {
            XCTAssertEqual($0 as? RTKGainDecodeError, expected, file: file, line: line)
        }
    }

    func testSupportedSummaryCopiesReportedUnitsWithoutAnotherDivisionOrInventedInvariant() throws {
        var summary = valid
        // Deliberately not input - output, and more commands than saved tokens.
        summary["total_saved"] = 1
        summary["oversized_excluded"] = 2
        summary["total_time_ms"] = 101
        summary["avg_time_ms"] = 14
        let decoded = try RTKGainDecoder.decode(payload(summary))
        XCTAssertEqual(decoded.commandsTracked, 7)
        XCTAssertEqual(decoded.estimatedInputTokens, 4001)
        XCTAssertEqual(decoded.estimatedOutputTokens, 1000)
        XCTAssertEqual(decoded.estimatedSavedTokens, 1)
        XCTAssertEqual(decoded.averageSavingsPercent, 75.00625)
        XCTAssertEqual(decoded.oversizedExcluded, 2)
    }

    func testEmptyRetainedHistoryAndNullPercentageAreSupportedNotFabricated() throws {
        let decoded = try RTKGainDecoder.decode(rtkFixture(
            "\"total_commands\":0,\"total_input\":0,\"total_output\":0,\"total_saved\":0,\"avg_savings_pct\":null"
        ))
        XCTAssertEqual(decoded.commandsTracked, 0)
        XCTAssertEqual(decoded.estimatedSavedTokens, 0)
        XCTAssertNil(decoded.averageSavingsPercent)
        XCTAssertNil(decoded.oversizedExcluded)
    }

    func testEveryRequiredFieldMustBePresentAndNullCountsAreNotZero() throws {
        for key in valid.keys.sorted() {
            var missing = valid
            missing.removeValue(forKey: key)
            rejected(try payload(missing), .missingField(key))
            if key != "avg_savings_pct" {
                missing[key] = NSNull()
                rejected(try payload(missing), .invalidField(key))
            }
        }
    }

    func testCountsRejectBooleanStringFractionNegativeAndOverflowForEveryKnownField() throws {
        let keys = ["total_commands", "total_input", "total_output", "total_saved",
                    "oversized_excluded", "total_time_ms", "avg_time_ms"]
        let invalid: [Any] = [true, false, "42", 1.25, -1, UInt64(9_007_199_254_740_993),
                              NSNull(), [], ["value": 1]]
        for key in keys {
            for value in invalid {
                var summary = valid
                summary[key] = value
                rejected(try payload(summary), .invalidField(key))
            }
        }
    }

    func testIntegerPrecisionBoundaryIsAcceptedExactlyAndLargerIntegersNeverRoundDown() throws {
        let limit: Int64 = 9_007_199_254_740_992
        let summary = try RTKGainDecoder.decode(rtkFixture(
            "\"total_commands\":\(limit),\"total_input\":\(limit - 1),\"total_output\":0,\"total_saved\":0,\"avg_savings_pct\":100"
        ))
        XCTAssertEqual(summary.commandsTracked, limit)
        XCTAssertEqual(summary.estimatedInputTokens, limit - 1)
        for invalid in ["9007199254740993", "18446744073709551615", "9007199254740993.0", "1e100"] {
            rejected(rtkFixture(
                "\"total_commands\":\(invalid),\"total_input\":0,\"total_output\":0,\"total_saved\":0,\"avg_savings_pct\":0"
            ), .invalidField("total_commands"))
        }
    }

    func testPercentAcceptsEndpointsFractionAndNullButRejectsCoercionsAndOutOfRange() throws {
        for value in [0.0, 0.125, 100.0] {
            var summary = valid
            summary["avg_savings_pct"] = value
            XCTAssertEqual(try RTKGainDecoder.decode(payload(summary)).averageSavingsPercent, value)
        }
        for value: Any in [true, false, "75", -0.01, 100.01, [], ["value": 1]] {
            var summary = valid
            summary["avg_savings_pct"] = value
            rejected(try payload(summary), .invalidField("avg_savings_pct"))
        }
        for raw in ["NaN", "Infinity", "-Infinity", "1e9999"] {
            XCTAssertThrowsError(try RTKGainDecoder.decode(rtkFixture(
                "\"total_commands\":0,\"total_input\":0,\"total_output\":0,\"total_saved\":0,\"avg_savings_pct\":\(raw)"
            )))
        }
    }

    func testUnknownForwardKeysAndHistoryContentsDoNotBecomeSummaryFields() throws {
        var summary = valid
        summary["future_version"] = ["anything": NSNull()]
        let decoded = try RTKGainDecoder.decode(payload(summary, extras: [
            "future_root": ["total_saved": 999999],
            "daily": [["total_saved": -123], "not interpreted", NSNull()],
            "weekly": [], "monthly": [true]
        ]))
        XCTAssertEqual(decoded, try RTKGainDecoder.decode(payload(valid)))
    }

    func testKnownHistorySectionsMustBeArraysAndCountBounded() throws {
        for key in ["daily", "weekly", "monthly"] {
            for value: Any in [NSNull(), [:], "[]", 0] {
                rejected(try payload(valid, extras: [key: value]), .invalidSection(key))
            }
            let maximum = [Int](repeating: 0, count: RTKGainDecoder.maxSectionCount)
            XCTAssertNoThrow(try RTKGainDecoder.decode(payload(valid, extras: [key: maximum])))
            rejected(try payload(valid, extras: [key: maximum + [0]]), .invalidSection(key))
        }
    }

    func testEmptyMalformedUnsupportedAndMissingSummaryFailHonestly() {
        for input in ["", " \t\r\n"] { rejected(Data(input.utf8), .empty) }
        for input in ["{bad", "{\"summary\":", "SYNTHETIC_PRIVATE_OUTPUT"] {
            rejected(Data(input.utf8), .notJSON)
        }
        rejected(Data("[]".utf8), .notObject)
        for input in ["{}", "{\"summary\":null}", "{\"summary\":[]}", "{\"totals\":{}}"] {
            rejected(Data(input.utf8), .missingSummary)
        }
    }

    func testByteLimitAllowsExactBoundaryAndRefusesOneByteMoreBeforeParsing() throws {
        var data = rtkFixture()
        data.append(Data(repeating: 0x20, count: RTKGainDecoder.maxBytes - data.count))
        XCTAssertNoThrow(try RTKGainDecoder.decode(data))
        data.append(0x20)
        rejected(data, .tooLarge)
        rejected(Data(repeating: 0xFF, count: RTKGainDecoder.maxBytes + 1), .tooLarge)
    }
}
