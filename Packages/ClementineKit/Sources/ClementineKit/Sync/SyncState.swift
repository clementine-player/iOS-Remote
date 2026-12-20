import Foundation

extension SyncStore {
    /// What the phone keeps from the Clementine `serverID`, as REPORT_SYNC_STATE tells it: its
    /// rules in their order with the songs each keeps, every song kept, and the space.
    /// `freeBytes` is free where songs are kept, or nil if unknown.
    public func syncState(serverID: String, freeBytes: Int64?) throws -> Pb_Remote_RequestReportSyncState {
        var state = Pb_Remote_RequestReportSyncState()
        for rule in try rules(serverID: serverID) {
            var ruleState = Pb_Remote_SyncRuleState()
            ruleState.ruleID = rule.ruleID
            ruleState.revision = rule.revision
            ruleState.sourceID = rule.sourceID
            ruleState.title = rule.title
            ruleState.kind = rule.kind
            ruleState.refresh = rule.refreshPolicy.proto
            ruleState.refreshIntervalHours = Int32(clamping: rule.refreshIntervalHours)
            ruleState.refreshAfterPercent = Int32(clamping: rule.refreshAfterPercent)
            ruleState.limitItems = Int32(clamping: rule.limitItems)
            ruleState.limitBytes = rule.limitBytes
            if let lastSynced = rule.lastSynced {
                ruleState.lastSyncedMsec = Int64((lastSynced.timeIntervalSince1970 * 1000).rounded())
            }
            ruleState.itemKeys = try ruleItems(ruleID: rule.id).map(\.itemKey)
            state.rules.append(ruleState)
        }
        var usedBytes: Int64 = 0
        for item in try items(serverID: serverID) {
            usedBytes += item.sizeBytes
            var itemState = Pb_Remote_SyncItemState()
            itemState.itemKey = item.itemKey
            itemState.version = item.version
            itemState.sizeBytes = item.sizeBytes
            itemState.hold = item.pinned ? .pinned : .rules
            // Clementine looks up its own library's songs; the rest it can't, so they say what
            // they are.
            if !item.itemKey.hasPrefix(Self.libraryItemPrefix),
               let song = try? Pb_Remote_SongMetadata(serializedBytes: item.metadata) {
                itemState.song = song
            }
            state.items.append(itemState)
        }
        state.storage.usedBytes = usedBytes
        if let freeBytes {
            state.storage.freeBytes = freeBytes
        }
        return state
    }

    private static let libraryItemPrefix = "library/"
}

extension RefreshPolicy {
    var proto: Pb_Remote_SyncRefresh {
        switch self {
        case .never: .never
        case .onConnect: .onConnect
        case .interval: .interval
        case .afterListening: .afterListening
        }
    }
}
