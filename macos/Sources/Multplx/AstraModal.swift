import ScrollChrome
import SwiftUI

extension View {
    /// Apply inside a native sheet, where SwiftUI supplies the correct
    /// dismissal binding and AppKit owns keyboard navigation and focus return.
    func astraModalClose(disabled: Bool = false, close: (() -> Void)? = nil) -> some View {
        modifier(AstraSheetClose(disabled: disabled, close: close))
    }
}

private struct AstraSheetClose: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    let disabled: Bool
    let close: (() -> Void)?

    func body(content: Content) -> some View {
        content.background {
            AstraModalAnchor(.sheet, disabled: disabled, close: close ?? { dismiss() })
                .accessibilityHidden(true)
        }
    }
}

/// Lowest layer of an in-window dialog. The color stays hit-testable even
/// when dismissal is locked, so the click cannot reach the workspace.
struct AstraModalBackdrop: View {
    @Environment(\.isEnabled) private var enabled
    var color: Color = .black.opacity(0.22)
    var disabled = false
    var handlesEscape = true
    let close: () -> Void

    var body: some View {
        color.ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture { if !disabled { close() } }
            .background {
                if enabled {
                    AstraModalAnchor(.overlay, disabled: disabled, handlesEscape: handlesEscape, close: close)
                }
            }
            .accessibilityHidden(true)
    }
}

// Keep SwiftUI's native roles, keyboard commands and accessibility. Outside
// never invokes any of the decision closures, including destructive actions.
extension View {
    func astraAlert<Actions: View, Message: View>(_ title: String, isPresented: Binding<Bool>,
                                                @ViewBuilder actions: () -> Actions,
                                                @ViewBuilder message: () -> Message = { EmptyView() }) -> some View {
        alert(title, isPresented: isPresented, actions: actions, message: message)
            .astraConfirmationDismissal(isPresented)
    }

    func astraAlert<Value, Actions: View, Message: View>(
        _ title: String, isPresented: Binding<Bool>, presenting value: Value?,
        @ViewBuilder actions: (Value) -> Actions, @ViewBuilder message: (Value) -> Message
    ) -> some View {
        alert(title, isPresented: isPresented, presenting: value, actions: actions, message: message)
            .astraConfirmationDismissal(isPresented)
    }

    func astraAlert<Item: Identifiable>(item: Binding<Item?>, content: (Item) -> Alert) -> some View {
        alert(item: item, content: content)
            .astraConfirmationDismissal(Binding(get: { item.wrappedValue != nil },
                                                  set: { if !$0 { item.wrappedValue = nil } }))
    }

    func astraConfirmationDialog<Actions: View, Message: View>(
        _ title: String, isPresented: Binding<Bool>, titleVisibility: Visibility = .automatic,
        @ViewBuilder actions: () -> Actions, @ViewBuilder message: () -> Message = { EmptyView() }
    ) -> some View {
        confirmationDialog(title, isPresented: isPresented, titleVisibility: titleVisibility,
                           actions: actions, message: message)
            .astraConfirmationDismissal(isPresented)
    }

    func astraConfirmationDialog<Value, Actions: View, Message: View>(
        _ title: String, isPresented: Binding<Bool>, titleVisibility: Visibility = .automatic, presenting value: Value?,
        @ViewBuilder actions: (Value) -> Actions, @ViewBuilder message: (Value) -> Message
    ) -> some View {
        confirmationDialog(title, isPresented: isPresented, titleVisibility: titleVisibility,
                           presenting: value, actions: actions, message: message)
            .astraConfirmationDismissal(isPresented)
    }
}
