import SwiftUI

extension View {
    /// A rail inspector belongs to the current conversation, but spans the
    /// entire chat, including the thread picker. The board retains its own
    /// presentation state and widget layout.
    @MainActor func agentThreadInspector(_ inspector: Binding<WidgetInspector?>, workspace: Workspace) -> some View {
        let covered = inspector.wrappedValue != nil
        return disabled(covered)
            .allowsHitTesting(!covered)
            .accessibilityHidden(covered)
            .overlay {
                if covered {
                    // Keep the full-window backdrop separate from the inset reader.
                    // Otherwise the scaled chat lends its bounds to the only accessible child.
                    WidgetInspectorOverlay(selection: inspector)
                        .accessibilityElement(children: .contain)
                }
            }
            .onChange(of: workspace.sheet?.agent?.id) { inspector.wrappedValue = nil }
            .onChange(of: GitPullRequestScope(workspace)) { inspector.wrappedValue = nil }
            .onChange(of: workspace.filePreviews.isPresented) { _, open in
                if open { inspector.wrappedValue = nil }
            }
    }
}
