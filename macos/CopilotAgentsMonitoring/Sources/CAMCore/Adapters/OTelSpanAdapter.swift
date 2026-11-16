import Foundation

/// Candidate adapter for `~/.copilot/otel/copilot-otel-*.jsonl`.
///
/// **Schema status: unverified.** The local file format has not been
/// confirmed. This adapter accepts, per line, either a single span object or
/// an OTLP-JSON envelope (`resourceSpans[].scopeSpans[].spans[]`), with
/// attributes as a plain object or OTLP key/value array. Token and model
/// attribute names are candidates from the OpenTelemetry GenAI semantic
/// conventions; alternatives are tried in a fixed order. Anything else is
/// counted as unrecognized, and metrics/logs are ignored on purpose (token
/// metrics overlap span usage and would double count).
///
/// Measured usage is taken only from chat spans (`gen_ai.operation.name ==
/// "chat"`, or a span name `chat`/`chat …` when the operation attribute is
/// absent). Usage on other spans (e.g. `invoke_agent`) is ignored and counted,
/// because such spans may aggregate their children.
///
/// Session attribution uses only an explicit attribute value
/// (`gen_ai.conversation.id`, then `session.id`) that passes the session-key
/// character policy. Whether that value equals a session-state directory name
/// is unknown; the UI joins only on exact equality and otherwise shows the
/// usage as not matched to a session. No timestamp/name/order inference.
enum OTelSpanAdapter {
    static let maxSpansPerRecord = 10_000
    static let maxAttributes = 1_024

    static let inputKeys = ["gen_ai.usage.input_tokens", "gen_ai.usage.prompt_tokens"]
    static let outputKeys = ["gen_ai.usage.output_tokens", "gen_ai.usage.completion_tokens"]
    static let cacheReadKeys = ["gen_ai.usage.cache_read.input_tokens", "gen_ai.usage.cache_read_input_tokens"]
    static let cacheWriteKeys = [
        "gen_ai.usage.cache_creation.input_tokens",
        "gen_ai.usage.cache_creation_input_tokens",
        "gen_ai.usage.cache_write_input_tokens"
    ]
    static let reasoningKeys = ["gen_ai.usage.reasoning.output_tokens", "gen_ai.usage.reasoning_tokens"]
    static let sessionKeys = ["gen_ai.conversation.id", "session.id"]

    static func apply(
        _ object: [String: Any],
        delta: inout IngestDelta,
        dedup: inout BoundedFIFOMap<String, Bool>,
        counters: inout SourceCounters
    ) {
        if let resourceSpans = object["resourceSpans"] as? [Any] {
            counters.recognized += 1
            var budget = maxSpansPerRecord
            for resource in resourceSpans {
                guard let resource = resource as? [String: Any] else { continue }
                let scopes = (resource["scopeSpans"] as? [Any]) ?? (resource["instrumentationLibrarySpans"] as? [Any]) ?? []
                for scope in scopes {
                    guard let spans = (scope as? [String: Any])?["spans"] as? [Any] else { continue }
                    for span in spans {
                        guard budget > 0 else {
                            // Remaining spans in this record are skipped and
                            // the record is counted so coverage is partial.
                            counters.cappedRecords += 1
                            return
                        }
                        budget -= 1
                        if let span = span as? [String: Any] {
                            applySpan(span, delta: &delta, dedup: &dedup, counters: &counters)
                        }
                    }
                }
            }
            return
        }
        if isIgnoredTelemetry(object) {
            counters.recognized += 1
            counters.ignoredTelemetry += 1
            return
        }
        if object["name"] is String, traceId(object) != nil, spanId(object) != nil {
            counters.recognized += 1
            applySpan(object, delta: &delta, dedup: &dedup, counters: &counters)
            return
        }
        counters.unrecognized += 1
    }

    private static func applySpan(
        _ span: [String: Any],
        delta: inout IngestDelta,
        dedup: inout BoundedFIFOMap<String, Bool>,
        counters: inout SourceCounters
    ) {
        var attributesCapped = false
        let attributes = flattenAttributes(span["attributes"], capped: &attributesCapped)
        if attributesCapped { counters.cappedRecords += 1 }
        var totals = UsageTotals()
        totals.facts = 1
        totals.input.add(firstCount(attributes, inputKeys))
        totals.output.add(firstCount(attributes, outputKeys))
        guard !totals.input.isUnknown || !totals.output.isUnknown else { return } // no usage on this span

        let operation = attributes["gen_ai.operation.name"] as? String
        let name = span["name"] as? String ?? ""
        let isChat = operation.map { $0 == "chat" } ?? (name == "chat" || name.hasPrefix("chat "))
        guard isChat else {
            counters.nonChatUsageIgnored += 1
            return
        }

        if let trace = traceId(span), let spanID = spanId(span) {
            let identity = trace + ":" + spanID
            if dedup.contains(identity) {
                counters.duplicates += 1
                return
            }
            dedup.set(identity, true)
        } else {
            counters.missingIdentifier += 1
        }

        totals.cacheRead.add(firstCount(attributes, cacheReadKeys))
        totals.cacheWrite.add(firstCount(attributes, cacheWriteKeys))
        totals.reasoning.add(firstCount(attributes, reasoningKeys))
        let model = JSONFields.label(attributes["gen_ai.response.model"]) ?? JSONFields.label(attributes["gen_ai.request.model"])
        let session = sessionKeys.lazy.compactMap { JSONFields.sessionKey(attributes[$0]) }.first ?? ""
        let time = spanTime(span, end: true) ?? spanTime(span, end: false)

        counters.usageFacts += 1
        delta.addUsage(totals, key: UsageKey(
            hourBucket: UsageKey.bucket(for: time),
            sessionKey: session,
            model: model ?? "",
            basis: .otelChatSpan
        ))
    }

    // MARK: - Shape helpers

    private static func isIgnoredTelemetry(_ object: [String: Any]) -> Bool {
        if object["resourceMetrics"] != nil || object["resourceLogs"] != nil { return true }
        if let type = object["type"] as? String, type == "metric" || type == "log" { return true }
        return object["descriptor"] != nil && object["dataPoints"] != nil
    }

    static func traceId(_ span: [String: Any]) -> String? {
        let context = (span["spanContext"] as? [String: Any]) ?? (span["context"] as? [String: Any])
        return identifier(span["traceId"]) ?? identifier(span["trace_id"])
            ?? identifier(context?["traceId"]) ?? identifier(context?["trace_id"])
    }

    static func spanId(_ span: [String: Any]) -> String? {
        let context = (span["spanContext"] as? [String: Any]) ?? (span["context"] as? [String: Any])
        return identifier(span["spanId"]) ?? identifier(span["span_id"])
            ?? identifier(context?["spanId"]) ?? identifier(context?["span_id"])
            ?? identifier(span["id"])
    }

    private static func identifier(_ value: Any?) -> String? {
        JSONFields.identifier(value, maxBytes: 128)
    }

    private static func spanTime(_ span: [String: Any], end: Bool) -> Date? {
        let nanosKey = end ? "endTimeUnixNano" : "startTimeUnixNano"
        let timeKey = end ? "endTime" : "startTime"
        return JSONFields.unixNanos(span[nanosKey])
            ?? JSONFields.hrTime(span[timeKey])
            ?? JSONFields.isoDate(span[timeKey])
    }

    private static func firstCount(_ attributes: [String: Any], _ keys: [String]) -> Int64? {
        for key in keys {
            if let value = attributes[key] { return JSONFields.count(value) }
        }
        return nil
    }

    /// Plain object, or OTLP `[{key, value: {intValue|stringValue|…}}]`.
    /// Only the first `maxAttributes` OTLP entries are read; `capped` is set
    /// when more were present.
    static func flattenAttributes(_ value: Any?, capped: inout Bool) -> [String: Any] {
        if let object = value as? [String: Any] { return object }
        guard let list = value as? [Any] else { return [:] }
        if list.count > maxAttributes { capped = true }
        var out: [String: Any] = [:]
        for item in list.prefix(maxAttributes) {
            guard let pair = item as? [String: Any], let key = pair["key"] as? String,
                  let wrapped = pair["value"] as? [String: Any] else { continue }
            if let v = wrapped["stringValue"] { out[key] = v }
            else if let v = wrapped["intValue"] { out[key] = v }
            else if let v = wrapped["doubleValue"] { out[key] = v }
            else if let v = wrapped["boolValue"] { out[key] = v }
        }
        return out
    }
}
