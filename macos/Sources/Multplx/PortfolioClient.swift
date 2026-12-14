import Foundation
import ImageIO

enum PortfolioRuntime {
    // Retained for preference model initializers. Child process environment
    // and executable discovery are never supplied by a workspace view.
    static let environment: [String: String] = [:]
}

enum PortfolioEndpoint {
    // Existing read-only archives may contain encoded artifact routes.
    // They are never used as a network endpoint by the native client.
    static func isArtifactRoute(_ route: String) -> Bool {
        let segments = route.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count >= 4, segments[0].isEmpty, segments[1] == "artifact" else { return false }
        if segments[2] == "ref" {
            let token = segments[3]
            return segments.count == 4 && token.utf8.count == 64 && token.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            }
        }
        guard segments[2] == "data" || segments[2] == "docs" else { return false }
        return segments.dropFirst(3).allSatisfy { segment in
            guard segment.utf8.allSatisfy(isEncodedComponentByte),
                  let decoded = segment.removingPercentEncoding, !decoded.isEmpty,
                  decoded != ".", decoded != ".." else { return false }
            return !decoded.unicodeScalars.contains {
                $0 == "/" || $0 == "\\" || CharacterSet.controlCharacters.contains($0)
            }
        }
    }

    private static func isEncodedComponentByte(_ value: UInt8) -> Bool {
        switch value {
        case 48...57, 65...90, 97...122, 33, 37, 39...42, 45...46, 95, 126: true
        default: false
        }
    }

}

struct EvidenceRead: Encodable, Sendable {
    let target: NativeTarget
    let evidenceID: String
}

struct EvidenceContent: Decodable, Sendable {
    let evidenceID: String
    let text: String
    let truncated: Bool
    enum CodingKeys: String, CodingKey { case evidenceID = "evidence_id", text, truncated }
}

enum ArtifactPreview: Sendable {
    case text(String)
    case image(CGImage)

    static func thumbnail(_ data: Data) throws -> Self {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg"].contains(type),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
              ] as CFDictionary) else { throw PortfolioError.artifactIsBinary }
        return .image(image)
    }
}
