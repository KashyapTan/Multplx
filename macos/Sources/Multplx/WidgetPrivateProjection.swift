import Foundation

/// Rebuild the SDK result from allowed values, even for native host output.
/// No upstream strings, response metadata or unselected JSON enter the frame.
struct WidgetPrivateProjection: Codable {
    static let unavailable = Data(
        #"{"version":0,"asOf":null,"data":null,"stale":true,"reason":"unavailable","error":"Private data unavailable.","retry_after_ms":60000}"#.utf8
    )
    private static let maxInteger: Int64 = 9_007_199_254_740_991

    private enum Scalar: Codable {
        case integer(Int64)
        case flag(Bool)

        init(from decoder: Decoder) throws {
            let input = try decoder.singleValueContainer()
            if let flag = try? input.decode(Bool.self) {
                self = .flag(flag)
            } else {
                let number = try input.decode(Int64.self)
                guard (-maxInteger...maxInteger).contains(number) else { throw NativeHostError.invalidFrame }
                self = .integer(number)
            }
        }

        func encode(to encoder: Encoder) throws {
            var output = encoder.singleValueContainer()
            switch self {
            case .integer(let value): try output.encode(value)
            case .flag(let value): try output.encode(value)
            }
        }
    }

    private let data: [String: Scalar]
    private let asOf, version, retry_after_ms: Int64
    private let stale: Bool

    static func checked(_ bytes: Data, fields: [String]) throws -> Data {
        guard bytes.count <= 2048,
              let result = try? JSONDecoder().decode(Self.self, from: bytes),
              !result.stale, result.retry_after_ms == 60_000,
              (1...maxInteger).contains(result.version), (1...maxInteger).contains(result.asOf),
              !fields.isEmpty, result.data.count == fields.count, Set(result.data.keys) == Set(fields),
              result.data.keys.allSatisfy({ $0.utf8.allSatisfy { $0 < 128 } })
        else { throw NativeHostError.invalidFrame }
        return try JSONEncoder().encode(result)
    }
}
