extension NativeHostStore {
    /// The vault hashes account identity before keeping it in a scope. Lack of
    /// a current principal still allows managing the workspace's saved items.
    var widgetSecretScope: WidgetSecretScope? {
        guard hasLiveSnapshot, let snapshot else { return nil }
        return snapshot.widgetSecretScope
    }
}

extension NativeHostSnapshot {
    var widgetSecretScope: WidgetSecretScope? {
        guard !readOnly, !homeID.isEmpty, !ownerID.isEmpty, let main,
              main.target.homeID == homeID, main.target.ownerID == ownerID else { return nil }
        let matches = providers.filter { $0.id == main.provider }
        let account: String?
        // The host's account is an exact provider binding. accountDisplay
        // is masked presentation text and must never stand in for identity.
        if matches.count == 1, let provider = matches.first, provider.state == "connected",
           !provider.executionBlocked, provider.executionBlockReason == nil,
           !provider.requiresPlanConsent || provider.planApproved,
           !provider.id.isEmpty, !provider.id.contains("|"), let id = provider.account, !id.isEmpty {
            account = provider.id + "|" + id
        } else {
            account = nil
        }
        return WidgetSecretScope(homeID: homeID, ownerID: ownerID, sessionID: workspaceSessionID, account: account)
    }
}
