import Foundation
import SwiftData

enum ReviewState: String, Codable, CaseIterable, Identifiable {
    case pending, needsReview, personal, sharedDraft, queued, published, failed
    var id: String { rawValue }

    var title: String {
        switch self {
        case .pending: "Pending"
        case .needsReview: "Needs review"
        case .personal: "Personal"
        case .sharedDraft: "Shared"
        case .queued: "Queued"
        case .published: "Published"
        case .failed: "Failed"
        }
    }
}

enum TransactionSource: String, Codable { case plaid, csv }

enum SplitMode: String, CaseIterable, Identifiable {
    case equal, exact, parts
    var id: String { rawValue }
    var title: String { self == .equal ? "Equal" : self == .exact ? "Amount" : "Parts" }
}

enum SplitCalculator {
    static func exactMinor(_ value: String, decimalSeparator: String = ".") -> Int? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: decimalSeparator, with: ".")
        guard trimmed.range(of: "^[0-9]+(?:\\.[0-9]{1,2})?$", options: .regularExpression) != nil,
              let decimal = Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX")),
              decimal > 0, decimal * 100 <= Decimal(Int32.max) else { return nil }
        return NSDecimalNumber(decimal: decimal * 100).intValue
    }

    static func equal(totalMinor: Int, friendIDs: [Int]) -> (friends: [Int: Int], selfAmount: Int) {
        weighted(totalMinor: totalMinor, friendParts: friendIDs.map { ($0, 1) }, selfParts: 1)
    }

    static func weighted(totalMinor: Int, friendParts: [(Int, Int)], selfParts: Int) -> (friends: [Int: Int], selfAmount: Int) {
        guard totalMinor >= 0, selfParts > 0, friendParts.allSatisfy({ $0.1 > 0 }) else { return ([:], totalMinor) }
        let totalParts = selfParts + friendParts.reduce(0) { $0 + $1.1 }
        guard totalParts > 0 else { return ([:], totalMinor) }
        let base = totalMinor / totalParts
        var remainder = totalMinor % totalParts
        var amounts = [Int: Int]()
        // Allocate indivisible cents deterministically to selected friends first. For 2:1 on $100 this yields $66.67 / $33.33.
        for (id, parts) in friendParts {
            let extra = min(remainder, parts)
            amounts[id] = base * parts + extra
            remainder -= extra
        }
        let friendsTotal = amounts.values.reduce(0, +)
        return (amounts, totalMinor - friendsTotal)
    }
}

enum ExpenseDescription {
    static let maxTitleLength = 242 // Reserve the UTF-16 units needed for " · YYYY-MM-DD".

    static func customTitle(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func dateSuffix(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = .gmt
        return " · \(formatter.string(from: date))"
    }

    static func editableTitle(_ description: String, date: Date) -> String {
        let suffix = dateSuffix(date)
        return description.hasSuffix(suffix) ? String(description.dropLast(suffix.count)) : description
    }

    static func posted(_ title: String, date: Date) -> String {
        let suffix = dateSuffix(date)
        var length = suffix.utf16.count
        let prefix = title.prefix { character in
            length += String(character).utf16.count
            return length <= 255
        }
        return (prefix.isEmpty ? "Expense" : String(prefix)) + suffix
    }
}

@Model
final class TransactionRecord {
    @Attribute(.unique) var id: UUID
    var externalID: String?
    var sourceRaw: String
    var accountName: String
    var accountMask: String
    var accountID: UUID?
    var merchant: String
    var originalDescription: String
    var customDescription: String?
    var date: Date
    var amountMinor: Int
    var currencyCode: String
    var stateRaw: String
    var category: String?
    var fingerprint: String
    var possibleDuplicateID: UUID?
    var updatedAt: Date
    var isDemo: Bool = false
    var categoryDetail: String?
    var city: String?
    var region: String?
    var country: String?
    var paymentChannel: String?
    var isCredit: Bool = false
    var isRemovedFromSource: Bool = false
    var isCombined: Bool?
    var reviewNeedsSync: Bool = false
    var reviewHasSynced: Bool = false
    // Nil on migrated caches: existing history must not all become "New" after an update.
    var inboxReceivedAt: Date?
    var newImportDismissed: Bool = false

    var isNewInInbox: Bool {
        inboxReceivedAt != nil && !newImportDismissed && state == .needsReview && !isCredit && amountMinor > 0
    }

    var canClassify: Bool { [.needsReview, .sharedDraft, .personal].contains(state) }
    var canSplit: Bool { !isCredit && !isRemovedFromSource && [.needsReview, .sharedDraft].contains(state) }
    var canCombine: Bool {
        !isDeleted && !isCredit && !isRemovedFromSource && isCombined != true && amountMinor > 0 &&
        [.needsReview, .personal, .sharedDraft, .queued].contains(state)
    }
    var displayDescription: String { customDescription ?? merchant }
    var locationLabel: String {
        let parts = [city, region, country].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return parts.isEmpty ? "Unknown location" : parts.joined(separator: ", ")
    }
    var cardLabel: String { accountMask.isEmpty ? accountName : "\(accountName) • \(accountMask)" }
    var accountColorKey: String {
        if let accountID { return accountID.uuidString }
        // Older caches and offline imports do not yet have a server account ID.
        return "\(isDemo ? "demo" : "local"):\(accountName)|\(accountMask)"
    }

    var source: TransactionSource { TransactionSource(rawValue: sourceRaw) ?? .csv }
    var state: ReviewState {
        get { ReviewState(rawValue: stateRaw) ?? .needsReview }
        set { stateRaw = newValue.rawValue; updatedAt = .now }
    }
    var amount: Decimal { Decimal(amountMinor) / 100 }

    init(id: UUID = UUID(), externalID: String? = nil, source: TransactionSource, accountName: String, accountMask: String = "", merchant: String, originalDescription: String = "", date: Date, amountMinor: Int, currencyCode: String = "USD", state: ReviewState = .needsReview, category: String? = nil, fingerprint: String? = nil, isDemo: Bool = false) {
        self.id = id
        self.externalID = externalID
        self.sourceRaw = source.rawValue
        self.accountName = accountName
        self.accountMask = accountMask
        self.merchant = merchant
        self.originalDescription = originalDescription
        self.date = date
        self.amountMinor = amountMinor
        self.currencyCode = currencyCode
        self.stateRaw = state.rawValue
        self.category = category
        self.fingerprint = fingerprint ?? TransactionFingerprint.make(account: accountName + accountMask, date: date, amountMinor: amountMinor, merchant: merchant)
        self.updatedAt = .now
        self.inboxReceivedAt = .now
        self.isDemo = isDemo
    }
}

@Model
final class SplitDraft {
    @Attribute(.unique) var id: UUID
    var transactionID: UUID
    var splitwiseGroupID: Int?
    var splitKind: String
    var createdAt: Date
    var approvedAt: Date?
    var expenseDescription: String?
    var expenseAmountMinor: Int?
    var expenseDate: Date?
    // Optional fields permit lightweight migration of existing on-device drafts.
    var backupRevision: Int?
    var backupChangeID: UUID?
    var backedUpChangeID: UUID?
    @Relationship(deleteRule: .cascade, inverse: \SplitParticipant.draft) var participants: [SplitParticipant]

    init(transactionID: UUID, splitwiseGroupID: Int? = nil, splitKind: String = "equal", participants: [SplitParticipant] = [], expenseDescription: String? = nil, expenseAmountMinor: Int? = nil, expenseDate: Date? = nil) {
        id = UUID(); self.transactionID = transactionID; self.splitwiseGroupID = splitwiseGroupID
        self.splitKind = splitKind; self.createdAt = .now; self.participants = participants
        self.expenseDescription = expenseDescription
        self.expenseAmountMinor = expenseAmountMinor
        self.expenseDate = expenseDate
    }

    func payload(for transaction: TransactionRecord) -> PublishBody {
        let date = expenseDate ?? transaction.date
        return PublishBody(draftID: id, transactionID: transaction.id,
            merchant: expenseDescription ?? ExpenseDescription.posted(transaction.merchant, date: date),
            date: date, amountMinor: expenseAmountMinor ?? transaction.amountMinor,
            currencyCode: transaction.currencyCode, groupID: splitwiseGroupID,
            participants: participants.map { PublishParticipant(userID: $0.splitwiseUserID, owedMinor: $0.owedMinor, paidMinor: $0.paidMinor) })
    }

    func canEdit(_ attempt: ExportAttempt, transaction: TransactionRecord) -> Bool {
        attempt.draftID == id && transaction.id == transactionID && attempt.status == "queued" &&
        attempt.splitwiseExpenseID == nil && transaction.state == .queued && !transaction.isDeleted &&
        !transaction.isRemovedFromSource && !transaction.isCredit
    }

    var needsBackup: Bool { backupRevision == nil || backupChangeID != backedUpChangeID }
}

@Model
final class SplitParticipant {
    @Attribute(.unique) var id: UUID
    var splitwiseUserID: Int
    var displayName: String
    var owedMinor: Int
    var paidMinor: Int
    var draft: SplitDraft?

    init(splitwiseUserID: Int, displayName: String, owedMinor: Int, paidMinor: Int = 0) {
        id = UUID(); self.splitwiseUserID = splitwiseUserID; self.displayName = displayName
        self.owedMinor = owedMinor; self.paidMinor = paidMinor
    }
}

@Model
final class SuggestionRule {
    @Attribute(.unique) var id: UUID
    var normalizedMerchant: String
    var participantIDsJSON: String
    var participantNamesJSON: String
    var splitKind: String
    var confirmations: Int
    var updatedAt: Date

    init(merchant: String, participantIDs: [Int], participantNames: [String], splitKind: String = "equal") {
        id = UUID(); normalizedMerchant = TransactionFingerprint.normalize(merchant)
        participantIDsJSON = (try? String(data: JSONEncoder().encode(participantIDs), encoding: .utf8)) ?? "[]"
        participantNamesJSON = (try? String(data: JSONEncoder().encode(participantNames), encoding: .utf8)) ?? "[]"
        self.splitKind = splitKind; confirmations = 1; updatedAt = .now
    }
}

@Model
final class ImportBatch {
    @Attribute(.unique) var id: UUID
    var fileName: String
    var importedAt: Date
    var rowCount: Int
    var duplicateCount: Int
    var issuerKey: String

    init(fileName: String, rowCount: Int, duplicateCount: Int, issuerKey: String) {
        id = UUID(); self.fileName = fileName; importedAt = .now; self.rowCount = rowCount
        self.duplicateCount = duplicateCount; self.issuerKey = issuerKey
    }
}

@Model
final class ExportAttempt {
    @Attribute(.unique) var id: UUID
    var draftID: UUID
    var idempotencyKey: String
    var status: String
    var splitwiseExpenseID: Int?
    var errorMessage: String?
    var attemptedAt: Date

    init(draftID: UUID) {
        id = UUID(); self.draftID = draftID; idempotencyKey = UUID().uuidString
        status = "queued"; attemptedAt = .now
    }
}

enum TransactionFingerprint {
    static func normalize(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .replacingOccurrences(of: "[^a-zA-Z0-9]", with: "", options: .regularExpression)
            .lowercased()
    }

    static func make(account: String, date: Date, amountMinor: Int, merchant: String) -> String {
        let day = ISO8601DateFormatter.string(from: date, timeZone: .gmt, formatOptions: [.withFullDate])
        return [normalize(account), day, String(amountMinor), normalize(merchant)].joined(separator: "|")
    }
}

struct SplitwiseFriend: Identifiable, Codable, Hashable {
    let id: Int
    let firstName: String
    let lastName: String?
    let alias: String?
    let sortOrder: Int?
    let interactionCount: Int
    var originalName: String { [firstName, lastName].compactMap { $0 }.joined(separator: " ") }
    var displayName: String { alias ?? originalName }

    init(id: Int, firstName: String, lastName: String?, alias: String? = nil, sortOrder: Int? = nil, interactionCount: Int = 0) {
        self.id = id; self.firstName = firstName; self.lastName = lastName; self.alias = alias
        self.sortOrder = sortOrder; self.interactionCount = interactionCount
    }
}

struct SplitwiseGroup: Identifiable, Decodable {
    let id: Int
    let name: String
    let members: [Member]

    struct Member: Identifiable, Decodable {
        let id: Int
        let firstName: String
        let lastName: String?
        var displayName: String { [firstName, lastName].compactMap { $0 }.joined(separator: " ") }
    }
}

struct FriendGroup: Identifiable, Codable, Hashable {
    let id: UUID
    let name: String
    let friendIDs: [Int]
    let createdAt: Date
}

struct CoverageMonth: Identifiable {
    let date: Date
    let source: TransactionSource?
    var id: Date { date }
}
