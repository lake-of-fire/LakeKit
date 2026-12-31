import Foundation
import StoreKit

public enum SubscriptionEntitlementState: Equatable, Sendable {
    case checking
    case active
    case inactive
    case unavailable
}

/// Evidence from StoreKit's current-entitlements sequence, not its product catalog.
/// Membership includes billing grace periods; expirationDate alone cannot decide access.
enum SubscriptionEntitlement: Sendable {
    case verified(
        productID: String,
        revoked: Bool = false,
        upgraded: Bool = false,
        transactionID: UInt64? = nil,
        expirationDate: Date? = nil
    )
    case unverified(productID: String, transactionID: UInt64? = nil)

    var productID: String {
        switch self {
        case .verified(let id, _, _, _, _), .unverified(let id, _): return id
        }
    }

    var transactionID: UInt64? {
        switch self {
        case .verified(_, _, _, let id, _), .unverified(_, let id): return id
        }
    }

    var verifiedTransactionID: UInt64? {
        guard case .verified(_, revoked: false, upgraded: false, let transactionID, _) = self else { return nil }
        return transactionID
    }

    var verifiedProductID: String? {
        guard case .verified(let productID, revoked: false, upgraded: false, _, _) = self else { return nil }
        return productID
    }

    // A paid period may end without a status event. Its date is only a
    // reason to read StoreKit again. Membership can continue during grace.
    static func nextRefresh(in entitlements: [Self], recognizing productIDs: Set<String>, after now: Date) -> Date? {
        entitlements.compactMap { item -> Date? in
            guard case .verified(let id, false, false, _, let expiration?) = item,
                  productIDs.contains(id) else { return nil }
            // Allow the current-entitlements feed to settle across a renewal.
            let refresh = expiration.addingTimeInterval(2)
            return refresh > now ? refresh : nil
        }.min()
    }

    static func state(for entitlements: [Self], recognizing productIDs: Set<String>) -> SubscriptionEntitlementState {
        var hasVerificationFailure = false
        for entitlement in entitlements where productIDs.contains(entitlement.productID) {
            switch entitlement {
            case .verified(_, revoked: false, upgraded: false, _, _): return .active
            case .verified: continue
            case .unverified: hasVerificationFailure = true
            }
        }
        // An empty sequence has no error channel. Do not silently turn an old Boolean
        // into an indefinite grant, or claim that we can detect every StoreKit outage.
        return hasVerificationFailure ? .unavailable : .inactive
    }

    static func isTerminalTransaction(
        transactionID: UInt64,
        revoked: Bool,
        upgraded: Bool,
        status: Product.SubscriptionInfo.RenewalState? = nil,
        statusTransactionID: UInt64? = nil
    ) -> Bool {
        revoked || upgraded
            || (transactionID == statusTransactionID && (status == .revoked || status == .expired))
    }
}

struct SubscriptionEntitlementUpdate: Sendable {
    var finish: (@Sendable () async -> Void)?
    var transactionID: UInt64?
    var isTerminal = false
}

/// Injectable StoreKit boundary used by the same reconciliation code in tests and the app.
@MainActor
struct SubscriptionEntitlementClient {
    var current: () async throws -> [SubscriptionEntitlement]
    var sync: () async throws -> Void
    var updates: (Set<String>) -> AsyncStream<SubscriptionEntitlementUpdate>
    // The model rechecks its current snapshot before each acknowledgement.
    var finishUnfinished: ((Set<String>, @escaping @MainActor (UInt64, Bool) -> Bool) async -> Void)? = nil

    private static func finishUnfinishedTransactions(
        matching productIDs: Set<String>,
        shouldFinish: @MainActor (UInt64, Bool) -> Bool
    ) async {
        for await result in StoreKit.Transaction.unfinished {
            guard !Task.isCancelled else { break }
            guard case .verified(let transaction) = result,
                  productIDs.contains(transaction.productID) else { continue }
            let hasDelivered = shouldFinish(transaction.id, false)
            if !hasDelivered {
                guard shouldFinish(transaction.id, true),
                      await hasTerminalEvidence(for: transaction),
                      shouldFinish(transaction.id, true) else { continue }
            }
            await transaction.finish()
        }
    }

    private static func hasTerminalEvidence(for transaction: StoreKit.Transaction) async -> Bool {
        if transaction.revocationDate != nil || transaction.isUpgraded { return true }
        // Expiration can coexist with billing grace. Ask StoreKit for the status
        // and use it only if its verified transaction matches this one.
        guard transaction.expirationDate.map({ $0 <= Date() }) ?? true,
              let status = await transaction.subscriptionStatus,
              case .verified(let statusTransaction) = status.transaction else { return false }
        return SubscriptionEntitlement.isTerminalTransaction(
            transactionID: transaction.id,
            revoked: false,
            upgraded: false,
            status: status.state,
            statusTransactionID: statusTransaction.id
        )
    }

    static var live: Self {
        Self(
            current: {
                var entitlements: [SubscriptionEntitlement] = []
                for await result in StoreKit.Transaction.currentEntitlements {
                    try Task.checkCancellation()
                    switch result {
                    case .verified(let transaction):
#if DEBUG
                        SubscriptionEntitlementDiagnostics.transaction("current", transaction)
#endif
                        entitlements.append(.verified(
                            productID: transaction.productID,
                            revoked: transaction.revocationDate != nil,
                            upgraded: transaction.isUpgraded,
                            transactionID: transaction.id,
                            expirationDate: transaction.expirationDate
                        ))
                    case .unverified(let transaction, _):
                        entitlements.append(.unverified(
                            productID: transaction.productID,
                            transactionID: transaction.id
                        ))
                    }
                }
                return entitlements
            },
            sync: { try await AppStore.sync() },
            updates: { productIDs in
                AsyncStream { continuation in
                    let transactions = Task {
                        for await result in StoreKit.Transaction.updates {
                            guard !Task.isCancelled else { break }
                            switch result {
                            case .verified(let transaction):
                                guard productIDs.contains(transaction.productID) else { continue }
#if DEBUG
                                SubscriptionEntitlementDiagnostics.transaction("transaction-event", transaction)
#endif
                                let isTerminal = await hasTerminalEvidence(for: transaction)
                                guard !Task.isCancelled else { break }
                                continuation.yield(.init(
                                    finish: { await transaction.finish() },
                                    transactionID: transaction.id,
                                    isTerminal: isTerminal
                                ))
                            case .unverified(let transaction, _):
                                guard productIDs.contains(transaction.productID) else { continue }
                                // An individual bad transaction must not terminate observation.
                                continuation.yield(.init())
                            }
                        }
                    }
                    let statuses = Task {
                        for await status in Product.SubscriptionInfo.Status.updates {
                            guard !Task.isCancelled else { break }
#if DEBUG
                            if case .verified(let transaction) = status.transaction,
                               productIDs.contains(transaction.productID) {
                                SubscriptionEntitlementDiagnostics.transaction("status-event state=\(status.state)", transaction)
                            }
#endif
                            if case .verified(let transaction) = status.transaction,
                               productIDs.contains(transaction.productID),
                               SubscriptionEntitlement.isTerminalTransaction(
                                   transactionID: transaction.id,
                                   revoked: transaction.revocationDate != nil,
                                   upgraded: transaction.isUpgraded,
                                   status: status.state,
                                   statusTransactionID: transaction.id
                               ) {
                                continuation.yield(.init(
                                    finish: { await transaction.finish() },
                                    transactionID: transaction.id,
                                    isTerminal: true
                                ))
                            } else {
                                // Grace, billing retry, and renewal can change without a purchase.
                                continuation.yield(.init())
                            }
                        }
                    }
                    continuation.onTermination = { _ in
                        transactions.cancel()
                        statuses.cancel()
                    }
                }
            },
            finishUnfinished: { productIDs, shouldFinish in
                await finishUnfinishedTransactions(matching: productIDs, shouldFinish: shouldFinish)
            }
        )
    }
}

#if DEBUG
/// Opt-in diagnostics for authentic local StoreKit integration runs only.
@MainActor
enum SubscriptionEntitlementDiagnostics {
    private(set) static var lines: [String] = []

    static func beginScenario(_ label: String) {
        lines.removeAll(keepingCapacity: true)
        record("scenario=\(label)")
    }

    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["MANABI_STOREKIT_DIAGNOSTICS"] == "1"
    }

    static func record(_ message: String) {
        guard isEnabled else { return }
        guard lines.count < 256 else { return }
        let line = "[PremiumStoreKit] time=\(Date().timeIntervalSince1970) \(message.prefix(512))"
        lines.append(line)
        print(line)
    }

    static func transaction(_ source: String, _ transaction: StoreKit.Transaction) {
        guard isEnabled else { return }
        if #available(iOS 16, macOS 13, tvOS 16, watchOS 9, *) {
            guard transaction.environment == .xcode else { return }
            record("source=\(source) localID=\(transaction.id) product=\(transaction.productID) "
                + "purchase=\(transaction.purchaseDate.timeIntervalSince1970) "
                + "expiration=\(transaction.expirationDate?.timeIntervalSince1970.description ?? "nil") "
                + "revoked=\(transaction.revocationDate != nil) upgraded=\(transaction.isUpgraded)")
        }
    }
}
#endif
