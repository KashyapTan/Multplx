import Foundation

struct NativeSlashCapabilities: Equatable {
    let sessionID: String
    let version: String?
    let commands: [SlashSuggestion]
}

struct NativeSettingRequest: Identifiable {
    let id = UUID()
    let title: String
    var detail: String? = nil
    let sections: [NativeSettingSection]
    let apply: (String) async throws -> Void
}

struct NativeSettingSection: Identifiable {
    let id: String
    var title: String? = nil
    let options: [NativeSettingOption]
}

struct NativeSettingOption: Identifiable {
    let id: String
    let title: String
    var detail = ""
    var isSelected = false
    var confirmation: String? = nil
    var isEnabled = true
    var draftInsertion: String? = nil
}

struct NativeCommandReadout: Identifiable {
    struct Field: Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    let id = UUID()
    let title: String
    var detail: String? = nil
    var fields: [Field] = []
}

struct NativeTextRequest: Identifiable {
    let id = UUID()
    let title: String
    let placeholder: String
    let initialValue: String
    let apply: (String) async throws -> Void
}
