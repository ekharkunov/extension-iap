#if os(iOS)

import Foundation
import StoreKit

// The raw values match TransactionState in iap.h
@objc(IAPExtTransactionState)
public enum StoreTransactionState: Int32 {
    case purchasing = 0
    case purchased = 1
    case failed = 2
    case restored = 3
    case unverified = 4
}

// The raw values match ErrorReason in iap.h
@objc(IAPExtErrorReason)
public enum StoreErrorReason: Int32 {
    case unspecified = 0
    case userCanceled = 1
}

@objc(IAPExtProduct)
public final class StoreProduct: NSObject {
    @objc public let ident: String
    @objc public let title: String
    @objc public let desc: String
    @objc public let price: Float
    @objc public let priceString: String
    @objc public let currencyCode: String

    init(_ product: Product) {
        ident = product.id
        title = product.displayName
        desc = product.description
        price = NSDecimalNumber(decimal: product.price).floatValue
        priceString = product.displayPrice
        currencyCode = product.priceFormatStyle.currencyCode
    }
}

@objc(IAPExtTransaction)
public final class StoreTransaction: NSObject {
    @objc public let ident: String?
    @objc public let state: StoreTransactionState
    @objc public let date: Date?
    @objc public let transIdent: String?
    @objc public let receipt: Data?
    @objc public let jwsRepresentation: String?
    @objc public let originalTransaction: StoreTransaction?
    @objc public let error: String?
    @objc public let errorReason: StoreErrorReason
    let transaction: Transaction?
    let source: StoreSource
    // The listener was called with it
    var isOffered = false
    var check: StoreCheck?

    init(ident: String?, state: StoreTransactionState, date: Date? = nil, transIdent: String? = nil, error: String? = nil, errorReason: StoreErrorReason = .unspecified) {
        self.ident = ident
        self.state = state
        self.date = date
        self.transIdent = transIdent
        self.receipt = nil
        self.jwsRepresentation = nil
        self.originalTransaction = nil
        self.error = error
        self.errorReason = errorReason
        self.transaction = nil
        self.source = .purchase
    }

    init(_ result: VerificationResult<Transaction>, source: StoreSource, check: StoreCheck, originalIdent: String? = nil) {
        let transaction = result.unsafePayloadValue
        self.transaction = transaction
        self.check = check
        ident = transaction.productID
        date = transaction.purchaseDate
        transIdent = String(transaction.id)
        jwsRepresentation = result.jwsRepresentation
        errorReason = .unspecified
        self.source = source

        if case .unverified(_, let verificationError) = result {
            state = .unverified
            error = verificationError.localizedDescription
        } else {
            state = source == .restore ? .restored : .purchased
            error = nil
        }

        receipt = state == .purchased ? Bundle.main.appStoreReceiptURL.flatMap { try? Data(contentsOf: $0) } : nil
        originalTransaction = state == .restored
            ? StoreTransaction(ident: originalIdent, state: .purchased, date: transaction.originalPurchaseDate, transIdent: String(transaction.originalID))
            : nil
    }
}

enum StoreSource {
    case purchase, replay, restore
}

// When the transaction was known to be active
struct StoreCheck {
    let generation: Int
    let date = Date()
}

private extension Transaction {
    // False after a refund, an upgrade or the end of a subscription, which stays an entitlement during a billing grace period
    var isActive: Bool {
        get async {
            if revocationDate != nil || isUpgraded {
                return false
            }
            guard let expirationDate, expirationDate <= Date() else {
                return true
            }
            for await result in Transaction.currentEntitlements where result.unsafePayloadValue.id == id {
                return true
            }
            return false
        }
    }

    // The other products are owned, and buying them again returns the same transaction
    var isRepeatable: Bool {
        productType == .consumable || productType == .nonRenewable
    }

    // A subscription can start with another product than the current one
    var originalProductID: String? {
        get async {
            if originalID == id {
                return productID
            }
            for await result in Transaction.all where result.unsafePayloadValue.id == originalID {
                return result.unsafePayloadValue.productID
            }
            return nil
        }
    }
}

@objc(IAPExtStore)
public final class Store: NSObject {
    private let transactionHandler: (StoreTransaction) -> Void
    private var isStopped = false
    private var reported = Set<String>()
    private var updatesTask: Task<Void, Never>?

    // Guards the state of the stores and the state below, which outlives a restart of the extension
    private static let lock = NSLock()
    // A purchase can complete after the extension was restarted, its result goes to the store that is active then
    private static var active: Store?
    // The results of iap.buy() that the listener hasn't handled yet. StoreKit doesn't send a pending purchase or
    // a repeated purchase of an owned product again, so the next store reports them
    private static var undelivered: [StoreTransaction] = []
    private static var records: [String: Record] = [:]
    // Changes when the queued transactions may be no longer active
    private static var generation = 0

    private struct Record {
        var transaction: Transaction
        // StoreKit can send a transaction once more right after it was finished
        var isFinished = false
    }

    @objc public init(transactionHandler: @escaping (StoreTransaction) -> Void) {
        self.transactionHandler = transactionHandler
        super.init()
        updatesTask = Task { [weak self] in
            for await result in Transaction.updates {
                await self?.process(result, source: .replay, skipReported: true)
            }
        }

        Store.lock.lock()
        Store.active = self
        Store.generation += 1
        let undelivered = Store.undelivered
        Store.lock.unlock()
        undelivered.forEach { track($0) }

        // Transaction.updates sends the unfinished transactions only once per application launch, and a purchase
        // that completed while the extension was restarted is not sent there at all
        Task { [weak self] in
            for await result in Transaction.unfinished {
                await self?.process(result, source: .replay, skipReported: true)
            }
        }
    }

    // No callback is running or starts after this returns
    @objc public func stop() {
        Store.lock.withLock {
            isStopped = true
            if Store.active === self {
                Store.active = nil
            }
        }
        updatesTask?.cancel()
    }

    @objc public func listProducts(_ idents: [String], completion: @escaping ([StoreProduct], String?) -> Void) {
        Task {
            do {
                let products = try await Product.products(for: idents).map { StoreProduct($0) }
                deliver { completion(products, nil) }
            } catch {
                deliver { completion([], error.localizedDescription) }
            }
        }
    }

    @objc public func getCountry(completion: @escaping (String?) -> Void) {
        Task {
            let country = await Storefront.current?.countryCode
            deliver { completion(country) }
        }
    }

    @objc public func buy(_ ident: String) {
        track(StoreTransaction(ident: ident, state: .purchasing))
        Task {
            do {
                guard let product = try await Product.products(for: [ident]).first else {
                    Store.complete(StoreTransaction(ident: ident, state: .failed, error: "Unknown product"))
                    return
                }
                // StoreKit returns the unfinished periods of a subscription that has ended instead of a new purchase
                for await case .verified(let transaction) in Transaction.unfinished
                where transaction.productID == ident && transaction.expirationDate != nil && transaction.revocationDate == nil {
                    if await !transaction.isActive {
                        await transaction.finish()
                    }
                }
                // StoreKit can lose finish() and then returns that purchase again instead of a new one
                let used = Store.lock.withLock { Store.records.filter { $0.value.isFinished && $0.value.transaction.isRepeatable } }
                var purchase = try await product.purchase()
                for _ in 0..<3 {
                    guard case .success(let result) = purchase, used[String(result.unsafePayloadValue.id)] != nil else {
                        break
                    }
                    await result.unsafePayloadValue.finish()
                    purchase = try await product.purchase()
                }
                switch purchase {
                case .success(let result):
                    let (transaction, check) = Store.receive(result.unsafePayloadValue)
                    if used[String(transaction.id)] != nil {
                        Store.complete(StoreTransaction(ident: ident, state: .failed, error: "The previous purchase of the product isn't finished yet"))
                        return
                    }
                    if case .verified = result, await !transaction.isActive {
                        // StoreKit returns it for every purchase of the product until it is finished
                        await transaction.finish()
                        Store.complete(StoreTransaction(ident: ident, state: .failed, error: "The purchased transaction is no longer active"))
                        return
                    }
                    Store.complete(StoreTransaction(result, source: .purchase, check: check))
                case .userCancelled:
                    Store.complete(StoreTransaction(ident: ident, state: .failed, error: "Purchase canceled by the user", errorReason: .userCanceled))
                case .pending:
                    Store.complete(StoreTransaction(ident: ident, state: .unverified))
                @unknown default:
                    Store.complete(StoreTransaction(ident: ident, state: .failed, error: "Unknown purchase result"))
                }
            } catch {
                var reason = StoreErrorReason.unspecified
                if case StoreKitError.userCancelled = error {
                    reason = .userCanceled
                }
                Store.complete(StoreTransaction(ident: ident, state: .failed, error: error.localizedDescription, errorReason: reason))
            }
        }
    }

    @objc public func processPendingTransactions() {
        Task {
            for await result in Transaction.unfinished {
                await process(result, source: .replay)
            }
        }
    }

    // The completion is called with the error if the sync with the App Store failed
    @objc public func restore(completion: @escaping (String) -> Void) {
        Task {
            do {
                try await AppStore.sync()
            } catch {
                deliver { completion(error.localizedDescription) }
            }
            for await result in Transaction.currentEntitlements {
                await process(result, source: .restore)
            }
        }
    }

    @discardableResult
    @objc public func finishTransaction(_ transIdent: String) -> Bool {
        let transaction = Store.lock.withLock { () -> Transaction? in
            Store.records[transIdent]?.isFinished = true
            Store.undelivered.removeAll { $0.transIdent == transIdent && $0.isOffered }
            return Store.records[transIdent]?.transaction
        }
        guard let transaction else {
            return false
        }
        Task {
            await transaction.finish()
        }
        return true
    }

    // False if the listener has already handled the transaction, or if it may be no longer active.
    // The latter is checked again and goes back to the queue if it is still active
    @objc public func shouldDeliver(_ transaction: StoreTransaction) -> Bool {
        guard let payload = transaction.transaction, let transIdent = transaction.transIdent else {
            return true
        }
        Store.lock.lock()
        defer { Store.lock.unlock() }
        if Store.isHandled(transaction, transIdent) {
            return false
        }
        if transaction.state != .unverified && !Store.isCurrent(transaction.check, for: payload) {
            Task {
                await checkAgain(transaction, payload)
            }
            return false
        }
        transaction.isOffered = true
        return true
    }

    // Called when the listener has handled the transaction
    @objc public func didDeliver(_ transaction: StoreTransaction) {
        Store.lock.withLock {
            Store.undelivered.removeAll { $0 === transaction }
            guard let transIdent = transaction.transIdent else {
                return
            }
            // The listener failed to handle these before
            Store.undelivered.removeAll { $0.transIdent == transIdent && $0.isOffered }
        }
    }

    private func process(_ result: VerificationResult<Transaction>, source: StoreSource, skipReported: Bool = false) async {
        let (transaction, check) = Store.receive(result.unsafePayloadValue)

        if case .verified = result, await !transaction.isActive {
            await discard(transaction)
            return
        }

        let originalIdent = source == .restore ? await transaction.originalProductID : nil
        track(StoreTransaction(result, source: source, check: check, originalIdent: originalIdent), skipReported: skipReported)
    }

    private func checkAgain(_ transaction: StoreTransaction, _ payload: Transaction) async {
        let transIdent = String(payload.id)
        // Transaction.all doesn't have a refunded consumable
        var (latest, check) = Store.lock.withLock {
            (Store.records[transIdent]?.transaction ?? payload, StoreCheck(generation: Store.generation))
        }
        for await case .verified(let other) in Transaction.all where other.id == payload.id && other.signedDate >= latest.signedDate {
            latest = other
        }
        if await latest.isActive {
            Store.lock.withLock { transaction.check = check }
            track(transaction)
        } else {
            await discard(latest)
        }
    }

    private func discard(_ transaction: Transaction) async {
        let transIdent = String(transaction.id)
        // An expired subscription is active again when its billing grace period starts
        let isFinal = transaction.revocationDate != nil || transaction.isUpgraded
        Store.lock.withLock {
            reported.remove(transIdent)
            if isFinal {
                Store.undelivered.removeAll { $0.transIdent == transIdent }
            }
        }
        if isFinal {
            await transaction.finish()
        }
    }

    private func track(_ transaction: StoreTransaction, skipReported: Bool = false) {
        Store.lock.withLock {
            if let transIdent = transaction.transIdent, !reported.insert(transIdent).inserted, skipReported {
                return
            }
            if !isStopped {
                transactionHandler(transaction)
            }
        }
    }

    private static func complete(_ transaction: StoreTransaction) {
        lock.lock()
        undelivered.append(transaction)
        let store = active
        lock.unlock()
        store?.track(transaction)
    }

    // Called with the lock held
    private static func isHandled(_ transaction: StoreTransaction, _ transIdent: String) -> Bool {
        switch transaction.source {
        case .purchase:
            // StoreKit can return a purchase that the listener has already got from another source
            if transaction.transaction?.isRepeatable == true && records[transIdent]?.isFinished == true {
                undelivered.removeAll { $0 === transaction }
            }
            return !undelivered.contains { $0 === transaction }
        case .replay:
            return records[transIdent]?.isFinished == true
        case .restore:
            return false
        }
    }

    // A refund or a new subscription can make the queued transactions inactive. StoreKit doesn't send the subscription
    // that an upgrade replaced. Transaction.unfinished can return a version that is older than the known one
    private static func receive(_ transaction: Transaction) -> (Transaction, StoreCheck) {
        let transIdent = String(transaction.id)
        return lock.withLock {
            let known = records[transIdent]?.transaction
            if let known, known.signedDate > transaction.signedDate {
                return (known, StoreCheck(generation: generation))
            }
            if (transaction.revocationDate != nil && known?.revocationDate == nil) || (transaction.subscriptionGroupID != nil && known == nil) {
                generation += 1
            }
            records[transIdent, default: Record(transaction: transaction)].transaction = transaction
            return (transaction, StoreCheck(generation: generation))
        }
    }

    // Called with the lock held
    private static func isCurrent(_ check: StoreCheck?, for transaction: Transaction) -> Bool {
        guard let check, check.generation == generation else {
            return false
        }
        guard let expirationDate = transaction.expirationDate, expirationDate <= Date() else {
            return true
        }
        // The subscription was in a billing grace period, which can end too
        return check.date > expirationDate && check.date.timeIntervalSinceNow > -10
    }

    private func deliver(_ callback: () -> Void) {
        Store.lock.withLock {
            if !isStopped {
                callback()
            }
        }
    }
}

#endif
