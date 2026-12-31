import Foundation

/// Only closed, host-classified actions can supply a title or symbol.
enum ChatWorkAction {
    static func presentation(_ name: String) -> (title: String, symbol: String)? {
        switch name {
        case "mx_application": ("Multplx", "app")
        case "mx_inspect": ("Inspect workspace", "rectangle.and.text.magnifyingglass")
        case "mx_delegate": ("Delegate task", "arrow.triangle.branch")
        case "mx_send": ("Send instructions", "paperplane")
        case "mx_revise": ("Revise task", "pencil.and.list.clipboard")
        case "mx_deliver": ("Deliver result", "tray.and.arrow.down")
        case "mx_cancel": ("Cancel task", "stop.circle")
        case "mx_read_evidence": ("Read evidence", "doc.text.magnifyingglass")
        case "mx_cleanup": ("Clean up workspace", "trash")
        case "mx_ask": ("Ask a question", "questionmark.bubble")
        case "mx_reply": ("Reply to agent", "arrowshape.turn.up.left")
        case "mx_wait": ("Wait for agents", "hourglass")
        case "mx_list_capabilities": ("List capabilities", "list.bullet.rectangle")
        case "mx_read_skill": ("Read skill", "book")
        case "mx_list_mcp_tools": ("List integration tools", "wrench.and.screwdriver")
        case "mx_call_mcp": ("Call integration", "puzzlepiece.extension")
        case "mx_images": ("Inspect images", "photo.stack")
        case "mx_record_evidence": ("Record evidence", "doc.badge.plus")
        case "mx_report_status": ("Report progress", "waveform.path.ecg")
        case "mx_start_hold": ("Pause task", "pause.circle")
        case "peer": ("Message another agent", "bubble.left.and.bubble.right")
        case "spawn": ("Spawn subagent", "person.badge.plus")
        case "done": ("Report completion", "checkmark.seal")
        case "approval": ("Request approval", "hand.raised")
        case "question": ("Request input", "questionmark.circle")
        case "changes": ("Update changes", "plus.forwardslash.minus")
        case "retry": ("Retry", "arrow.clockwise")
        case "plan": ("Update plan", "checklist")
        case "reasoning": ("Reasoning summary", "lightbulb")
        case "commentary": ("Progress update", "text.bubble")
        case "command": ("Run command", "terminal")
        case "read": ("Read file", "doc.text")
        case "edit": ("Edit files", "square.and.pencil")
        case "search": ("Search files", "magnifyingglass")
        case "web": ("Search the web", "globe")
        case "fetch": ("Open page", "link")
        case "image": ("Generate image", "photo")
        case "tool": ("Tool call", "wrench")
        default: nil
        }
    }
}
