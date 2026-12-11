import Foundation

enum ChatActivityStatus: Equatable {
    case running, completed, failed, interrupted, unknown
}

/// A projection of provider-reported work. Never store raw provider objects here.
struct ChatActivityEntry: Identifiable, Equatable {
    enum Kind: Equatable { case command, tool, agent, commentary, reasoning }

    let id: String
    let kind: Kind
    var title: String
    var detail: String?
    var output: String?
    var status: ChatActivityStatus
    var startedAt: Date?
    var durationMs: Int?
}

struct ChatTurnActivity: Identifiable, Equatable {
    let id: String
    var entries: [ChatActivityEntry]
    var status: ChatActivityStatus
    var startedAt: Date?
    var durationMs: Int?
}
