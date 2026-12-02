import SwiftUI

struct AccessView: View {
    @Bindable var access: AccessStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("使用权限", value: status)
                    if case let .trial(end) = access.status {
                        LabeledContent("到期时间", value: end.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                if access.status != .unlocked && access.status != .deviceTesting {
                    Section {
                        if access.status == .unactivated {
                            Button("开始 7 天免费试用") { Task { await access.purchase(AccessPolicy.trialProductID) } }
                                .disabled(!available(AccessPolicy.trialProductID) || access.isBusy)
                        }
                        Button(lifetimeTitle) { Task { await access.purchase(AccessPolicy.fullProductID) } }
                            .disabled(!available(AccessPolicy.fullProductID) || access.isBusy)
                    } footer: {
                        Text("试用连续 7 天，到期不会扣费。到期后需买断才能继续分析和归档。已经加入系统相册的项目仍可在「照片」中查看。")
                    }
                }
                if access.status != .deviceTesting {
                    Section {
                        Button("恢复购买") { Task { await access.restorePurchases() } }.disabled(access.isBusy)
                        if access.hasMissingProducts && access.status != .unlocked {
                            Button("重新载入商店") { Task { await access.start() } }.disabled(access.isLoadingProducts)
                        }
                        if access.isLoadingProducts || access.isBusy { ProgressView() }
                        if let text = access.errorMessage ?? access.notice { Text(text).font(.footnote) }
                    }
                }
            }
            .navigationTitle("试用与买断")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }

    private func available(_ id: String) -> Bool { access.products.contains { $0.id == id } }

    private var lifetimeTitle: String {
        if let product = access.products.first(where: { $0.id == AccessPolicy.fullProductID }) {
            return "一次买断 · \(product.displayPrice)"
        }
        return access.isLoadingProducts ? "正在载入买断价格…" : "买断商品暂不可用"
    }

    private var status: String {
        switch access.status {
        case .unknown: return "正在核对"
        case .unactivated: return "尚未开始试用"
        case .trial: return "试用中"
        case .unlocked: return "已买断"
        case .deviceTesting: return "设备测试版 · 已开放"
        case .expired: return "试用已结束"
        }
    }
}
