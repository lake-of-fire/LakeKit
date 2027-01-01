import Combine
import StoreKit
import Foundation
import XCTest
@testable import LakeKit

final class SubscriptionEntitlementTests: XCTestCase {
    private static let monthly = "premium.monthly"
    private static let annual = "premium.annual"

    func testPaywallImpression_RequiresVisibleConfirmedInactiveEntitlementOnce() {
        var impression = PaywallImpression()
        XCTAssertFalse(impression.shouldReport(isPresented: true, entitlement: .checking))
        XCTAssertFalse(impression.shouldReport(isPresented: true, entitlement: .unavailable))
        XCTAssertFalse(impression.shouldReport(isPresented: true, entitlement: .active))
        XCTAssertFalse(impression.shouldReport(isPresented: false, entitlement: .inactive))
        XCTAssertTrue(impression.shouldReport(isPresented: true, entitlement: .inactive))
        XCTAssertFalse(impression.shouldReport(isPresented: true, entitlement: .checking))
        XCTAssertFalse(impression.shouldReport(isPresented: true, entitlement: .inactive))
    }

    func testDeliveredSubscriptionOutcome_UsesVerifiedTrialAndPositiveTransactionPrice() {
        XCTAssertEqual(SubscriptionPurchaseOutcome.delivered(isFreeTrial: true, price: 10), .trial)
        XCTAssertEqual(SubscriptionPurchaseOutcome.delivered(isFreeTrial: true, price: nil), .trial)
        XCTAssertEqual(SubscriptionPurchaseOutcome.delivered(isFreeTrial: false, price: 10), .paid)
        XCTAssertEqual(SubscriptionPurchaseOutcome.delivered(isFreeTrial: false, price: 0), .verifiedUnknown)
        XCTAssertEqual(SubscriptionPurchaseOutcome.delivered(isFreeTrial: false, price: -1), .verifiedUnknown)
        XCTAssertEqual(SubscriptionPurchaseOutcome.delivered(isFreeTrial: false, price: nil), .verifiedUnknown)
    }

    @MainActor
    func testConcurrentPurchaseAttemptsAreRejectedUntilFirstOperationCompletes() async {
        await withModel { model in
            let firstStarted = EntitlementTestGate<Void>()
            let releaseFirst = EntitlementTestGate<Void>()
            var operations = 0
            let firstAccepted = model.performPurchase {
                operations += 1
                firstStarted.open(())
                await releaseFirst.wait()
                return .result(.cancelled)
            }
            let firstTask = model.purchaseTask
            guard firstAccepted else {
                return XCTFail("The first purchase should be admitted")
            }
            await firstStarted.wait()

            let secondAccepted = model.performPurchase {
                operations += 1
                return .result(.cancelled)
            }
            let stateWhileFirstIsPending = model.purchaseState
            releaseFirst.open(())
            await firstTask?.value

            XCTAssertTrue(firstAccepted)
            XCTAssertFalse(secondAccepted)
            XCTAssertEqual(stateWhileFirstIsPending, .inProgress)
            XCTAssertEqual(operations, 1)
            XCTAssertNil(model.purchaseTask)
            XCTAssertEqual(model.purchaseState, .cancelled)

            let retryStarted = EntitlementTestGate<Void>()
            let retryAccepted = model.performPurchase {
                operations += 1
                retryStarted.open(())
                return .result(.notPurchased)
            }
            let retryTask = model.purchaseTask
            guard retryAccepted else {
                return XCTFail("A completed purchase should allow another attempt")
            }
            await retryStarted.wait()
            await retryTask?.value

            XCTAssertTrue(retryAccepted)
            XCTAssertEqual(operations, 2)
            XCTAssertEqual(model.purchaseState, .notPurchased)
            XCTAssertNil(model.purchaseTask)
        }
    }

    @MainActor
    func testDirectPurchaseFinishesOnlyAfterFreshAppleGrantDespiteExternalAccess() async {
        await withModel { model in
            let appleStarted = EntitlementTestGate<Void>()
            let releaseApple = EntitlementTestGate<[SubscriptionEntitlement]>()
            model.entitlementClient.current = {
                appleStarted.open(())
                return await releaseApple.wait()
            }
            model.isSubscribedFromElsewhereCallback = { _ in true }
            var finishes = 0
            let admitted = model.performPurchase {
                .verifiedSubscription(transactionID: 10) {
                    XCTAssertTrue(model.isSubscribed)
                    XCTAssertEqual(model.purchaseState, .purchased)
                    finishes += 1
                }
            }
            guard admitted else { return XCTFail("The first purchase should be admitted") }
            await appleStarted.wait()
            await model.externalSubscriptionTask?.value
            XCTAssertTrue(model.isSubscribedFromElsewhere)
            XCTAssertEqual(finishes, 0)
            XCTAssertEqual(model.purchaseState, .inProgress)
            XCTAssertFalse(model.performPurchase { .result(.cancelled) })

            releaseApple.open([.verified(productID: Self.monthly, transactionID: 10)])
            await model.purchaseTask?.value
            XCTAssertEqual(finishes, 1)
            XCTAssertNil(model.purchaseTask)
        }
    }

    @MainActor
    func testDirectPurchaseRemainsUnfinishedIfAppleCannotVerifyDelivery() async {
        await withModel { model in
            model.entitlementClient.current = { throw FixtureError.offline }
            XCTAssertTrue(model.performPurchase {
                .verifiedSubscription(transactionID: 10) { XCTFail("An unavailable snapshot cannot confirm delivery") }
            })
            await model.purchaseTask?.value
            XCTAssertEqual(model.entitlementState, .unavailable)
            XCTAssertEqual(model.purchaseState, .failedVerification)
            XCTAssertNil(model.purchaseTask)

            model.entitlementClient.current = { [] }
            XCTAssertTrue(model.performPurchase { throw FixtureError.offline })
            await model.purchaseTask?.value
            XCTAssertEqual(model.purchaseState, .failed)
            XCTAssertEqual(model.entitlementState, .inactive)
            XCTAssertNil(model.purchaseTask)
        }
    }

    @MainActor
    func testPendingPurchaseBlocksRetryAfterItsTaskCompletes() async {
        await withModel { model in
            let accepted = model.performPurchase {
                .result(.pending)
            }
            let task = model.purchaseTask
            await task?.value

            XCTAssertTrue(accepted)
            XCTAssertNil(model.purchaseTask)
            XCTAssertEqual(model.purchaseState, .pending)
            XCTAssertFalse(model.performPurchase { .result(.cancelled) })
            XCTAssertEqual(model.purchaseState, .pending)
        }
    }

    func testSubscriptionPurchasePresentationUsesCanonicalOwnership() {
        XCTAssertEqual(SubscriptionPurchasePolicy.presentationState(entitlementState: .inactive, purchaseState: .purchased), .notPurchased)
        XCTAssertEqual(SubscriptionPurchasePolicy.presentationState(entitlementState: .active, purchaseState: .notPurchased), .purchased)
        XCTAssertEqual(SubscriptionPurchasePolicy.presentationState(entitlementState: .active, purchaseState: .pending), .purchased)
        for state in [SubscriptionEntitlementState.checking, .unavailable] {
            XCTAssertEqual(SubscriptionPurchasePolicy.presentationState(entitlementState: state, purchaseState: .purchased), .unknown)
        }
        for state in [SubscriptionEntitlementState.checking, .inactive, .unavailable] {
            XCTAssertEqual(SubscriptionPurchasePolicy.presentationState(entitlementState: state, purchaseState: .pending), .pending)
        }
        for state in [SubscriptionEntitlementState.checking, .active, .inactive, .unavailable] {
            XCTAssertEqual(SubscriptionPurchasePolicy.presentationState(entitlementState: state, purchaseState: .inProgress), .inProgress)
        }
    }

    @MainActor
    func testPendingPurchaseCanBeRetriedAfterExplicitNegativeCheckWithoutAnApprovalEvent() async {
        await withModel { model in
            XCTAssertTrue(model.performPurchase { .result(.pending) })
            await model.purchaseTask?.value
            await model.reconcileEntitlements()
            XCTAssertEqual(model.purchaseState, .pending, "Automatic refresh must not authorize a duplicate tap")

            model.entitlementClient.current = { throw FixtureError.offline }
            await model.checkPendingPurchase()
            XCTAssertEqual(model.entitlementState, .unavailable)
            XCTAssertEqual(model.purchaseState, .pending)
            XCTAssertFalse(model.performPurchase { .result(.cancelled) })

            model.entitlementClient.current = { [] }
            await model.checkPendingPurchase()
            XCTAssertEqual(model.entitlementState, .inactive)
            XCTAssertEqual(model.purchaseState, .notPurchased)
            XCTAssertTrue(model.performPurchase { .result(.cancelled) })
            await model.purchaseTask?.value
        }
    }

    @MainActor
    func testExternalPremiumGrantDoesNotApprovePendingApplePurchase() async {
        await withModel { model in
            model.purchaseState = .pending
            model.isSubscribedFromElsewhereCallback = { _ in true }
            await model.reconcileEntitlements()
            await model.subscriptionRefreshTask?.value
            XCTAssertTrue(model.isSubscribed)
            XCTAssertEqual(model.purchaseState, .pending)

            model.isSubscribedFromElsewhereCallback = { _ in false }
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .inactive)
            XCTAssertEqual(model.purchaseState, .pending)
        }
    }

    @MainActor
    func testApprovedPendingPurchaseDoesNotBlockResubscriptionAfterExpiry() async {
        await withModel { model in
            model.purchaseState = .pending
            model.entitlementClient.current = { [.verified(productID: Self.monthly)] }
            await model.reconcileEntitlements()
            XCTAssertEqual(model.purchaseState, .purchased)

            model.entitlementClient.current = { [] }
            await model.reconcileEntitlements()

            XCTAssertEqual(SubscriptionPurchasePolicy.presentationState(
                entitlementState: model.entitlementState, purchaseState: model.purchaseState
            ), .notPurchased)
        }
    }

    func testVerifiedEntitlementWinsAfterUnverifiedOtherSKU() {
        XCTAssertEqual(SubscriptionEntitlement.state(
            for: [.unverified(productID: Self.monthly), .verified(productID: Self.annual)],
            recognizing: [Self.monthly, Self.annual]
        ), .active)
    }

    func testRevokedAndUpgradedEntitlementsDoNotGrantAccess() {
        XCTAssertEqual(SubscriptionEntitlement.state(
            for: [
                .verified(productID: Self.monthly, revoked: true),
                .verified(productID: Self.annual, upgraded: true),
            ],
            recognizing: [Self.monthly, Self.annual]
        ), .inactive)
    }

    func testUnknownProductIDsDoNotGrantOrInvalidateAccess() {
        XCTAssertEqual(SubscriptionEntitlement.state(
            for: [.verified(productID: "unknown"), .unverified(productID: "another.unknown")],
            recognizing: [Self.monthly]
        ), .inactive)
    }

    func testEmptySnapshotIsInactiveAndRecognizedVerificationFailureIsUnavailable() {
        XCTAssertEqual(SubscriptionEntitlement.state(for: [], recognizing: [Self.monthly]), .inactive)
        XCTAssertEqual(SubscriptionEntitlement.state(
            for: [.unverified(productID: Self.monthly)], recognizing: [Self.monthly]
        ), .unavailable)
    }

    @MainActor
    func testRecognizedEntitlementGrantsPremiumWithoutLoadedProductMetadata() async {
        await withModel { model in
            XCTAssertTrue(model.products.isEmpty)
            XCTAssertTrue(model.studentProducts.isEmpty)
            XCTAssertEqual(model.entitlementState, .checking)
            XCTAssertFalse(model.isInitialized)
            XCTAssertTrue(model.showAds)
            model.entitlementClient.current = { [.verified(productID: Self.monthly)] }

            await model.reconcileEntitlements()

            XCTAssertEqual(model.entitlementState, .active)
            XCTAssertTrue(model.isSubscribed)
            XCTAssertTrue(model.isInitialized)
            XCTAssertFalse(AdsViewModel.shared.showAds)
            XCTAssertTrue(AdsViewModel.shared.isInitialized)
        }
    }

    @MainActor
    func testCurrentEntitlementErrorPublishesUnavailableWithoutPremium() async {
        await withModel { model in
            model.entitlementClient.current = { throw FixtureError.offline }

            await model.reconcileEntitlements()

            XCTAssertEqual(model.entitlementState, .unavailable)
            XCTAssertFalse(model.isSubscribed)
            XCTAssertTrue(model.isInitialized)
            XCTAssertTrue(AdsViewModel.shared.showAds)
        }
    }

    @MainActor
    func testExternalAccountErrorPublishesUnavailableWithoutPremium() async {
        await withModel { model in
            model.isSubscribedFromElsewhereCallback = { _ in throw FixtureError.offline }

            await model.reconcileEntitlements()

            XCTAssertEqual(model.entitlementState, .unavailable)
            XCTAssertFalse(model.isSubscribed)
            XCTAssertFalse(model.isSubscribedFromElsewhere)
            XCTAssertTrue(model.showAds)
        }
    }

    @MainActor
    func testNegativeAndUnavailableResultsBecomeCheckingWhileAppleReadIsPending() async {
        let cases: [([SubscriptionEntitlement], SubscriptionEntitlementState)] = [
            ([], .inactive),
            ([.unverified(productID: Self.monthly)], .unavailable),
        ]
        for (initialSnapshot, initialState) in cases {
            await withModel { model in
                model.entitlementClient.current = { initialSnapshot }
                model.isSubscribedFromElsewhereCallback = { _ in false }
                await model.reconcileEntitlements()
                XCTAssertEqual(model.entitlementState, initialState)

                let readStarted = EntitlementTestGate<Void>()
                let releaseRead = EntitlementTestGate<[SubscriptionEntitlement]>()
                model.entitlementClient.current = {
                    readStarted.open(())
                    return await releaseRead.wait()
                }
                let refresh = Task { @MainActor in await model.reconcileEntitlements() }
                await readStarted.wait()
                XCTAssertEqual(model.entitlementState, .checking)
                await model.externalSubscriptionTask?.value
                XCTAssertEqual(model.entitlementState, .checking, "A completed negative backend check cannot decide Apple ownership")
                XCTAssertFalse(model.isInitialized)
                XCTAssertTrue(AdsViewModel.shared.showAds)

                releaseRead.open([.verified(productID: Self.monthly)])
                await refresh.value
                XCTAssertTrue(model.isSubscribed)
            }
        }
    }

    @MainActor
    func testRestoreExplicitlyRescansWhenPurchasedSKUHasNotChanged() async {
        await withModel { model in
            var snapshot: [SubscriptionEntitlement] = [.verified(productID: Self.monthly, revoked: true)]
            var reads = 0
            var syncs = 0
            model.entitlementClient.current = {
                reads += 1
                return snapshot
            }
            model.entitlementClient.sync = {
                syncs += 1
                snapshot = [.verified(productID: Self.monthly)]
            }
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .inactive)

            await model.restorePurchases()

            XCTAssertEqual(syncs, 1)
            XCTAssertEqual(reads, 2)
            XCTAssertTrue(model.isSubscribed)
            XCTAssertNil(model.restorePurchasesError)
            XCTAssertFalse(model.isRestoringPurchases)
        }
    }

    @MainActor
    func testRestoreSyncFailureIsSurfacedAndDoesNotDiscardVerifiedAccess() async {
        await withModel { model in
            var reads = 0
            model.entitlementClient.current = {
                reads += 1
                return [.verified(productID: Self.monthly)]
            }
            model.entitlementClient.sync = { throw FixtureError.offline }
            await model.reconcileEntitlements()

            await model.restorePurchases()

            XCTAssertEqual(model.restorePurchasesError, FixtureError.offline.localizedDescription)
            XCTAssertEqual(reads, 1)
            XCTAssertTrue(model.isSubscribed)
            XCTAssertFalse(model.isRestoringPurchases)
        }
    }

    @MainActor
    func testRestoreReportsVerificationFailureAfterSuccessfulSync() async {
        await withModel { model in
            model.entitlementClient.current = { [.unverified(productID: Self.monthly)] }

            await model.restorePurchases()

            XCTAssertEqual(model.entitlementState, .unavailable)
            XCTAssertNotNil(model.restorePurchasesError)
            XCTAssertFalse(model.isRestoringPurchases)
        }
    }

    @MainActor
    func testRestoreReportsNoActiveSubscriptionAfterSuccessfulSync() async {
        await withModel { model in
            await model.restorePurchases()

            XCTAssertEqual(model.entitlementState, .inactive)
            XCTAssertFalse(model.isSubscribed)
            XCTAssertNotNil(model.restorePurchasesError)
            XCTAssertFalse(model.isRestoringPurchases)
        }
    }

    @MainActor
    func testConcurrentRestoresShareSynchronizationAndCompletedError() async {
        await withModel { model in
            let syncStarted = EntitlementTestGate<Void>()
            let releaseSync = EntitlementTestGate<Void>()
            let secondStarted = EntitlementTestGate<Void>()
            var syncs = 0
            var secondReturned = false
            model.entitlementClient.sync = {
                syncs += 1
                syncStarted.open(())
                await releaseSync.wait()
                throw FixtureError.offline
            }
            let first = Task { @MainActor in await model.restorePurchases() }
            await syncStarted.wait()
            let second = Task { @MainActor in
                secondStarted.open(())
                let error = await model.restorePurchases()
                secondReturned = true
                return error
            }
            await secondStarted.wait()
            XCTAssertFalse(secondReturned)
            XCTAssertTrue(model.isRestoringPurchases)
            XCTAssertEqual(syncs, 1)

            releaseSync.open(())
            let firstError = await first.value
            let secondError = await second.value
            XCTAssertEqual(firstError, FixtureError.offline.localizedDescription)
            XCTAssertEqual(secondError, firstError)
            XCTAssertEqual(model.restorePurchasesError, firstError)
            XCTAssertFalse(model.isRestoringPurchases)
            XCTAssertEqual(syncs, 1)
        }
    }

    @MainActor
    func testRestoreTimesOutStalledExternalReadAndRejectsItsLateGrantAfterRetry() async {
        await withModel { model in
            let backendStarted = EntitlementTestGate<Void>()
            let releaseBackend = EntitlementTestGate<Bool>()
            let timeout = EntitlementTestGate<Void>()
            let normalTimeout = model.waitForExternalSubscriptionTimeout
            model.waitForExternalSubscriptionTimeout = { await timeout.wait() }
            model.isSubscribedFromElsewhereCallback = { _ in
                backendStarted.open(())
                return await releaseBackend.wait()
            }

            let restore = Task { @MainActor in await model.restorePurchases() }
            await backendStarted.wait()
            let obsoleteWorker = model.externalSubscriptionTask
            await model.subscriptionRefreshTask?.value
            XCTAssertTrue(model.isRestoringPurchases)
            XCTAssertEqual(model.entitlementState, .checking)

            timeout.open(())
            let error = await restore.value
            XCTAssertNotNil(error)
            XCTAssertEqual(model.entitlementState, .unavailable)
            XCTAssertFalse(model.isRestoringPurchases)
            XCTAssertEqual(obsoleteWorker?.isCancelled, true)

            model.waitForExternalSubscriptionTimeout = normalTimeout
            model.isSubscribedFromElsewhereCallback = { _ in false }
            await model.restorePurchases()
            XCTAssertEqual(model.entitlementState, .inactive)
            releaseBackend.open(true)
            await obsoleteWorker?.value
            XCTAssertFalse(model.isSubscribedFromElsewhere)
            XCTAssertEqual(model.entitlementState, .inactive)
        }
    }

    @MainActor
    func testRestoreReportsInterruptedVerificationDuringAccountTransition() async {
        await withModel { model in
            let backendStarted = EntitlementTestGate<Void>()
            let releaseBackend = EntitlementTestGate<Bool>()
            model.isSubscribedFromElsewhereCallback = { _ in
                backendStarted.open(())
                return await releaseBackend.wait()
            }
            let restore = Task { @MainActor in await model.restorePurchases() }
            await backendStarted.wait()
            let obsoleteWorker = model.externalSubscriptionTask
            // Apple has completed without a grant, but the departing account's
            // backend check has not returned. Retiring it must not imply success.
            await model.subscriptionRefreshTask?.value
            XCTAssertTrue(model.isRestoringPurchases)
            model.invalidateExternalSubscription()

            let error = await restore.value

            XCTAssertEqual(model.entitlementState, .checking)
            XCTAssertFalse(model.isSubscribed)
            XCTAssertNotNil(error)
            XCTAssertEqual(model.restorePurchasesError, error)
            XCTAssertFalse(model.isRestoringPurchases)
            releaseBackend.open(true)
            await obsoleteWorker?.value
            XCTAssertFalse(model.isSubscribed, "A retired account cannot complete Restore later")

            model.isSubscribedFromElsewhereCallback = { _ in false }
            model.resumeExternalSubscription()
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .inactive)
        }
    }

    @MainActor
    func testAccountInvalidationDoesNotCancelPendingAppleEntitlementRead() async {
        await withModel { model in
            let readStarted = EntitlementTestGate<Void>()
            let releaseRead = EntitlementTestGate<[SubscriptionEntitlement]>()
            let readReturned = EntitlementTestGate<Bool>()
            model.isSubscribedFromElsewhereCallback = { _ in false }
            model.entitlementClient.current = {
                readStarted.open(())
                let snapshot = await releaseRead.wait()
                readReturned.open(Task.isCancelled)
                return snapshot
            }
            let refresh = Task { @MainActor in await model.reconcileEntitlements() }
            await readStarted.wait()

            model.invalidateExternalSubscription()
            releaseRead.open([.verified(productID: Self.monthly)])
            let wasCancelled = await readReturned.wait()
            await refresh.value

            XCTAssertFalse(wasCancelled)
            XCTAssertTrue(model.isSubscribed)
            XCTAssertFalse(model.isSubscribedFromElsewhere)
            XCTAssertFalse(AdsViewModel.shared.showAds)
        }
    }

    @MainActor
    func testAccountObservationRetiresExternalGrantWithoutAnyMountedView() async {
        await withModel { model in
            let session = Session(
                credentialStore: InMemoryCredentialStore().credentialStore,
                authenticationPresentationDelayNanoseconds: 0
            )
            session.authenticated(authToken: "premium-fixture", userID: 42)
            let granted = EntitlementTestGate<Void>()
            let signedOutChecked = EntitlementTestGate<Void>()
            var externalReads = 0
            model.isSubscribedFromElsewhereCallback = { _ in
                externalReads += 1
                if session.accountSessionSnapshot.identity == .authenticated(userID: 42) {
                    granted.open(())
                    return true
                }
                signedOutChecked.open(())
                return false
            }
            model.observeExternalSubscriptionAccount(session)
            model.observeExternalSubscriptionAccount(session)
            await granted.wait()
            await model.externalSubscriptionTask?.value
            XCTAssertTrue(model.isSubscribedFromElsewhere)
            XCTAssertTrue(model.isSubscribed)

            XCTAssertTrue(session.logout())
            // Invalidation is synchronous with the account boundary, independent
            // of reader/Settings appearance and before the replacement query.
            XCTAssertFalse(model.isSubscribedFromElsewhere)
            XCTAssertFalse(model.isSubscribed)
            await signedOutChecked.wait()
            await model.externalSubscriptionTask?.value
            await model.subscriptionRefreshTask?.value
            XCTAssertEqual(model.entitlementState, .inactive)
            XCTAssertEqual(externalReads, 2, "Repeated setup must not add account observers")
        }
    }

    @MainActor
    func testAccountInvalidationPreservesAppleGrantUntilFreshSnapshotReplacesIt() async {
        await withModel { model in
            model.isSubscribedFromElsewhereCallback = { _ in false }
            model.entitlementClient.current = { [.verified(productID: Self.monthly)] }
            await model.reconcileEntitlements()

            let readStarted = EntitlementTestGate<Void>()
            let releaseRead = EntitlementTestGate<[SubscriptionEntitlement]>()
            model.entitlementClient.current = {
                readStarted.open(())
                return await releaseRead.wait()
            }
            let refresh = Task { @MainActor in await model.reconcileEntitlements() }
            await readStarted.wait()

            model.invalidateExternalSubscription()
            XCTAssertTrue(model.isSubscribed)
            XCTAssertFalse(AdsViewModel.shared.showAds)

            // A completed negative StoreKit snapshot still withdraws Apple access.
            releaseRead.open([])
            await refresh.value
            XCTAssertFalse(model.isSubscribed)
            XCTAssertEqual(model.entitlementState, .checking, "The Manabi account is still transitioning")
            XCTAssertTrue(AdsViewModel.shared.showAds)

            model.entitlementClient.current = { [] }
            model.resumeExternalSubscription()
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .inactive)
        }
    }

    @MainActor
    func testUpdatesContinueAfterUnverifiedRevokedAndUpgradedEventsAndFinishAfterReconciliation() async {
        await withModel { model in
            var continuation: AsyncStream<SubscriptionEntitlementUpdate>.Continuation!
            let stream = AsyncStream<SubscriptionEntitlementUpdate> { continuation = $0 }
            defer { continuation.finish() }
            var snapshot: [SubscriptionEntitlement] = []
            var observedProductIDs: Set<String> = []
            var observers = 0
            let firstRead = EntitlementTestGate<Void>()
            var isFirstRead = true
            model.entitlementClient.current = {
                if isFirstRead {
                    isFirstRead = false
                    firstRead.open(())
                }
                return snapshot
            }
            model.invalidateExternalSubscription()
            model.entitlementClient.updates = { productIDs in
                observedProductIDs = productIDs
                observers += 1
                return stream
            }
            model.startMonitoringEntitlements()
            model.startMonitoringEntitlements()
            XCTAssertEqual(observers, 1)
            XCTAssertEqual(observedProductIDs, [Self.monthly, Self.annual])

            snapshot = [.unverified(productID: Self.monthly)]
            continuation.yield(.init())
            await firstRead.wait()
            let events: [([SubscriptionEntitlement], SubscriptionEntitlementState)] = [
                ([.verified(productID: Self.monthly, revoked: true)], .inactive),
                ([.verified(productID: Self.monthly, upgraded: true)], .inactive),
                ([.verified(productID: Self.annual, transactionID: 20)], .active),
            ]
            for (entitlements, expectedState) in events {
                snapshot = entitlements
                let finished = EntitlementTestGate<SubscriptionEntitlementState>()
                continuation.yield(.init(
                    finish: { await finished.open(model.entitlementState) },
                    transactionID: expectedState == .active ? 20 : 10,
                    isTerminal: expectedState == .inactive
                ))
                let stateWhenFinished = await finished.wait()
                XCTAssertEqual(stateWhenFinished, expectedState)
                XCTAssertEqual(model.entitlementState, expectedState)
            }
            XCTAssertTrue(model.isSubscribed)
        }
    }

    @MainActor
    func testLateCanceledAppleSnapshotCannotOverwriteNewerResult() async {
        await withModel { model in
            let firstReadStarted = EntitlementTestGate<Void>()
            let releaseFirstRead = EntitlementTestGate<[SubscriptionEntitlement]>()
            let firstReadReturned = EntitlementTestGate<Void>()
            var reads = 0
            model.entitlementClient.current = {
                reads += 1
                if reads == 1 {
                    firstReadStarted.open(())
                    // Deliberately ignores cancellation, like a late external completion.
                    let result = await releaseFirstRead.wait()
                    firstReadReturned.open(())
                    return result
                }
                return []
            }
            let firstRefresh = Task { @MainActor in await model.reconcileEntitlements() }
            await firstReadStarted.wait()
            let obsoleteWorker = model.subscriptionRefreshTask

            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .inactive)
            releaseFirstRead.open([.verified(productID: Self.monthly)])
            await firstReadReturned.wait()
            await obsoleteWorker?.value
            await firstRefresh.value

            XCTAssertEqual(model.entitlementState, .inactive)
            XCTAssertFalse(model.isSubscribed)
        }
    }

    @MainActor
    func testVerifiedAppleGrantDoesNotWaitForExternalAccount() async {
        await withModel { model in
            let externalStarted = EntitlementTestGate<Void>()
            let releaseExternal = EntitlementTestGate<Bool>()
            let externalReturned = EntitlementTestGate<Void>()
            model.entitlementClient.current = { [.verified(productID: Self.monthly)] }
            model.isSubscribedFromElsewhereCallback = { _ in
                externalStarted.open(())
                let result = await releaseExternal.wait()
                externalReturned.open(())
                return result
            }
            let refresh = Task { @MainActor in await model.reconcileEntitlements() }
            await externalStarted.wait()
            let externalWorker = model.externalSubscriptionTask
            await refresh.value

            XCTAssertTrue(model.isSubscribed)
            XCTAssertEqual(model.entitlementState, .active)
            releaseExternal.open(false)
            await externalReturned.wait()
            await externalWorker?.value
            XCTAssertTrue(model.isSubscribed)
        }
    }

    @MainActor
    func testExternalGrantDoesNotWaitForStalledAppleRead() async {
        await withModel { model in
            let readStarted = EntitlementTestGate<Void>()
            let releaseRead = EntitlementTestGate<[SubscriptionEntitlement]>()
            let readReturned = EntitlementTestGate<Void>()
            model.entitlementClient.current = {
                readStarted.open(())
                let snapshot = await releaseRead.wait()
                readReturned.open(())
                return snapshot
            }
            model.isSubscribedFromElsewhereCallback = { _ in true }
            let refresh = Task { @MainActor in await model.reconcileEntitlements() }
            await readStarted.wait()
            let appleWorker = model.subscriptionRefreshTask
            await refresh.value

            XCTAssertTrue(model.isSubscribed)
            XCTAssertTrue(model.isSubscribedFromElsewhere)
            releaseRead.open([])
            await readReturned.wait()
            await appleWorker?.value
            XCTAssertTrue(model.isSubscribed)
        }
    }

    @MainActor
    func testConfirmedExternalGrantSurvivesRefreshUntilFreshNegativeOrError() async {
        for fails in [false, true] {
            await withModel { model in
                model.isSubscribedFromElsewhereCallback = { _ in true }
                await model.reconcileEntitlements()
                XCTAssertTrue(model.isSubscribedFromElsewhere)

                let started = EntitlementTestGate<Void>()
                let release = EntitlementTestGate<Void>()
                model.isSubscribedFromElsewhereCallback = { _ in
                    started.open(())
                    await release.wait()
                    if fails { throw FixtureError.offline }
                    return false
                }
                let refresh = Task { @MainActor in await model.reconcileEntitlements() }
                await started.wait()
                await model.subscriptionRefreshTask?.value

                XCTAssertTrue(model.isSubscribed)
                XCTAssertTrue(model.isSubscribedFromElsewhere)
                XCTAssertFalse(AdsViewModel.shared.showAds)

                release.open(())
                await refresh.value
                XCTAssertEqual(model.entitlementState, fails ? .unavailable : .inactive)
                XCTAssertFalse(model.isSubscribed)
                XCTAssertFalse(model.isSubscribedFromElsewhere)
                XCTAssertTrue(AdsViewModel.shared.showAds)
            }
        }
    }

    @MainActor
    func testRestoreWaitsForFreshExternalResultDespiteRetainedGrant() async {
        await withModel { model in
            model.isSubscribedFromElsewhereCallback = { _ in true }
            await model.reconcileEntitlements()
            let started = EntitlementTestGate<Void>()
            let release = EntitlementTestGate<Void>()
            model.isSubscribedFromElsewhereCallback = { _ in
                started.open(())
                await release.wait()
                return false
            }
            let restore = Task { @MainActor in await model.restorePurchases() }
            await started.wait()
            await model.subscriptionRefreshTask?.value
            XCTAssertTrue(model.isSubscribed)
            XCTAssertTrue(model.isRestoringPurchases, "A cached grant must not complete Restore")

            release.open(())
            let error = await restore.value
            XCTAssertNotNil(error)
            XCTAssertEqual(model.entitlementState, .inactive)
            XCTAssertFalse(model.isRestoringPurchases)
        }
    }

    @MainActor
    func testRestoreCompletesAfterNewAppleGrantBeforeCanceledBackendReturns() async {
        await withModel { model in
            var snapshot: [SubscriptionEntitlement] = []
            let backendStarted = EntitlementTestGate<Void>()
            let releaseBackend = EntitlementTestGate<Bool>()
            let backendReturned = EntitlementTestGate<Void>()
            model.entitlementClient.current = { snapshot }
            model.isSubscribedFromElsewhereCallback = { _ in
                backendStarted.open(())
                let result = await releaseBackend.wait()
                backendReturned.open(())
                return result
            }
            let restore = Task { @MainActor in await model.restorePurchases() }
            await backendStarted.wait()
            let obsoleteWorker = model.externalSubscriptionTask
            XCTAssertTrue(model.isRestoringPurchases)

            snapshot = [.verified(productID: Self.monthly)]
            // The new account result is immediate; the canceled provider remains suspended.
            model.isSubscribedFromElsewhereCallback = { _ in false }
            await model.reconcileEntitlements()
            await restore.value

            XCTAssertTrue(model.isSubscribed)
            XCTAssertFalse(model.isRestoringPurchases)
            XCTAssertNil(model.restorePurchasesError)
            releaseBackend.open(false)
            await backendReturned.wait()
            await obsoleteWorker?.value
            XCTAssertTrue(model.isSubscribed)
        }
    }

    @MainActor
    func testMonitorProcessesRevocationAndRenewalWhileExternalAccountIsStalled() async {
        await withModel { model in
            var continuation: AsyncStream<SubscriptionEntitlementUpdate>.Continuation!
            let stream = AsyncStream<SubscriptionEntitlementUpdate> { continuation = $0 }
            defer { continuation.finish() }
            var snapshot: [SubscriptionEntitlement] = []
            let releaseExternal = EntitlementTestGate<Bool>()
            let externalStarted = (0..<3).map { _ in EntitlementTestGate<Void>() }
            let externalReturned = (0..<3).map { _ in EntitlementTestGate<Void>() }
            var externalReads = 0
            var externalWorkers: [Task<Void, Never>] = []
            model.entitlementClient.current = { snapshot }
            model.entitlementClient.updates = { _ in stream }
            model.isSubscribedFromElsewhereCallback = { _ in
                let index = externalReads
                externalReads += 1
                externalStarted[index].open(())
                let result = await releaseExternal.wait()
                externalReturned[index].open(())
                return result
            }
            model.startMonitoringEntitlements()

            let events: [([SubscriptionEntitlement], SubscriptionEntitlementState)] = [
                ([.verified(productID: Self.monthly, transactionID: 10)], .active),
                ([.verified(productID: Self.monthly, revoked: true)], .checking),
                ([.verified(productID: Self.annual, transactionID: 20)], .active),
            ]
            for (index, event) in events.enumerated() {
                snapshot = event.0
                let finished = EntitlementTestGate<SubscriptionEntitlementState>()
                continuation.yield(.init(
                    finish: { await finished.open(model.entitlementState) },
                    transactionID: index == 2 ? 20 : 10,
                    isTerminal: index == 1
                ))
                let stateWhenFinished = await finished.wait()
                await externalStarted[index].wait()
                if let worker = model.externalSubscriptionTask { externalWorkers.append(worker) }
                XCTAssertEqual(stateWhenFinished, event.1)
                XCTAssertEqual(model.isSubscribed, event.1 == .active)
                XCTAssertEqual(AdsViewModel.shared.showAds, event.1 != .active)
            }

            // Late canceled callbacks must be harmless, including after the final renewal.
            model.invalidateExternalSubscription()
            releaseExternal.open(true)
            for returned in externalReturned { await returned.wait() }
            for worker in externalWorkers { await worker.value }
            XCTAssertTrue(model.isSubscribed)
            XCTAssertFalse(model.isSubscribedFromElsewhere)
        }
    }

    @MainActor
    func testLateDepartingAccountGrantCannotOverwriteNewAccountResult() async {
        await withModel { model in
            let departingAccountStarted = EntitlementTestGate<Void>()
            let releaseDepartingAccount = EntitlementTestGate<Bool>()
            let departingAccountReturned = EntitlementTestGate<Void>()
            var externalReads = 0
            model.isSubscribedFromElsewhereCallback = { _ in
                externalReads += 1
                if externalReads == 1 {
                    departingAccountStarted.open(())
                    let result = await releaseDepartingAccount.wait()
                    departingAccountReturned.open(())
                    return result
                }
                return false
            }
            let oldRefresh = Task { @MainActor in await model.reconcileEntitlements() }
            await departingAccountStarted.wait()
            let obsoleteWorker = model.externalSubscriptionTask

            model.invalidateExternalSubscription()
            model.resumeExternalSubscription()
            await model.reconcileEntitlements()
            releaseDepartingAccount.open(true)
            await departingAccountReturned.wait()
            await obsoleteWorker?.value
            await oldRefresh.value

            XCTAssertEqual(externalReads, 2)
            XCTAssertEqual(model.entitlementState, .inactive)
            XCTAssertFalse(model.isSubscribedFromElsewhere)
        }
    }

    @MainActor
    func testInvalidationSuppressesExternalAccountReadsUntilResume() async {
        await withModel { model in
            var externalReads = 0
            model.isSubscribedFromElsewhereCallback = { _ in
                externalReads += 1
                return true
            }
            await model.reconcileEntitlements()
            XCTAssertTrue(model.isSubscribedFromElsewhere)

            model.invalidateExternalSubscription()
            XCTAssertFalse(model.isSubscribedFromElsewhere)
            XCTAssertEqual(model.entitlementState, .checking)
            await model.reconcileEntitlements()
            XCTAssertEqual(externalReads, 1)
            XCTAssertFalse(model.isSubscribed)
            XCTAssertEqual(model.entitlementState, .checking)

            model.resumeExternalSubscription()
            await model.reconcileEntitlements()
            XCTAssertEqual(externalReads, 2)
            XCTAssertTrue(model.isSubscribedFromElsewhere)
            XCTAssertTrue(model.isSubscribed)
        }
    }

    @MainActor
    func testFencedEntitlementPublicationPersistsCompatibilitySnapshots() async {
        let suite = "LakeKit.SubscriptionSnapshotTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        await withModel(defaults: defaults) { model in
            model.isSubscribedFromElsewhereCallback = { _ in true }
            await model.reconcileEntitlements()
            await model.externalSubscriptionTask?.value
            XCTAssertTrue(defaults.bool(forKey: "LakeKit.isSubscribed"))
            XCTAssertTrue(defaults.bool(forKey: "LakeKit.isSubscribedFromElsewhere"))

            model.invalidateExternalSubscription()
            XCTAssertFalse(defaults.bool(forKey: "LakeKit.isSubscribed"))
            XCTAssertFalse(defaults.bool(forKey: "LakeKit.isSubscribedFromElsewhere"))
            model.resumeExternalSubscription()
            model.isSubscribedFromElsewhereCallback = { _ in false }
            model.entitlementClient.current = { [.verified(productID: Self.monthly)] }
            await model.reconcileEntitlements()
            await model.externalSubscriptionTask?.value
            XCTAssertTrue(defaults.bool(forKey: "LakeKit.isSubscribed"))
            XCTAssertFalse(defaults.bool(forKey: "LakeKit.isSubscribedFromElsewhere"))
        }
    }

    @MainActor
    func testPersistedSubscriptionBooleansCannotAuthorizeFreshModel() async {
        let suite = "LakeKit.SubscriptionSnapshotTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "LakeKit.isSubscribed")
        defaults.set(true, forKey: "LakeKit.isSubscribedFromElsewhere")
        await withModel(defaults: defaults) { model in
            XCTAssertEqual(model.entitlementState, .checking)
            XCTAssertFalse(model.isSubscribed)
            XCTAssertFalse(model.isSubscribedFromElsewhere)
            XCTAssertTrue(model.showAds)
            await model.reconcileEntitlements()
            XCTAssertFalse(defaults.bool(forKey: "LakeKit.isSubscribed"))
            XCTAssertFalse(defaults.bool(forKey: "LakeKit.isSubscribedFromElsewhere"))
        }
    }

    @MainActor
    func testObsoleteAccountCompletionCannotOverwritePersistedSnapshots() async {
        let suite = "LakeKit.SubscriptionSnapshotTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        await withModel(defaults: defaults) { model in
            let started = EntitlementTestGate<Void>()
            let release = EntitlementTestGate<Bool>()
            var reads = 0
            model.isSubscribedFromElsewhereCallback = { _ in
                reads += 1
                if reads == 1 {
                    started.open(())
                    return await release.wait()
                }
                return false
            }
            let oldRefresh = Task { @MainActor in await model.reconcileEntitlements() }
            await started.wait()
            let obsoleteWorker = model.externalSubscriptionTask
            model.invalidateExternalSubscription()
            model.resumeExternalSubscription()
            await model.reconcileEntitlements()
            XCTAssertFalse(defaults.bool(forKey: "LakeKit.isSubscribed"))
            XCTAssertFalse(defaults.bool(forKey: "LakeKit.isSubscribedFromElsewhere"))
            release.open(true)
            await obsoleteWorker?.value
            await oldRefresh.value
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(model.entitlementState, .inactive)
            XCTAssertFalse(defaults.bool(forKey: "LakeKit.isSubscribed"))
            XCTAssertFalse(defaults.bool(forKey: "LakeKit.isSubscribedFromElsewhere"))
        }
    }

    @MainActor
    func testMonitorRetriesWithoutFinishingBeforeAppleDeliversTheTransaction() async {
        await withModel { model in
            let (stream, continuation) = AsyncStream.makeStream(of: SubscriptionEntitlementUpdate.self)
            defer { continuation.finish() }
            let retryStarted = EntitlementTestGate<Void>()
            let releaseRetry = EntitlementTestGate<[SubscriptionEntitlement]>()
            let finishState = EntitlementTestGate<SubscriptionEntitlementState>()
            var reads = 0
            model.deliveryRetryDelaysNanoseconds = [0]
            model.entitlementClient.current = {
                reads += 1
                if reads == 1 { return [] }
                retryStarted.open(())
                return await releaseRetry.wait()
            }
            model.entitlementClient.updates = { _ in stream }
            model.startMonitoringEntitlements()
            continuation.yield(.init(
                finish: { await finishState.open(model.entitlementState) },
                transactionID: 10
            ))

            await retryStarted.wait()
            XCTAssertFalse(model.isSubscribed)
            releaseRetry.open([.verified(productID: Self.monthly, transactionID: 10)])
            let deliveredState = await finishState.wait()
            XCTAssertEqual(deliveredState, .active)
            XCTAssertEqual(reads, 2)
        }
    }

    @MainActor
    func testUnfinishedTransactionIsRecoveredAfterItsOwnAppleEntitlementAppears() async {
        await withModel { model in
            let (stream, continuation) = AsyncStream.makeStream(of: SubscriptionEntitlementUpdate.self)
            defer { continuation.finish() }
            let terminalFinished = EntitlementTestGate<Void>()
            var reads = 0
            var sweptTransactionIDs: Set<UInt64> = []
            model.deliveryRetryDelaysNanoseconds = [0, 0]
            model.entitlementClient.current = {
                reads += 1
                switch reads {
                case 1: return []
                case 2: return [.unverified(productID: Self.monthly)]
                case 3: return [.verified(productID: Self.monthly, transactionID: 11)]
                case 4: throw FixtureError.offline
                default: return [.verified(productID: Self.monthly, transactionID: 10)]
                }
            }
            model.entitlementClient.finishUnfinished = { _, shouldFinish in
                let transactionIDs: [UInt64] = [10, 11, 12]
                for id in transactionIDs where shouldFinish(id, false) {
                    sweptTransactionIDs.insert(id)
                }
            }
            model.entitlementClient.updates = { _ in stream }
            model.startMonitoringEntitlements()
            continuation.yield(.init(
                finish: { XCTFail("Only the delivered transaction can be acknowledged") },
                transactionID: 10
            ))
            continuation.yield(.init(
                finish: { await terminalFinished.open(()) },
                transactionID: 9,
                isTerminal: true
            ))

            await terminalFinished.wait()
            XCTAssertEqual(model.entitlementState, .unavailable)
            XCTAssertEqual(reads, 4)
            XCTAssertEqual(sweptTransactionIDs, [11])

            await model.reconcileEntitlements()
            XCTAssertTrue(model.isSubscribed)
            XCTAssertEqual(sweptTransactionIDs, [10, 11])
        }
    }

    @MainActor
    func testDirectPurchaseRetriesWithoutGrantingAccessFromThePurchaseResult() async {
        await withModel { model in
            let retryStarted = EntitlementTestGate<Void>()
            let releaseRetry = EntitlementTestGate<[SubscriptionEntitlement]>()
            var reads = 0
            var finishes = 0
            model.deliveryRetryDelaysNanoseconds = [0]
            model.entitlementClient.current = {
                reads += 1
                if reads == 1 { return [] }
                retryStarted.open(())
                return await releaseRetry.wait()
            }
            XCTAssertTrue(model.performPurchase(productID: Self.monthly) {
                .verifiedSubscription(transactionID: 10) { finishes += 1 }
            })
            await retryStarted.wait()
            XCTAssertEqual(model.purchaseState, .inProgress)
            XCTAssertFalse(model.isSubscribed)
            XCTAssertEqual(finishes, 0)

            releaseRetry.open([.verified(productID: Self.monthly, transactionID: 10)])
            await model.purchaseTask?.value
            XCTAssertTrue(model.isSubscribed)
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(finishes, 1)
        }
    }

    @MainActor
    func testExternalOutageOnlyPermitsApplePurchaseAfterFreshInactiveSnapshot() async {
        await withModel { model in
            model.isSubscribedFromElsewhereCallback = { _ in throw FixtureError.offline }
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .unavailable)
            XCTAssertEqual(model.subscriptionPurchasePresentation(for: Self.monthly, purchaseState: .notStarted), .notPurchased)

            model.entitlementClient.current = { [.unverified(productID: Self.monthly)] }
            await model.reconcileEntitlements()
            XCTAssertEqual(model.subscriptionPurchasePresentation(for: Self.monthly, purchaseState: .notStarted), .unknown)

            model.entitlementClient.current = { [] }
            model.isSubscribedFromElsewhereCallback = { _ in true }
            await model.reconcileEntitlements()
            XCTAssertEqual(model.subscriptionPurchasePresentation(for: Self.monthly, purchaseState: .notStarted), .purchased)
        }
    }

    @MainActor
    func testPendingPurchaseStaysScopedWhenAnotherProductFailsOrIsApproved() async {
        await withModel { model in
            XCTAssertTrue(model.performPurchase(productID: Self.monthly) { .result(.pending) })
            await model.purchaseTask?.value
            XCTAssertEqual(model.subscriptionPurchasePresentation(for: Self.monthly, purchaseState: model.purchaseState), .pending)
            XCTAssertEqual(model.subscriptionPurchasePresentation(for: Self.annual, purchaseState: model.purchaseState), .notPurchased)
            XCTAssertFalse(model.performPurchase(productID: Self.monthly) { .result(.pending) })

            // A different plan may be selected and cancelled independently.
            XCTAssertTrue(model.performPurchase(productID: Self.annual) { .result(.cancelled) })
            await model.purchaseTask?.value
            XCTAssertEqual(model.purchaseState, .cancelled)
            XCTAssertTrue(model.isPurchasePending(for: Self.monthly))
            XCTAssertFalse(model.performPurchase(productID: Self.monthly) { .result(.pending) })
            XCTAssertEqual(
                model.subscriptionPurchasePresentation(for: Self.monthly, purchaseState: model.purchaseState),
                .pending
            )

            XCTAssertTrue(model.performPurchase(productID: Self.annual) { throw FixtureError.offline })
            await model.purchaseTask?.value
            XCTAssertTrue(model.isPurchasePending(for: Self.monthly))
            XCTAssertEqual(model.purchaseError, FixtureError.offline.localizedDescription)

            XCTAssertTrue(model.performPurchase(productID: Self.annual) { .result(.pending) })
            await model.purchaseTask?.value
            XCTAssertNil(model.purchaseError)
            model.entitlementClient.current = { [.verified(productID: Self.annual, transactionID: 20)] }
            await model.reconcileEntitlements()
            XCTAssertFalse(model.isPurchasePending(for: Self.annual))
            XCTAssertTrue(model.isPurchasePending(for: Self.monthly))

            model.entitlementClient.sync = { throw StoreKitError.userCancelled }
            let cancelledRestore = await model.restorePurchases()
            XCTAssertNotNil(cancelledRestore)
            XCTAssertTrue(model.isPurchasePending(for: Self.monthly))
            XCTAssertFalse(model.performPurchase(productID: Self.monthly) { .result(.pending) })

            model.entitlementClient.current = { [] }
            await model.reconcileEntitlements()
            XCTAssertTrue(model.isPurchasePending(for: Self.monthly))
            await model.checkPendingPurchase()
            XCTAssertFalse(model.hasPendingPurchase)
        }
    }

    @MainActor
    func testColdLaunchRetryRecoversTransientEmptySnapshotWithoutAuthorizingFromDefaults() async {
        // Case 1: Persisted hint triggers one-shot cold-launch retry that recovers a lagging StoreKit snapshot.
        let suite1 = "LakeKit.ColdLaunchRetryRecover." + UUID().uuidString
        let defaults1 = UserDefaults(suiteName: suite1)!
        defer { defaults1.removePersistentDomain(forName: suite1) }
        defaults1.set(true, forKey: "LakeKit.isSubscribed")
        await withModel(defaults: defaults1) { model in
            model.coldLaunchRetryDelaysNanoseconds = [0]
            var reads = 0
            model.entitlementClient.current = {
                reads += 1
                return reads == 1 ? [] : [.verified(productID: Self.annual)]
            }
            XCTAssertFalse(model.isSubscribed, "Hint must never pre-authorize a fresh model")
            await model.reconcileEntitlements()
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(model.entitlementState, .active)
            XCTAssertTrue(model.isSubscribed)
        }

        // Case 2: If StoreKit remains empty across the retry, access stays inactive (hint never grants access).
        let suite2 = "LakeKit.ColdLaunchRetryInactive." + UUID().uuidString
        let defaults2 = UserDefaults(suiteName: suite2)!
        defer { defaults2.removePersistentDomain(forName: suite2) }
        defaults2.set(true, forKey: "LakeKit.isSubscribed")
        await withModel(defaults: defaults2) { model in
            model.coldLaunchRetryDelaysNanoseconds = [0]
            var reads = 0
            model.entitlementClient.current = {
                reads += 1
                return []
            }
            await model.reconcileEntitlements()
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(model.entitlementState, .inactive)
            XCTAssertFalse(model.isSubscribed)
        }
    }

    @MainActor
    func testOverlappingStartupReconciliationPreservesColdLaunchRetryHint() async {
        let suite = "LakeKit.ColdLaunchRetryOverlap." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "LakeKit.isSubscribed")
        await withModel(defaults: defaults) { model in
            model.coldLaunchRetryDelaysNanoseconds = [10_000_000_000]
            let firstReadStarted = EntitlementTestGate<Void>()
            let releaseFirstRead = EntitlementTestGate<[SubscriptionEntitlement]>()
            var reads = 0
            model.entitlementClient.current = {
                reads += 1
                if reads == 1 {
                    firstReadStarted.open(())
                    return await releaseFirstRead.wait()
                }
                // Generation 2's initial read (read 2) is still empty; its retry (read 3) recovers.
                return reads >= 3 ? [.verified(productID: Self.annual)] : []
            }

            let firstRefresh = Task { @MainActor in await model.reconcileEntitlements() }
            await firstReadStarted.wait()
            let obsoleteWorker = model.subscriptionRefreshTask
            releaseFirstRead.open([])
            await Task.yield()
            await Task.yield()
            XCTAssertEqual(model.entitlementState, .checking)
            XCTAssertTrue(model.appleRefreshPending)

            // Overlapping generation 2 cancels generation 1 during retry sleep and must still retry.
            model.coldLaunchRetryDelaysNanoseconds = [0]
            await model.reconcileEntitlements()
            await obsoleteWorker?.value
            await firstRefresh.value

            XCTAssertEqual(reads, 3)
            XCTAssertEqual(model.entitlementState, .active)
            XCTAssertTrue(model.isSubscribed)
        }
    }

    func testTerminalTransactionRequiresRevocationUpgradeOrMatchingExpiredStatus() {
        let transactionID: UInt64 = 10
        XCTAssertTrue(SubscriptionEntitlement.isTerminalTransaction(
            transactionID: transactionID, revoked: true, upgraded: false
        ))
        XCTAssertTrue(SubscriptionEntitlement.isTerminalTransaction(
            transactionID: transactionID, revoked: false, upgraded: true
        ))
        XCTAssertTrue(SubscriptionEntitlement.isTerminalTransaction(
            transactionID: transactionID, revoked: false, upgraded: false,
            status: .expired, statusTransactionID: transactionID
        ))
        XCTAssertFalse(SubscriptionEntitlement.isTerminalTransaction(
            transactionID: transactionID, revoked: false, upgraded: false,
            status: .expired, statusTransactionID: 20
        ))
        for status in [nil, .inGracePeriod, .inBillingRetryPeriod] as [Product.SubscriptionInfo.RenewalState?] {
            XCTAssertFalse(SubscriptionEntitlement.isTerminalTransaction(
                transactionID: transactionID, revoked: false, upgraded: false,
                status: status, statusTransactionID: transactionID
            ))
        }
    }

    func testPartiallyLoadedCatalogRequiresVisibleProductVariant() {
        let plan = StoreProductVersions(
            product: StoreProduct(id: Self.monthly, isSubscription: true, iconSymbolName: "book"),
            referralProduct: StoreProduct(id: "premium.monthly.referral", isSubscription: true, iconSymbolName: "book")
        )
        let regularOnly: Set<String> = [plan.product.id]
        let referralOnly: Set<String> = [plan.referralProduct.id]
        XCTAssertTrue(regularOnly.contains(plan.selectedProduct(pendingReferralCode: nil).id))
        XCTAssertFalse(referralOnly.contains(plan.selectedProduct(pendingReferralCode: nil).id))
        XCTAssertFalse(referralOnly.contains(plan.selectedProduct(pendingReferralCode: "").id))
        XCTAssertTrue(referralOnly.contains(plan.selectedProduct(pendingReferralCode: "REFERRAL").id))
        XCTAssertFalse(regularOnly.contains(plan.selectedProduct(pendingReferralCode: "REFERRAL").id))
    }

    @MainActor
    func testRestoreRetriesAppleWhenExternalEntitlementIsUnavailable() async {
        await withModel { model in
            model.restoreRetryDelaysNanoseconds = [0]
            var appleReads = 0
            var externalReads = 0
            model.isSubscribedFromElsewhereCallback = { _ in
                externalReads += 1
                throw FixtureError.offline
            }
            model.entitlementClient.current = {
                appleReads += 1
                return appleReads >= 2 ? [.verified(productID: Self.annual)] : []
            }

            let error = await model.restorePurchases()

            XCTAssertNil(error)
            XCTAssertTrue(model.isSubscribed)
            XCTAssertEqual(appleReads, 2)
            XCTAssertEqual(externalReads, 1)
        }
    }

    @MainActor
    func testRestoreUnlocksFromLocalEntitlementsWhenSyncIsCancelledOrFails() async {
        await withModel { model in
            var finishSweepCount = 0
            model.entitlementClient.sync = { throw StoreKitError.userCancelled }
            model.entitlementClient.current = { [.verified(productID: Self.annual)] }
            model.entitlementClient.finishUnfinished = { _, _ in finishSweepCount += 1 }

            let error = await model.restorePurchases()

            XCTAssertNil(error)
            XCTAssertNil(model.restorePurchasesError)
            XCTAssertTrue(model.isSubscribed)
            XCTAssertEqual(finishSweepCount, 1)
            XCTAssertFalse(model.isRestoringPurchases)
        }
    }

    @MainActor
    func testStartupRecoversUnfinishedTransactionEvenIfAnExternalGrantReturnsFirst() async {
        await withModel { model in
            let appleStarted = EntitlementTestGate<Void>()
            let releaseApple = EntitlementTestGate<[SubscriptionEntitlement]>()
            let swept = EntitlementTestGate<Bool>()
            model.entitlementClient.current = {
                appleStarted.open(())
                return await releaseApple.wait()
            }
            model.isSubscribedFromElsewhereCallback = { _ in true }
            model.entitlementClient.finishUnfinished = { _, shouldFinish in
                swept.open(shouldFinish(10, false) && !shouldFinish(20, false))
            }

            await model.reconcileEntitlements()
            await appleStarted.wait()
            XCTAssertTrue(model.isSubscribedFromElsewhere)
            releaseApple.open([.verified(productID: Self.monthly, transactionID: 10)])
            let exactTransactionWasSwept = await swept.wait()
            XCTAssertTrue(exactTransactionWasSwept)
        }
    }

    @MainActor
    func testVerifiedPurchaseGraceWindowSurvivesEmptySnapshotUntilDeadlineOrMatch() async {
        await withModel { model in
            let start = Date(timeIntervalSince1970: 1_700_000_000)
            var currentTime = start
            model.now = { currentTime }
            model.verifiedPurchaseGraceInterval = 30
            XCTAssertTrue(model.recordVerifiedPurchase(
                productID: Self.monthly,
                transactionID: 77,
                expirationDate: start.addingTimeInterval(3600)
            ))
            XCTAssertEqual(model.entitlementState, .active)

            // Empty currentEntitlements within the 30s grace window keeps access active.
            currentTime = start.addingTimeInterval(29)
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .active)

            // Once the grace deadline passes, an empty snapshot revokes access.
            currentTime = start.addingTimeInterval(30)
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .inactive)

            // A matching transaction in currentEntitlements clears the grace window immediately.
            currentTime = start
            XCTAssertTrue(model.recordVerifiedPurchase(productID: Self.monthly, transactionID: 78))
            model.entitlementClient.current = { [.verified(productID: Self.monthly, transactionID: 78)] }
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .active)
            model.entitlementClient.current = { [] }
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .inactive)
        }
    }

    @MainActor
    func testVerifiedPurchaseGraceClearedByTerminalUpdateAndSync() async {
        await withModel { model in
            let start = Date(timeIntervalSince1970: 1_700_000_000)
            model.now = { start }
            model.verifiedPurchaseGraceInterval = 30

            // Terminal Transaction.updates clears grace for that transaction ID.
            let handled = EntitlementTestGate<Void>()
            var continuation: AsyncStream<SubscriptionEntitlementUpdate>.Continuation!
            model.entitlementClient.updates = { _ in
                AsyncStream { continuation = $0 }
            }
            model.startMonitoringEntitlements()
            XCTAssertTrue(model.recordVerifiedPurchase(productID: Self.monthly, transactionID: 88))
            XCTAssertEqual(model.entitlementState, .active)
            continuation.yield(.init(
                finish: { await handled.open(()) },
                transactionID: 88,
                isTerminal: true
            ))
            await handled.wait()
            continuation.finish()
            XCTAssertEqual(model.entitlementState, .inactive)

            // AppStore.sync() clears grace before reconciling.
            XCTAssertTrue(model.recordVerifiedPurchase(productID: Self.monthly, transactionID: 89))
            XCTAssertEqual(model.entitlementState, .active)
            _ = await model.restorePurchases()
            XCTAssertEqual(model.entitlementState, .inactive)
        }
    }

    @MainActor
    func testVerifiedPurchaseGraceRejectsRevokedUpgradedExpiredOrUnknownProduct() async {
        await withModel { model in
            let start = Date(timeIntervalSince1970: 1_700_000_000)
            model.now = { start }
            XCTAssertFalse(model.recordVerifiedPurchase(productID: "com.example.unknown", transactionID: 1))
            XCTAssertFalse(model.recordVerifiedPurchase(productID: Self.monthly, transactionID: 2, revoked: true))
            XCTAssertFalse(model.recordVerifiedPurchase(productID: Self.monthly, transactionID: 3, upgraded: true))
            XCTAssertFalse(model.recordVerifiedPurchase(
                productID: Self.monthly,
                transactionID: 4,
                expirationDate: start
            ))
            XCTAssertNotEqual(model.entitlementState, .active)
        }
    }

    @MainActor
    func testRestoreSurfacesFriendlyMessageOnUserCancelledSync() async {
        await withModel { model in
            model.entitlementClient.sync = { throw StoreKitError.userCancelled }

            let error = await model.restorePurchases()

            XCTAssertEqual(error, "Restore was cancelled. Please try again to restore your purchases.")
            XCTAssertEqual(model.restorePurchasesError, error)
            XCTAssertFalse(model.isRestoringPurchases)
        }
    }

    @MainActor
    func testRestoreWhenAppleInactiveOnlyFinishesTerminalUnfinishedTransactions() async {
        await withModel { model in
            var allSweepCount = 0
            var terminalSweptProductIDs: Set<String> = []
            model.entitlementClient.current = { [] }
            model.entitlementClient.finishUnfinished = { ids, shouldFinish in
                if shouldFinish(10, false) { allSweepCount += 1 }
                if shouldFinish(20, true) { terminalSweptProductIDs = ids }
            }

            let inactiveError = await model.restorePurchases()

            XCTAssertNotNil(inactiveError)
            XCTAssertEqual(model.appleEntitlementState, .inactive)
            XCTAssertEqual(allSweepCount, 0, "Restore must not finish active unfinished transactions when Apple entitlement is inactive")
            XCTAssertEqual(terminalSweptProductIDs, [Self.monthly, Self.annual])

            // When Apple entitlement is unavailable, neither sweep should run.
            terminalSweptProductIDs = []
            model.entitlementClient.current = { [.unverified(productID: Self.monthly)] }

            let unavailableError = await model.restorePurchases()

            XCTAssertNotNil(unavailableError)
            XCTAssertEqual(model.appleEntitlementState, .unavailable)
            XCTAssertEqual(allSweepCount, 0)
            XCTAssertTrue(terminalSweptProductIDs.isEmpty)
        }
    }

    @MainActor
    func testRestoreCatchFallbackGuardsUnfinishedAppleTransactionSweepByAppleState() async {
        // Case 1: External entitlement confirms access while Apple read is still pending (.checking).
        await withModel { model in
            let appleStarted = EntitlementTestGate<Void>()
            let releaseApple = EntitlementTestGate<[SubscriptionEntitlement]>()
            var allSweepCount = 0
            var terminalSweepCount = 0
            model.entitlementClient.sync = { throw StoreKitError.userCancelled }
            model.entitlementClient.current = {
                appleStarted.open(())
                return await releaseApple.wait()
            }
            model.entitlementClient.finishUnfinished = { _, shouldFinish in
                if shouldFinish(10, false) { allSweepCount += 1 }
                if shouldFinish(20, true) { terminalSweepCount += 1 }
            }
            model.isSubscribedFromElsewhereCallback = { _ in true }

            let error = await model.restorePurchases()
            await appleStarted.wait()
            let pendingAppleWorker = model.subscriptionRefreshTask

            XCTAssertNil(error)
            XCTAssertTrue(model.isSubscribed)
            XCTAssertEqual(model.appleEntitlementState, .checking)
            XCTAssertEqual(allSweepCount, 0)
            XCTAssertEqual(terminalSweepCount, 0)

            releaseApple.open([])
            await pendingAppleWorker?.value
        }

        // Case 2: External entitlement confirms access while Apple read fails (.unavailable).
        await withModel { model in
            let appleFailed = EntitlementTestGate<Void>()
            var allSweepCount = 0
            var terminalSweepCount = 0
            model.entitlementClient.sync = { throw StoreKitError.userCancelled }
            model.entitlementClient.current = {
                appleFailed.open(())
                throw FixtureError.offline
            }
            model.entitlementClient.finishUnfinished = { _, shouldFinish in
                if shouldFinish(10, false) { allSweepCount += 1 }
                if shouldFinish(20, true) { terminalSweepCount += 1 }
            }
            model.isSubscribedFromElsewhereCallback = { _ in
                await appleFailed.wait()
                return true
            }

            let error = await model.restorePurchases()

            XCTAssertNil(error)
            XCTAssertTrue(model.isSubscribed)
            XCTAssertEqual(model.appleEntitlementState, .unavailable)
            XCTAssertEqual(allSweepCount, 0)
            XCTAssertEqual(terminalSweepCount, 0)
        }

        // Case 3: External entitlement confirms access after Apple explicitly resolves .inactive.
        await withModel { model in
            let appleCompleted = EntitlementTestGate<Void>()
            var allSweepCount = 0
            var terminalSweepCount = 0
            model.entitlementClient.sync = { throw StoreKitError.userCancelled }
            model.entitlementClient.current = {
                appleCompleted.open(())
                return []
            }
            model.entitlementClient.finishUnfinished = { _, shouldFinish in
                if shouldFinish(10, false) { allSweepCount += 1 }
                if shouldFinish(20, true) { terminalSweepCount += 1 }
            }
            model.isSubscribedFromElsewhereCallback = { _ in
                await appleCompleted.wait()
                return true
            }

            let error = await model.restorePurchases()

            XCTAssertNil(error)
            XCTAssertTrue(model.isSubscribed)
            XCTAssertEqual(model.appleEntitlementState, .inactive)
            XCTAssertEqual(allSweepCount, 0)
            XCTAssertEqual(terminalSweepCount, 1)
        }
    }

    @MainActor
    func testAccountTransitionSettlingSynchronouslyDoesNotDuplicateAppleReconcile() async {
        await withModel { model in
            let session = Session.ephemeralForTesting()
            var appleReads = 0
            var externalReads = 0
            let externalDone = EntitlementTestGate<Void>()
            model.entitlementClient.current = {
                appleReads += 1
                return []
            }
            model.isSubscribedFromElsewhereCallback = { _ in
                externalReads += 1
                externalDone.open(())
                return false
            }

            model.observeExternalSubscriptionAccount(session)
            session.authenticated(authToken: "token", userID: 42)
            await externalDone.wait()
            await model.subscriptionRefreshTask?.value
            await model.externalSubscriptionTask?.value

            XCTAssertEqual(appleReads, 1)
            XCTAssertEqual(externalReads, 1)
        }
    }

    @MainActor
    func testMonitorDoesNotFinishTransactionWhenAppleUnavailableOrModelDeallocated() async {
        await withModel { model in
            let (stream, continuation) = AsyncStream.makeStream(of: SubscriptionEntitlementUpdate.self)
            defer { continuation.finish() }

            var shouldFail = true
            let failedRead = EntitlementTestGate<Void>()
            model.entitlementClient.current = {
                if shouldFail {
                    failedRead.open(())
                    throw FixtureError.offline
                }
                return [.verified(productID: Self.monthly, transactionID: 20)]
            }
            model.entitlementClient.updates = { _ in stream }
            model.startMonitoringEntitlements()

            let failedUpdateFinished = TestFlag()
            continuation.yield(.init(finish: { await failedUpdateFinished.set() }, transactionID: 10))
            await failedRead.wait()

            shouldFail = false
            let recoveredFinished = EntitlementTestGate<SubscriptionEntitlementState>()
            continuation.yield(.init(
                finish: { await recoveredFinished.open(model.entitlementState) },
                transactionID: 20
            ))
            let stateAfterRecovery = await recoveredFinished.wait()

            XCTAssertFalse(failedUpdateFinished.value)
            XCTAssertEqual(stateAfterRecovery, .active)
        }

        // Verify deallocated model never calls update.finish on subsequent updates.
        let (stream, continuation) = AsyncStream.makeStream(of: SubscriptionEntitlementUpdate.self)
        let suite = "LakeKit.MonitorDeallocTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        do {
            let ephemeral = StoreViewModel(
                products: [], studentProducts: [], highlightedProductID: Self.monthly,
                headline: "Premium", subheadline: "", productGroupHeading: "", productGroupSubtitle: nil,
                awardTitle: nil, awardImage: nil, awardTestimonial: "", awardLink: nil, benefits: [],
                termsOfService: URL(string: "https://example.com/terms")!,
                privacyPolicy: URL(string: "https://example.com/privacy")!, faq: [:],
                additionalSubscriptionProductIDs: [Self.monthly],
                subscriptionDefaults: defaults
            )
            ephemeral.entitlementClient = .init(current: { [] }, sync: {}, updates: { _ in stream })
            ephemeral.startMonitoringEntitlements()
        }

        let finishedAfterDealloc = TestFlag()
        continuation.yield(.init(finish: { await finishedAfterDealloc.set() }))
        continuation.finish()
        await Task.yield()
        XCTAssertFalse(finishedAfterDealloc.value)
    }

    @MainActor
    func testRecordVerifiedPurchaseIgnoresStaleInFlightReadAndUnverifiedOtherTransaction() async {
        await withModel { model in
            let currentTime = Date(timeIntervalSince1970: 1_000_000)
            model.now = { currentTime }
            model.verifiedPurchaseGraceInterval = 30

            let staleStarted = EntitlementTestGate<Void>()
            let releaseStale = EntitlementTestGate<[SubscriptionEntitlement]>()
            var useStaleGate = true
            var snapshot: [SubscriptionEntitlement] = []
            model.entitlementClient.current = {
                if useStaleGate {
                    useStaleGate = false
                    staleStarted.open(())
                    return await releaseStale.wait()
                }
                return snapshot
            }

            let reconcileTask = Task { @MainActor in await model.reconcileEntitlements() }
            await staleStarted.wait()
            XCTAssertTrue(model.appleRefreshPending)

            XCTAssertTrue(model.recordVerifiedPurchase(
                productID: Self.annual,
                transactionID: 10,
                expirationDate: currentTime.addingTimeInterval(3600)
            ))
            // A pre-purchase snapshot reporting revocation must not clear the newly recorded verified purchase.
            releaseStale.open([.verified(productID: Self.annual, revoked: true, transactionID: 10)])
            await reconcileTask.value
            XCTAssertEqual(model.entitlementState, .active)
            XCTAssertFalse(model.appleRefreshPending)

            // The same SKU can have more than one transaction.
            snapshot = [.unverified(productID: Self.annual, transactionID: 20)]
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .active)

            snapshot = [.unverified(productID: Self.annual, transactionID: 10)]
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .unavailable)
        }
    }

    @MainActor
    func testMonitorTerminalUpdateClearsOnlyMatchingRecentVerifiedPurchaseGrace() async {
        await withModel { model in
            var continuation: AsyncStream<SubscriptionEntitlementUpdate>.Continuation!
            let stream = AsyncStream<SubscriptionEntitlementUpdate> { continuation = $0 }
            defer { continuation.finish() }

            let currentTime = Date(timeIntervalSince1970: 2_000_000)
            model.now = { currentTime }
            model.entitlementClient.current = { [] }
            model.entitlementClient.updates = { _ in stream }
            model.startMonitoringEntitlements()

            XCTAssertTrue(model.recordVerifiedPurchase(
                productID: Self.annual,
                transactionID: 10,
                expirationDate: currentTime.addingTimeInterval(3600)
            ))
            XCTAssertTrue(model.isSubscribed)

            let otherTransactionFinished = EntitlementTestGate<SubscriptionEntitlementState>()
            continuation.yield(.init(
                finish: { await otherTransactionFinished.open(model.entitlementState) },
                transactionID: 20,
                isTerminal: true
            ))
            let stateAfterOtherTransaction = await otherTransactionFinished.wait()
            XCTAssertEqual(stateAfterOtherTransaction, .active)

            // A failing AppStore.sync() preserves recentVerifiedPurchase grace.
            model.entitlementClient.sync = { throw FixtureError.offline }
            let syncError = await model.restorePurchases()
            XCTAssertEqual(syncError, FixtureError.offline.localizedDescription)
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .active)
            XCTAssertTrue(model.isSubscribed)
            model.entitlementClient.sync = {}

            let finishedState = EntitlementTestGate<SubscriptionEntitlementState>()
            continuation.yield(.init(
                finish: { await finishedState.open(model.entitlementState) },
                transactionID: 10,
                isTerminal: true
            ))

            let state = await finishedState.wait()
            XCTAssertEqual(state, .inactive)
            XCTAssertFalse(model.isSubscribed)
        }
    }

    @MainActor
    func testPerformPurchaseCompletesWhileExternalEntitlementCheckHangs() async {
        await withModel { model in
            let externalStarted = EntitlementTestGate<Void>()
            let externalStartedFlag = TestFlag()
            let releaseExternal = EntitlementTestGate<Bool>()
            model.isSubscribedFromElsewhereCallback = { _ in
                if !externalStartedFlag.value {
                    externalStartedFlag.set()
                    externalStarted.open(())
                }
                return await releaseExternal.wait()
            }

            let firstAccepted = model.performPurchase(productID: Self.monthly) {
                // Leave purchaseState as .inProgress to confirm immediate reset before reconciliation.
                .result(.inProgress)
            }
            let firstTask = model.purchaseTask
            await externalStarted.wait()
            await firstTask?.value

            XCTAssertTrue(firstAccepted)
            XCTAssertNil(model.purchaseTask)
            XCTAssertEqual(model.purchaseState, .unknown)
            XCTAssertTrue(model.externalRefreshPending)

            let obsoleteExternalTask = model.externalSubscriptionTask
            var switched = false
            let switchAccepted = model.performPurchase(productID: Self.annual) {
                switched = true
                return .result(.cancelled)
            }
            await model.purchaseTask?.value

            XCTAssertTrue(switchAccepted)
            XCTAssertTrue(switched)
            XCTAssertNil(model.purchaseTask)
            XCTAssertEqual(model.purchaseState, .cancelled)

            releaseExternal.open(false)
            await obsoleteExternalTask?.value
            await model.externalSubscriptionTask?.value
        }
    }

    @MainActor
    func testPurchaseErrorIsRecordedAndClearedOnRetryOrActiveEntitlement() async {
        await withModel { model in
            model.recordPurchaseOutcomeError(for: .failedVerification)
            XCTAssertNotNil(model.purchaseError)

            model.recordPurchaseOutcomeError(for: .userCannotMakePayments)
            XCTAssertNotNil(model.purchaseError)

            XCTAssertTrue(model.performPurchase(productID: Self.annual) {
                throw StoreKitError.userCancelled
            })
            await model.purchaseTask?.value
            XCTAssertEqual(model.purchaseState, .cancelled)
            XCTAssertNil(model.purchaseError)

            XCTAssertTrue(model.performPurchase(productID: Self.annual) {
                throw FixtureError.offline
            })
            await model.purchaseTask?.value
            XCTAssertEqual(model.purchaseState, .failed)
            XCTAssertEqual(model.purchaseError, FixtureError.offline.localizedDescription)

            // Starting a new purchase clears the previous error.
            let accepted = model.performPurchase(productID: Self.annual) {
                XCTAssertNil(model.purchaseError)
                throw FixtureError.offline
            }
            XCTAssertTrue(accepted)
            await model.purchaseTask?.value
            XCTAssertNotNil(model.purchaseError)

            // Becoming active clears any lingering purchase error.
            model.entitlementClient.current = { [.verified(productID: Self.annual)] }
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .active)
            XCTAssertNil(model.purchaseError)
        }
    }

    @MainActor
    func testVerifiedPurchaseGraceCompletesDeliveryWithoutFailedVerificationErrorWhenCurrentEntitlementsLags() async {
        await withModel { model in
            let start = Date(timeIntervalSince1970: 1_700_000_000)
            model.now = { start }
            model.verifiedPurchaseGraceInterval = 30
            model.deliveryRetryDelaysNanoseconds = [0]
            var reads = 0
            model.entitlementClient.current = {
                reads += 1
                return []
            }
            var finishes = 0
            let admitted = model.performPurchase(productID: Self.monthly) {
                XCTAssertTrue(model.recordVerifiedPurchase(
                    productID: Self.monthly,
                    transactionID: 10,
                    expirationDate: start.addingTimeInterval(3600)
                ))
                return .verifiedSubscription(transactionID: 10) {
                    finishes += 1
                }
            }
            XCTAssertTrue(admitted)
            await model.purchaseTask?.value

            XCTAssertEqual(reads, 2)
            XCTAssertEqual(model.purchaseState, .purchased)
            XCTAssertNil(model.purchaseError)
            XCTAssertTrue(model.isSubscribed)
            XCTAssertEqual(finishes, 1)
        }
    }

    @MainActor
    func testRecordVerifiedPurchaseSurvivesTransientEmptySnapshotAndRespectsRevocationAndExpiry() async {
        await withModel { model in
            var currentTime = Date(timeIntervalSince1970: 1_000_000)
            model.now = { currentTime }
            model.verifiedPurchaseGraceInterval = 30
            model.restorePurchasesError = "Previous error"

            var snapshot: [SubscriptionEntitlement] = []
            model.entitlementClient.current = { snapshot }

            // Direct verified purchase unlocks immediately, even before StoreKit's cache catches up.
            XCTAssertTrue(model.recordVerifiedPurchase(
                productID: Self.annual,
                transactionID: 10,
                expirationDate: currentTime.addingTimeInterval(3600)
            ))
            XCTAssertTrue(model.isSubscribed)
            XCTAssertFalse(AdsViewModel.shared.showAds)
            XCTAssertNil(model.restorePurchasesError)

            // Transient empty currentEntitlements snapshot within the grace window keeps access active.
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .active)

            snapshot = [.verified(productID: Self.annual, revoked: true, transactionID: 20)]
            await model.reconcileEntitlements()
            XCTAssertTrue(model.isSubscribed, "Revocation of a different transaction for the same SKU preserves grace")

            snapshot = [.verified(productID: Self.annual, revoked: true, transactionID: 10)]
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .inactive)
            XCTAssertFalse(model.isSubscribed)

            // After the grace window expires, an empty snapshot returns to inactive.
            snapshot = []
            XCTAssertTrue(model.recordVerifiedPurchase(
                productID: Self.annual,
                transactionID: 10,
                expirationDate: currentTime.addingTimeInterval(3600)
            ))
            XCTAssertEqual(model.entitlementState, .active)
            currentTime = currentTime.addingTimeInterval(31)
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .inactive)

            // An unknown or already-expired purchase never grants access.
            XCTAssertFalse(model.recordVerifiedPurchase(productID: "com.example.unknown", transactionID: 99))
            XCTAssertFalse(model.recordVerifiedPurchase(
                productID: Self.annual,
                transactionID: 10,
                expirationDate: currentTime.addingTimeInterval(-1)
            ))
            XCTAssertEqual(model.entitlementState, .inactive)
        }
    }

    @MainActor
    func testRestoreRetriesWhenCurrentEntitlementsLagsAfterSync() async {
        await withModel { model in
            model.restoreRetryDelaysNanoseconds = [0, 0]
            var appleReads = 0
            var externalReads = 0
            model.isSubscribedFromElsewhereCallback = { _ in
                externalReads += 1
                return false
            }
            model.entitlementClient.current = {
                appleReads += 1
                return appleReads >= 3 ? [.verified(productID: Self.annual)] : []
            }

            let error = await model.restorePurchases()

            XCTAssertNil(error)
            XCTAssertNil(model.restorePurchasesError)
            XCTAssertTrue(model.isSubscribed)
            XCTAssertEqual(appleReads, 3)
            XCTAssertEqual(externalReads, 1, "Post-sync Apple retries must not re-query the external backend")
            XCTAssertFalse(model.isRestoringPurchases)
        }
    }

    @MainActor
    func testMonitorRevocationAndRestoreClearRecentVerifiedPurchaseGrace() async {
        await withModel { model in
            let currentTime = Date(timeIntervalSince1970: 1_000_000)
            model.now = { currentTime }
            model.verifiedPurchaseGraceInterval = 30
            model.entitlementClient.current = { [] }

            var continuation: AsyncStream<SubscriptionEntitlementUpdate>.Continuation!
            let stream = AsyncStream<SubscriptionEntitlementUpdate> { continuation = $0 }
            defer { continuation.finish() }
            model.entitlementClient.updates = { _ in stream }
            model.startMonitoringEntitlements()

            XCTAssertTrue(model.recordVerifiedPurchase(
                productID: Self.annual,
                transactionID: 10,
                expirationDate: currentTime.addingTimeInterval(3600)
            ))
            XCTAssertEqual(model.entitlementState, .active)

            // Terminal evidence for the purchase clears grace even when currentEntitlements is empty.
            let revokedFinished = EntitlementTestGate<SubscriptionEntitlementState>()
            continuation.yield(.init(
                finish: { await revokedFinished.open(model.entitlementState) },
                transactionID: 10,
                isTerminal: true
            ))
            let stateAfterRevocation = await revokedFinished.wait()
            XCTAssertEqual(stateAfterRevocation, .inactive)
            XCTAssertFalse(model.isSubscribed)

            // A failing AppStore.sync() preserves recentVerifiedPurchase grace.
            XCTAssertTrue(model.recordVerifiedPurchase(
                productID: Self.annual,
                transactionID: 10,
                expirationDate: currentTime.addingTimeInterval(3600)
            ))
            model.entitlementClient.sync = { throw FixtureError.offline }
            let syncError = await model.restorePurchases()
            XCTAssertEqual(syncError, FixtureError.offline.localizedDescription)
            await model.reconcileEntitlements()
            XCTAssertEqual(model.entitlementState, .active)

            // A succeeding AppStore.sync() clears recentVerifiedPurchase so empty currentEntitlements is authoritative.
            model.entitlementClient.sync = {}
            let restoreError = await model.restorePurchases()
            XCTAssertNotNil(restoreError)
            XCTAssertEqual(model.entitlementState, .inactive)
        }
    }

    @MainActor
    func testRestoreSweepsUnfinishedTransactionsAfterReconciliation() async {
        await withModel { model in
            var sweptProductIDs: Set<String> = []
            model.entitlementClient.current = { [.verified(productID: Self.monthly)] }
            model.entitlementClient.finishUnfinished = { ids, _ in sweptProductIDs = ids }

            let error = await model.restorePurchases()

            XCTAssertNil(error)
            XCTAssertTrue(model.isSubscribed)
            XCTAssertEqual(sweptProductIDs, [Self.monthly, Self.annual])
        }
    }

    @MainActor
    func testReviewCannotPurchaseDuringOwnershipChangesOrAppleFailure() async {
        await withModel { model in
            XCTAssertFalse(model.subscriptionPurchaseAllowed)
            await model.reconcileEntitlements()
            XCTAssertTrue(model.subscriptionPurchaseAllowed)

            // A confirmation already holds the purchase lock when the final
            // storefront read suspends. It must still observe entitlement changes.
            model.purchaseState = .inProgress
            XCTAssertTrue(model.subscriptionPurchaseAllowed)
            let started = EntitlementTestGate<Void>()
            let release = EntitlementTestGate<Void>()
            model.entitlementClient.current = {
                started.open(())
                await release.wait()
                throw FixtureError.offline
            }
            let refresh = Task { @MainActor in await model.reconcileEntitlements() }
            await started.wait()
            XCTAssertFalse(model.subscriptionPurchaseAllowed)
            release.open(())
            await refresh.value
            XCTAssertFalse(model.subscriptionPurchaseAllowed)

            model.entitlementClient.current = { [] }
            model.isSubscribedFromElsewhereCallback = { _ in throw FixtureError.offline }
            await model.reconcileEntitlements()
            XCTAssertTrue(model.subscriptionPurchaseAllowed)
            model.invalidateExternalSubscription()
            XCTAssertFalse(model.subscriptionPurchaseAllowed)
            model.resumeExternalSubscription()
            model.isSubscribedFromElsewhereCallback = { _ in true }
            await model.reconcileEntitlements()
            XCTAssertFalse(model.subscriptionPurchaseAllowed)
        }
    }

    @MainActor
    func testCheckoutRevalidatesAppleOwnershipAndDiscardsASupersededRead() async {
        await withModel { model in
            var externalReads = 0
            model.isSubscribedFromElsewhereCallback = { _ in
                externalReads += 1
                return false
            }
            model.entitlementClient.sync = { XCTFail("Checkout should not request an App Store sync") }
            await model.reconcileEntitlements()
            XCTAssertTrue(model.subscriptionPurchaseAllowed)
            XCTAssertEqual(externalReads, 1)

            let started = EntitlementTestGate<Void>()
            let release = EntitlementTestGate<Void>()
            var appleReads = 0
            model.entitlementClient.current = {
                appleReads += 1
                if appleReads == 1 {
                    started.open(())
                    await release.wait()
                    return []
                }
                return [.verified(productID: Self.monthly)]
            }
            let validation = Task { @MainActor in await model.revalidateAppleOwnershipForPurchase() }
            await started.wait()
            let obsoleteRead = model.subscriptionRefreshTask
            XCTAssertFalse(model.subscriptionPurchaseAllowed)

            let freshResult = await model.revalidateAppleOwnershipForPurchase()
            release.open(())
            await obsoleteRead?.value
            let obsoleteResult = await validation.value

            XCTAssertFalse(freshResult)
            XCTAssertFalse(obsoleteResult)
            XCTAssertEqual(model.effectiveAppleEntitlementState, .active)
            XCTAssertEqual(appleReads, 2)
            XCTAssertEqual(externalReads, 1)
        }
    }

    func testSubscriptionRefreshUsesOnlyRecognizedLiveEvidenceAndDoesNotEndGrace() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let paidThrough = now.addingTimeInterval(30)
        let events: [SubscriptionEntitlement] = [
            .unverified(productID: Self.monthly),
            .verified(productID: "other", expirationDate: now),
            .verified(productID: Self.monthly, revoked: true, expirationDate: now),
            .verified(productID: Self.monthly, upgraded: true, expirationDate: now),
            .verified(productID: Self.monthly, expirationDate: now.addingTimeInterval(90)),
            .verified(productID: Self.monthly, expirationDate: paidThrough)
        ]
        XCTAssertEqual(
            SubscriptionEntitlement.nextRefresh(in: events, recognizing: [Self.monthly], after: now),
            paidThrough.addingTimeInterval(2)
        )
        let grace = [SubscriptionEntitlement.verified(productID: Self.monthly, expirationDate: paidThrough)]
        XCTAssertNil(
            SubscriptionEntitlement.nextRefresh(
                in: grace,
                recognizing: [Self.monthly],
                after: paidThrough.addingTimeInterval(2)
            )
        )
        XCTAssertEqual(SubscriptionEntitlement.state(for: grace, recognizing: [Self.monthly]), .active)
    }

    @MainActor
    func testDeliveryAfterThreeEmptySnapshotsRequiresVerifiedTransactionBeforeFinish() async {
        await withModel { model in
            let (stream, continuation) = AsyncStream.makeStream(of: SubscriptionEntitlementUpdate.self)
            defer { continuation.finish() }
            let processed = EntitlementTestGate<Void>()
            var finishedWhileActive = false
            var reads = 0
            // Exercise every scheduled attempt without sleeping for real StoreKit latency.
            model.deliveryRetryDelaysNanoseconds = StoreViewModel.deliveryRetrySchedule.map { _ in 0 }
            model.entitlementClient.current = {
                reads += 1
                XCTAssertFalse(model.isSubscribed)
                if reads <= 3 { return [] }
                return [.verified(productID: Self.monthly, transactionID: 10)]
            }
            model.entitlementClient.updates = { _ in stream }
            model.entitlementClient.finishUnfinished = { _, _ in processed.open(()) }
            model.startMonitoringEntitlements()
            continuation.yield(.init(finish: {
                await MainActor.run { finishedWhileActive = model.entitlementState == .active }
            }, transactionID: 10))
            // The sweep runs after delivery even when the retries are exhausted.
            await processed.wait()
            XCTAssertTrue(finishedWhileActive)
            XCTAssertEqual(reads, 4)
        }
    }

    @MainActor
    func testPublishedChangesCannotAdmitASecondPurchase() async {
        await withModel { model in
            var sawErrorClear = false
            var sawStart = false
            var sawCancellation = false
            model.purchaseError = "Previous error"
            let errorObserver = model.$purchaseError.dropFirst().sink { error in
                guard error == nil, !sawErrorClear else { return }
                sawErrorClear = true
                XCTAssertFalse(model.performPurchase {
                    XCTFail("Reentered while clearing the error")
                    return .result(.cancelled)
                })
            }
            let stateObserver = model.$purchaseState.dropFirst().sink { state in
                switch state {
                case .inProgress where !sawStart: sawStart = true
                case .cancelled where !sawCancellation: sawCancellation = true
                default: return
                }
                XCTAssertFalse(model.performPurchase {
                    XCTFail("Reentered from a state observer")
                    return .result(.cancelled)
                })
            }
            defer { errorObserver.cancel(); stateObserver.cancel() }
            XCTAssertTrue(model.performPurchase { .result(.cancelled) })
            await model.purchaseTask?.value
            XCTAssertTrue(sawErrorClear)
            XCTAssertTrue(sawStart)
            XCTAssertTrue(sawCancellation)
            XCTAssertNil(model.purchaseTask)
        }
    }

    @MainActor
    func testAdmittedPurchaseRunsAfterPresentingOwnerIsReleased() async {
        let name = "LakeKit.SubscriptionEntitlementTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let ads = AdsViewModel.shared
        let savedShowAds = ads.showAds
        let savedInitialized = ads.isInitialized
        defer {
            ads.showAds = savedShowAds
            ads.isInitialized = savedInitialized
        }
        var model: StoreViewModel? = makeModel(defaults: defaults)
        weak var owner = model
        var started = false
        let accepted = model?.performPurchase {
            started = true
            return .result(.cancelled)
        }
        let task = model?.purchaseTask
        model = nil
        XCTAssertEqual(accepted, true)
        XCTAssertNotNil(owner)
        await task?.value
        XCTAssertTrue(started)
    }

}

private enum FixtureError: LocalizedError {
    case offline
    var errorDescription: String? { "Fixture StoreKit connection failed." }
}

/// One-shot rendezvous: event order is controlled by continuations, never scheduler delays.
@MainActor
private final class TestFlag {
    var value = false

    func set() {
        value = true
    }
}

@MainActor
private final class EntitlementTestGate<Value: Sendable> {
    private var value: Value?
    private var continuations: [CheckedContinuation<Value, Never>] = []

    func wait() async -> Value {
        if let value { return value }
        return await withCheckedContinuation { continuations.append($0) }
    }

    func open(_ value: Value) {
        precondition(self.value == nil, "A test gate can only be opened once")
        self.value = value
        for continuation in continuations { continuation.resume(returning: value) }
        continuations = []
    }

    @MainActor
    func testPurchaseStateObserversCannotReenterDuringAdmissionOrCompletion() async {
        await withModel { model in
            var observedProgress = false
            var observedCancellation = false
            let observer = model.$purchaseState.dropFirst().sink { state in
                switch state {
                case .inProgress where !observedProgress: observedProgress = true
                case .cancelled where !observedCancellation: observedCancellation = true
                default: return
                }
                let accepted = model.performPurchase {
                    XCTFail("Observer admitted a second purchase")
                    return .result(.cancelled)
                }
                XCTAssertFalse(accepted)
            }
            defer { observer.cancel() }
            let accepted = model.performPurchase {
                model.purchaseState = .unknown
                let second = model.performPurchase {
                    XCTFail("Changing presentation state must not release the purchase")
                    return .result(.cancelled)
                }
                XCTAssertFalse(second)
                return .result(.cancelled)
            }
            XCTAssertTrue(accepted)
            await model.purchaseTask?.value
            XCTAssertTrue(observedProgress)
            XCTAssertTrue(observedCancellation)
            XCTAssertNil(model.purchaseTask)
        }
    }

    @MainActor
    func testSubscriptionStartedCallbackCannotAdmitAnotherPurchase() async {
        let name = "LakeKit.SubscriptionEntitlementTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let ads = AdsViewModel.shared
        let showAds = ads.showAds
        let initialized = ads.isInitialized
        defer {
            ads.showAds = showAds
            ads.isInitialized = initialized
        }
        weak var presentingModel: StoreViewModel?
        var nestedAdmission: Bool?
        let model = makeModel(defaults: defaults) {
            nestedAdmission = presentingModel?.performPurchase {
                XCTFail("Reporting admitted a second purchase")
                return .result(.cancelled)
            }
            return nil
        }
        presentingModel = model
        XCTAssertTrue(model.performPurchase(reportSubscriptionStarted: true) { .result(.cancelled) })
        XCTAssertEqual(nestedAdmission, false)
        await model.purchaseTask?.value
        XCTAssertNil(model.purchaseTask)
    }

    @MainActor
    private func makeModel(
        defaults isolatedDefaults: UserDefaults,
        onStart: (@MainActor () -> StoreViewModel.SubscriptionPurchaseCompletion?)? = nil
    ) -> StoreViewModel {
        let model = StoreViewModel(
            products: [], studentProducts: [], highlightedProductID: Self.monthly,
            headline: "Premium", subheadline: "", productGroupHeading: "", productGroupSubtitle: nil,
            awardTitle: nil, awardImage: nil, awardTestimonial: "", awardLink: nil, benefits: [],
            termsOfService: URL(string: "https://example.com/terms")!,
            privacyPolicy: URL(string: "https://example.com/privacy")!, faq: [:],
            additionalSubscriptionProductIDs: [Self.monthly, Self.annual],
            subscriptionDefaults: isolatedDefaults,
            onSubscriptionPurchaseStarted: onStart
        )
        model.entitlementClient = .init(current: { [] }, sync: {}, updates: { _ in
            AsyncStream { $0.finish() }
        })
        model.deliveryRetryDelaysNanoseconds = []
        model.restoreRetryDelaysNanoseconds = []
        model.coldLaunchRetryDelaysNanoseconds = []
        return model
    }

    @MainActor
    private func withModel(defaults: UserDefaults? = nil, _ body: @MainActor (StoreViewModel) async -> Void) async {
        let suiteName = "LakeKit.SubscriptionEntitlementTests." + UUID().uuidString
        let isolatedDefaults = defaults ?? UserDefaults(suiteName: suiteName)!
        defer { if defaults == nil { isolatedDefaults.removePersistentDomain(forName: suiteName) } }
        let ads = AdsViewModel.shared
        let savedShowAds = ads.showAds
        let savedInitialized = ads.isInitialized
        defer {
            ads.showAds = savedShowAds
            ads.isInitialized = savedInitialized
        }
        let model = makeModel(defaults: isolatedDefaults)
        await body(model)
        // Fence any independent callback before restoring the process-wide ad fixture.
        model.invalidateExternalSubscription()
        model.entitlementClient.current = { [] }
        model.entitlementClient.finishUnfinished = nil
        await model.reconcileEntitlements()
    }

}
