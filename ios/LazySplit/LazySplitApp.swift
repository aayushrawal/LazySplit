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
    @ObservationIgnored private var pendingReviews: [UUID: TransactionRecord] = [:]
    @ObservationIgnored private var reviewSyncTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledReviewSync: Task<Void, Never>?
    private var lastRefreshFinishedAt: Date?
    private static let transactionSyncKey = "transactions.lastSuccessfulSyncAt"
    let api = APIClient()

    func refreshTransactions(in context: ModelContext, force: Bool = false, bypassThrottle: Bool = false) async {
        guard !isDemoMode, isAuthenticated, !isRefreshingTransactions else { return }
        if !force, !bypassThrottle, let lastRefreshFinishedAt, Date.now.timeIntervalSince(lastRefreshFinishedAt) < 30 { return }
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
        } catch {
            transactionRefreshError = "Could not refresh transactions: \(error.localizedDescription)"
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
