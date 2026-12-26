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
            default: throw GitHubError.invalid
            }
            output = "HTTP/2.0 200 OK\r\nX-GitHub-Enterprise-Version: fixture\r\n\r\n" + payload
        }
        return (0, Data(output.utf8))
    }
}
#endif
