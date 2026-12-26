import AppKit

/// The host supplies alert typography without a resource dependency
/// from the shared modal controls back to the application.
@MainActor
package enum AstraChromeTypography {
    package static var prepareAlert: ((NSAlert) -> Void)?
}
