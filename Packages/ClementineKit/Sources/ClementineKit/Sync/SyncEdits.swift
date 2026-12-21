import Foundation

/// What applying changes from Clementine did.
public struct AppliedEdits: Sendable, Equatable {
    /// One for each change, in order, for REPORT_SYNC_EDITS_RESULT.
    public var results: [Pb_Remote_SyncEditResult]
    /// The rules removed, whose songs may now be unwanted.
    public var removed: [SyncRule]
    /// Whether a rule was added or changed, so there's something to sync.
    public var needsSync: Bool
}

extension SyncStore {
    /// Applies `edits`, changes to the rules for the Clementine `serverID` made there
    /// (SYNC_EDITS), in order. A change Clementine made to a rule that has changed on the phone
    /// since isn't applied, and a change answered before gets the same answer and isn't applied
    /// again.
    public func applySyncEdits(serverID: String, edits: [Pb_Remote_SyncEdit], now: Date) throws -> AppliedEdits {
        var applied = AppliedEdits(results: [], removed: [], needsSync: false)
        for edit in edits {
            let answer: AppliedEdit
            if !edit.editID.isEmpty, let answered = try appliedEdit(serverID: serverID, editID: edit.editID) {
                answer = answered
            } else {
                let (outcome, ruleID, removed) = try apply(edit, serverID: serverID)
                answer = AppliedEdit(outcome: outcome, ruleID: ruleID)
                if outcome == .applied {
                    if let removed {
                        applied.removed.append(removed)
                    } else {
                        applied.needsSync = true
                    }
                }
                if !edit.editID.isEmpty {
                    try rememberEdit(serverID: serverID, editID: edit.editID, answer, answeredAt: now)
                }
            }
            var result = Pb_Remote_SyncEditResult()
            result.editID = edit.editID
            result.outcome = answer.outcome
            if !answer.ruleID.isEmpty {
                result.ruleID = answer.ruleID
            }
            applied.results.append(result)
        }
        return applied
    }

    /// Applies `edit`: its outcome, the rule's id, and the rule if it was removed.
    private func apply(
        _ edit: Pb_Remote_SyncEdit, serverID: String
    ) throws -> (Pb_Remote_SyncEditOutcome, String, SyncRule?) {
        guard !edit.editID.isEmpty else { return (.refused, "", nil) }
        switch edit.kind {
        case .addRule:
            return try add(edit.rule, serverID: serverID)
        case .changeRule:
            guard let rule = try self.rule(serverID: serverID, ruleID: edit.ruleID) else { return (.ruleGone, "", nil) }
            guard rule.revision == edit.baseRevision else { return (.changedOnClient, rule.ruleID, nil) }
            guard edit.hasRule else { return (.refused, rule.ruleID, nil) }
            try updateRule(rule.withSettings(of: edit.rule))
            return (.applied, rule.ruleID, nil)
        case .removeRule:
            guard let rule = try self.rule(serverID: serverID, ruleID: edit.ruleID) else { return (.ruleGone, "", nil) }
            guard rule.revision == edit.baseRevision else { return (.changedOnClient, rule.ruleID, nil) }
            try removeRule(id: rule.id)
            return (.applied, rule.ruleID, rule)
        case .unspecified:
            return (.refused, "", nil)
        }
    }

    private func add(
        _ state: Pb_Remote_SyncRuleState, serverID: String
    ) throws -> (Pb_Remote_SyncEditOutcome, String, SyncRule?) {
        guard !state.sourceID.isEmpty, !state.title.isEmpty, state.kind != .unspecified else {
            return (.refused, "", nil)
        }
        let kept = try rules(serverID: serverID)
        if let existing = kept.first(where: { $0.sourceID == state.sourceID }) {
            return (.alreadyKept, existing.ruleID, nil)
        }
        let rule = SyncRule(
            serverID: serverID, sourceID: state.sourceID, title: state.title, kind: state.kind,
            refreshPolicy: RefreshPolicy.default(for: state.kind),
            position: (kept.map(\.position).max() ?? -1) + 1
        ).withSettings(of: state)
        let id = try addRule(rule)
        return (.applied, try self.rule(id: id)?.ruleID ?? "", nil)
    }
}

extension RefreshPolicy {
    /// As the phone makes rules for each kind of source (`SyncSources`).
    static func `default`(for kind: Pb_Remote_SyncSourceKind) -> RefreshPolicy {
        switch kind {
        case .playlist, .smartPlaylist: .onConnect
        default: .never
        }
    }

    init?(_ refresh: Pb_Remote_SyncRefresh) {
        switch refresh {
        case .never: self = .never
        case .onConnect: self = .onConnect
        case .interval: self = .interval
        case .afterListening: self = .afterListening
        case .unspecified: return nil
        }
    }
}

extension SyncRule {
    /// This rule with how `state` says to refresh it and how much to keep, where it says.
    func withSettings(of state: Pb_Remote_SyncRuleState) -> SyncRule {
        var rule = self
        if state.hasRefresh, let policy = RefreshPolicy(state.refresh) {
            rule.refreshPolicy = policy
        }
        if state.hasRefreshIntervalHours {
            rule.refreshIntervalHours = Int(state.refreshIntervalHours)
        }
        if state.hasRefreshAfterPercent {
            rule.refreshAfterPercent = Int(state.refreshAfterPercent)
        }
        if state.hasLimitItems {
            rule.limitItems = Int(state.limitItems)
        }
        if state.hasLimitBytes {
            rule.limitBytes = state.limitBytes
        }
        return rule
    }
}
