import SwiftUI

/// Keep native alert consent separate from inspecting the files being approved.
struct SetupFileReview: View {
    struct File {
        let title: String
        let path: String
    }

    let files: [File]
    var pasteboard: NSPasteboard = .general

    var body: some View {
        VStack(spacing: 6) {
            ForEach(files.indices, id: \.self) { index in
                let file = files[index]
                HStack(spacing: 6) {
                    Text(verbatim: file.title).fontWeight(.medium).fixedSize()
                    Spacer(minLength: 0)
                    Text(verbatim: WorkspaceLocation.pathLabel(file.path))
                        .lineLimit(1).truncationMode(.middle)
                    WorkspacePathButton(path: file.path, actionLabel: "Copy \(file.title.lowercased()) path",
                                        pasteboard: pasteboard, showsReviewButton: true)
                        .fixedSize()
                }
            }
        }
        .font(.astra(.callout)).frame(width: 310)
    }
}

extension NSAlert {
    func reviewFiles(_ files: [SetupFileReview.File]) {
        let view = NSHostingView(rootView: SetupFileReview(files: files).astraWindowControls())
        view.setFrameSize(view.fittingSize)
        accessoryView = view
    }
}
