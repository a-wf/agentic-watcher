import Foundation

/// Built-in **synthetic** fixture for FIXTURE mode.
///
/// Hand-written from the candidate event type names and the `data.toolCallId`
/// key in the pinned SDK documentation (collector contract S3). It was NOT
/// sampled, copied, or derived from any local Copilot data, and it is not
/// evidence of the on-disk format. Every identifier is an obvious placeholder.
///
/// It intentionally covers: a matched completion with its spawning tool start,
/// a matched failure, an open invocation, an unmatched terminal, an
/// unrecognized type, a malformed line, and an incomplete trailing record.
public enum SyntheticFixture {
    public static let lines: [String] = [
        #"{"type":"synthetic.unrecognized","data":{}}"#,
        #"{"type":"tool.execution_start","data":{"toolCallId":"SYNTHETIC-A"}}"#,
        #"{"type":"subagent.started","data":{"toolCallId":"SYNTHETIC-A"}}"#,
        #"{"type":"subagent.completed","data":{"toolCallId":"SYNTHETIC-A"}}"#,
        #"{"type":"tool.execution_start","data":{"toolCallId":"SYNTHETIC-B"}}"#,
        #"{"type":"subagent.started","data":{"toolCallId":"SYNTHETIC-B"}}"#,
        #"{"type":"subagent.failed","data":{"toolCallId":"SYNTHETIC-B"}}"#,
        #"{"type":"subagent.started","data":{"toolCallId":"SYNTHETIC-C"}}"#,
        #"{"type":"subagent.completed","data":{"toolCallId":"SYNTHETIC-D"}}"#,
        #"SYNTHETIC malformed record"#
    ]

    /// Newline-terminated records followed by one deliberately unterminated record.
    public static var data: Data {
        let body = lines.map { $0 + "\n" }.joined()
        let tail = #"{"type":"subagent.started","data":{"toolCallId":"SYNTHETIC-E"}}"#
        return Data((body + tail).utf8)
    }
}
