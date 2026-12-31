import SwiftUI
import Testing
@testable import Multplx

@MainActor struct ChatTableLayoutTests {
    @Test(arguments: [CGFloat(390), 740, 980], [CGFloat(14), 18])
    func wrappedRowsReserveSpaceBeforeFollowingProse(width: CGFloat, size: CGFloat) async throws {
        let source = """
        | Verification | First | Second |
        | --- | --- | --- |
        | Pull request description and discussion | ✅ | ✅ |
        | Acceptance criteria and reviewer comments | ✅ | ✅ |
        | Related tickets and previous changes | ✅ | ✅ |
        | Existing and added tests inspected | ✅ | ✅ |
        | Integration checks and code review | Passing | Passing |
        | Reviewed commit | abc123 | def456 |

        Both reviews are complete.
        """
        let view = HostedView(ChatMarkdown(source: source, size: size, allowsSideSelection: true)
            .frame(width: width, alignment: .leading)
            .frame(maxHeight: .infinity, alignment: .top), width: width, height: 1200)
        defer { view.close() }
        func frame(_ text: String) -> CGRect? {
            guard let cell = view.views(NSTextView.self).first(where: { $0.string == text }) else { return nil }
            return cell.convert(cell.bounds, to: view.host)
        }
        try await view.wait(for: "laid out final row") { frame("Reviewed commit") != nil }
        let final = try #require(frame("Reviewed commit"))
        let next = try #require(frame("Both reviews are complete."))
        #expect(final.height > 0 && next.height > 0)
        #expect(view.host.isFlipped ? next.minY > final.maxY : next.maxY < final.minY)
    }
}
