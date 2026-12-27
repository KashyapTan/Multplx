#if MULTPLX_UI_TESTS
import Darwin
import Foundation

/// Synthetic signed UI fixture. A private sibling marker opts in. It supplies
/// no paths, commands or data, and the fixture never runs gh or contacts a host.
actor GitHubFixture {
    static let shared = GitHubFixture()
    private var switched = false

    static var enabled: Bool {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        guard let path = ProcessInfo.processInfo.environment["MX_UI_TEST_HOME"],
              let home = NativeUITestHome.validate(path, temporary: temporary) else { return false }
        let directory = home.deletingLastPathComponent().appending(path: ".host-e2e")
        var info = stat()
        return lstat(directory.path, &info) == 0 && info.st_uid == geteuid()
            && info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o7777 == 0o700
            && lstat(directory.appending(path: "discover-github").path, &info) == 0
            && info.st_uid == geteuid() && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1
    }

    func result(_ arguments: [String]) throws -> (Int32, Data) {
        let output: String
        switch arguments {
        case ["auth", "status", "--help"]:
            output = "--no-refresh --json hosts"
        case ["auth", "status", "--no-refresh", "--json", "hosts"]:
            output = """
            {"hosts":{
              "github.com":[{"login":"personal","active":\(!switched),"state":"success"},
                            {"login":"second","active":\(switched),"state":"success"}],
              "forge.example.test":[{"login":"workshop","active":true,"state":"success"}],
              "lab.ghe.com":[{"login":"offline","active":true,"state":"timeout"}]
            }}
            """
        case ["auth", "switch", "--hostname", "github.com", "--user", "second"]:
            switched = true
            output = ""
        case ["auth", "switch", "--hostname", "github.com", "--user", "personal"]:
            switched = false
            output = ""
        default:
            guard arguments.count == 7, arguments[0] == "api",
                  ["github.com", "forge.example.test"].contains(arguments[2]) else { throw GitHubError.cliFailed }
            let enterprise = arguments[2] == "forge.example.test"
            let login = enterprise ? "workshop" : switched ? "second" : "personal"
            let payload: String
            switch arguments[6].prefix(while: { $0 != "?" }) {
            case "user": payload = #"{"login":"\#(login)","id":\#(enterprise ? 9 : switched ? 3 : 1)}"#
            case "user/orgs": payload = #"[{"id":10,"login":"tools"}]"#
            case "user/repos":
                payload = """
                [{"full_name":"tools/common"},{"full_name":"\(login)/desktop"},{"full_name":"\(login)/library"}]
                """
            case let path where path.hasSuffix("/pulls"): payload = "[]"
            case let path where path.hasPrefix("repos/tools/common/"):
                payload = try Self.pull(String(path))
            default: throw GitHubError.invalid
            }
            output = "HTTP/2.0 200 OK\r\nX-GitHub-Enterprise-Version: fixture\r\n\r\n" + payload
        }
        return (0, Data(output.utf8))
    }

    private static func pull(_ path: String) throws -> String {
        let sha = String(repeating: "a", count: 40)
        let user = #"{"login":"workshop","id":9}"#
        let date = "2026-12-27T09:00:00Z"
        if path.hasSuffix("/commits/\(sha)/check-runs") {
            return #"{"check_runs":[{"name":"Mac tests","head_sha":"\#(sha)","status":"completed","conclusion":"success"}]}"#
        }
        if path.hasSuffix("/commits/\(sha)/status") { return #"{"sha":"\#(sha)","statuses":[]}"# }
        let fields = path.split(separator: "/")
        let titles = ["Update desktop layout", "Refresh release notes", "Retire old theme", "Try new palette"]
        guard fields.count >= 5, let number = Int(fields[4]), (1...4).contains(number) else {
            throw GitHubError.invalid
        }
        switch fields.last {
        case "files":
            return #"[{"filename":"Sources/Theme.swift","status":"modified","additions":1,"deletions":1,"patch":"@@ -1,1 +1,1 @@\n-let padding = 8\n+let padding = 12"}]"#
        case "reviews":
            return #"[{"id":1,"user":\#(user),"state":"APPROVED","commit_id":"\#(sha)","submitted_at":"\#(date)","body":"Looks good."}]"#
        case "comments" where fields[3] == "issues":
            return #"[{"id":2,"user":\#(user),"created_at":"\#(date)","body":"Checked the compact layout."}]"#
        case "comments":
            return #"[{"id":3,"user":\#(user),"created_at":"\#(date)","path":"Sources/Theme.swift","line":1,"body":"The spacing is consistent."}]"#
        default:
            guard fields.count == 5, fields[3] == "pulls" else { throw GitHubError.invalid }
            return """
            {"number":\(number),"title":"\(titles[number - 1])","state":"\(number == 2 || number == 3 ? "closed" : "open")",
             "merged":\(number == 2),"draft":\(number == 4),"updated_at":"\(date)","user":\(user),
             "body":"Keep the desktop layout consistent across window sizes.","additions":1,"deletions":1,
             "changed_files":1,"commits":1,"base":{"ref":"main","sha":"\(String(repeating: "b", count: 40))","repo":{"full_name":"tools/common"}},
             "head":{"ref":"theme-\(number)","sha":"\(sha)","repo":{"full_name":"tools/common"}}}
            """
        }
    }
}
#endif
