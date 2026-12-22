import AuthenticationServices
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
#if canImport(LinkKit)
import LinkKit
#endif

struct CardsAccountsView: View {
    @SwiftUI.Environment(\.modelContext) private var modelContext
    @SwiftUI.Environment(AppSession.self) private var session
    @SwiftUI.Environment(\.openURL) private var openURL
    @SwiftUI.Environment(\.scenePhase) private var scenePhase
    @Query(sort: \TransactionRecord.date) private var transactions: [TransactionRecord]
    @State private var showingImporter = false
    @State private var showingManualAccount = false
    @State private var importAccount: StatementAccount?
    @State private var overview: ConnectionOverview?
    @State private var message: String?
    @State private var isRefreshing = false
    @State private var renamingAccount: ConnectedAccountSummary?
    @State private var accountNickname = ""
    @State private var selectedAccountID: String?

    private var visibleTransactions: [TransactionRecord] {
        transactions.filter { DemoData.shouldDisplay($0, inDemoMode: session.isDemoMode) && !$0.isRemovedFromSource }
    }

    private var accounts: [AccountPresentation] {
        var values = [String: AccountPresentation]()
        for account in overview?.accounts ?? [] {
            let key = account.id.uuidString
            values[key] = AccountPresentation(id: key, remoteID: account.id, name: account.name, mask: account.mask, currencyCode: account.currencyCode, connected: account.connected, transactions: [])
        }
        for transaction in visibleTransactions {
            let matchingRemoteKey = values.first { _, account in
                account.name == transaction.accountName && account.mask == transaction.accountMask
            }?.key
            let key = transaction.accountID?.uuidString ?? matchingRemoteKey ?? transaction.accountName + "|" + transaction.accountMask
            if var current = values[key] {
                current.transactions.append(transaction); values[key] = current
            } else {
                values[key] = AccountPresentation(id: key, remoteID: transaction.accountID, name: transaction.accountName, mask: transaction.accountMask, currencyCode: transaction.currencyCode, connected: false, transactions: [transaction])
            }
        }
        return values.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        let accountValues = accounts
        let selectedAccount = accountValues.first { $0.id == selectedAccountID } ?? accountValues.first
        List {
            if accountValues.isEmpty {
                Section { ContentUnavailableView("No accounts yet", systemImage: "creditcard", description: Text("Connect through Plaid or add a statement-only account such as Apple Card.")) }
            } else {
                Section("Your wallet") {
                    ScrollView(.horizontal) {
                        HStack(spacing: 10) {
                            ForEach(accountValues) { account in
                                AccountSelectorCard(account: account, selected: selectedAccount?.id == account.id) {
                                    withAnimation(.snappy) { selectedAccountID = account.id }
                                }
                            }
                        }.padding(.vertical, 2)
                    }.scrollIndicators(.hidden)
                }

                if let account = selectedAccount {
                    Section("Account history") {
                        AccountHistoryCard(account: account) {
                            importAccount = account.remoteID.map { StatementAccount(id: $0, name: account.name, mask: account.mask, currencyCode: account.currencyCode) }
                            showingImporter = true
                        } onSync: {
                            Task { await refreshConnections(refreshTransactions: true) }
                        }
                        if let remote = overview?.accounts.first(where: { $0.id == account.remoteID }) {
                            Button {
                                accountNickname = remote.name
                                renamingAccount = remote
                            } label: { Label("Rename this account", systemImage: "pencil") }
                        }
                    }
                }
            }

            Section("Connections") {
                PlaidConnectRow(message: $message) { Task { await refreshConnections(refreshTransactions: true) } }
                Text("Connect supported institutions with Plaid. Use + for Apple Card and statement-only accounts.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Splitwise") {
                HStack(spacing: 12) {
                    Image(systemName: "person.2.fill").foregroundStyle(.teal)
                        .frame(width: 38, height: 38).background(Color.teal.opacity(0.12), in: .circle)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(overview?.splitwiseConnected == true ? "Connected" : "Not connected").font(.headline)
                        Text("Friends and groups used when you approve a shared charge.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Circle().fill(overview?.splitwiseConnected == true ? Color.green : Color.secondary.opacity(0.3)).frame(width: 9, height: 9)
                }
                Button {
                    Task {
                        do { openURL(try await session.api.splitwiseConnectURL()) }
                        catch { message = error.localizedDescription }
                    }
                } label: {
                    Label(overview?.splitwiseConnected == true ? "Reconnect Splitwise" : "Connect Splitwise", systemImage: "arrow.up.right.square")
                }.disabled(session.isDemoMode)
            }

            if session.isDemoMode {
                Section { Text("Live account connections are disabled in demo mode.").font(.caption).foregroundStyle(.secondary) }
            }
            if let message { Section { Text(message).foregroundStyle(.secondary) } }
            if session.isRefreshingTransactions { ProgressView("Loading transactions…") }
            if let error = session.transactionRefreshError { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle("Cards & Accounts")
        .refreshable { await refreshConnections(refreshTransactions: true) }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button { importAccount = nil; showingImporter = true } label: { Label("Upload statements", systemImage: "doc.badge.plus") }
                    Button { showingManualAccount = true } label: { Label("Add account manually", systemImage: "creditcard.badge.plus") }
                } label: { Label("Add", systemImage: "plus") }
                Button { Task { await refreshConnections(refreshTransactions: true) } } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isRefreshing || session.isDemoMode)
                NavigationLink { SettingsView() } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
        .sheet(isPresented: $showingImporter) { NavigationStack { CSVImportView(account: importAccount) } }
        .sheet(isPresented: $showingManualAccount) {
            NavigationStack { ManualAccountView { _ in Task { await refreshConnections() } } }
        }
        .alert("Rename card", isPresented: Binding(get: { renamingAccount != nil }, set: { if !$0 { renamingAccount = nil } })) {
            TextField("Card product or nickname", text: $accountNickname)
            Button("Save") {
                if let account = renamingAccount {
                    let nickname = accountNickname.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        do {
                            try await session.api.renameAccount(id: account.id, nickname: nickname)
                            await refreshConnections()
                        } catch { message = error.localizedDescription }
                    }
                }
            }.disabled(accountNickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || accountNickname.count > 80)
            Button("Cancel", role: .cancel) { renamingAccount = nil }
        } message: {
            Text("Your bank supplied “\(renamingAccount?.providerName ?? renamingAccount?.name ?? "Account")”. Set the product name you prefer; this only changes LazySplit.")
        }
        .task { await refreshConnections() }
        .onChange(of: accountValues.map(\.id)) { _, ids in
            if selectedAccountID == nil || !ids.contains(selectedAccountID!) { selectedAccountID = ids.first }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await refreshConnections() } } }
    }

    @MainActor private func refreshConnections(refreshTransactions: Bool = false) async {
        guard !session.isDemoMode else { overview = nil; return }
        isRefreshing = true; defer { isRefreshing = false }
        do { overview = try await session.api.connections() }
        catch { message = error.localizedDescription }
        if refreshTransactions { await session.refreshTransactions(in: modelContext, force: true) }
    }
}

private struct AccountPresentation: Identifiable {
    let id: String
    var remoteID: UUID?
    var name: String
    var mask: String
    var currencyCode: String
    var connected: Bool
    var transactions: [TransactionRecord]
}

private struct AccountSelectorCard: View {
    let account: AccountPresentation
    let selected: Bool
    let action: () -> Void

    var body: some View {
        let latest = account.transactions.map(\.date).max()
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Image(systemName: account.connected ? "creditcard.fill" : "creditcard")
                    Spacer()
                    Image(systemName: account.connected ? "checkmark.icloud.fill" : "doc.fill")
                        .font(.caption).foregroundStyle(.white.opacity(0.85))
                }
                Text(account.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(account.mask.isEmpty ? account.currencyCode : "•••• \(account.mask)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.82))
                Spacer(minLength: 0)
                Text(latest.map { "Updated \($0.formatted(.relative(presentation: .named)))" } ?? "Ready for statements")
                    .font(.caption2).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(14).frame(width: 180, height: 118, alignment: .leading)
            .background(
                LinearGradient(colors: selected ? [.indigo, .blue] : [.gray.opacity(0.85), .gray.opacity(0.6)], startPoint: .topLeading, endPoint: .bottomTrailing),
                in: .rect(cornerRadius: 18)
            )
            .overlay { RoundedRectangle(cornerRadius: 18).stroke(selected ? Color.white.opacity(0.65) : Color.clear, lineWidth: 2) }
            .shadow(color: selected ? Color.indigo.opacity(0.25) : .black.opacity(0.08), radius: selected ? 10 : 4, y: 4)
        }.buttonStyle(.plain)
        .accessibilityLabel("View \(account.name)\(account.mask.isEmpty ? "" : ", ending \(account.mask)")")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct AccountHistoryCard: View {
    let account: AccountPresentation
    let onUpload: () -> Void
    let onSync: () -> Void
    @AppStorage("accounts.historyMonthCount") private var historyMonthCount = 12
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)

    var body: some View {
        let history = AccountHistoryWindow.summary(transactions: account.transactions, monthCount: historyMonthCount)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "creditcard.fill").foregroundStyle(.indigo).font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.name).font(.headline)
                    Text(account.mask.isEmpty ? account.currencyCode : "•••• \(account.mask) · \(account.currencyCode)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Label(account.connected ? "Connected" : "History", systemImage: account.connected ? "checkmark.circle.fill" : "clock.arrow.circlepath")
                    .font(.caption).foregroundStyle(account.connected ? .green : .secondary)
            }
            HStack(spacing: 18) {
                LabeledContent("Purchases", value: "\(history.purchaseCount)")
                if let latest = history.latestPurchase {
                    Spacer(); LabeledContent("Latest", value: latest.formatted(date: .abbreviated, time: .omitted))
                }
            }.font(.caption).foregroundStyle(.secondary)

            HStack {
                Button(action: onUpload) { Label("Upload statement", systemImage: "doc.badge.plus") }
                    .buttonStyle(.borderedProminent).tint(.cyan)
                if account.connected {
                    Button(action: onSync) { Label("Sync now", systemImage: "arrow.clockwise") }.buttonStyle(.bordered)
                }
            }

            Divider()
            HStack {
                Text("Month-by-month history").font(.subheadline.weight(.semibold))
                Spacer()
                Menu {
                    Picker("History range", selection: $historyMonthCount) {
                        ForEach(AccountHistoryWindow.options, id: \.self) { count in Text("Last \(count) months").tag(count) }
                    }
                } label: {
                    Label("\(AccountHistoryWindow.normalized(historyMonthCount)) months", systemImage: "calendar")
                        .font(.caption.weight(.medium))
                }.buttonStyle(.borderless)
            }
            Text("Tap any missing month to upload its statement. Plaid months update when you sync.").font(.caption).foregroundStyle(.secondary)
            ForEach(history.years) { year in
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(year.year)).font(.headline.monospacedDigit())
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(year.months) { month in
                            Button { if month.isMissing { onUpload() } } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(month.date.formatted(.dateTime.month(.abbreviated).year()))
                                        .font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                                    Label(month.status, systemImage: month.symbol)
                                        .font(.caption2).lineLimit(1).minimumScaleFactor(0.72)
                                    if month.count > 0 { Text("\(month.count) purchase\(month.count == 1 ? "" : "s")").font(.caption2).foregroundStyle(.secondary) }
                                }
                                .foregroundStyle(month.foreground)
                                .padding(9).frame(maxWidth: .infinity, minHeight: 72, alignment: .topLeading)
                                .background(month.background, in: .rect(cornerRadius: 11))
                            }.buttonStyle(.plain).allowsHitTesting(month.isMissing)
                            .accessibilityLabel("\(month.date.formatted(.dateTime.month(.wide).year())): \(month.status), \(month.count) purchases")
                        }
                    }
                }
            }
            HStack(spacing: 13) {
                Label("Plaid sync", systemImage: "circle.fill").foregroundStyle(.indigo)
                Label("Uploaded", systemImage: "circle.fill").foregroundStyle(.cyan)
                Label("Missing", systemImage: "circle").foregroundStyle(.secondary)
            }.font(.caption2)
        }.padding(.vertical, 6)
    }
}

enum AccountHistoryWindow {
    static let options = [12, 24, 36, 48]

    static func normalized(_ monthCount: Int) -> Int {
        options.contains(monthCount) ? monthCount : 12
    }

    static func monthStarts(monthCount: Int, endingAt date: Date, calendar: Calendar = .current) -> [Date] {
        let count = normalized(monthCount)
        guard let current = calendar.date(from: calendar.dateComponents([.year, .month], from: date)),
              let first = calendar.date(byAdding: .month, value: -(count - 1), to: current) else { return [] }
        return (0..<count).compactMap { calendar.date(byAdding: .month, value: $0, to: first) }
    }

    static func summary(transactions: [TransactionRecord], monthCount: Int, endingAt date: Date = .now, calendar: Calendar = .current) -> AccountHistorySummary {
        let purchases = transactions.filter { !$0.isCredit && $0.amountMinor > 0 }
        var values = [Date: AccountMonthAccumulator]()
        for transaction in purchases {
            guard let month = calendar.date(from: calendar.dateComponents([.year, .month], from: transaction.date)) else { continue }
            var value = values[month] ?? AccountMonthAccumulator()
            value.count += 1
            value.hasPlaid = value.hasPlaid || transaction.source == .plaid
            value.hasStatement = value.hasStatement || transaction.source == .csv
            values[month] = value
        }
        let months = monthStarts(monthCount: monthCount, endingAt: date, calendar: calendar).map { month in
            let value = values[month] ?? AccountMonthAccumulator()
            return AccountCoverageMonth(date: month, hasPlaid: value.hasPlaid, hasStatement: value.hasStatement, count: value.count)
        }
        let years = Dictionary(grouping: months.reversed()) { calendar.component(.year, from: $0.date) }
            .map { AccountCoverageYear(year: $0.key, months: $0.value) }.sorted { $0.year > $1.year }
        return AccountHistorySummary(purchaseCount: purchases.count, latestPurchase: purchases.lazy.map(\.date).max(), years: years)
    }
}

struct AccountHistorySummary {
    let purchaseCount: Int
    let latestPurchase: Date?
    let years: [AccountCoverageYear]
}

private struct AccountMonthAccumulator {
    var count = 0
    var hasPlaid = false
    var hasStatement = false
}

struct AccountCoverageYear: Identifiable {
    let year: Int
    let months: [AccountCoverageMonth]
    var id: Int { year }
}

struct AccountCoverageMonth: Identifiable {
    let date: Date
    let hasPlaid: Bool
    let hasStatement: Bool
    let count: Int
    var id: Date { date }
    var isMissing: Bool { !hasPlaid && !hasStatement }
    var status: String { hasPlaid && hasStatement ? "Both" : hasPlaid ? "Synced" : hasStatement ? "Uploaded" : "Missing" }
    var symbol: String { hasPlaid && hasStatement ? "checkmark.circle.fill" : hasPlaid ? "arrow.triangle.2.circlepath.circle.fill" : hasStatement ? "doc.circle.fill" : "plus.circle" }
    var foreground: Color { hasPlaid ? .indigo : hasStatement ? .cyan : .secondary }
    var background: Color { foreground.opacity(isMissing ? 0.07 : 0.12) }
}

enum OutboxPublishing {
    static func isEligible(status: String, transaction: TransactionRecord) -> Bool {
        (status == "queued" || status == "failed") &&
        transaction.state != .personal && transaction.state != .pending && transaction.state != .published &&
        !transaction.isCredit && !transaction.isRemovedFromSource
    }

    static func pendingTotals(_ expenses: [(draft: SplitDraft, transaction: TransactionRecord, status: String)]) -> [String: Int64] {
        var totals: [String: Int64] = [:]
        for expense in expenses where isEligible(status: expense.status, transaction: expense.transaction) || expense.status == "publishing" {
            totals[expense.transaction.currencyCode, default: 0] += Int64(expense.draft.expenseAmountMinor ?? expense.transaction.amountMinor)
        }
        return totals
    }
}

struct OutboxView: View {
    @SwiftUI.Environment(\.modelContext) private var modelContext
    @SwiftUI.Environment(AppSession.self) private var session
    @Query(sort: \ExportAttempt.attemptedAt, order: .reverse) private var attempts: [ExportAttempt]
    @Query private var drafts: [SplitDraft]
    @Query private var transactions: [TransactionRecord]
    @State private var publishing = false
    @State private var selecting = false
    @State private var selected = Set<UUID>()
    @State private var confirmation: PublishSelection?
    @State private var resultMessage: String?
    @State private var editingRow: Row?
    @State private var combining: CombineSelection?

    private struct PublishSelection: Identifiable {
        let id = UUID()
        let attemptIDs: Set<UUID>
        let description: String
    }

    private struct Row: Identifiable {
        let attempt: ExportAttempt
        let draft: SplitDraft
        let transaction: TransactionRecord
        var id: UUID { attempt.id }
        var title: String { draft.expenseDescription ?? transaction.displayDescription }
        var eligible: Bool { OutboxPublishing.isEligible(status: attempt.status, transaction: transaction) }
    }

    private var rows: [Row] {
        let byTransaction = Dictionary(uniqueKeysWithValues: transactions
            .filter { DemoData.shouldDisplay($0, inDemoMode: session.isDemoMode) }
            .map { ($0.id, $0) })
        let byDraft = Dictionary(uniqueKeysWithValues: drafts.map { ($0.id, $0) })
        return attempts.compactMap { attempt in
            guard attempt.status != "combined", let draft = byDraft[attempt.draftID], let transaction = byTransaction[draft.transactionID] else { return nil }
            return Row(attempt: attempt, draft: draft, transaction: transaction)
        }
    }

    var body: some View {
        let visible = rows
        let eligible = visible.filter(\.eligible)
        let pending = visible.filter { $0.eligible || $0.attempt.status == "publishing" }
        let totals = OutboxPublishing.pendingTotals(visible.map { ($0.draft, $0.transaction, $0.attempt.status) })
        List {
            if session.isDemoMode { Text("Publishing to Splitwise is unavailable in demo mode.").foregroundStyle(.secondary) }
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Pending unpublished").font(.subheadline).foregroundStyle(.secondary)
                    if totals.isEmpty { Text("No pending expenses").font(.headline) }
                    ForEach(totals.keys.sorted(), id: \.self) { currency in
                        Text(Decimal(totals[currency] ?? 0) / 100, format: .currency(code: currency))
                            .font(.title2.weight(.semibold)).monospacedDigit()
                    }
                    Text("\(pending.count) expenses • total to publish").font(.caption).foregroundStyle(.secondary)
                    if !session.isDemoMode {
                        let waiting = visible.filter { !["published", "combined"].contains($0.attempt.status) && $0.draft.needsBackup }.count
                        if session.isSyncingOutbox { Label("Backing up…", systemImage: "arrow.triangle.2.circlepath").font(.caption) }
                        else if waiting > 0 { Label("\(waiting) drafts awaiting backup", systemImage: "icloud.slash").font(.caption).foregroundStyle(.orange) }
                        else if session.hasVerifiedOutboxBackup && session.outboxSyncError == nil { Label("Drafts backed up", systemImage: "checkmark.icloud").font(.caption).foregroundStyle(.secondary) }
                        else if session.outboxSyncError == nil { Label("Backup not yet verified", systemImage: "icloud").font(.caption).foregroundStyle(.secondary) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if let error = session.outboxSyncError, !session.isDemoMode {
                    Text(error).font(.footnote).foregroundStyle(.orange)
                    Button("Retry backup") { Task { await session.refreshTransactions(in: modelContext, bypassThrottle: true) } }
                        .disabled(session.isSyncingOutbox)
                }
            }
            if let resultMessage { Text(resultMessage).font(.subheadline) }
            if visible.isEmpty { ContentUnavailableView("Outbox is empty", systemImage: "paperplane", description: Text("Approved splits appear here before publishing.")) }
            ForEach(visible) { row in
                if selecting && row.eligible {
                    Button { toggle(row.id) } label: {
                        HStack {
                            Image(systemName: selected.contains(row.id) ? "checkmark.circle.fill" : "circle").foregroundStyle(.indigo)
                            expenseLabel(row)
                        }
                    }.buttonStyle(.plain)
                     .accessibilityAddTraits(selected.contains(row.id) ? .isSelected : [])
                } else {
                    HStack {
                        expenseLabel(row)
                        if !selecting && row.draft.canEdit(row.attempt, transaction: row.transaction) {
                            Button("Edit") { editingRow = row }
                                .buttonStyle(.bordered)
                                .accessibilityLabel("Edit \(row.title)")
                        }
                        if row.eligible && !selecting {
                            Button(row.attempt.status == "failed" ? "Retry" : "Publish") { confirm([row]) }
                                .buttonStyle(.bordered).disabled(session.isDemoMode)
                                .accessibilityLabel("Publish \(row.title) to Splitwise")
                        }
                    }
                }
            }
        }
        .disabled(publishing)
        .task { await session.syncOutbox(in: modelContext) }
        .refreshable { await session.refreshTransactions(in: modelContext, bypassThrottle: true) }
        .navigationTitle("Outbox")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if selecting {
                    Button("Cancel") { selecting = false; selected.removeAll() }.disabled(publishing)
                } else if !eligible.isEmpty && !session.isDemoMode {
                    Button("Select") { selecting = true }.disabled(publishing)
                    Button("Publish all") { confirm(eligible) }.disabled(publishing)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if selecting {
                let chosen = eligible.filter { selected.contains($0.id) }
                VStack(spacing: 8) {
                    HStack {
                        Text("\(chosen.count) selected").monospacedDigit()
                        Spacer()
                        Button("Publish selected") { confirm(chosen) }
                            .buttonStyle(.borderedProminent).disabled(chosen.isEmpty || publishing)
                    }
                    if chosen.count >= 2 {
                        Button {
                            combining = CombineSelection(charges: chosen.map(\.transaction), attempts: chosen.map(\.attempt))
                        } label: {
                            Label("Combine selected", systemImage: "rectangle.stack.badge.plus").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(publishing || !CombineSelection.valid(chosen.map(\.transaction)) ||
                            !chosen.allSatisfy { $0.draft.canEdit($0.attempt, transaction: $0.transaction) })
                    }
                }.padding().background(.regularMaterial)
            }
        }
        .alert("Publish to Splitwise?", isPresented: Binding(
            get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { selection in
            Button("Cancel", role: .cancel) {}
            Button("Publish") { Task { await publish(selection.attemptIDs) } }
        } message: { selection in
            Text(selection.description)
        }
        .overlay { if publishing { ProgressView("Publishing…").padding().background(.regularMaterial, in: .rect(cornerRadius: 14)) } }
        .sheet(item: $editingRow) { row in
            NavigationStack {
                SplitEditorView(transaction: row.transaction, draft: row.draft, attempt: row.attempt)
            }
        }
        .sheet(item: $combining) { selection in
            CombineChargesView(selection: selection) {
                selected.removeAll()
                selecting = false
                resultMessage = "Combined charges are ready in Review."
            }
        }
    }

    private func expenseLabel(_ row: Row) -> some View {
        HStack {
            Image(systemName: symbol(row.attempt.status)).foregroundStyle(color(row.attempt.status)).accessibilityHidden(true)
            VStack(alignment: .leading) {
                Text(row.title)
                Text(row.attempt.status.capitalized).font(.caption).foregroundStyle(.secondary)
                if !row.eligible && ["queued", "failed"].contains(row.attempt.status) {
                    Text("Not publishable — source charge is unavailable or has changed.").font(.caption).foregroundStyle(.secondary)
                }
                if row.attempt.status == "failed", let error = row.attempt.errorMessage {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(Decimal(row.draft.expenseAmountMinor ?? row.transaction.amountMinor) / 100,
                 format: .currency(code: row.transaction.currencyCode)).monospacedDigit()
        }
    }
    private func toggle(_ id: UUID) {
        if selected.remove(id) == nil { selected.insert(id) }
    }
    private func confirm(_ rows: [Row]) {
        guard !rows.isEmpty else { return }
        let names = rows.prefix(4).map(\.title).joined(separator: "\n")
        let remainder = rows.count > 4 ? "\nAnd \(rows.count - 4) more." : ""
        confirmation = PublishSelection(attemptIDs: Set(rows.map(\.id)),
            description: "Only the \(rows.count == 1 ? "following expense will" : "\(rows.count) expenses listed here will") be sent:\n\n\(names)\(remainder)")
    }
    private func publish(_ ids: Set<UUID>) async {
        guard !publishing, !session.isDemoMode, session.isAuthenticated,
              let token = KeychainStore.read("sessionToken") else { return }
        publishing = true; defer { publishing = false }
        resultMessage = nil
        await session.syncReviewDecisions(in: modelContext)
        await session.syncOutbox(in: modelContext)
        session.isPublishingOutbox = true
        defer { session.isPublishingOutbox = false }
        var sent = 0, failed = 0
        for row in rows where ids.contains(row.id) {
            guard session.isAuthenticated, !session.isDemoMode, KeychainStore.read("sessionToken") == token else { break }
            guard row.eligible, !row.transaction.reviewNeedsSync, !row.draft.needsBackup else { continue }
            let attempt = row.attempt, transaction = row.transaction
            let body = row.draft.payload(for: transaction)
            attempt.status = "publishing"; try? modelContext.save()
            do {
                attempt.splitwiseExpenseID = try await session.api.publish(body, idempotencyKey: attempt.idempotencyKey, sessionToken: token)
                attempt.status = "published"; attempt.errorMessage = nil; transaction.state = .published
                sent += 1
            } catch {
                attempt.status = "failed"; attempt.errorMessage = error.localizedDescription; transaction.state = .failed
                failed += 1
            }
            attempt.attemptedAt = .now; try? modelContext.save()
        }
        selected.removeAll(); selecting = false
        let skipped = ids.count - sent - failed
        var summary = ["Published \(sent) of \(ids.count)."]
        if failed > 0 { summary.append("\(failed) failed; use Retry to try again.") }
        if skipped > 0 { summary.append("\(skipped) not ready to publish; refresh and check their status.") }
        resultMessage = summary.joined(separator: " ")
    }
    private func symbol(_ status: String) -> String { status == "published" ? "checkmark.circle.fill" : status == "failed" ? "exclamationmark.circle.fill" : status == "removed" ? "xmark.circle.fill" : "clock.fill" }
    private func color(_ status: String) -> Color { status == "published" ? .green : status == "failed" ? .red : status == "removed" ? .secondary : .orange }
}

struct SettingsView: View {
    @SwiftUI.Environment(AppSession.self) private var session
    @State private var digestEnabled = true
    @State private var plaidMessage: String?
    @State private var confirmation: DestructiveAction?
    @SwiftUI.Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            Section("Connections") {
                PlaidConnectRow(message: $plaidMessage)
                Button { Task { do { openURL(try await session.api.splitwiseConnectURL()) } catch { plaidMessage = error.localizedDescription } } } label: { Label("Connect Splitwise", systemImage: "person.2") }
                    .disabled(session.isDemoMode)
                Button("Disconnect all cards", role: .destructive) { confirmation = .plaid }
                    .disabled(session.isDemoMode)
                Button("Disconnect Splitwise", role: .destructive) { confirmation = .splitwise }
                    .disabled(session.isDemoMode)
                if session.isDemoMode { Text("Sign in with Google or a development code to use live connections.").font(.caption).foregroundStyle(.secondary) }
            }
            Section("Review") {
                Toggle("Daily review digest", isOn: $digestEnabled).onChange(of: digestEnabled) { _, enabled in if enabled { Task { _ = try? await NotificationService.requestAuthorization() } } }
                Text("Notifications are sent only when posted charges are waiting for review.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Privacy") {
                Text("Bank credentials are handled by Plaid. Provider tokens stay encrypted on the LazySplit server.")
                Button("Sign out", role: .destructive) { session.signOut() }
                Button("Delete account and data", role: .destructive) { confirmation = .account }
            }
            if let plaidMessage { Section { Text(plaidMessage) } }
        }
        .navigationTitle("Settings")
        .confirmationDialog("Are you sure?", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), titleVisibility: .visible) {
            Button(confirmation?.buttonTitle ?? "Continue", role: .destructive) { performConfirmedAction() }
            Button("Cancel", role: .cancel) { confirmation = nil }
        } message: {
            Text(confirmation?.message ?? "")
        }
    }

    private func performConfirmedAction() {
        guard let action = confirmation else { return }
        confirmation = nil
        Task {
            do {
                switch action {
                case .plaid: try await session.api.disconnectPlaid(); plaidMessage = "Cards disconnected. Imported transaction history remains available."
                case .splitwise: try await session.api.disconnectSplitwise(); plaidMessage = "Splitwise disconnected."
                case .account: try await session.api.deleteAccount(); session.isAuthenticated = false
                }
            } catch { plaidMessage = error.localizedDescription }
        }
    }

    private enum DestructiveAction: Equatable {
        case plaid, splitwise, account
        var buttonTitle: String { self == .account ? "Delete account" : "Disconnect" }
        var message: String {
            switch self {
            case .plaid: "LazySplit will revoke all Plaid connections. Existing imported transactions remain until you delete your account."
            case .splitwise: "LazySplit will delete its stored Splitwise token and cached friends and groups."
            case .account: "This permanently deletes all LazySplit sessions, connections, transactions, drafts, and settings."
            }
        }
    }
}

private struct PlaidConnectRow: View {
    @SwiftUI.Environment(AppSession.self) private var session
    @Binding var message: String?
    var onConnected: @MainActor () -> Void = {}
    @State private var linkToken: String?
    @State private var loading = false
    @State private var hostedAuthSession: ASWebAuthenticationSession?
    @State private var hostedLink: HostedPlaidLink?
    @State private var showingHostedConnection = false
    @State private var activeHostedSessionID: UUID?
    @State private var hostedPresentationContext = PlaidHostedLinkPresentationContext()
    #if canImport(LinkKit)
    @State private var linkSession: PlaidLinkSession?
    @State private var showingLink = false
    #endif

    var body: some View {
        Button { Task { await connect() } } label: { Label(loading ? "Preparing secure connection…" : "Connect cards with Plaid", systemImage: "building.columns") }
            .disabled(loading || session.isDemoMode || showingHostedConnection)
            .sheet(isPresented: $showingHostedConnection, onDismiss: closeHostedConnection) {
                NavigationStack {
                    VStack(spacing: 20) {
                        Image(systemName: "building.columns").font(.largeTitle).foregroundStyle(.teal)
                        Text("Connect your account").font(.title2.bold())
                        Text("Complete the secure Plaid page. Use Cancel on that page, or close this panel, to return to LazySplit.")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button("Back to LazySplit") { closeHostedConnection() }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding()
                    .navigationTitle("Connect account")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button { closeHostedConnection() } label: {
                                Image(systemName: "xmark").frame(minWidth: 44, minHeight: 44)
                            }
                            .accessibilityLabel("Close account connection")
                        }
                    }
                    .task {
                        if let hostedLink, activeHostedSessionID == nil { startHostedLink(hostedLink) }
                    }
                }
            }
        #if canImport(LinkKit)
            .sheet(isPresented: $showingLink, onDismiss: { linkSession = nil }) {
                VStack(spacing: 0) {
                    HStack {
                        Text("Connect account").font(.headline)
                        Spacer()
                        Button {
                            showingLink = false
                            message = "Connection page closed."
                        } label: {
                            Image(systemName: "xmark").frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("Close account connection")
                    }
                    .padding(.horizontal)
                    Divider()
                    if let linkSession { linkSession.sheet() }
                    else { Spacer(); Text("Connection page unavailable.").foregroundStyle(.secondary); Spacer() }
                }
            }
        #endif
    }

    @MainActor private func connect() async {
        loading = true; defer { loading = false }
        do {
            #if DEBUG
            hostedLink = try await session.api.createPlaidHostedLink()
            showingHostedConnection = true
            #else
            let token = try await session.api.createPlaidLinkToken(); linkToken = token
            #if canImport(LinkKit)
            let configuration = LinkTokenConfiguration(token: token, onSuccess: { success in
                Task { @MainActor in
                    showingLink = false
                    do {
                        try await session.api.exchangePlaid(publicToken: success.publicToken)
                        message = "Account connected. Historical sync has started."
                        onConnected()
                    }
                    catch { message = error.localizedDescription }
                }
            }, onExit: { exit in
                Task { @MainActor in
                    showingLink = false
                    if let error = exit.error { message = error.localizedDescription }
                }
            }, onEvent: nil, onLoad: nil)
            linkSession = try Plaid.createPlaidLinkSession(configuration: configuration); showingLink = true
            #else
            message = "Plaid LinkKit is unavailable in this build."
            #endif
            #endif
        } catch { message = error.localizedDescription }
    }

    @MainActor private func startHostedLink(_ hostedLink: HostedPlaidLink) {
        activeHostedSessionID = hostedLink.sessionID
        let authSession = ASWebAuthenticationSession(url: hostedLink.url, callbackURLScheme: "lazysplit") { callbackURL, error in
            Task { @MainActor in
                guard activeHostedSessionID == hostedLink.sessionID else { return }
                activeHostedSessionID = nil
                hostedAuthSession = nil
                showingHostedConnection = false
                if let authError = error as? ASWebAuthenticationSessionError, authError.code == .canceledLogin {
                    await checkClosedHostedConnection(sessionID: hostedLink.sessionID)
                    return
                }
                guard error == nil, callbackURL?.scheme == "lazysplit" else {
                    message = error?.localizedDescription ?? "Plaid did not return a valid completion response."
                    return
                }
                await finishHostedLink(sessionID: hostedLink.sessionID)
            }
        }
        authSession.presentationContextProvider = hostedPresentationContext
        hostedAuthSession = authSession
        if !authSession.start() {
            activeHostedSessionID = nil
            hostedAuthSession = nil
            showingHostedConnection = false
            message = "Could not open Plaid's secure connection page."
        }
    }

    @MainActor private func closeHostedConnection() {
        let sessionID = activeHostedSessionID
        activeHostedSessionID = nil
        hostedAuthSession?.cancel()
        hostedAuthSession = nil
        showingHostedConnection = false
        hostedLink = nil
        if let sessionID {
            Task { await checkClosedHostedConnection(sessionID: sessionID) }
        }
    }

    @MainActor private func checkClosedHostedConnection(sessionID: UUID) async {
        message = "Connection page closed. Checking whether Plaid finished…"
        do {
            let status = try await session.api.completePlaidHostedLink(sessionID: sessionID)
            if status.state == "connected" {
                message = "Bank connection completed. Historical sync has started."
                onConnected()
            } else {
                message = "Connection page closed. If you completed Plaid, refresh Accounts shortly to check the result."
            }
        } catch {
            message = "Connection page closed. Could not check its status; refresh Accounts when you’re online."
        }
    }

    @MainActor private func finishHostedLink(sessionID: UUID) async {
        loading = true; defer { loading = false }
        do {
            for _ in 0..<20 {
                let status = try await session.api.completePlaidHostedLink(sessionID: sessionID)
                switch status.state {
                case "connected":
                    message = status.connectedCount == 1 ? "Bank connection completed. Historical sync has started." : "\(status.connectedCount) bank connections completed. Historical sync has started."
                    onConnected()
                    return
                case "exited":
                    message = status.message ?? "Plaid connection was not completed."
                    return
                case "failed":
                    message = status.message ?? "Plaid could not finish this connection."
                    return
                default:
                    try await Task.sleep(for: .seconds(1))
                }
            }
            message = "Plaid is still finishing the connection. Refresh Cards & Accounts in a moment."
        } catch { message = error.localizedDescription }
    }
}

@MainActor
private final class PlaidHostedLinkPresentationContext: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }
}

enum DemoData {
    static let friends = [
        SplitwiseFriend(id: 101, firstName: "Maya", lastName: "Chen", sortOrder: 0, interactionCount: 12),
        SplitwiseFriend(id: 102, firstName: "Jordan", lastName: "Lee", sortOrder: 1, interactionCount: 7),
        SplitwiseFriend(id: 103, firstName: "Sam", lastName: "Patel", sortOrder: 2, interactionCount: 3)
    ]
    static func isLegacyDemo(_ transaction: TransactionRecord) -> Bool {
        guard transaction.accountID == nil, transaction.externalID == nil, transaction.originalDescription.isEmpty else { return false }
        switch (transaction.accountName, transaction.merchant, transaction.amountMinor) {
        case ("Sapphire • 4242", "Taco Joint", 6840), ("Sapphire • 4242", "United Airlines", 42819),
             ("Freedom • 8811", "City Market", 9732), ("Freedom • 8811", "Lyft", 2487),
             ("Sapphire • 4242", "Mountain Cabin", 61200): return true
        default: return false
        }
    }

    static func shouldDisplay(_ transaction: TransactionRecord, inDemoMode: Bool) -> Bool {
        let demo = transaction.isDemo || isLegacyDemo(transaction)
        return inDemoMode ? demo : !demo
    }

    static var transactions: [TransactionRecord] {
        [
            TransactionRecord(source: .plaid, accountName: "Sapphire • 4242", merchant: "Taco Joint", date: .now.addingTimeInterval(-86_400), amountMinor: 6840, category: "Food", isDemo: true),
            TransactionRecord(source: .plaid, accountName: "Sapphire • 4242", merchant: "United Airlines", date: .now.addingTimeInterval(-172_800), amountMinor: 42819, category: "Travel", isDemo: true),
            TransactionRecord(source: .plaid, accountName: "Freedom • 8811", merchant: "City Market", date: .now.addingTimeInterval(-250_000), amountMinor: 9732, category: "Food", isDemo: true),
            TransactionRecord(source: .plaid, accountName: "Freedom • 8811", merchant: "Lyft", date: .now.addingTimeInterval(-340_000), amountMinor: 2487, state: .pending, category: "Transportation", isDemo: true),
            TransactionRecord(source: .csv, accountName: "Sapphire • 4242", merchant: "Mountain Cabin", date: Calendar.current.date(byAdding: .year, value: -2, to: .now)!, amountMinor: 61200, category: "Travel", isDemo: true)
        ]
    }
}
