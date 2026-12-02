import StoreKit

@MainActor
final class StoreKitClient: PurchaseClient {
    private var products: [String: Product] = [:]
    private static let ids = [AccessPolicy.trialProductID, AccessPolicy.fullProductID]

    func loadProducts() async throws -> [PurchaseProduct] {
        let loaded = try await Product.products(for: Self.ids)
        products = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, $0) })
        return loaded.map { PurchaseProduct(id: $0.id, displayName: $0.displayName, displayPrice: $0.displayPrice) }
    }

    func loadTransactions() async throws -> [AccessTransaction] {
        var transactions: [AccessTransaction] = []
        for await result in Transaction.all {
            let transaction = try verified(result)
            guard Self.ids.contains(transaction.productID) else { continue }
            transactions.append(Self.accessTransaction(transaction))
        }
        return transactions
    }

    func purchase(_ productID: String) async throws -> PurchaseOutcome {
        guard Self.ids.contains(productID) else { throw PurchaseError.unavailable }
        if products[productID] == nil { _ = try await loadProducts() }
        guard let product = products[productID] else { throw PurchaseError.unavailable }
        switch try await product.purchase() {
        case let .success(result):
            let transaction = try verified(result)
            await transaction.finish()
            return .purchased(Self.accessTransaction(transaction))
        case .userCancelled: return .cancelled
        case .pending: return .pending
        @unknown default: throw PurchaseError.unverified
        }
    }

    func sync() async throws { try await AppStore.sync() }

    func transactionUpdates() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let task = Task {
                for await result in Transaction.updates {
                    guard !Task.isCancelled else { break }
                    if case let .verified(transaction) = result, Self.ids.contains(transaction.productID) {
                        await transaction.finish()
                    }
                    continuation.yield(())
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func verified<T>(_ result: VerificationResult<T>) throws -> T {
        guard case let .verified(value) = result else { throw PurchaseError.unverified }
        return value
    }

    private static func accessTransaction(_ transaction: Transaction) -> AccessTransaction {
        AccessTransaction(productID: transaction.productID, originalPurchaseDate: transaction.originalPurchaseDate,
                          revocationDate: transaction.revocationDate, isFamilyShared: transaction.ownershipType == .familyShared)
    }

    private enum PurchaseError: LocalizedError {
        case unavailable, unverified

        var errorDescription: String? {
            switch self {
            case .unavailable: return "暂时无法购买，请检查网络后重试。"
            case .unverified: return "无法验证购买记录，请尝试恢复购买。"
            }
        }
    }
}
