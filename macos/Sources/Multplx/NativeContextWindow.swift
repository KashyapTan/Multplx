import Foundation

struct NativeUsage: Codable, Equatable, Sendable {
    let inputTokens, outputTokens: UInt64
    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens", outputTokens = "output_tokens"
    }
}

struct NativeCompaction: Codable, Equatable, Sendable {
    let id, status, message: String
}

/// One provider observation bound to the containing agent's session and execution.
struct NativeContextWindow: Codable, Equatable, Sendable {
    let usedTokens, capacityTokens: UInt64

    enum CodingKeys: String, CodingKey {
        case usedTokens = "used_tokens", capacityTokens = "capacity_tokens"
    }

    init?(usedTokens: UInt64, capacityTokens: UInt64) {
        guard capacityTokens > 0, usedTokens <= capacityTokens else { return nil }
        self.usedTokens = usedTokens
        self.capacityTokens = capacityTokens
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = try Self(usedTokens: fields.decode(UInt64.self, forKey: .usedTokens),
                                   capacityTokens: fields.decode(UInt64.self, forKey: .capacityTokens)) else {
            throw DecodingError.dataCorruptedError(forKey: .capacityTokens, in: fields,
                                                   debugDescription: "Invalid context window")
        }
        self = value
    }

    var remainingTokens: UInt64 { capacityTokens - usedTokens }
    var usedFraction: Double { Double(usedTokens) / Double(capacityTokens) }
}

extension NativeContextWindow {
    // Round once without overflowing even for the largest provider counters.
    var roundedPercent: UInt64 {
        let (whole, remainder) = capacityTokens.dividingFullWidth(usedTokens.multipliedFullWidth(by: 100))
        return remainder >= capacityTokens - remainder ? whole + 1 : whole
    }

    var percentageLabel: String {
        if roundedPercent == 0 && usedTokens > 0 { return "<1%" }
        if roundedPercent == 100 && remainingTokens > 0 { return ">99%" }
        return "\(roundedPercent)%"
    }

    func tokenSummary(locale: Locale = .current) -> String {
        let format = IntegerFormatStyle<UInt64>.number.locale(locale)
        let capacity: String
        if capacityTokens.isMultiple(of: 1_000_000) {
            capacity = (capacityTokens / 1_000_000).formatted(format) + "M"
        } else if capacityTokens.isMultiple(of: 1_000) {
            capacity = (capacityTokens / 1_000).formatted(format) + "K"
        } else {
            capacity = capacityTokens.formatted(format)
        }
        return "\(usedTokens.formatted(format))/\(capacity) tokens (\(percentageLabel))"
    }

    var spokenUsage: String {
        "\(usedTokens.formatted()) of \(capacityTokens.formatted()) tokens used, \(percentageLabel)"
    }
}

extension KeyedDecodingContainer {
    // Optional display telemetry must never invalidate the rest of the conversation.
    func decodeIfPresent(_ type: NativeContextWindow.Type, forKey key: Key) throws -> NativeContextWindow? {
        try? decode(type, forKey: key)
    }
}

extension NativeAgent {
    var contextWindow: NativeContextWindow? {
        guard let reportedContext, let actualModel, !actualModel.isEmpty,
              target.sessionID?.isEmpty == false, !target.executionID.isEmpty,
              questionAccountMatches != false,
              requestedModel == nil || requestedModel == actualModel,
              preferences?.model == nil || preferences?.model == actualModel,
              turnVerification == nil || turnVerification == "awaiting_exit" else { return nil }
        return reportedContext
    }
}
