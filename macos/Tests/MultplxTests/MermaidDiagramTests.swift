import Foundation
import Testing
@testable import Multplx

struct MermaidDiagramTests {
    private func render(_ source: String, dark: Bool = false) throws -> String {
        let svg = try #require(MermaidDiagram.svg(source: source, dark: dark))
        #expect(XMLParser(data: Data(svg.utf8)).parse())
        #expect(svg.hasPrefix("<svg "))
        #expect(svg.contains(#"viewBox="0 0 "#))
        for forbidden in ["<script", "<foreignObject", "<image", "<a ", "href=", "url(", "<style", "<!DOCTYPE"] {
            #expect(!svg.contains(forbidden))
        }
        return svg
    }

    @Test func branchingFlowchartHasLabeledCyclesAndConsistentThemeGeometry() throws {
        let source = """
        %% one comment
        flowchart TD
            A([Draft]) --> B{Ready to share?}
            B -->|Yes| C[Publish]
            B -->|No| D[Revise the draft]
            D -->|Review again| B
            C --> E[(Archive)]
        """
        let light = try render(source)
        let dark = try render(source, dark: true)
        #expect(light != dark)
        #expect(light.split(separator: "\n").first == dark.split(separator: "\n").first)
        for text in ["Draft", "Ready to share?", "Yes", "No", "Publish", "Review again", "Archive"] {
            #expect(light.contains(">\(text)</text>"))
            #expect(dark.contains(">\(text)</text>"))
        }
        #expect(light.contains("#ffffff"))
        #expect(dark.contains("#171717"))
        #expect(try render(source) == light)
    }

    @Test func directedEdgesPreserveAuthorOrientation() throws {
        for direction in ["TB", "TD", "BT", "LR", "RL"] {
            let svg = try render("graph \(direction); A[Start] --> B[Finish];")
            let text = try XMLDocument(xmlString: svg).rootElement()?.elements(forName: "g").first?.elements(forName: "text")
            let labels = try #require(text)
            let horizontal = ["LR", "RL"].contains(direction)
            let values = labels.compactMap { element in
                element.attribute(forName: horizontal ? "x" : "y")?.stringValue.flatMap { Int($0) }
            }
            try #require(values.count == 2)
            #expect(labels.first?.stringValue == "Start")
            #expect(labels.last?.stringValue == "Finish")
            #expect((values[0] > values[1]) == ["BT", "RL"].contains(direction))
        }
    }

    @Test func flowchartSupportsSharedNodesChainsAndLongEdgesWithoutDiscardingLabels() throws {
        let source = """
        flowchart LR
          A((Start)) --> B{Ready?}
          B -- Yes --> C[Check] & D[[Build]]
          B -. not yet .-> B
          C & D ==> E([Complete])
          A -.->|Skip| E
          E <--> F{{Mirror}}
          F[New label]
        """
        let svg = try render(source)
        #expect(svg.contains("stroke-dasharray"))
        #expect(svg.contains(#"stroke-width="3.0""#))
        #expect(svg.components(separatedBy: ">Yes</text>").count == 3)
        for label in ["Ready?", "not yet", "Check", "Build", "Complete", "Skip", "New label"] {
            #expect(svg.components(separatedBy: ">\(label)</text>").count == 2)
        }
        #expect(!svg.contains("Mirror"))
    }

    @Test func plainLabelsWrapAndEscapeXML() throws {
        let flow = try render("""
        graph TD
          A["A & B < C; yes"] --> B["First<br/>Second"]
          B --> C["Always display every word of a long label across several lines"]
          C --> D["你好 🌳"]
        """)
        #expect(flow.contains("A &amp; B &lt; C; yes"))
        #expect(flow.contains(">First</text>"))
        #expect(flow.contains(">Second</text>"))
        #expect(flow.contains("你好 🌳"))
        for word in ["Always", "display", "every", "word", "long", "label", "across", "several", "lines"] {
            #expect(flow.contains(word))
        }
        let sequence = try render("sequenceDiagram\n A->>B: 3 > 2 & 1 < 2")
        #expect(sequence.contains("3 &gt; 2 &amp; 1 &lt; 2"))
    }

    @Test func sequenceHandlesAliasesActivationsBranchesAndNotes() throws {
        let source = """
        sequenceDiagram
            autonumber
            actor R as Reviewer
            participant A as Multplx
            participant F as File viewer
            R->>+A: Open artifact
            A->>+F: Read local file
            F-->>-A: Return contents
            alt Supported
                A-->>R: Show preview
            else Unknown
                A-->>R: Show file details
            end
            deactivate A
            Note over A,F: On device
        """
        for dark in [true, false] {
            let svg = try render(source, dark: dark)
            for label in ["Reviewer", "Multplx", "File viewer", "1. Open artifact", "3. Return contents",
                          "alt Supported", "5. Show file details", "else Unknown", "On device"] {
                #expect(svg.contains(">\(label)</text>"))
            }
            #expect(svg.contains("stroke-dasharray"))
        }
    }

    @Test func sequenceHandlesSelfMessagesAndBoundedNestedFrames() throws {
        let svg = try render("""
        sequenceDiagram
            activate Queue
            loop Until empty
                Queue->>Queue: Pop
                par One
                    Queue-)Worker: Work
                    Note right of Worker: Stand by
                and Two
                    Worker<<-->>Queue: Status
                    note left of Queue: Refresh
                end
            end
            deactivate Queue
        """)
        for label in ["Pop", "loop Until empty", "par One", "Work", "Status", "Stand by", "Refresh"] {
            #expect(svg.contains(">\(label)</text>"))
        }
    }

    @Test func unsupportedStatementsFailAsAWhole() {
        for malformed in ["", "graph", "xychart-beta\nline [1,2]", "graph SW\nA-->B", "flowchart LR\nA-->",
                          "flowchart TD\nA-->B\nC[unfinished", "graph LR\nA --> B\nsubgraph C\nD\nend",
                          "graph TD\nA --> B\nclick B \"https://example.invalid\"",
                          "graph LR\nA---oB\nB-->C", "graph LR\nA---xB", "graph TD\nA--oB-->C",
                          "graph TD\nA -- name --- B --> C", "graph TD\nA[fa:fa-car]",
                          "sequenceDiagram\nA->>B: Literal#59;", "sequenceDiagram\nautonumber\nA->>B:",
                          "%%{init: {}}%%\ngraph TD\nA-->B", "graph LR\nA-->B:::primary",
                          "graph TD\nA-->B\nstyle B fill:red", "graph TD\nA[<script>alert(1)</script>]",
                          "graph TD\nA[<img src=x>]", "flowchart TB\nA[\u{0000}]", "graph TD\nA[\u{202E}x]",
                          "sequenceDiagram\nA->>B: Done\nactivate B", "sequenceDiagram\nA->>B: Done\ndeactivate A",
                          "sequenceDiagram\nA->>B: Done\nend", "sequenceDiagram\nalt OK\nA->>B: Done",
                          "sequenceDiagram\nA->>B: Done\nlink A: https://example.invalid",
                          "sequenceDiagram\nA->>B: Ready\nelse", "sequenceDiagram\nA->>B"] {
            #expect(MermaidDiagram.svg(source: malformed, dark: false) == nil, "\(malformed)")
        }
    }

    @Test func boundsRejectExcessiveGraphsOrMessagesBeforeDisplay() {
        let manyNodes = (0..<81).map { "N\($0)" }.joined(separator: " --> ")
        let manyEdges = (0..<11).map { "N\($0)" }.joined(separator: " & ")
        let participants = (0..<11).map { "participant Customer\($0)" }.joined(separator: "\n")
        for oversized in [
            "flowchart TD\nA-->B\n%%" + String(repeating: "x", count: 16_384),
            "flowchart TD\n\(manyNodes)",
            "flowchart TD\n\(manyEdges) --> \(manyEdges)",
            "flowchart LR\n" + (0..<70).map { "N\($0)[Very long node]" }.joined(separator: "-->"),
            "flowchart LR\nA[" + String(repeating: "x", count: 513) + "]",
            "sequenceDiagram\n\(participants)",
            "sequenceDiagram\n" + String(repeating: "A->>B: Ping\n", count: 81),
            "sequenceDiagram\n" + String(repeating: "loop X\n", count: 5) + "A->>B: Ping\n" + String(repeating: "end\n", count: 5)
        ] {
            #expect(MermaidDiagram.svg(source: oversized, dark: true) == nil)
        }
    }
}
