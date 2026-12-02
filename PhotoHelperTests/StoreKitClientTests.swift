import XCTest
import StoreKitTest
@testable import PhotoHelper

@MainActor
final class StoreKitClientTests: XCTestCase {
    private func session() throws -> SKTestSession {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "PhotoHelper", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
        return session
    }

    func testLoadsBothProductsWithStorePrices() async throws {
        let session = try session()
        defer { session.clearTransactions() }
        let products = try await StoreKitClient().loadProducts()
        XCTAssertEqual(Set(products.map(\.id)), [AccessPolicy.trialProductID, AccessPolicy.fullProductID])
        XCTAssertEqual(products.first { $0.id == AccessPolicy.fullProductID }?.displayPrice, "$4.99")
    }

    func testTrialPurchaseAndNewClientKeepOriginalStart() async throws {
        let session = try session()
        defer { session.clearTransactions() }
        let client = StoreKitClient()
        guard case let .purchased(trial) = try await client.purchase(AccessPolicy.trialProductID) else {
            return XCTFail("Expected a verified trial transaction")
        }
        let restored = try await StoreKitClient().loadTransactions()
        XCTAssertEqual(restored, [trial])
        XCTAssertEqual(AccessPolicy.status(for: restored, at: trial.originalPurchaseDate.addingTimeInterval(7 * 86400)), .expired)
    }

    func testRefundRemovesPermanentAccessAndKeepsTrial() async throws {
        let session = try session()
        defer { session.clearTransactions() }
        let client = StoreKitClient()
        _ = try await client.purchase(AccessPolicy.trialProductID)
        guard case .purchased = try await client.purchase(AccessPolicy.fullProductID) else {
            return XCTFail("Expected a verified full purchase")
        }
        let before = try await client.loadTransactions()
        XCTAssertEqual(AccessPolicy.status(for: before, at: Date()), .unlocked)
        let purchase = try XCTUnwrap(session.allTransactions().first { $0.productIdentifier == AccessPolicy.fullProductID })
        try session.refundTransaction(identifier: purchase.identifier)
        var after = try await client.loadTransactions()
        // The test server posts refunds asynchronously to StoreKit's local transaction cache.
        for _ in 0..<100 where !after.contains(where: { $0.productID == AccessPolicy.fullProductID && $0.revocationDate != nil }) {
            try await Task.sleep(for: .milliseconds(20))
            after = try await client.loadTransactions()
        }
        guard case .trial = AccessPolicy.status(for: after, at: Date()) else {
            return XCTFail("Refund should fall back to the existing trial: \(after)")
        }
    }
}
