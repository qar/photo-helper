import Foundation
import Observation

struct PurchaseProduct: Identifiable, Equatable {
    let id: String
    let displayName: String
    let displayPrice: String
}

enum PurchaseOutcome {
    case purchased(AccessTransaction)
    case cancelled
    case pending
}

@MainActor
protocol PurchaseClient: AnyObject {
    func loadProducts() async throws -> [PurchaseProduct]
    func loadTransactions() async throws -> [AccessTransaction]
    func purchase(_ productID: String) async throws -> PurchaseOutcome
    func sync() async throws
    func transactionUpdates() -> AsyncStream<Void>
}

@MainActor
@Observable
final class AccessStore {
    #if DEBUG && PHOTOHELPER_DEVICE_TESTING
    private(set) var status: AccessStatus = .deviceTesting
    #else
    private(set) var status: AccessStatus = .unknown
    #endif
    private(set) var products: [PurchaseProduct] = []
    private(set) var isLoadingProducts = false
    private(set) var isBusy = false
    private(set) var errorMessage: String?
    private(set) var notice: String?
    var presentationRequested = false
    var hasMissingProducts: Bool {
        !products.contains { $0.id == AccessPolicy.fullProductID }
            || (status == .unactivated && !products.contains { $0.id == AccessPolicy.trialProductID })
    }
    @ObservationIgnored var onStatusChange: ((AccessStatus) -> Void)?

    @ObservationIgnored private let client: PurchaseClient
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var transactions: [AccessTransaction]?
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var updatesTask: Task<Void, Never>?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledExpiry: Date?
    @ObservationIgnored private var scheduledUptime: TimeInterval?
    @ObservationIgnored private var lastEffectiveDate: Date?
    @ObservationIgnored private var lastUptime = ProcessInfo.processInfo.systemUptime
    @ObservationIgnored private var lastSavedDate: Date?

    private static let clockKey = "photohelper.trial.lastObservedDate"

    init(client: PurchaseClient, now: @escaping () -> Date = Date.init,
         defaults: UserDefaults? = .standard) {
        self.client = client
        self.now = now
        self.defaults = defaults
        lastEffectiveDate = defaults?.object(forKey: Self.clockKey) as? Date
        lastSavedDate = lastEffectiveDate
    }

    deinit {
        updatesTask?.cancel()
        expiryTask?.cancel()
    }

    func start() async {
        guard status != .deviceTesting else { return }
        if updatesTask == nil {
            let updates = client.transactionUpdates()
            updatesTask = Task { [weak self] in
                for await _ in updates {
                    guard !Task.isCancelled else { break }
                    await self?.refresh()
                }
            }
        }
        async let productLoad: Void = loadProducts()
        await refresh()
        await productLoad
    }

    func loadProducts() async {
        guard !isLoadingProducts else { return }
        isLoadingProducts = true
        defer { isLoadingProducts = false }
        do {
            products = try await client.loadProducts()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refresh() async {
        guard status != .deviceTesting else { return }
        refreshGeneration += 1
        let generation = refreshGeneration
        do {
            let snapshot = try await client.loadTransactions()
            guard generation == refreshGeneration else { return }
            transactions = snapshot
            errorMessage = nil
            refreshTime()
        } catch {
            guard generation == refreshGeneration else { return }
            errorMessage = error.localizedDescription
            // A failed lookup is not evidence that an earlier verified purchase was revoked.
            refreshTime()
        }
    }

    func purchase(_ productID: String) async {
        guard !isBusy, productID == AccessPolicy.trialProductID || productID == AccessPolicy.fullProductID else { return }
        refreshTime()
        if status == .unlocked { return }
        if productID == AccessPolicy.trialProductID, status != .unactivated { return }
        isBusy = true
        errorMessage = nil
        notice = nil
        defer { isBusy = false }
        do {
            switch try await client.purchase(productID) {
            case let .purchased(transaction):
                guard transaction.productID == productID else {
                    errorMessage = "无法验证购买记录，请尝试恢复购买。"
                    return
                }
                refreshGeneration += 1
                var snapshot = transactions ?? []
                if !snapshot.contains(transaction) { snapshot.append(transaction) }
                transactions = snapshot
                refreshTime()
            case .cancelled:
                break
            case .pending:
                notice = "购买正在等待批准，批准后会自动解锁。"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func restorePurchases() async {
        guard !isBusy else { return }
        isBusy = true
        errorMessage = nil
        notice = nil
        defer { isBusy = false }
        do {
            try await client.sync()
            await refresh()
            if errorMessage == nil {
                notice = status == .unactivated ? "此 Apple 账户没有可恢复的购买。" : "已恢复购买。"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshTime() {
        guard status != .deviceTesting else { return }
        let date = effectiveNow()
        let updated = transactions.map { AccessPolicy.status(for: $0, at: date) } ?? .unknown
        if status != updated {
            status = updated
            if updated.allowsOrganizing { presentationRequested = false }
            onStatusChange?(updated)
        }
        scheduleExpiry(at: date)
    }

    @discardableResult
    func requireAccess(presentPurchase: Bool = true) -> Bool {
        refreshTime()
        if status.allowsOrganizing { return true }
        if presentPurchase { presentationRequested = true }
        return false
    }

    private func effectiveNow() -> Date {
        let uptime = ProcessInfo.processInfo.systemUptime
        var date = now()
        if let lastEffectiveDate {
            let elapsed = max(0, uptime - lastUptime)
            date = max(date, lastEffectiveDate.addingTimeInterval(elapsed))
        }
        // A verified purchase also supplies a lower bound when the device clock is behind.
        if let purchased = transactions?.map(\.originalPurchaseDate).max() { date = max(date, purchased) }
        lastEffectiveDate = date
        lastUptime = uptime
        if lastSavedDate == nil || date.timeIntervalSince(lastSavedDate!) >= 60 {
            defaults?.set(date, forKey: Self.clockKey)
            lastSavedDate = date
        }
        return date
    }

    private func scheduleExpiry(at date: Date) {
        guard case let .trial(end) = status else {
            expiryTask?.cancel()
            expiryTask = nil
            scheduledExpiry = nil
            scheduledUptime = nil
            return
        }
        let delay = max(0.01, end.timeIntervalSince(date))
        let wakeUptime = ProcessInfo.processInfo.systemUptime + delay
        if end == scheduledExpiry, let scheduledUptime, abs(scheduledUptime - wakeUptime) < 1 { return }
        expiryTask?.cancel()
        scheduledExpiry = end
        scheduledUptime = wakeUptime
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.scheduledExpiry = nil
            self?.refreshTime()
        }
    }
}
