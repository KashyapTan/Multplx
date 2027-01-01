import Foundation

/// These are one-use local documents. No installation identifiers, file paths
/// or native capabilities go into the URLs, page source or bridge envelopes.
struct WidgetFrameDocument {
    static let scheme = "mx-widget"
    static let rules = #"""
    [
      {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^mx-widget://","resource-type":["document"]},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^data:image/","resource-type":["image"]},"action":{"type":"ignore-previous-rules"}}
    ]
    """#

    let url: URL
    let main: Bool
    let bytes: Data

    init?() {
        guard let url = URL(string: "\(Self.scheme)://shell/\(UUID().uuidString)") else { return nil }
        self.url = url
        main = true
        bytes = Data("<!doctype html><meta charset=utf-8><title>Widgets</title><body></body>".utf8)
    }

    init?(html: String, sdk: String, challenge: UUID) {
        guard let url = URL(string: "\(Self.scheme)://frame/\(UUID().uuidString)") else { return nil }
        self.url = url
        main = false
        // The SDK claims a channel before running ANY authored markup. The
        // self-contained document may run inline code only inside this frame.
        bytes = Data("""
        <!doctype html><meta charset=utf-8>
        <script data-challenge="\(challenge.uuidString)">\(sdk)</script>
        \(html)
        """.utf8)
    }

    var headers: [String: String] {
        let common = "default-src 'none'; base-uri 'none'; form-action 'none'; connect-src 'none'; "
            + "worker-src 'none'; object-src 'none'; style-src 'unsafe-inline'; "
        let policy = main
            ? "frame-src \(Self.scheme):; script-src 'none'"
            : "sandbox allow-scripts; frame-src 'none'; script-src 'unsafe-inline'; img-src data:"
        return [
            "Content-Type": "text/html; charset=utf-8",
            "Content-Security-Policy": common + policy,
            "Permissions-Policy": "camera=(), microphone=(), geolocation=(), display-capture=(), "
                + "payment=(), fullscreen=(), clipboard-write=(), clipboard-read=(), autoplay=()",
            "Cache-Control": "no-store",
            "Referrer-Policy": "no-referrer",
            "X-Content-Type-Options": "nosniff",
            "X-DNS-Prefetch-Control": "off"
        ]
    }
}

/// A URL is valid for exactly one initial navigation, scheme load and
/// response, in that order. Removing a mount revokes every outstanding step.
struct WidgetFrameLoads {
    private var documents: [URL: WidgetFrameDocument] = [:]
    private var approved = Set<URL>()
    private var responses: [URL: Bool] = [:]

    mutating func insert(_ document: WidgetFrameDocument) { documents[document.url] = document }

    mutating func remove(_ url: URL) {
        documents[url] = nil
        approved.remove(url)
        responses[url] = nil
    }

    mutating func allow(_ request: URLRequest, main: Bool?, sourceIsMain: Bool, loadingShell: URL?) -> Bool {
        guard request.httpMethod == "GET", let url = request.url, let document = documents[url],
              main == document.main else { return false }
        if let loadingShell {
            // The initial native load can report a non-main source.
            // No frame exists yet that can authorize a child navigation.
            guard document.main, url == loadingShell else { return false }
        } else {
            guard !document.main, sourceIsMain else { return false }
        }
        return approved.insert(url).inserted
    }

    mutating func consume(_ request: URLRequest) -> WidgetFrameDocument? {
        guard request.httpMethod == "GET", let url = request.url, approved.remove(url) != nil,
              let document = documents.removeValue(forKey: url) else { return nil }
        responses[url] = document.main
        return document
    }

    mutating func allowResponse(_ url: URL?, main: Bool) -> Bool {
        guard let url, responses[url] == main else { return false }
        responses[url] = nil
        return true
    }
}

struct WidgetFrameMessage {
    enum Kind: String { case ready, error, heartbeat, request }
    let handle: String
    let kind: Kind
    let request: Data?
    let method: String?
    private(set) var earlyReads: [String] = []

    // The shell preserves the exact JSON argument string. Quotes and
    // backslashes can double in size when escaped into the outer envelope.
    static let limit = 128 * 1024
    static let transportLimit = 2 * limit + 1024
    static let ok = #"{"ok":true,"value":null}"#
    static let denied = #"{"ok":false,"error":"Widget request unavailable"}"#
    static func reviewDelayed(_ delay: WidgetReviewDelay) -> String {
        let unit = delay.seconds == 1 ? "second" : "seconds"
        return #"{"ok":false,"error":"Try again in \#(delay.seconds) \#(unit)."}"#
    }

    static func missingPermission(_ missing: WidgetMissingPermission) -> String {
        #"{"ok":false,"error":"Add \#(missing.rawValue) to the widget manifest permissions."}"#
    }

    static let storageConflict = #"{"ok":false,"code":"storage_conflict","error":"Saved state changed. Reload or reconcile before saving."}"#

    static func reply(_ data: Data) -> String? {
        guard data.count <= limit, let value = String(data: data, encoding: .utf8) else { return nil }
        return #"{"ok":true,"value":\#(value)}"#
    }

    init?(_ body: Any) {
        guard let text = body as? String, text.utf8.count <= Self.transportLimit,
              let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let id = value["handle"] as? String, UUID(uuidString: id)?.uuidString == id,
              let type = value["type"] as? String, let kind = Kind(rawValue: type) else { return nil }
        handle = id
        self.kind = kind
        if kind == .request {
            guard value.count == 3, let request = value["request"] as? [String: Any], request.count == 2,
                  let method = request["method"] as? String, let args = request["args_json"] as? String,
                  args.first == "{", args.last == "}",
                  let encodedMethod = try? JSONEncoder().encode(method),
                  encodedMethod.count + args.utf8.count + #"{"method":,"args":}"#.utf8.count <= Self.limit,
                  let data = try? JSONSerialization.data(withJSONObject: request, options: .withoutEscapingSlashes),
                  data.count <= Self.transportLimit else { return nil }
            self.method = method
            self.request = data
        } else {
            if kind == .ready, let names = value["earlyReads"] as? [String] {
                guard value.count == 3, (1...8).contains(names.count),
                      names.allSatisfy({ $0.utf8.count <= 65 &&
                          $0.wholeMatch(of: #/[a-z][a-z0-9-]{0,31}\.[a-z][a-zA-Z0-9-]{0,31}/#) != nil }),
                      Set(names).count == names.count else { return nil }
                earlyReads = names
            } else if value.count != 2 { return nil }
            method = nil
            request = nil
        }
    }
}
