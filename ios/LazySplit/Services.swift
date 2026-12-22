import AuthenticationServices
import CryptoKit
import Foundation
import Security
import SwiftData
import UserNotifications
import UIKit

enum APIError: LocalizedError {
    case notConfigured, invalidResponse, server(String)
    var errorDescription: String? {
        switch self {
        case .notConfigured: "Connect the app to a LazySplit API first."
        case .invalidResponse: "The server returned an invalid response."
        case .server(let message): message
        }
    }
}

actor APIClient {
    private static let defaultBaseURL = URL(string: "https://lazysplit.aayushrawal.com")!
    private let session: URLSession
    private let baseURL: URL

    init(session: URLSession = .shared) {
        self.session = session
        let raw = Bundle.main.object(forInfoDictionaryKey: "API_BASE_URL") as? String
        baseURL = raw.flatMap(URL.init(string:)) ?? Self.defaultBaseURL
    }

    func request<T: Decodable>(_ path: String, method: String = "GET", body: Encodable? = nil, idempotencyKey: String? = nil, sessionToken: String? = nil) async throws -> T {
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else { throw APIError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let token = sessionToken ?? KeychainStore.read("sessionToken")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let idempotencyKey { request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder.api.encode(AnyEncodable(body))
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONDecoder.api.decode(ServerError.self, from: data).message) ?? "Request failed (\(http.statusCode))."
            // Reinstalling an app does not necessarily remove its Keychain items. If the
            // server-side session has expired, stop treating that stale token as a valid
            // login and let the UI present authentication again.
            if http.statusCode == 401, !path.hasPrefix("/v1/auth/"), KeychainStore.read("sessionToken") == token {
                KeychainStore.delete("sessionToken")
                NotificationCenter.default.post(name: .lazySplitSessionExpired, object: message)
            }
            throw APIError.server(message)
        }
        return try JSONDecoder.api.decode(T.self, from: data)
    }

    func authenticate(identityToken: String, authorizationCode: String?) async throws {
        let response: SessionResponse = try await request("/v1/auth/apple", method: "POST", body: AppleAuthBody(identityToken: identityToken, authorizationCode: authorizationCode))
        try KeychainStore.write(response.token, key: "sessionToken")
    }

    func authenticateForDevelopment(accessCode: String) async throws {
        let response: SessionResponse = try await request("/v1/auth/development", method: "POST", body: ["accessCode": accessCode])
        try KeychainStore.write(response.token, key: "sessionToken")
    }

    func authenticateWithGoogle(identityToken: String) async throws {
        let response: SessionResponse = try await request("/v1/auth/google", method: "POST", body: ["identityToken": identityToken])
        try KeychainStore.write(response.token, key: "sessionToken")
    }

    func createPlaidLinkToken() async throws -> String {
        let response: LinkTokenResponse = try await request("/v1/plaid/link-token", method: "POST")
        return response.linkToken
    }

    func createPlaidHostedLink() async throws -> HostedPlaidLink {
        let response: HostedPlaidLinkResponse = try await request("/v1/plaid/hosted-link", method: "POST")
        guard let url = URL(string: response.hostedLinkURL) else { throw APIError.invalidResponse }
        return HostedPlaidLink(sessionID: response.sessionID, url: url)
    }

    func syncPlaid() async throws {
        let _: PlaidSyncResponse = try await request("/v1/plaid/sync", method: "POST")
    }

    func completePlaidHostedLink(sessionID: UUID) async throws -> HostedPlaidStatus {
        let response: HostedPlaidStatusResponse = try await request("/v1/plaid/hosted-link/\(sessionID.uuidString)/complete", method: "POST")
        return HostedPlaidStatus(state: response.status, connectedCount: response.connectedCount, message: response.message)
    }

    func exchangePlaid(publicToken: String) async throws {
        let _: EmptyResponse = try await request("/v1/plaid/exchange", method: "POST", body: ["publicToken": publicToken])
    }

    func friends() async throws -> [SplitwiseFriend] {
        let response: FriendsResponse = try await request("/v1/friends")
        return response.friends
    }

    func availableFriends(refresh: Bool = false) async throws -> [SplitwiseFriend] {
        let response: FriendsResponse = try await request("/v1/friends?available=true&refresh=\(refresh)")
        return response.friends
    }

    func addFriends(ids: [Int]) async throws {
        let _: EmptyResponse = try await request("/v1/friends", method: "POST", body: FriendOrderBody(friendIDs: ids))
    }

    func removeFriend(id: Int) async throws {
        let _: EmptyResponse = try await request("/v1/friends/\(id)", method: "DELETE")
    }

    func renameFriend(id: Int, alias: String?) async throws {
        let _: EmptyResponse = try await request("/v1/friends/\(id)", method: "PATCH", body: FriendAliasBody(alias: alias))
    }

    func reorderFriends(ids: [Int]) async throws {
        let _: EmptyResponse = try await request("/v1/friends/order", method: "PUT", body: FriendOrderBody(friendIDs: ids))
    }

    func friendGroups() async throws -> [FriendGroup] {
        let response: FriendGroupsResponse = try await request("/v1/friend-groups")
        return response.groups
    }

    func createFriendGroup(name: String, friendIDs: [Int]) async throws -> FriendGroup {
        let response: FriendGroupResponse = try await request("/v1/friend-groups", method: "POST", body: FriendGroupBody(name: name, friendIDs: friendIDs))
        return response.group
    }

    func updateFriendGroup(id: UUID, name: String, friendIDs: [Int]) async throws {
        let _: EmptyResponse = try await request("/v1/friend-groups/\(id.uuidString)", method: "PUT", body: FriendGroupBody(name: name, friendIDs: friendIDs))
    }

    func deleteFriendGroup(id: UUID) async throws {
        let _: EmptyResponse = try await request("/v1/friend-groups/\(id.uuidString)", method: "DELETE")
    }

    func connections() async throws -> ConnectionOverview {
        try await request("/v1/connections")
    }

    func transactions(updatedAfter: Date? = nil) async throws -> TransactionSyncResult {
        var records = [RemoteTransaction]()
        var cursor: UUID?
        var seen = Set<UUID>()
        var syncTimestamp: Date?
        repeat {
            let path = Self.transactionQuery(
                updatedAfter: updatedAfter,
                updatedBefore: syncTimestamp,
                cursor: cursor
            )
            let response: TransactionsResponse = try await request(path)
            records.append(contentsOf: response.transactions)
            if syncTimestamp == nil { syncTimestamp = response.syncTimestamp }
            cursor = response.nextCursor
            if let cursor, !seen.insert(cursor).inserted { throw APIError.invalidResponse }
        } while cursor != nil
        return TransactionSyncResult(transactions: records, syncTimestamp: syncTimestamp ?? .now)
    }

    static func transactionQuery(updatedAfter: Date?, updatedBefore: Date?, cursor: UUID?) -> String {
        var items = [URLQueryItem(name: "limit", value: "500")]
        if let updatedAfter {
            items.append(URLQueryItem(name: "updatedAfter", value: queryDate(updatedAfter)))
            if let updatedBefore {
                items.append(URLQueryItem(name: "updatedBefore", value: queryDate(updatedBefore)))
            }
        }
        if let cursor { items.append(URLQueryItem(name: "cursor", value: cursor.uuidString)) }
        var components = URLComponents(); components.queryItems = items
        return "/v1/transactions?\(components.percentEncodedQuery ?? "limit=500")"
    }

    private static func queryDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    func renameAccount(id: UUID, nickname: String) async throws {
        let _: EmptyResponse = try await request("/v1/accounts/\(id.uuidString)", method: "PATCH", body: ["nickname": nickname])
    }

    func createManualAccount(_ account: StatementAccount) async throws -> StatementAccount {
        let response: ManualAccountResponse = try await request("/v1/accounts", method: "POST", body: account)
        return response.account
    }

    func setReview(id: UUID, state: ReviewState) async throws {
        let _: EmptyResponse = try await request("/v1/transactions/\(id.uuidString)/review", method: "PATCH", body: ["state": state.rawValue])
    }

    func setReviews(_ updates: [ReviewUpdate], sessionToken: String? = nil) async throws {
        guard !updates.isEmpty else { return }
        let _: ReviewBatchResponse = try await request("/v1/transactions/reviews", method: "PATCH", body: ReviewBatchBody(updates: updates), sessionToken: sessionToken)
    }

    func importTransactions(_ values: [ImportedTransaction], idempotencyKey: String) async throws -> ImportResponse {
        return try await request("/v1/transactions/import", method: "POST", body: ImportBody(idempotencyKey: idempotencyKey, transactions: values), idempotencyKey: idempotencyKey)
    }

    func splitwiseConnectURL() async throws -> URL {
        let response: ConnectResponse = try await request("/v1/splitwise/connect")
        guard let url = URL(string: response.url) else { throw APIError.invalidResponse }
        return url
    }

    func splitwiseGroups(refresh: Bool = false) async throws -> [SplitwiseGroup] {
        let response: SplitwiseGroupsResponse = try await request("/v1/splitwise/groups" + (refresh ? "?refresh=true" : ""))
        return response.groups.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func disconnectPlaid() async throws {
        let _: EmptyResponse = try await request("/v1/plaid", method: "DELETE")
    }

    func disconnectSplitwise() async throws {
        let _: EmptyResponse = try await request("/v1/splitwise", method: "DELETE")
    }

    func deleteAccount() async throws {
        let _: EmptyResponse = try await request("/v1/account", method: "DELETE")
        KeychainStore.delete("sessionToken")
    }

    func registerDevice(token: String, enabled: Bool = true) async throws {
        let _: EmptyResponse = try await request("/v1/devices/current", method: "PUT", body: DeviceBody(token: token, timezone: TimeZone.current.identifier, digestHour: 19, enabled: enabled))
    }

    func publish(_ body: PublishBody, idempotencyKey: String, sessionToken: String) async throws -> Int {
        let response: PublishResponse = try await request("/v1/splitwise/publish", method: "POST", body: body, idempotencyKey: idempotencyKey, sessionToken: sessionToken)
        return response.expenseID
    }
}

extension Notification.Name {
    static let lazySplitSessionExpired = Notification.Name("LazySplit.sessionExpired")
}

enum KeychainStore {
    static func write(_ value: String, key: String) throws {
        let data = Data(value.utf8)
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrAccount: key] as CFDictionary)
        let status = SecItemAdd([kSecClass: kSecClassGenericPassword, kSecAttrAccount: key, kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary, nil)
        guard status == errSecSuccess else { throw APIError.server("Could not securely save the session.") }
    }

    static func read(_ key: String) -> String? {
        var result: AnyObject?
        let status = SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrAccount: key, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne] as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ key: String) { SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrAccount: key] as CFDictionary) }
}

struct CSVMapping: Codable, Equatable {
    var dateColumn: String
    var descriptionColumn: String
    var amountColumn: String?
    var debitColumn: String?
    var creditColumn: String?
    var accountColumn: String?
    var currencyColumn: String?
}

struct CSVPreview {
    let headers: [String]
    let rows: [[String: String]]
    let suggestedMapping: CSVMapping
}

enum CSVImportError: LocalizedError {
    case unreadable, missingHeaders, unmappedAmount, invalidRows
    var errorDescription: String? {
        switch self {
        case .unreadable: "The statement is not readable text."
        case .missingHeaders: "The statement needs a header row."
        case .unmappedAmount: "Choose either an amount column or debit/credit columns."
        case .invalidRows: "No valid transactions were found."
        }
    }
}

enum CSVImporter {
    static func preview(data: Data) throws -> CSVPreview {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { throw CSVImportError.unreadable }
        let matrix = parse(text)
        guard let headers = matrix.first?.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }), !headers.isEmpty else { throw CSVImportError.missingHeaders }
        let rows = matrix.dropFirst().filter { !$0.allSatisfy(\.isEmpty) }.prefix(20).map { values in
            Dictionary(uniqueKeysWithValues: headers.enumerated().map { ($0.element, values.indices.contains($0.offset) ? values[$0.offset] : "") })
        }
        let normalized = Dictionary(uniqueKeysWithValues: headers.map { ($0.lowercased(), $0) })
        func match(_ names: [String]) -> String? { names.compactMap { candidate in normalized.first { $0.key.contains(candidate) }?.value }.first }
        let amount = match(["amount", "charge"])
        return CSVPreview(headers: headers, rows: Array(rows), suggestedMapping: CSVMapping(
            dateColumn: match(["transaction date", "posted date", "date"]) ?? headers[0],
            descriptionColumn: match(["merchant", "description", "details", "memo"]) ?? headers[min(1, headers.count - 1)],
            amountColumn: amount, debitColumn: amount == nil ? match(["debit", "withdrawal"]) : nil,
            creditColumn: amount == nil ? match(["credit", "deposit"]) : nil,
            accountColumn: match(["account", "card"]), currencyColumn: match(["currency"])))
    }

    static func transactions(data: Data, mapping: CSVMapping, fallbackAccount: String, knownFingerprints: Set<String>) throws -> ([TransactionRecord], Int) {
        guard mapping.amountColumn != nil || mapping.debitColumn != nil || mapping.creditColumn != nil else { throw CSVImportError.unmappedAmount }
        let preview = try preview(data: data)
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)!
        let matrix = parse(text)
        var seen = knownFingerprints
        var duplicates = 0
        let receivedAt = Date.now
        let dateParsers = ["MM/dd/yyyy", "MM/dd/yy", "yyyy-MM-dd", "M/d/yyyy"].map { format -> DateFormatter in let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .gmt; f.isLenient = false; f.dateFormat = format; return f }
        let records = matrix.dropFirst().compactMap { values -> TransactionRecord? in
            let row = Dictionary(uniqueKeysWithValues: preview.headers.enumerated().map { ($0.element, values.indices.contains($0.offset) ? values[$0.offset] : "") })
            guard let rawDate = row[mapping.dateColumn], let date = dateParsers.lazy.compactMap({ $0.date(from: rawDate.trimmingCharacters(in: .whitespaces)) }).first else { return nil }
            let merchant = row[mapping.descriptionColumn]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Unknown"
            let account = mapping.accountColumn.flatMap { row[$0] }.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackAccount
            let currency = mapping.currencyColumn.flatMap { row[$0] }.flatMap { $0.isEmpty ? nil : $0 } ?? "USD"
            let amountText: String
            if let column = mapping.amountColumn { amountText = row[column] ?? "" }
            else {
                let debit = decimal(row[mapping.debitColumn ?? ""] ?? "") ?? 0
                let credit = decimal(row[mapping.creditColumn ?? ""] ?? "") ?? 0
                amountText = NSDecimalNumber(decimal: debit - credit).stringValue
            }
            // Credit-card exports normally represent credits, refunds, and payments as
            // negative values. They are not expenses to split, so do not create ledger
            // records for them. Some issuers export these rows with positive values;
            // recognize their explicit descriptions as a second line of defense.
            guard let amount = decimal(amountText), amount > 0, !isNonPurchase(description: merchant) else { return nil }
            let minor = NSDecimalNumber(decimal: amount * 100).intValue
            let fingerprint = TransactionFingerprint.make(account: account, date: date, amountMinor: minor, merchant: merchant)
            if seen.contains(fingerprint) { duplicates += 1; return nil }
            seen.insert(fingerprint)
            let record = TransactionRecord(source: .csv, accountName: account, merchant: merchant, originalDescription: merchant, date: date, amountMinor: minor, currencyCode: currency.uppercased(), fingerprint: fingerprint)
            record.inboxReceivedAt = receivedAt
            return record
        }
        guard !records.isEmpty || duplicates > 0 else { throw CSVImportError.invalidRows }
        return (records, duplicates)
    }

    static func parse(_ text: String) -> [[String]] {
        var rows = [[String]](), row = [String](), field = "", quoted = false
        let characters = Array(text.replacingOccurrences(of: "\r\n", with: "\n"))
        var index = 0
        while index < characters.count {
            let char = characters[index]
            if char == "\"" {
                if quoted, index + 1 < characters.count, characters[index + 1] == "\"" { field.append("\""); index += 1 }
                else { quoted.toggle() }
            } else if char == ",", !quoted { row.append(field); field = "" }
            else if char == "\n", !quoted { row.append(field); rows.append(row); row = []; field = "" }
            else { field.append(char) }
            index += 1
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows
    }

    private static func decimal(_ value: String) -> Decimal? {
        let cleaned = value.replacingOccurrences(of: "$", with: "").replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "(", with: "-").replacingOccurrences(of: ")", with: "").trimmingCharacters(in: .whitespaces)
        return Decimal(string: cleaned, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func isNonPurchase(description: String) -> Bool {
        description.range(
            of: #"(?i)\b(?:auto\s*pay|mobile\s+payment|online\s+payment|payment(?:s| received)?|return(?:ed)?|refund(?:ed)?|credits?|adjustments?)\b"#,
            options: .regularExpression
        ) != nil
    }
}

enum NotificationService {
    static func requestAuthorization() async throws -> Bool {
        let approved = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
        if approved { await MainActor.run { UIApplication.shared.registerForRemoteNotifications() } }
        return approved
    }
}

private struct AnyEncodable: Encodable {
    let encodeClosure: (Encoder) throws -> Void
    init(_ value: Encodable) { encodeClosure = value.encode }
    func encode(to encoder: Encoder) throws { try encodeClosure(encoder) }
}
private struct ServerError: Decodable { let message: String }
private struct SessionResponse: Decodable { let token: String }
private struct AppleAuthBody: Encodable { let identityToken: String; let authorizationCode: String? }
private struct LinkTokenResponse: Decodable { let linkToken: String }
private struct HostedPlaidLinkResponse: Decodable { let sessionID: UUID; let hostedLinkURL: String }
private struct HostedPlaidStatusResponse: Decodable { let status: String; let connectedCount: Int; let message: String? }
private struct EmptyResponse: Decodable {}
private struct FriendsResponse: Decodable { let friends: [SplitwiseFriend] }
private struct PlaidSyncResponse: Decodable { let syncedCount: Int; let failedCount: Int }
private struct FriendAliasBody: Encodable { let alias: String? }
private struct FriendOrderBody: Encodable { let friendIDs: [Int] }
private struct FriendGroupBody: Encodable { let name: String; let friendIDs: [Int] }
private struct FriendGroupsResponse: Decodable { let groups: [FriendGroup] }
private struct SplitwiseGroupsResponse: Decodable { let groups: [SplitwiseGroup] }
private struct FriendGroupResponse: Decodable { let group: FriendGroup }
struct HostedPlaidLink: Sendable { let sessionID: UUID; let url: URL }
struct HostedPlaidStatus: Sendable { let state: String; let connectedCount: Int; let message: String? }
struct ConnectionOverview: Decodable {
    let plaidConnected: Bool
    let plaidConnectionCount: Int
    let splitwiseConnected: Bool
    let accounts: [ConnectedAccountSummary]
}
struct ConnectedAccountSummary: Identifiable, Decodable {
    let id: UUID
    let name: String
    let providerName: String?
    let mask: String
    let currencyCode: String
    let connected: Bool
    let hasPlaidHistory: Bool
    let hasStatementHistory: Bool
    let transactionCount: Int
    let lastTransactionDate: Date?
    var isManual: Bool? = nil
}
struct PublishParticipant: Encodable, Sendable { let userID: Int; let owedMinor: Int; let paidMinor: Int }
struct PublishBody: Encodable, Sendable { let draftID: UUID; let transactionID: UUID; let merchant: String; let date: Date; let amountMinor: Int; let currencyCode: String; let groupID: Int?; let participants: [PublishParticipant] }
private struct PublishResponse: Decodable { let expenseID: Int }
struct OutboxBackupParticipant: Codable, Sendable {
    let userID: Int; let displayName: String; let owedMinor: Int; let paidMinor: Int
}
struct OutboxSnapshot: Codable, Sendable {
    let draftID: UUID; let transactionID: UUID; let attemptID: UUID; let idempotencyKey: String
    let merchant: String; let customDescription: String?; let date: Date; let createdAt: Date; let attemptedAt: Date
    let amountMinor: Int; let currencyCode: String; let groupID: Int?; let splitKind: String
    let participants: [OutboxBackupParticipant]; let status: String
}
struct OutboxBackupChange: Encodable, Sendable { let snapshot: OutboxSnapshot; let changeID: UUID; let revision: Int }
struct OutboxBackupBatch: Encodable, Sendable { let changes: [OutboxBackupChange] }
struct OutboxBackupResult: Decodable, Sendable { let draftID: UUID; let revision: Int?; let changeID: UUID?; let error: String? }
struct OutboxBackupResults: Decodable, Sendable { let results: [OutboxBackupResult] }
struct RemoteOutboxDraft: Decodable, Sendable {
    let snapshot: OutboxSnapshot; let revision: Int; let changeID: UUID; let status: String; let expenseID: Int?
}
struct RemoteOutbox: Decodable, Sendable { let drafts: [RemoteOutboxDraft] }
struct CombinedChargeRequest: Encodable, Sendable {
    let id: UUID
    let name: String
    let transactionIDs: [UUID]
}
struct CombinedChargeResponse: Decodable, Sendable {
    let id: UUID
}

struct RemoteTransaction: Decodable {
    let accountID: UUID?
    let categoryDetail: String?; let city: String?; let region: String?; let country: String?
    let paymentChannel: String?; let isCredit: Bool?
    let id: UUID; let externalID: String?; let source: TransactionSource; let accountName: String; let accountMask: String
    let merchant: String; let originalDescription: String; let date: Date; let amountMinor: Int; let currencyCode: String
    let state: ReviewState; let category: String?; let fingerprint: String; let possibleDuplicateID: UUID?
    var deleted: Bool = false
    var isCombined: Bool? = nil
}
struct TransactionSyncResult { let transactions: [RemoteTransaction]; let syncTimestamp: Date }
private struct TransactionsResponse: Decodable { let transactions: [RemoteTransaction]; let nextCursor: UUID?; let syncTimestamp: Date? }
struct ReviewUpdate: Encodable, Sendable { let id: UUID; let state: ReviewState }
private struct ReviewBatchBody: Encodable { let updates: [ReviewUpdate] }
private struct ReviewBatchResponse: Decodable { let updated: Int }
struct ImportedTransaction: Encodable, Sendable { let id: UUID; let accountName: String; let accountMask: String; let merchant: String; let originalDescription: String; let date: Date; let amountMinor: Int; let currencyCode: String; let fingerprint: String; let isCredit: Bool; var accountID: UUID? = nil }
private struct ManualAccountResponse: Decodable { let account: StatementAccount }
private struct ImportBody: Encodable, Sendable { let idempotencyKey: String; let transactions: [ImportedTransaction] }
struct ImportResponse: Decodable { let inserted: Int; let duplicates: Int }
private struct ConnectResponse: Decodable { let url: String }
private struct DeviceBody: Encodable { let token: String; let timezone: String; let digestHour: Int; let enabled: Bool }

extension JSONEncoder {
    static var api: JSONEncoder { let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; return encoder }
}
extension JSONDecoder {
    static var api: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: value) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            if let date = formatter.date(from: value) { return date }
            formatter.formatOptions = [.withFullDate]
            if let date = formatter.date(from: value) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid API date")
        }
        return decoder
    }
}
