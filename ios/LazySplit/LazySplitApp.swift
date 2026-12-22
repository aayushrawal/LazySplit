import SwiftUI
import SwiftData
import UIKit
#if canImport(GoogleSignIn)
import GoogleSignIn
#endif

@main
struct LazySplitApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var session = AppSession()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(session)
                .onOpenURL { url in
                    #if canImport(GoogleSignIn)
                    GIDSignIn.sharedInstance.handle(url)
                    #endif
                }
        }
        .modelContainer(for: [TransactionRecord.self, SplitDraft.self, SplitParticipant.self, SuggestionRule.self, ImportBatch.self, ExportAttempt.self])
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        UserDefaults.standard.set(token, forKey: "apnsDeviceToken")
        NotificationCenter.default.post(name: .didReceiveAPNSToken, object: token)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        NotificationCenter.default.post(name: .didFailAPNSRegistration, object: error.localizedDescription)
    }
}

extension Notification.Name {
    static let didReceiveAPNSToken = Notification.Name("LazySplit.didReceiveAPNSToken")
    static let didFailAPNSRegistration = Notification.Name("LazySplit.didFailAPNSRegistration")
}

@MainActor
@Observable
final class AppSession {
    var isAuthenticated = KeychainStore.read("sessionToken") != nil
    var isDemoMode = false
    var demoFriends: [SplitwiseFriend] = []
    var demoAccounts: [StatementAccount] = []
    var onboardingStep: OnboardingStep = .welcome
    var lastError: String?
    var isRefreshingTransactions = false
    var transactionRefreshError: String?
    var reviewSyncError: String?
    var outboxSyncError: String?
    var isSyncingOutbox = false
    var isPublishingOutbox = false
    var hasVerifiedOutboxBackup = false
    @ObservationIgnored private var outboxSyncTask: Task<Void, Never>?
    @ObservationIgnored private var pendingReviews: [UUID: TransactionRecord] = [:]
    @ObservationIgnored private var reviewSyncTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledReviewSync: Task<Void, Never>?
    private var lastRefreshFinishedAt: Date?
    private static let transactionSyncKey = "transactions.lastSuccessfulSyncAt"
    let api = APIClient()

    func refreshTransactions(in context: ModelContext, force: Bool = false, bypassThrottle: Bool = false) async {
        guard !isDemoMode, isAuthenticated, !isRefreshingTransactions else { return }
        if !force, !bypassThrottle, let lastRefreshFinishedAt, Date.now.timeIntervalSince(lastRefreshFinishedAt) < 30 {
            await syncOutbox(in: context); return
        }
        let sessionToken = KeychainStore.read("sessionToken")
        guard sessionToken != nil else { return }
        isRefreshingTransactions = true
        defer { isRefreshingTransactions = false }
        do {
            await syncReviewDecisions(in: context)
            // Pull-to-refresh must ask Plaid for new data before rereading the backend.
            // Passive refreshes stay lightweight; the worker keeps cursors current.
            if force { try await api.syncPlaid() }
            // A swipe or Undo may finish syncing while this read is in flight.
            let existing = try context.fetch(FetchDescriptor<TransactionRecord>()).filter { !$0.isDemo }
            let reviewVersions = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, ($0.updatedAt, $0.reviewNeedsSync)) })
            let storedTimestamp = UserDefaults.standard.object(forKey: Self.transactionSyncKey) as? Date
            let result = try await api.transactions(updatedAfter: storedTimestamp)
            guard !isDemoMode, isAuthenticated, KeychainStore.read("sessionToken") == sessionToken else { return }
            var byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
            let deletedIDs = Set(result.transactions.lazy.filter(\.deleted).map(\.id))
            var retainedRemovedIDs = Set<UUID>()
            if !deletedIDs.isEmpty {
                let drafts = try context.fetch(FetchDescriptor<SplitDraft>()).filter { deletedIDs.contains($0.transactionID) }
                let draftIDs = Set(drafts.map(\.id))
                retainedRemovedIDs = Set(drafts.map(\.transactionID))
                if !draftIDs.isEmpty {
                    for attempt in try context.fetch(FetchDescriptor<ExportAttempt>()) where draftIDs.contains(attempt.draftID) && attempt.status != "published" && attempt.status != "combined" {
                        attempt.status = "removed"
                        attempt.errorMessage = "The source transaction was removed by the financial institution and cannot be published."
                    }
                }
            }
            let receivedAt = Date.now
            for item in result.transactions {
                if item.deleted {
                    if let current = byID.removeValue(forKey: item.id) {
                        if retainedRemovedIDs.contains(item.id) { current.isRemovedFromSource = true }
                        else { context.delete(current) }
                    }
                    continue
                }
                if let current = byID[item.id] {
                    let wasRemoved = current.isRemovedFromSource
                    if current.isRemovedFromSource { current.isRemovedFromSource = false }
                    if current.externalID != item.externalID { current.externalID = item.externalID }
                    if current.sourceRaw != item.source.rawValue { current.sourceRaw = item.source.rawValue }
                    if current.accountName != item.accountName { current.accountName = item.accountName }
                    if current.accountMask != item.accountMask { current.accountMask = item.accountMask }
                    if current.merchant != item.merchant { current.merchant = item.merchant }
                    if current.originalDescription != item.originalDescription { current.originalDescription = item.originalDescription }
                    if current.date != item.date { current.date = item.date }
                    if current.amountMinor != item.amountMinor { current.amountMinor = item.amountMinor }
                    if current.currencyCode != item.currencyCode { current.currencyCode = item.currencyCode }
                    // Refresh financial fields without discarding offline review decisions or drafts.
                    let unchanged = reviewVersions[current.id].map { $0.0 == current.updatedAt && !$0.1 } ?? false
                    if unchanged && !current.reviewNeedsSync && current.state != item.state && (wasRemoved || [.pending, .needsReview, .personal, .sharedDraft].contains(current.state) || item.state == .published) {
                        if current.state == .pending && item.state == .needsReview { current.inboxReceivedAt = receivedAt }
                        current.state = item.state
                    }
                    if current.category != item.category { current.category = item.category }
                    if current.fingerprint != item.fingerprint { current.fingerprint = item.fingerprint }
                    if current.possibleDuplicateID != item.possibleDuplicateID { current.possibleDuplicateID = item.possibleDuplicateID }
                } else {
                    let record = TransactionRecord(id: item.id, externalID: item.externalID, source: item.source, accountName: item.accountName, accountMask: item.accountMask, merchant: item.merchant, originalDescription: item.originalDescription, date: item.date, amountMinor: item.amountMinor, currencyCode: item.currencyCode, state: item.state, category: item.category, fingerprint: item.fingerprint)
                    record.possibleDuplicateID = item.possibleDuplicateID
                    record.reviewHasSynced = true
                    record.inboxReceivedAt = receivedAt
                    context.insert(record); byID[item.id] = record
                }
                if let current = byID[item.id] {
                    if current.accountID != item.accountID { current.accountID = item.accountID }
                    if current.categoryDetail != item.categoryDetail { current.categoryDetail = item.categoryDetail }
                    if current.city != item.city { current.city = item.city }
                    if current.region != item.region { current.region = item.region }
                    if current.country != item.country { current.country = item.country }
                    if current.paymentChannel != item.paymentChannel { current.paymentChannel = item.paymentChannel }
                    if current.isCredit != (item.isCredit ?? false) { current.isCredit = item.isCredit ?? false }
                    if (current.isCombined == true) != (item.isCombined == true) { current.isCombined = item.isCombined }
                }
            }
            try context.save()
            UserDefaults.standard.set(result.syncTimestamp, forKey: Self.transactionSyncKey)
            lastRefreshFinishedAt = .now
            transactionRefreshError = nil
            await syncOutbox(in: context)
        } catch {
            transactionRefreshError = "Could not refresh transactions: \(error.localizedDescription)"
        }
    }

    /// Back up legacy and offline drafts, then reconcile against server revisions.
    /// Both the draft UUID and idempotency key survive a reinstall.
    func syncOutbox(in context: ModelContext) async {
        guard !isDemoMode, isAuthenticated, !isPublishingOutbox, let token = KeychainStore.read("sessionToken") else { return }
        if let active = outboxSyncTask { await active.value }
        guard !isDemoMode, isAuthenticated, !isPublishingOutbox, KeychainStore.read("sessionToken") == token else { return }
        if let active = outboxSyncTask { await active.value; return }
        let task = Task { [weak self] in
            guard let self else { return }
            self.isSyncingOutbox = true
            await self.reconcileOutbox(in: context, token: token)
            self.isSyncingOutbox = false
            self.outboxSyncTask = nil
        }
        outboxSyncTask = task
        await task.value
    }

    private func reconcileOutbox(in context: ModelContext, token: String) async {
        do {
            let remote: RemoteOutbox = try await api.request("/v1/outbox", sessionToken: token)
            guard !isDemoMode, isAuthenticated, KeychainStore.read("sessionToken") == token else { return }
            let drafts = try context.fetch(FetchDescriptor<SplitDraft>())
            var byDraft = Dictionary(uniqueKeysWithValues: drafts.map { ($0.id, $0) })
            var byAttempt = Dictionary(grouping: try context.fetch(FetchDescriptor<ExportAttempt>()), by: \.draftID)
            let ids = Array(Set(drafts.map(\.transactionID) + remote.drafts.map { $0.snapshot.transactionID }))
            let transactions: [TransactionRecord]
            if ids.isEmpty { transactions = [] }
            else { transactions = try context.fetch(FetchDescriptor<TransactionRecord>(predicate: #Predicate { ids.contains($0.id) })) }
            let byTransaction = Dictionary(uniqueKeysWithValues: transactions.map { ($0.id, $0) })
            var failures: [String] = []
            for item in remote.drafts {
                let s = item.snapshot
                let terminal = ["published", "combined", "removed"].contains(item.status)
                guard let charge = byTransaction[s.transactionID], !charge.isDemo else {
                    if !terminal { failures.append("Backed-up drafts will appear once transaction history finishes syncing.") }
                    continue
                }
                let existing = byDraft[s.draftID]
                let preserveUnsent = terminal && existing?.needsBackup == true && existing?.backupChangeID != item.changeID
                if terminal && existing == nil && item.status != "published" { continue }
                if let existing, existing.needsBackup, existing.backupChangeID != item.changeID, !terminal {
                    // A newer server revision conflicts with an unsent local edit.
                    if (existing.backupRevision ?? 0) != item.revision {
                        failures.append("A draft changed on another device. Your local copy is retained.")
                    }
                    continue
                }
                let draft = existing ?? SplitDraft(transactionID: s.transactionID)
                let attempt = byAttempt[s.draftID]?.first(where: { $0.id == s.attemptID }) ?? byAttempt[s.draftID]?.first ?? ExportAttempt(draftID: s.draftID)
                if existing == nil {
                    draft.id = s.draftID; context.insert(draft); byDraft[draft.id] = draft
                }
                if byAttempt[s.draftID] == nil {
                    attempt.id = s.attemptID; context.insert(attempt); byAttempt[s.draftID] = [attempt]
                }
                if !preserveUnsent && (existing == nil || draft.backupRevision != item.revision || draft.backupChangeID != item.changeID) {
                    let old = draft.participants
                    let participants = s.participants.map { SplitParticipant(splitwiseUserID: $0.userID, displayName: $0.displayName, owedMinor: $0.owedMinor, paidMinor: $0.paidMinor) }
                    participants.forEach { context.insert($0) }
                    draft.participants = participants; old.forEach { context.delete($0) }
                    draft.splitwiseGroupID = s.groupID; draft.splitKind = s.splitKind; draft.createdAt = s.createdAt
                    draft.expenseDescription = s.merchant; draft.expenseAmountMinor = s.amountMinor; draft.expenseDate = s.date
                    if !terminal || item.status == "published" { charge.customDescription = s.customDescription }
                }
                if !preserveUnsent {
                    if draft.backupRevision != item.revision { draft.backupRevision = item.revision }
                    if draft.backupChangeID != item.changeID { draft.backupChangeID = item.changeID }
                    if draft.backedUpChangeID != item.changeID { draft.backedUpChangeID = item.changeID }
                    if attempt.idempotencyKey != s.idempotencyKey { attempt.idempotencyKey = s.idempotencyKey }
                } else {
                    failures.append("A draft was resolved elsewhere before its local edit synced. The local copy is retained.")
                }
                if attempt.status != item.status {
                    // Keep a locally recorded failure if the server has not attempted publication yet.
                    if !(attempt.status == "failed" && item.status == "queued") { attempt.status = item.status }
                }
                if attempt.splitwiseExpenseID != item.expenseID { attempt.splitwiseExpenseID = item.expenseID }
                if existing == nil { attempt.attemptedAt = s.attemptedAt }
                if item.status == "published" {
                    if charge.state != .published { charge.state = .published }
                    if attempt.errorMessage != nil { attempt.errorMessage = nil }
                }
                else if !terminal && !charge.isRemovedFromSource {
                    let state: ReviewState = attempt.status == "failed" ? .failed : .queued
                    if charge.state != state { charge.state = state }
                }
            }
            var changes: [OutboxBackupChange] = []
            for (id, draft) in byDraft where draft.needsBackup {
                guard let attempt = byAttempt[id]?.first, ["queued", "failed", "publishing", "removed"].contains(attempt.status) else { continue }
                guard let charge = byTransaction[draft.transactionID] else {
                    failures.append("A local draft is missing its source transaction. The draft has not been erased or backed up."); continue
                }
                guard DemoData.shouldDisplay(charge, inDemoMode: false) else { continue }
                guard !charge.isRemovedFromSource, !charge.isCredit, attempt.status != "removed" else {
                    failures.append("A local draft has an unavailable source charge. It remains on this phone and has not been backed up."); continue
                }
                if attempt.status == "publishing" { attempt.status = "failed" }
                let body = draft.payload(for: charge)
                // Freeze defaults for drafts created by older versions, so a later
                // bank update cannot silently change the approved publish payload.
                if draft.expenseDescription == nil { draft.expenseDescription = body.merchant }
                if draft.expenseAmountMinor == nil { draft.expenseAmountMinor = body.amountMinor }
                if draft.expenseDate == nil { draft.expenseDate = body.date }
                let changeID = draft.backupChangeID ?? UUID(); draft.backupChangeID = changeID
                let snapshot = OutboxSnapshot(draftID: id, transactionID: charge.id, attemptID: attempt.id, idempotencyKey: attempt.idempotencyKey,
                    merchant: body.merchant, customDescription: charge.customDescription, date: body.date, createdAt: draft.createdAt, attemptedAt: attempt.attemptedAt,
                    amountMinor: body.amountMinor, currencyCode: body.currencyCode, groupID: body.groupID, splitKind: draft.splitKind,
                    participants: draft.participants.map { OutboxBackupParticipant(userID: $0.splitwiseUserID, displayName: $0.displayName, owedMinor: $0.owedMinor, paidMinor: $0.paidMinor) },
                    status: attempt.status == "failed" ? "failed" : "queued")
                changes.append(OutboxBackupChange(snapshot: snapshot, changeID: changeID, revision: draft.backupRevision ?? 0))
            }
            try context.save() // Persist mutation IDs before any network request.
            for start in stride(from: 0, to: changes.count, by: 50) {
                let batch = Array(changes[start..<min(start + 50, changes.count)])
                let reply: OutboxBackupResults = try await api.request("/v1/outbox", method: "PUT", body: OutboxBackupBatch(changes: batch), sessionToken: token)
                guard !isDemoMode, isAuthenticated, KeychainStore.read("sessionToken") == token else { return }
                for result in reply.results {
                    if let error = result.error { failures.append(error); continue }
                    guard let draft = byDraft[result.draftID], let revision = result.revision, let changeID = result.changeID else { continue }
                    draft.backupRevision = revision; draft.backedUpChangeID = changeID
                }
                try context.save()
            }
            outboxSyncError = failures.first
            hasVerifiedOutboxBackup = failures.isEmpty
        } catch {
            guard !isDemoMode, isAuthenticated, KeychainStore.read("sessionToken") == token else { return }
            hasVerifiedOutboxBackup = false
            outboxSyncError = "Outbox backup pending. Drafts are still on this phone; retry when connected. \(error.localizedDescription)"
        }
    }

    func classify(_ record: TransactionRecord, as state: ReviewState, in context: ModelContext) {
        classify([(record, state)], in: context)
    }

    func classify(_ changes: [(TransactionRecord, ReviewState)], in context: ModelContext) {
        var needsSync = false
        for (record, state) in changes {
            guard !record.isDeleted, record.canClassify, record.state != state, !record.isRemovedFromSource else { continue }
            record.state = state
            record.reviewNeedsSync = !isDemoMode
            if !isDemoMode {
                pendingReviews[record.id] = record
                needsSync = true
            }
        }
        // The UI context autosaves these local changes. Do not force a disk save
        // on the gesture path or send a context-bound model to another executor.
        guard needsSync else { return }
        scheduledReviewSync?.cancel()
        scheduledReviewSync = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) }
            catch { return }
            await self?.syncReviewDecisions(in: context, recoverOffline: false)
        }
    }

    func syncReviewDecisions(in context: ModelContext, recoverOffline: Bool = true) async {
        guard !isDemoMode, isAuthenticated, let token = KeychainStore.read("sessionToken") else { return }
        if let active = reviewSyncTask {
            await active.value
            if !recoverOffline { return }
            if !isAuthenticated || KeychainStore.read("sessionToken") != token { return }
        }
        if let active = reviewSyncTask { await active.value; return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.drainReviews(in: context, token: token, recoverOffline: recoverOffline)
            self.reviewSyncTask = nil
        }
        reviewSyncTask = task
        await task.value
    }

    private func drainReviews(in context: ModelContext, token: String, recoverOffline: Bool) async {
        do {
            if recoverOffline {
                let container = context.container
                // Only identifiers cross executors. A separate context performs the
                // recovery query without materializing the ledger on the UI thread.
                let ids = try await Task.detached(priority: .utility) {
                    let background = ModelContext(container)
                    let descriptor = FetchDescriptor<TransactionRecord>(predicate: #Predicate {
                        !$0.isDemo && !$0.isRemovedFromSource && ($0.reviewNeedsSync ||
                            (!$0.reviewHasSynced && ($0.stateRaw == "personal" || $0.stateRaw == "sharedDraft")))
                    })
                    return try background.fetchIdentifiers(descriptor)
                }.value
                guard !isDemoMode, KeychainStore.read("sessionToken") == token else { return }
                for id in ids {
                    guard let record = context.model(for: id) as? TransactionRecord, !record.isDeleted,
                          DemoData.shouldDisplay(record, inDemoMode: false),
                          record.reviewNeedsSync || (!record.reviewHasSynced && [.personal, .sharedDraft].contains(record.state)) else { continue }
                    pendingReviews[record.id] = record
                }
            }
            while !pendingReviews.isEmpty {
                guard !isDemoMode, isAuthenticated, KeychainStore.read("sessionToken") == token else { return }
                let records = Array(pendingReviews.prefix(500))
                var batch: [(id: UUID, state: ReviewState, version: Date)] = []
                for (id, record) in records {
                    guard !record.isDeleted, !record.isRemovedFromSource,
                          DemoData.shouldDisplay(record, inDemoMode: false),
                          [.needsReview, .personal, .sharedDraft, .queued].contains(record.state) else {
                        pendingReviews.removeValue(forKey: id); continue
                    }
                    batch.append((id, record.state, record.updatedAt))
                }
                try await api.setReviews(batch.map { ReviewUpdate(id: $0.id, state: $0.state) }, sessionToken: token)
                guard !isDemoMode, isAuthenticated, KeychainStore.read("sessionToken") == token else { return }
                for entry in batch {
                    guard let record = pendingReviews[entry.id], !record.isDeleted else {
                        pendingReviews.removeValue(forKey: entry.id); continue
                    }
                    // If Undo or another swipe landed during the request, send its
                    // newer version next instead of acknowledging the wrong state.
                    guard record.updatedAt == entry.version else { continue }
                    record.reviewNeedsSync = false
                    record.reviewHasSynced = true
                    pendingReviews.removeValue(forKey: entry.id)
                }
            }
            reviewSyncError = nil
        } catch {
            guard !isDemoMode, isAuthenticated, KeychainStore.read("sessionToken") == token else { return }
            reviewSyncError = "Review changes are saved on this phone and will retry on refresh: \(error.localizedDescription)"
        }
    }

    private func resetReviewQueue() {
        scheduledReviewSync?.cancel()
        pendingReviews.removeAll()
        reviewSyncError = nil
        hasVerifiedOutboxBackup = false
        outboxSyncError = nil
    }

    func useDemoMode() {
        resetReviewQueue()
        demoAccounts = []
        demoFriends = []
        KeychainStore.delete("sessionToken")
        UserDefaults.standard.removeObject(forKey: Self.transactionSyncKey)
        lastRefreshFinishedAt = nil
        isDemoMode = true
        isAuthenticated = true
        onboardingStep = .complete
    }

    func completeAuthentication() {
        resetReviewQueue()
        demoAccounts = []
        demoFriends = []
        isDemoMode = false
        isAuthenticated = true
        UserDefaults.standard.removeObject(forKey: Self.transactionSyncKey)
        lastRefreshFinishedAt = nil
        onboardingStep = .complete
    }

    func signOut() {
        resetReviewQueue()
        demoAccounts = []
        demoFriends = []
        KeychainStore.delete("sessionToken")
        UserDefaults.standard.removeObject(forKey: Self.transactionSyncKey)
        lastRefreshFinishedAt = nil
        isDemoMode = false
        isAuthenticated = false
    }

    func expireAuthentication(message: String? = nil) {
        guard !isDemoMode else { return }
        signOut()
        lastError = message ?? "Your LazySplit session expired. Sign in again to continue."
    }
}

enum OnboardingStep: Int, CaseIterable {
    case welcome, splitwise, cards, history, complete
}
