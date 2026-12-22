import AuthenticationServices
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
#if canImport(GoogleSignIn)
import GoogleSignIn
#endif

struct RootView: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        Group {
            if session.isAuthenticated { MainTabView() }
            else { OnboardingView() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .lazySplitSessionExpired).receive(on: RunLoop.main)) { notification in
            session.expireAuthentication(message: notification.object as? String)
        }
        .alert("Something went wrong", isPresented: Binding(get: { session.lastError != nil }, set: { if !$0 { session.lastError = nil } })) {
            Button("OK", role: .cancel) { session.lastError = nil }
        } message: { Text(session.lastError ?? "") }
    }
}

struct OnboardingView: View {
    @Environment(AppSession.self) private var session
    @State private var isWorking = false
    @State private var developmentAccessCode = ""

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color.indigo.opacity(0.85), Color.blue.opacity(0.65)], startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 28) {
                Spacer()
                Image(systemName: "arrow.left.arrow.right.circle.fill")
                    .font(.system(size: 64)).symbolRenderingMode(.hierarchical).foregroundStyle(.white)
                VStack(alignment: .leading, spacing: 12) {
                    Text("Catch up without the spreadsheet.").font(.largeTitle.bold())
                    Text("Bring in card history, review shared charges, then send only what you approve to Splitwise.").font(.title3).foregroundStyle(.white.opacity(0.82))
                }.foregroundStyle(.white)
                Spacer()
                #if DEBUG
                SecureField("Development access code", text: $developmentAccessCode)
                    .textContentType(.password)
                    .padding().background(.white.opacity(0.14), in: .rect(cornerRadius: 12))
                    .foregroundStyle(.white)
                Button {
                    isWorking = true
                    Task {
                        do {
                            try await session.api.authenticateForDevelopment(accessCode: developmentAccessCode)
                            session.completeAuthentication()
                        } catch { session.lastError = error.localizedDescription }
                        isWorking = false
                    }
                } label: {
                    Label("Connect to LazySplit", systemImage: "server.rack")
                        .font(.headline).frame(maxWidth: .infinity).frame(height: 52)
                }
                .buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.indigo)
                .clipShape(.rect(cornerRadius: 14))
                .disabled(developmentAccessCode.isEmpty || isWorking)
                Text("The development code is stored only on your Mac and creates a real backend session for Plaid and Splitwise testing.")
                    .font(.caption).foregroundStyle(.white.opacity(0.75))
                #else
                SignInWithAppleButton(.continue) { request in
                    request.requestedScopes = [.email, .fullName]
                } onCompletion: { result in
                    guard case .success(let authorization) = result,
                          let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                          let identityData = credential.identityToken,
                          let identityToken = String(data: identityData, encoding: .utf8) else {
                        session.lastError = "Apple sign-in did not return an identity token."
                        return
                    }
                    let code = credential.authorizationCode.flatMap { String(data: $0, encoding: .utf8) }
                    isWorking = true
                    Task {
                        do { try await session.api.authenticate(identityToken: identityToken, authorizationCode: code); session.completeAuthentication() }
                        catch { session.lastError = error.localizedDescription }
                        isWorking = false
                    }
                }
                .signInWithAppleButtonStyle(.white)
                .frame(height: 52).clipShape(.rect(cornerRadius: 14))
                #endif
                Button {
                    Task { await signInWithGoogle() }
                } label: {
                    Label("Continue with Google", systemImage: "g.circle.fill")
                        .font(.headline).frame(maxWidth: .infinity).frame(height: 52)
                }
                .buttonStyle(.bordered).tint(.white).foregroundStyle(.white)
                .clipShape(.rect(cornerRadius: 14))
                .disabled(isWorking)
                Button("Preview demo data (connections disabled)") { session.useDemoMode() }
                    .frame(maxWidth: .infinity).foregroundStyle(.white).padding(.bottom, 12)
            }.padding(28)
            if isWorking { ProgressView().tint(.white) }
        }
    }

    @MainActor private func signInWithGoogle() async {
        #if canImport(GoogleSignIn)
        guard let clientID = Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String,
              let serverClientID = Bundle.main.object(forInfoDictionaryKey: "GIDServerClientID") as? String,
              !clientID.isEmpty, !serverClientID.isEmpty,
              let presenting = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController else {
            session.lastError = "Google Sign-In is not configured in this build."
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID, serverClientID: serverClientID)
            let result = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenting)
            guard let identityToken = result.user.idToken?.tokenString else { throw APIError.invalidResponse }
            try await session.api.authenticateWithGoogle(identityToken: identityToken)
            session.completeAuthentication()
        } catch { session.lastError = error.localizedDescription }
        #else
        session.lastError = "Google Sign-In is unavailable in this build."
        #endif
    }
}

struct MainTabView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var modelContext
    @Environment(AppSession.self) private var session
    @Query private var exportAttempts: [ExportAttempt]
    var body: some View {
        TabView {
            NavigationStack { InboxView(reviewScope: .toReview) }
                .tabItem { Label("Review", systemImage: "checklist") }
            NavigationStack { CardsAccountsView() }
                .tabItem { Label("Accounts", systemImage: "creditcard.and.123") }
            NavigationStack { FriendsManagementView() }
                .tabItem { Label("People", systemImage: "person.2.fill") }
            NavigationStack { ActivityView() }
                .tabItem { Label("Activity", systemImage: "clock.arrow.circlepath") }
                .badge(exportAttempts.filter { $0.status == "queued" || $0.status == "failed" }.count)
        }
        .tint(.indigo)
        .task(id: session.isDemoMode) {
            prepareLocalDataForCurrentSession()
            guard !session.isDemoMode, KeychainStore.read("sessionToken") != nil else { return }
            if let deviceToken = UserDefaults.standard.string(forKey: "apnsDeviceToken") { try? await session.api.registerDevice(token: deviceToken) }
            await session.refreshTransactions(in: modelContext)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await session.refreshTransactions(in: modelContext) } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .didReceiveAPNSToken)) { notification in
            guard let token = notification.object as? String, KeychainStore.read("sessionToken") != nil else { return }
            Task { try? await session.api.registerDevice(token: token) }
        }
    }

    private func prepareLocalDataForCurrentSession() {
        guard let transactions = try? modelContext.fetch(FetchDescriptor<TransactionRecord>()) else { return }
        if session.isDemoMode {
            guard !transactions.contains(where: \.isDemo) else { return }
            DemoData.transactions.forEach(modelContext.insert)
            try? modelContext.save()
            return
        }

        let demoIDs = Set(transactions.filter { $0.isDemo || DemoData.isLegacyDemo($0) }.map(\.id))
        guard !demoIDs.isEmpty else { return }
        let drafts = (try? modelContext.fetch(FetchDescriptor<SplitDraft>())) ?? []
        let exportAttempts = (try? modelContext.fetch(FetchDescriptor<ExportAttempt>())) ?? []
        drafts.filter { demoIDs.contains($0.transactionID) }.forEach { draft in
            exportAttempts.filter { $0.draftID == draft.id }.forEach(modelContext.delete)
            modelContext.delete(draft)
        }
        transactions.filter { demoIDs.contains($0.id) }.forEach(modelContext.delete)
        try? modelContext.save()
    }
}

struct InboxView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(AppSession.self) private var session
    @Query private var allTransactions: [TransactionRecord]
    let reviewScope: InboxReviewScope
    @State private var reviewedCount = 0
    @State private var filters = InboxFilters()
    @State private var showingFilters = false
    @State private var search = ""
    @State private var debouncedSearch = ""
    @State private var selected = Set<UUID>()
    @State private var combining: CombineSelection?
    @State private var undoActions: [(TransactionRecord, ReviewState)] = []
    @State private var lastAction = ""
    @State private var collapsedGroups = Set<String>()
    @AppStorage("inbox.historyGrouping") private var historyGrouping: InboxGrouping = .month
    @State private var newExpanded = true
    @State private var newDisplayLimit = 100
    @State private var didInitializeGroups = false
    @State private var quickFilter = InboxQuickFilter.all
    @State private var showingFocusReview = false
    @AppStorage("inbox.colorCodeByAccount") private var colorCodeByAccount = false
    @AppStorage("inbox.accountColors") private var savedAccountColors = Data()

    init(reviewScope: InboxReviewScope) {
        self.reviewScope = reviewScope
        if reviewScope == .toReview {
            _allTransactions = Query(
                filter: #Predicate<TransactionRecord> { $0.stateRaw == "pending" || $0.stateRaw == "needsReview" },
                sort: \TransactionRecord.date,
                order: .reverse
            )
        } else {
            _allTransactions = Query(
                filter: #Predicate<TransactionRecord> { $0.stateRaw != "pending" && $0.stateRaw != "needsReview" },
                sort: \TransactionRecord.date,
                order: .reverse
            )
        }
    }

    var body: some View {
        let inboxTransactions = allTransactions.filter {
            DemoData.shouldDisplay($0, inDemoMode: session.isDemoMode) && !$0.isRemovedFromSource && !$0.isCredit && $0.amountMinor > 0
        }
        let scopedTransactions = inboxTransactions.filter(reviewScope.includes)
        let quickFilteredTransactions = reviewScope == .toReview ? scopedTransactions.filter(quickFilter.includes) : scopedTransactions
        let snapshot = InboxSnapshot.make(records: quickFilteredTransactions, demoMode: session.isDemoMode, filters: filters, search: debouncedSearch, grouping: historyGrouping)
        let colors = AccountColors.assignments(for: snapshot.accountKeys, retaining: (try? JSONDecoder().decode([String: Int].self, from: savedAccountColors)) ?? [:])
        let groups = snapshot.historyGroups
        let arrivals = snapshot.newTransactions
        let displayedArrivals = Array(arrivals.prefix(newDisplayLimit))
        let combineCandidates = selected.count >= 2 ? allTransactions.filter { selected.contains($0.id) } : []
        List(selection: $selected) {
            if reviewScope == .toReview {
                Section {
                    ReviewSummaryCard(transactions: scopedTransactions, reviewedCount: reviewedCount) {
                        showingFocusReview = true
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
            } else {
                Section {
                    WeeklyRecapCard(transactions: scopedTransactions)
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
            }
            if session.isRefreshingTransactions || filters.validationError != nil || session.reviewSyncError != nil || session.transactionRefreshError != nil {
                Section {
                if session.isRefreshingTransactions { ProgressView("Updating charges…") }
                if let error = filters.validationError { Text(error).foregroundStyle(.red) }
                if let error = session.reviewSyncError { Text(error).foregroundStyle(.orange) }
                if let error = session.transactionRefreshError { Text(error).foregroundStyle(.red) }
                }
                .listRowSeparator(.hidden)
            }
            if reviewScope == .toReview {
                Section {
                HStack(spacing: 12) {
                    Button {
                        newExpanded.toggle()
                        if !newExpanded { selected.subtract(arrivals.map(\.id)) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkle").foregroundStyle(.indigo)
                            Text("New").font(.headline)
                            InboxCountBadge(count: arrivals.count)
                            Image(systemName: newExpanded ? "chevron.up" : "chevron.down")
                                .font(.caption2).foregroundStyle(.secondary)
                        }.frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New, \(arrivals.count) newly imported charges")
                    .accessibilityValue(newExpanded ? "Expanded" : "Collapsed")
                    Spacer(minLength: 4)
                    if !arrivals.isEmpty {
                        Button("Mark seen") { markNewSeen(arrivals) }
                            .font(.caption.weight(.semibold)).buttonStyle(.borderless)
                            .accessibilityHint("Moves the \(arrivals.count) matching new charges into the grouped history without changing their review status.")
                    }
                }
                .listRowSeparator(.hidden)
                if newExpanded {
                    if arrivals.isEmpty {
                        Text(filters.activeCount > 0 || !search.isEmpty ? "No new charges match these filters." : "Newly imported charges will appear here.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(displayedArrivals) { transaction in transactionLink(transaction, colors: colors) }
                        if displayedArrivals.count < arrivals.count {
                            Button("Show 100 more (\(arrivals.count - displayedArrivals.count) remaining)") {
                                newDisplayLimit = min(newDisplayLimit + 100, arrivals.count)
                            }
                            .frame(maxWidth: .infinity).font(.subheadline.weight(.semibold))
                            .accessibilityHint("Loads the next page of newly imported charges.")
                        }
                    }
                }
                }
            }
            if snapshot.filtered.isEmpty {
                ContentUnavailableView(
                    reviewScope == .toReview ? "Nothing to review" : "No reviewed charges",
                    systemImage: reviewScope == .toReview ? "checkmark.circle" : "clock.arrow.circlepath",
                    description: Text(reviewScope == .toReview
                        ? "New and pending charges will appear here. Credits and refunds are excluded."
                        : "Charges appear here after you mark them personal, shared, queued, published, or failed.")
                )
                    .listRowBackground(Color.clear)
            }
            if !groups.isEmpty {
                Text(historyGrouping.sectionTitle).font(.headline).foregroundStyle(.secondary)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(groups) { group in
                Section {
                    InboxGroupHeader(group: group, expanded: !collapsedGroups.contains(group.id)) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if collapsedGroups.contains(group.id) { collapsedGroups.remove(group.id) }
                            else {
                                collapsedGroups.insert(group.id)
                                selected.subtract(group.transactions.map(\.id))
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowSeparator(.hidden)
                    if !collapsedGroups.contains(group.id) {
                        ForEach(group.transactions) { transaction in
                            transactionLink(transaction, colors: colors)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(14)
        .scrollContentBackground(.hidden)
        .background(Color(.systemGroupedBackground))
        .navigationTitle(reviewScope == .toReview ? "Review" : "Activity")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                InboxAccountLegend(accounts: snapshot.accountLegend, colors: colors, selectedAccount: Binding(
                    get: { filters.account },
                    set: { filters.account = $0 }
                ))
                if reviewScope == .toReview { InboxQuickFilterBar(selection: $quickFilter) }
            }
        }
        .fullScreenCover(isPresented: $showingFocusReview) {
            FocusReviewView(transactions: scopedTransactions)
        }
        .refreshable { await session.refreshTransactions(in: modelContext, force: true) }
        .onChange(of: snapshot.accountKeys, initial: true) { _, _ in
            if let data = try? JSONEncoder().encode(colors) { savedAccountColors = data }
        }
        .task(id: search) {
            do {
                try await Task.sleep(for: .milliseconds(200))
                debouncedSearch = search
            } catch {}
        }
        .task(id: "\(scopedTransactions.count):\(session.isDemoMode)") {
            guard reviewScope == .toReview else { return }
            refreshReviewedCount()
        }
        .onChange(of: search) { _, _ in newExpanded = true; newDisplayLimit = 100; selected.removeAll() }
        .onChange(of: filters) { _, _ in collapsedGroups.removeAll(); didInitializeGroups = false; newExpanded = true; newDisplayLimit = 100; selected.removeAll() }
        .onChange(of: quickFilter) { _, _ in collapsedGroups.removeAll(); didInitializeGroups = false; selected.removeAll() }
        .onChange(of: historyGrouping) { _, _ in collapsedGroups.removeAll(); didInitializeGroups = false; selected.removeAll() }
        .onChange(of: arrivals.count) { old, new in
            if new > old { newExpanded = true; newDisplayLimit = 100 }
        }
        .onChange(of: groups.map(\.id), initial: true) { _, ids in
            guard !didInitializeGroups else { return }
            collapsedGroups = groups.reduce(0, { $0 + $1.transactions.count }) > 300 ? Set(ids.dropFirst()) : []
            didInitializeGroups = true
        }
        .onChange(of: filters.excludePersonal) { _, hide in if hide && filters.state == .personal { filters.state = nil } }
        .searchable(text: $search, prompt: "Search charges")
        .sheet(isPresented: $showingFilters) {
            InboxFilterSheet(filters: $filters, transactions: snapshot.visible, allowedStates: reviewScope.states)
        }
        .sheet(item: $combining) { selection in
            CombineChargesView(selection: selection) { selected.removeAll(); undoActions = [] }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { showingFilters = true } label: {
                    Image(systemName: "line.3.horizontal.decrease")
                        .overlay(alignment: .topTrailing) {
                            if filters.activeCount > 0 {
                                Circle().fill(Color.indigo).frame(width: 7, height: 7).offset(x: 3, y: -2)
                            }
                        }
                }
                .accessibilityLabel(filters.activeCount == 0 ? "Filters" : "Filters, \(filters.activeCount) active")
                Menu {
                    Picker("Group by", selection: $historyGrouping) {
                        ForEach(InboxGrouping.allCases) { Text($0.title).tag($0) }
                    }
                    Divider()
                    Toggle("Color by card / account", isOn: $colorCodeByAccount)
                    if reviewScope == .reviewed {
                        Toggle("Hide personal transactions", isOn: $filters.excludePersonal)
                    }
                    Divider()
                    Button("Expand all groups", systemImage: "rectangle.expand.vertical") { collapsedGroups.removeAll() }
                    Button("Collapse all groups", systemImage: "rectangle.compress.vertical") {
                        collapsedGroups = Set(groups.map(\.id)); selected.removeAll()
                    }
                } label: { Image(systemName: "slider.horizontal.3") }
                .accessibilityLabel("View options")
                EditButton()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !selected.isEmpty || !undoActions.isEmpty {
                VStack(spacing: 8) {
                    if !selected.isEmpty {
                        InboxBulkActionBar(
                            count: selected.count,
                            markPersonal: { bulkSet(.personal) },
                            returnToReview: { bulkSet(.needsReview) }
                        )
                        if selected.count >= 2 {
                            Button {
                                combining = CombineSelection(charges: combineCandidates)
                            } label: {
                                Label("Combine charges", systemImage: "rectangle.stack.badge.plus")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!CombineSelection.valid(combineCandidates) ||
                                combineCandidates.count != selected.count || combineCandidates.contains { $0.state == .queued })
                        }
                    }
                    if !undoActions.isEmpty {
                        HStack {
                            Text(lastAction).font(.subheadline).lineLimit(1)
                            Spacer()
                            Button("Undo") { undo() }.fontWeight(.semibold)
                        }
                        .padding(.horizontal, 14).frame(minHeight: 44)
                        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 14))
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.regularMaterial)
            }
        }
    }

    private func transactionLink(_ transaction: TransactionRecord, colors: [String: Int]) -> some View {
        NavigationLink {
            if reviewScope == .reviewed && transaction.state == .queued {
                ReviewedChargeEditor(transaction: transaction)
            } else {
                SplitEditorView(transaction: transaction)
            }
        } label: {
            TransactionRow(transaction: transaction, accountColor: colorCodeByAccount ? AccountColors.color(for: transaction.accountColorKey, in: colors) : nil)
        }
        .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 14))
        .listRowBackground(Color(.secondarySystemGroupedBackground))
        .tag(transaction.id)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if transaction.canClassify {
                Button { set(transaction, to: transaction.state == .personal ? .needsReview : .sharedDraft) } label: {
                    Label(transaction.state == .personal ? "Return to review" : "Shared", systemImage: "person.2.fill")
                }.tint(.indigo)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if transaction.canClassify && transaction.state != .personal {
                Button { set(transaction, to: .personal) } label: { Label("Personal", systemImage: "person.fill") }.tint(.gray)
            }
        }
    }

    private func refreshReviewedCount() {
        let descriptor: FetchDescriptor<TransactionRecord>
        if session.isDemoMode {
            descriptor = FetchDescriptor(predicate: #Predicate {
                $0.isDemo && $0.stateRaw != "pending" && $0.stateRaw != "needsReview" && !$0.isCredit && !$0.isRemovedFromSource && $0.amountMinor > 0
            })
        } else {
            descriptor = FetchDescriptor(predicate: #Predicate {
                !$0.isDemo && $0.stateRaw != "pending" && $0.stateRaw != "needsReview" && !$0.isCredit && !$0.isRemovedFromSource && $0.amountMinor > 0
            })
        }
        reviewedCount = (try? modelContext.fetchCount(descriptor)) ?? 0
    }

    private func markNewSeen(_ records: [TransactionRecord]) {
        records.forEach { $0.newImportDismissed = true }
        selected.subtract(records.map(\.id))
        // Reveal the destination groups; "seen" never changes review or approval state.
        collapsedGroups.removeAll(); didInitializeGroups = false; newDisplayLimit = 100
        do { try modelContext.save() }
        catch {
            records.forEach { $0.newImportDismissed = false }
            session.reviewSyncError = "Could not mark charges seen: \(error.localizedDescription)"
        }
    }

    private func set(_ transaction: TransactionRecord, to state: ReviewState) {
        apply([transaction], state: state)
    }
    private func undo() {
        session.classify(undoActions, in: modelContext)
        undoActions = []
    }
    private func bulkSet(_ state: ReviewState) {
        // Selection is cleared whenever filters/grouping change, so selected IDs
        // already identify the visible rows. Avoid filtering and sorting the full
        // multi-year inbox again on every bulk action.
        apply(allTransactions.filter { selected.contains($0.id) }, state: state)
        selected.removeAll()
    }
    private func apply(_ records: [TransactionRecord], state: ReviewState) {
        let editable = records.filter { $0.canClassify && $0.state != state }
        guard !editable.isEmpty else { return }
        undoActions = editable.map { ($0, $0.state) }
        session.classify(editable.map { ($0, state) }, in: modelContext)
        lastAction = "\(editable.count) marked \(state.title.lowercased())"
    }
}

struct CombineSelection: Identifiable {
    let id = UUID()
    let charges: [TransactionRecord]
    var attempts: [ExportAttempt] = []

    static func valid(_ charges: [TransactionRecord]) -> Bool {
        charges.count >= 2 && charges.count <= 100 && Set(charges.map(\.id)).count == charges.count &&
        Set(charges.map(\.currencyCode)).count == 1 && charges.allSatisfy(\.canCombine) &&
        charges.reduce(Int64(0)) { $0 + Int64($1.amountMinor) } <= Int64(Int32.max)
    }
}

struct CombineChargesView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(AppSession.self) private var session
    let selection: CombineSelection
    let onCombined: () -> Void
    @State private var name = ""
    @State private var saving = false
    @State private var error: String?

    private var total: Int { selection.charges.reduce(0) { $0 + $1.amountMinor } }
    private var currency: String { selection.charges.first?.currencyCode ?? "USD" }
    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var eligible: Bool {
        CombineSelection.valid(selection.charges) &&
        (selection.attempts.isEmpty
         ? selection.charges.allSatisfy { $0.state != .queued }
         : selection.attempts.count == selection.charges.count &&
           selection.attempts.allSatisfy { $0.status == "queued" && $0.splitwiseExpenseID == nil } &&
           selection.charges.allSatisfy { $0.state == .queued })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Combined charge") {
                    TextField("Name (e.g. Weekend trip)", text: $name)
                    LabeledContent("Total") { Text(Decimal(total) / 100, format: .currency(code: currency)).fontWeight(.semibold) }
                    Text("Uses the most recent transaction date. All charges must be in the same currency.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("\(selection.charges.count) original charges") {
                    ForEach(selection.charges) { charge in
                        LabeledContent(charge.displayDescription) {
                            Text(charge.amount, format: .currency(code: charge.currencyCode))
                        }
                    }
                }
                if !selection.attempts.isEmpty {
                    Text("The selected queued splits will be replaced by one new charge in Review using the sum of the original charges. Choose the split total, people and shares again before publishing.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let error { Text(error).foregroundStyle(.red) }
                Button(saving ? "Combining…" : "Combine charges") { Task { await combine() } }
                    .disabled(saving || !eligible || title.isEmpty || title.utf16.count > 200 || session.isRefreshingTransactions)
            }
            .navigationTitle("Combine transactions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) } }
            .interactiveDismissDisabled(saving)
        }
    }

    private func combine() async {
        guard !saving, eligible, !title.isEmpty, title.utf16.count <= 200 else { return }
        saving = true; defer { saving = false }
        do {
            let records = selection.charges
            if !session.isDemoMode {
                await session.syncReviewDecisions(in: modelContext)
                guard eligible, records.allSatisfy({ !$0.reviewNeedsSync }) else {
                    error = "Review changes are still syncing. Refresh and try again."; return
                }
                let response: CombinedChargeResponse = try await session.api.request("/v1/transactions/combine", method: "POST",
                    body: CombinedChargeRequest(id: selection.id, name: title, transactionIDs: records.map(\.id)))
                guard response.id == selection.id else { error = "Unexpected combination response."; return }
            }
            // The server has committed the combination. Hide the original charges
            // locally and retire any selected, never-published outbox attempts.
            records.forEach { $0.isRemovedFromSource = true }
            selection.attempts.forEach { $0.status = "combined" }
            if session.isDemoMode {
                let charge = TransactionRecord(id: selection.id, source: .csv, accountName: "Combined charges", merchant: title,
                    originalDescription: records.map(\.merchant).joined(separator: " · "), date: records.map(\.date).max() ?? .now,
                    amountMinor: total, currencyCode: currency, isDemo: true)
                charge.isCombined = true
                modelContext.insert(charge)
            }
            try modelContext.save()
            onCombined()
            if !session.isDemoMode {
                await session.refreshTransactions(in: modelContext, bypassThrottle: true)
            }
            dismiss()
        } catch {
            self.error = errorMessage(error)
        }
    }

    private func errorMessage(_ error: Error) -> String { "Could not combine charges: \(error.localizedDescription)" }
}

struct InboxBulkActionBar: View {
    let count: Int
    let markPersonal: () -> Void
    let returnToReview: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text("\(count) selected")
                .font(.subheadline.weight(.semibold)).monospacedDigit()
                .lineLimit(1)
            Spacer(minLength: 4)
            Button(action: returnToReview) {
                Label("Review", systemImage: "arrow.uturn.backward")
            }
            .buttonStyle(.bordered)
            Button(action: markPersonal) {
                Label("Personal", systemImage: "person.fill")
            }
            .buttonStyle(.borderedProminent).tint(.gray)
        }
        .padding(.horizontal, 14).frame(minHeight: 52)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
        .accessibilityElement(children: .contain)
    }
}

private struct ReviewedChargeEditor: View {
    let transaction: TransactionRecord
    @Query private var drafts: [SplitDraft]
    @Query(filter: #Predicate<ExportAttempt> { $0.status == "queued" }) private var attempts: [ExportAttempt]

    init(transaction: TransactionRecord) {
        self.transaction = transaction
        let id = transaction.id
        _drafts = Query(filter: #Predicate<SplitDraft> { $0.transactionID == id })
    }

    var body: some View {
        if let draft = drafts.first(where: { draft in attempts.contains { draft.canEdit($0, transaction: transaction) } }),
           let attempt = attempts.first(where: { draft.canEdit($0, transaction: transaction) }) {
            SplitEditorView(transaction: transaction, draft: draft, attempt: attempt)
        } else {
            SplitEditorView(transaction: transaction)
        }
    }
}

struct SplitEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(AppSession.self) private var session
    let transaction: TransactionRecord
    private let editingDraft: SplitDraft?
    private let editingAttempt: ExportAttempt?
    private let originalGroupID: Int?
    private let savedPeople: [SplitwiseFriend]
    @Query private var rules: [SuggestionRule]
    @State private var friends: [SplitwiseFriend] = []
    @State private var groups: [FriendGroup] = []
    @State private var splitwiseGroups: [SplitwiseGroup] = []
    @State private var splitwiseGroupID: Int?
    @State private var splitwiseGroupsError: String?
    @State private var selected = Set<Int>()
    @State private var exactAmounts = [Int: String]()
    @State private var parts = [Int: Int]()
    @State private var selfParts = 1
    @State private var splitMode = SplitMode.equal
    @State private var descriptionText: String
    @State private var totalText = ""
    @State private var saveError: String?
    @State private var confirmingUncombine = false
    @State private var separating = false

    private var customDescription: String? { ExpenseDescription.customTitle(descriptionText) }
    private var descriptionIsValid: Bool { (customDescription?.utf16.count ?? 0) <= ExpenseDescription.maxTitleLength }
    private var expenseDate: Date { editingDraft?.expenseDate ?? transaction.date }
    private var postedDescription: String { ExpenseDescription.posted(customDescription ?? transaction.merchant, date: expenseDate) }
    private var canSaveSplit: Bool {
        if let editingDraft, let editingAttempt { return editingDraft.canEdit(editingAttempt, transaction: transaction) }
        return transaction.canSplit
    }
    private var splitTotal: Int? {
        if totalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return transaction.amountMinor > 0 ? transaction.amountMinor : nil
        }
        return parseAmount(totalText)
    }

    private func parseAmount(_ text: String) -> Int? {
        SplitCalculator.exactMinor(text, decimalSeparator: Locale.current.decimalSeparator ?? ".")
    }

    private var splitPeople: [SplitwiseFriend] {
        let originalPeople = editingDraft != nil && originalGroupID == splitwiseGroupID ? savedPeople : []
        guard let group = splitwiseGroups.first(where: { $0.id == splitwiseGroupID }) else {
            if splitwiseGroupID != nil { return originalPeople }
            let friendIDs = Set(friends.map(\.id))
            return friends + originalPeople.filter { !friendIDs.contains($0.id) }
        }
        let saved = Dictionary(uniqueKeysWithValues: friends.map { ($0.id, $0) })
        return group.members.map { member in
            saved[member.id] ?? SplitwiseFriend(id: member.id, firstName: member.firstName, lastName: member.lastName)
        }
    }

    init(transaction: TransactionRecord, initialMode: SplitMode = .equal, initialSelected: Set<Int> = [],
         draft: SplitDraft? = nil, attempt: ExportAttempt? = nil) {
        self.transaction = transaction
        editingDraft = draft
        editingAttempt = attempt
        originalGroupID = draft?.splitwiseGroupID
        savedPeople = draft?.participants.map { SplitwiseFriend(id: $0.splitwiseUserID, firstName: $0.displayName, lastName: nil) } ?? []
        let date = draft?.expenseDate ?? transaction.date
        let title = draft?.expenseDescription.map { ExpenseDescription.editableTitle($0, date: date) }
        _descriptionText = State(initialValue: title ?? transaction.customDescription ?? "")
        _splitMode = State(initialValue: draft.map { $0.splitKind == SplitMode.equal.rawValue ? .equal : .exact } ?? initialMode)
        _selected = State(initialValue: draft.map { Set($0.participants.map(\.splitwiseUserID)) } ?? initialSelected)
        _parts = State(initialValue: Dictionary(uniqueKeysWithValues: initialSelected.map { ($0, 1) }))
        _splitwiseGroupID = State(initialValue: draft?.splitwiseGroupID)
        _totalText = State(initialValue: draft.map { Self.amountInput($0.expenseAmountMinor ?? transaction.amountMinor) } ?? "")
        _exactAmounts = State(initialValue: Dictionary(uniqueKeysWithValues: (draft?.participants ?? []).map {
            ($0.splitwiseUserID, Self.amountInput($0.owedMinor))
        }))
    }

    private static func amountInput(_ minor: Int) -> String {
        "\(minor / 100)\(Locale.current.decimalSeparator ?? ".")\(String(format: "%02d", minor % 100))"
    }

    private var amountIsValid: Bool {
        guard let total = splitTotal else { return false }
        guard splitMode == .exact else { return true }
        var remaining = total
        for id in selected {
            guard let value = parseAmount(exactAmounts[id] ?? ""), value <= remaining else { return false }
            remaining -= value
        }
        return true
    }
    private var calculated: (friends: [Int: Int], selfAmount: Int) {
        guard let total = splitTotal, amountIsValid else { return ([:], 0) }
        switch splitMode {
        case .equal: return SplitCalculator.equal(totalMinor: total, friendIDs: selected.sorted())
        case .parts: return SplitCalculator.weighted(totalMinor: total, friendParts: selected.sorted().map { ($0, parts[$0] ?? 1) }, selfParts: selfParts)
        case .exact:
            let amounts = Dictionary(uniqueKeysWithValues: selected.map { ($0, parseAmount(exactAmounts[$0] ?? "") ?? 0) })
            return (amounts, total - amounts.values.reduce(0, +))
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Merchant", value: transaction.merchant)
                if transaction.isCombined == true {
                    LabeledContent("Original charges", value: transaction.originalDescription)
                }
                LabeledContent("Original charge") { Text(transaction.amount, format: .currency(code: transaction.currencyCode)).fontWeight(.semibold) }
                LabeledContent("Date", value: expenseDate.formatted(InboxMonth.dayFormat.year()))
                LabeledContent("Category", value: TransactionClassification.category(for: transaction).name)
                if TransactionClassification.category(for: transaction).inferred { Text("Suggested from the merchant name.").font(.caption).foregroundStyle(.secondary) }
                if let detail = transaction.categoryDetail { LabeledContent("Detail", value: TransactionClassification.title(detail)) }
                LabeledContent("Location", value: transaction.locationLabel)
                LabeledContent("Channel", value: transaction.paymentChannel ?? "Unknown")
            }
            Section("Description") {
                TextField("Description", text: $descriptionText, prompt: Text(transaction.merchant))
                if !descriptionIsValid { Text("Shorten the description to leave room for the date.").foregroundStyle(.red) }
                if editingDraft == nil && customDescription != transaction.customDescription {
                    Button("Save description") { saveDescription() }.disabled(!descriptionIsValid)
                }
                LabeledContent("Splitwise preview", value: postedDescription)
            }
            if canSaveSplit {
                Section("Split total") {
                    LabeledContent("Amount to split") {
                        TextField("Full charge", text: $totalText)
                            .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                            .accessibilityLabel("Amount to split in \(transaction.currencyCode)")
                    }
                    if splitTotal == nil { Text("Enter a positive amount with up to two decimal places.").foregroundStyle(.red) }
                    else if let splitTotal, splitTotal > transaction.amountMinor {
                        Text("This split is larger than the original charge.").foregroundStyle(.orange)
                    }
                    if !totalText.isEmpty { Button("Use original charge") { totalText = "" } }
                    Text("Leave blank to split the full charge. This does not change the bank transaction.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let saveError { Text(saveError).foregroundStyle(.red) }
            Section {
                if transaction.canClassify {
                    Button(transaction.state == .personal ? "Return to splitting review" : "Mark as personal — exclude from splitting") {
                        session.classify(transaction, as: transaction.state == .personal ? .needsReview : .personal, in: modelContext)
                    }
                }
                if transaction.isCombined == true && transaction.canClassify && !session.isDemoMode {
                    Button("Separate original charges", role: .destructive) { confirmingUncombine = true }
                        .disabled(separating || session.isRefreshingTransactions)
                }
                if transaction.state == .personal { Text("Personal transaction. It cannot be approved or published unless you return it to review.") }
                if transaction.isCredit { Text("Credit or refund. This is not a splittable charge.") }
                if let error = session.reviewSyncError { Text(error).foregroundStyle(.orange) }
            }
            if !splitwiseGroups.isEmpty || splitwiseGroupsError != nil || splitwiseGroupID != nil {
                Section("Splitwise destination") {
                    Picker("Group", selection: $splitwiseGroupID) {
                        Text("No group").tag(nil as Int?)
                        if let originalGroupID, !splitwiseGroups.contains(where: { $0.id == originalGroupID }) {
                            Text("Saved Splitwise group").tag(Optional(originalGroupID))
                        }
                        ForEach(splitwiseGroups) { group in Text(group.name).tag(Optional(group.id)) }
                    }
                    if let splitwiseGroupsError { Text(splitwiseGroupsError).font(.caption).foregroundStyle(.secondary) }
                    if splitwiseGroupID != nil {
                        Text("Only selected members share this charge. The expense goes to this group when you publish it from the outbox.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                Picker("Split", selection: $splitMode) {
                    ForEach(SplitMode.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented)
                if editingDraft?.splitKind == SplitMode.parts.rawValue && splitMode == .exact {
                    Text("Saved shares from the original parts split are shown as exact amounts.").font(.caption).foregroundStyle(.secondary)
                }
                if splitMode == .parts {
                    Stepper("Your parts: \(selfParts)", value: $selfParts, in: 1...99)
                    Text("Give someone 2 parts when they are covering two people's share. Parts are converted to exact amounts with cent-safe rounding.").font(.caption).foregroundStyle(.secondary)
                }
                if splitPeople.isEmpty {
                    Label(splitwiseGroupID == nil ? "Add people in the People tab or choose a Splitwise group." : "This group has no other members.", systemImage: "person.2.slash")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(splitPeople) { friend in
                    HStack {
                        Button { toggle(friend.id) } label: {
                            Image(systemName: selected.contains(friend.id) ? "checkmark.circle.fill" : "circle").foregroundStyle(.indigo)
                            Text(friend.displayName).foregroundStyle(.primary)
                        }.buttonStyle(.plain)
                        Spacer()
                        if splitMode == .exact && selected.contains(friend.id) {
                            TextField("0.00", text: Binding(get: { exactAmounts[friend.id] ?? "" }, set: { exactAmounts[friend.id] = $0 }))
                                .keyboardType(.decimalPad).multilineTextAlignment(.trailing).frame(width: 90)
                        } else if splitMode == .parts && selected.contains(friend.id) {
                            Stepper(value: Binding(get: { parts[friend.id] ?? 1 }, set: { parts[friend.id] = $0 }), in: 1...99) {
                                VStack(alignment: .trailing) {
                                    Text("\(parts[friend.id] ?? 1) part\((parts[friend.id] ?? 1) == 1 ? "" : "s")")
                                    Text(Decimal(calculated.friends[friend.id] ?? 0) / 100, format: .currency(code: transaction.currencyCode)).font(.caption).foregroundStyle(.secondary)
                                }
                            }.frame(maxWidth: 180)
                        } else if selected.contains(friend.id) {
                            Text(Decimal(calculated.friends[friend.id] ?? 0) / 100, format: .currency(code: transaction.currencyCode)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: { Text("Who shared it?") } footer: {
                if splitMode == .exact && splitTotal != nil && !amountIsValid { Text("Enter a positive amount for each person. Together they cannot exceed the split total.").foregroundStyle(.red) }
                if !selected.isEmpty && amountIsValid { Text("You pay \(Decimal(calculated.selfAmount) / 100, format: .currency(code: transaction.currencyCode)).") }
            }
            if splitwiseGroupID == nil && !groups.isEmpty {
                Section("Quick groups") {
                    ForEach(groups) { group in
                        let missingMembers = !Set(group.friendIDs).isSubset(of: Set(friends.map(\.id)))
                        Button {
                            selected = Set(group.friendIDs)
                        } label: {
                            VStack(alignment: .leading) {
                                HStack { Label(group.name, systemImage: "person.3.fill"); Spacer(); Text("\(group.friendIDs.count)").foregroundStyle(.secondary) }
                                if missingMembers { Text("Add this group's members in Friends to use it.").font(.caption).foregroundStyle(.secondary) }
                            }
                        }.disabled(missingMembers)
                    }
                }
            }
            Section {
                Button(editingDraft == nil ? "Approve and add to outbox" : "Save changes") { approve() }
                    .frame(maxWidth: .infinity).disabled(selected.isEmpty || !amountIsValid || !descriptionIsValid || !canSaveSplit)
            }
        }
        .navigationTitle(editingDraft == nil ? "Split expense" : "Edit queued split").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Separate this combined charge?", isPresented: $confirmingUncombine, titleVisibility: .visible) {
            Button("Return originals to Review", role: .destructive) { Task { await separateCharges() } }
        } message: {
            Text("The combined charge will be removed. Its original charges will return to the review inbox.")
        }
        .toolbar {
            if editingDraft != nil {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .onChange(of: splitwiseGroupID) { _, groupID in
            selected = groupID == nil ? [] : Set(splitwiseGroups.first(where: { $0.id == groupID })?.members.map(\.id) ?? [])
            exactAmounts.removeAll()
            parts.removeAll()
        }
        .task {
            if session.isDemoMode {
                friends = session.demoFriends
                if editingDraft == nil { if selected.isEmpty { applySuggestion() }; selected.formIntersection(Set(friends.map(\.id))) }
                return
            }
            async let remoteGroups = session.api.splitwiseGroups()
            do {
                async let liveFriends = session.api.friends()
                async let liveGroups = session.api.friendGroups()
                friends = try await liveFriends
                groups = try await liveGroups
                if editingDraft == nil { applySuggestion(); selected.formIntersection(Set(friends.map(\.id))) }
            } catch { }
            do {
                splitwiseGroups = try await remoteGroups
                if editingDraft != nil, let group = splitwiseGroups.first(where: { $0.id == splitwiseGroupID }) {
                    selected.formIntersection(Set(group.members.map(\.id)))
                }
            }
            catch { splitwiseGroupsError = "Could not load Splitwise groups: \(error.localizedDescription)" }
        }
    }

    private func toggle(_ id: Int) {
        if selected.contains(id) { selected.remove(id); exactAmounts.removeValue(forKey: id); parts.removeValue(forKey: id) }
        else { selected.insert(id); parts[id] = 1 }
    }
    private func applySuggestion() {
        guard let rule = rules.first(where: { $0.normalizedMerchant == TransactionFingerprint.normalize(transaction.merchant) }),
              let data = rule.participantIDsJSON.data(using: .utf8), let ids = try? JSONDecoder().decode([Int].self, from: data) else { return }
        selected = Set(ids)
    }
    private func saveDescription() {
        guard descriptionIsValid else { return }
        let previous = transaction.customDescription
        transaction.customDescription = customDescription
        do {
            try modelContext.save()
            saveError = nil
        } catch {
            transaction.customDescription = previous
            saveError = "Could not save your description."
        }
    }
    private func separateCharges() async {
        guard !separating, transaction.isCombined == true, transaction.canClassify else { return }
        separating = true; defer { separating = false }
        do {
            await session.syncReviewDecisions(in: modelContext)
            guard transaction.canClassify, !transaction.reviewNeedsSync else { saveError = "Refresh reviews first."; return }
            struct Response: Decodable {}
            let _: Response = try await session.api.request("/v1/transactions/\(transaction.id.uuidString)/uncombine", method: "POST")
            transaction.isRemovedFromSource = true
            try modelContext.save()
            await session.refreshTransactions(in: modelContext, bypassThrottle: true)
            dismiss()
        } catch { saveError = error.localizedDescription }
    }
    private func approve() {
        guard canSaveSplit, !selected.isEmpty, amountIsValid, descriptionIsValid, let splitTotal,
              selected.isSubset(of: Set(splitPeople.map(\.id))) else { return }
        let ids = selected.sorted()
        let shares = calculated.friends
        let owed = ids.map { shares[$0] ?? 0 }
        let people = splitPeople
        let participants = zip(ids, owed).map { id, amount in SplitParticipant(splitwiseUserID: id, displayName: people.first(where: { $0.id == id })?.displayName ?? "Friend", owedMinor: amount) }
        if let draft = editingDraft {
            saveEdits(to: draft, participants: participants, total: splitTotal)
            return
        }
        let draft = SplitDraft(transactionID: transaction.id, splitwiseGroupID: splitwiseGroupID, splitKind: splitMode.rawValue,
                               participants: participants, expenseDescription: postedDescription, expenseAmountMinor: splitTotal, expenseDate: transaction.date)
        let attempt = ExportAttempt(draftID: draft.id)
        let oldState = transaction.stateRaw, oldDate = transaction.updatedAt, oldDescription = transaction.customDescription
        modelContext.insert(draft); modelContext.insert(attempt); transaction.state = .queued
        transaction.customDescription = customDescription
        do { try modelContext.save(); saveError = nil }
        catch {
            modelContext.delete(attempt); modelContext.delete(draft)
            transaction.stateRaw = oldState; transaction.updatedAt = oldDate; transaction.customDescription = oldDescription
            saveError = "Could not add the split to your outbox."
            return
        }
        if let existing = rules.first(where: { $0.normalizedMerchant == TransactionFingerprint.normalize(transaction.merchant) }) { existing.confirmations += 1; existing.updatedAt = .now }
        else { modelContext.insert(SuggestionRule(merchant: transaction.merchant, participantIDs: ids, participantNames: participants.map(\.displayName), splitKind: draft.splitKind)) }
        Task { await session.syncOutbox(in: modelContext) }
    }

    private func saveEdits(to draft: SplitDraft, participants: [SplitParticipant], total: Int) {
        let oldParticipants = draft.participants
        let old = (draft.splitwiseGroupID, draft.splitKind, draft.expenseDescription, draft.expenseAmountMinor, draft.expenseDate, transaction.customDescription)
        let date = expenseDate
        draft.splitwiseGroupID = splitwiseGroupID
        draft.splitKind = splitMode.rawValue
        draft.expenseDescription = postedDescription
        draft.expenseAmountMinor = total
        draft.expenseDate = date
        transaction.customDescription = customDescription
        participants.forEach { modelContext.insert($0) }
        draft.participants = participants
        let previousBackupChange = draft.backupChangeID
        draft.backupChangeID = UUID()
        do {
            try modelContext.save()
            oldParticipants.forEach { modelContext.delete($0) }
            Task { await session.syncOutbox(in: modelContext) }
            dismiss()
        } catch {
            // Revert just this edit; unrelated local changes may be awaiting autosave.
            (draft.splitwiseGroupID, draft.splitKind, draft.expenseDescription, draft.expenseAmountMinor, draft.expenseDate, transaction.customDescription) = old
            draft.participants = oldParticipants
            draft.backupChangeID = previousBackupChange
            participants.forEach { modelContext.delete($0) }
            saveError = "Could not save the changes to this split."
        }
    }
}
