import Foundation
import Testing
@testable import ClementineKit

/// Changes to the rules made in Clementine (SYNC_EDITS), and how the phone answers them.
struct SyncEditsTests {
    static let server = "4f1c2d6e-8a0b-4c8e-9b7a-2e3f5d6c7b8a"
    static let now = Date(timeIntervalSince1970: 1_766_300_000)

    let store: SyncStore

    init() throws {
        store = try SyncStore(url: nil)
    }

    func keep(_ sourceID: String, _ title: String) async throws -> SyncRule {
        let id = try await store.addRule(SyncRule(
            serverID: Self.server, sourceID: sourceID, title: title, kind: .album, refreshPolicy: .never))
        return try #require(try await store.rule(id: id))
    }

    func add(_ editID: String, _ sourceID: String, _ title: String, kind: Pb_Remote_SyncSourceKind) -> Pb_Remote_SyncEdit {
        var edit = Pb_Remote_SyncEdit()
        edit.editID = editID
        edit.kind = .addRule
        edit.rule.sourceID = sourceID
        edit.rule.title = title
        edit.rule.kind = kind
        return edit
    }

    func remove(_ editID: String, _ rule: SyncRule, baseRevision: Int64? = nil) -> Pb_Remote_SyncEdit {
        var edit = Pb_Remote_SyncEdit()
        edit.editID = editID
        edit.kind = .removeRule
        edit.ruleID = rule.ruleID
        edit.baseRevision = baseRevision ?? rule.revision
        return edit
    }

    func apply(_ edits: Pb_Remote_SyncEdit...) async throws -> AppliedEdits {
        try await store.applySyncEdits(serverID: Self.server, edits: edits, now: Self.now)
    }

    @Test func addsARuleAfterTheOthers() async throws {
        _ = try await keep("library/album/Radiohead/OK%20Computer", "OK Computer")

        let applied = try await apply(add("edit_1", "playlist/7", "Running", kind: .playlist))

        let result = try #require(applied.results.first)
        #expect(applied.results.count == 1)
        #expect(result.editID == "edit_1")
        #expect(result.outcome == .applied)
        #expect(applied.needsSync)
        let rules = try await store.rules(serverID: Self.server)
        #expect(rules.map(\.title) == ["OK Computer", "Running"])
        #expect(rules[1].ruleID == result.ruleID)
        #expect(result.ruleID.hasPrefix("rule_"))
        // As the phone keeps playlists it's asked to.
        #expect(rules[1].refreshPolicy == .onConnect)
    }

    @Test func addingASourceAlreadyKeptChangesNothing() async throws {
        let kept = try await keep("playlist/7", "Running")

        let applied = try await apply(add("edit_1", "playlist/7", "Running", kind: .playlist))

        #expect(applied.results.map(\.outcome) == [.alreadyKept])
        #expect(applied.results.map(\.ruleID) == [kept.ruleID])
        #expect(!applied.needsSync)
        #expect(try await store.rules(serverID: Self.server).count == 1)
    }

    @Test func removesARule() async throws {
        let kept = try await keep("playlist/7", "Running")

        let applied = try await apply(remove("edit_1", kept))

        #expect(applied.results.map(\.outcome) == [.applied])
        #expect(applied.removed.map(\.id) == [kept.id])
        #expect(!applied.needsSync)
        #expect(try await store.rules(serverID: Self.server).isEmpty)
    }

    @Test func leavesARuleChangedOnThePhone() async throws {
        let kept = try await keep("playlist/7", "Running")
        var changed = kept
        changed.limitItems = 50
        try await store.updateRule(changed)

        let applied = try await apply(remove("edit_1", kept, baseRevision: kept.revision))

        #expect(applied.results.map(\.outcome) == [.changedOnClient])
        #expect(applied.removed.isEmpty)
        #expect(try await store.rule(id: kept.id) != nil)
    }

    @Test func answersForARuleThatIsGone() async throws {
        let kept = try await keep("playlist/7", "Running")
        try await store.removeRule(id: kept.id)

        let applied = try await apply(remove("edit_1", kept))

        #expect(applied.results.map(\.outcome) == [.ruleGone])
    }

    @Test func changesOnlyTheSettingsGiven() async throws {
        var kept = try await keep("playlist/7", "Running")
        kept.limitBytes = 1_000_000
        try await store.updateRule(kept)
        let current = try #require(try await store.rule(id: kept.id))
        var edit = Pb_Remote_SyncEdit()
        edit.editID = "edit_1"
        edit.kind = .changeRule
        edit.ruleID = current.ruleID
        edit.baseRevision = current.revision
        edit.rule.refresh = .onConnect
        edit.rule.limitItems = 20

        let applied = try await apply(edit)

        #expect(applied.results.map(\.outcome) == [.applied])
        #expect(applied.needsSync)
        let changed = try #require(try await store.rule(id: kept.id))
        #expect(changed.refreshPolicy == .onConnect)
        #expect(changed.limitItems == 20)
        #expect(changed.limitBytes == 1_000_000)
        #expect(changed.revision == current.revision + 1)
        #expect(changed.title == "Running")
    }

    @Test func answersARepeatTheSameWithoutApplyingItAgain() async throws {
        let first = try await apply(add("edit_1", "playlist/7", "Running", kind: .playlist))
        let rule = try #require(try await store.rules(serverID: Self.server).first)
        // Removed on the phone, and then the same change arrives again.
        try await store.removeRule(id: rule.id)

        let again = try await apply(add("edit_1", "playlist/7", "Running", kind: .playlist))

        #expect(again.results == first.results)
        #expect(!again.needsSync)
        #expect(try await store.rules(serverID: Self.server).isEmpty)
    }

    @Test func refusesChangesItCantMakeSenseOf() async throws {
        var noKind = Pb_Remote_SyncEdit()
        noKind.editID = "edit_2"

        let applied = try await apply(
            add("", "playlist/7", "Running", kind: .playlist), noKind, add("edit_3", "", "Running", kind: .playlist))

        #expect(applied.results.map(\.outcome) == [.refused, .refused, .refused])
        #expect(try await store.rules(serverID: Self.server).isEmpty)
        #expect(try await store.appliedEdit(serverID: Self.server, editID: "") == nil)
    }

    @Test func appliesInOrder() async throws {
        let applied = try await apply(
            add("edit_1", "playlist/7", "Running", kind: .playlist),
            add("edit_2", "playlist/7", "Running", kind: .playlist))

        #expect(applied.results.map(\.outcome) == [.applied, .alreadyKept])
        #expect(applied.results[0].ruleID == applied.results[1].ruleID)
    }

    @Test func remembersOnlyTheLastAnswers() async throws {
        for i in 0...SyncStore.maxAppliedEdits {
            try await store.rememberEdit(
                serverID: Self.server, editID: "edit_\(i)", AppliedEdit(outcome: .ruleGone, ruleID: ""),
                answeredAt: Self.now.addingTimeInterval(TimeInterval(i)))
        }

        #expect(try await store.appliedEdit(serverID: Self.server, editID: "edit_0") == nil)
        #expect(try await store.appliedEdit(serverID: Self.server, editID: "edit_1") != nil)
        #expect(try await store.appliedEdit(serverID: Self.server, editID: "edit_\(SyncStore.maxAppliedEdits)") != nil)
    }
}
