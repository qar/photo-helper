import Photos
import SwiftUI

@MainActor @Observable
final class DuplicateReviewModel {
    private(set) var scope = DuplicateScope.all
    private(set) var progress = DuplicateProgress()
    private(set) var result: DuplicateResult?
    private(set) var deletionPreview: DuplicateDeletionPlan?
    private(set) var deleting = false
    private(set) var running = false
    private(set) var stopping = false
    private(set) var problem: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    private var generation = 0

    init(result: DuplicateResult? = nil) { self.result = result }

    func previewDeletion(groupID: String, selected: Set<String>) {
        guard !running, !deleting else { return }
        deletionPreview = result.flatMap { DuplicateDeletionPlan(result: $0, groupID: groupID, selected: selected) }
    }

    func cancelDeletion() { deletionPreview = nil }

    func confirmDeletion(id: UUID, accessAllowed: Bool, writer: DuplicateDeleting) async throws -> Set<String> {
        guard !deleting, let plan = deletionPreview, plan.id == id else { return [] }
        cancelDeletion()
        guard accessAllowed else { throw LibraryProblem.unavailable }
        deleting = true
        defer { deleting = false }
        do {
            try await writer.delete(plan)
        } catch let error as NSError where
            (error.domain == PHPhotosErrorDomain && error.code == PHPhotosError.Code.userCancelled.rawValue) ||
            (error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError) {
            return []
        }
        let ids = Set(plan.photos.map(\.id))
        result = result?.removing(ids)
        return ids
    }

    func setScope(_ next: DuplicateScope) {
        guard next != scope else { return }
        clear()
        scope = next
    }

    func start(engine: LibraryEngine, cloud: Bool) {
        guard task == nil, !deleting else { return }
        cancelDeletion()
        running = true
        stopping = false
        problem = nil
        progress = DuplicateProgress()
        let current = generation
        let selectedScope = scope
        task = Task {
            do {
                let found = try await engine.detectDuplicates(scope: selectedScope, cloud: cloud) { [weak self] update in
                    await self?.receive(update, generation: current)
                }
                guard generation == current else { return }
                result = found
            } catch {
                guard generation == current else { return }
                problem = error.localizedDescription
            }
            running = false
            stopping = false
            task = nil
        }
    }

    private func receive(_ update: DuplicateProgress, generation: Int) {
        if self.generation == generation { progress = update }
    }

    func pause() {
        guard running else { return }
        stopping = true
        task?.cancel()
    }

    func clear() {
        cancelDeletion()
        generation += 1
        task?.cancel()
        task = nil
        result = nil
        progress = DuplicateProgress()
        running = false
        stopping = false
        problem = nil
    }
}

struct DuplicateReview: View {
    @Bindable var organizer: Organizer
    let access: AccessStore
    private var review: DuplicateReviewModel { organizer.duplicates }

    var body: some View {
        List {
            Section {
                Picker("检测范围", selection: Binding(get: { review.scope }, set: { review.setScope($0) })) {
                    Text("个人图库和共享相册").tag(DuplicateScope.all)
                    Text("仅个人图库").tag(DuplicateScope.personal)
                    Text("所有共享相册").tag(DuplicateScope.sharedAlbums)
                    if !organizer.sharedAlbums.isEmpty {
                        Section("单个共享相册") {
                            ForEach(organizer.sharedAlbums) { album in
                                Text(album.title).tag(DuplicateScope.album(album.id))
                            }
                        }
                    }
                }.disabled(review.running || review.deleting)
                Button {
                    if review.running { review.pause() }
                    else if access.requireAccess() { review.start(engine: organizer.engine, cloud: organizer.allowCloud) }
                } label: {
                    Label(actionTitle, systemImage: review.running ? "pause.circle" : "magnifyingglass")
                }
                .disabled(review.stopping || review.deleting)
                Toggle("允许从 iCloud 获取缩略图", isOn: $organizer.allowCloud).disabled(review.running)
                if review.running {
                    let p = review.progress
                    VStack(alignment: .leading, spacing: 6) {
                        if let groups = p.groupsToCheck {
                            ProgressView(value: Double(p.groupsChecked), total: Double(max(1, groups)))
                            Text("核对本机文件 · \(p.groupsChecked) / \(groups) 组")
                        } else if p.total > 0 {
                            ProgressView(value: Double(p.examined), total: Double(p.total))
                            Text("已检测 \(p.examined) / \(p.total) 张")
                        } else { ProgressView("正在读取图库…") }
                    }.font(.footnote).foregroundStyle(.secondary)
                }
                if let problem = review.problem { Text(problem).foregroundStyle(.secondary) }
            } footer: {
                if !review.running, let result = review.result {
                    Text("\(result.paused ? "已暂停" : "检测完成") · 已检查 \(result.progress.examined) / \(result.progress.total) 张")
                    if result.progress.unavailable > 0 { Text("\(result.progress.unavailable) 张缩略图暂不可读。") }
                }
            }
            if let result = review.result, !review.running {
                if result.groups.isEmpty {
                    ContentUnavailableView(result.paused ? "已检查的照片中暂无候选" : "未发现重复或近似照片",
                                           systemImage: "photo.on.rectangle.angled")
                } else {
                    section("文件内容相同", groups: result.groups.filter(\.exact))
                    section("画面近似", groups: result.groups.filter { !$0.exact })
                }
            }
        }
        .navigationTitle("重复与相似照片").navigationBarTitleDisplayMode(.inline)
    }

    private var actionTitle: String {
        if review.stopping { return "正在暂停…" }
        if review.running { return "暂停检测" }
        guard let result = review.result else { return "开始检测" }
        return result.paused ? "继续检测" : "重新检测"
    }

    @ViewBuilder private func section(_ title: String, groups: [DuplicateGroup]) -> some View {
        if !groups.isEmpty {
            Section("\(title) · \(groups.count) 组") {
                ForEach(groups) { group in
                    NavigationLink {
                        DuplicateGroupView(groupID: group.id, organizer: organizer, access: access)
                    } label: {
                        HStack(spacing: 10) {
                            HStack(spacing: 2) {
                                PhotoTile(id: group.keeper.id, cloud: organizer.allowCloud)
                                PhotoTile(id: group.others.first?.id, cloud: organizer.allowCloud)
                            }.frame(width: 90, height: 44).clipShape(RoundedRectangle(cornerRadius: 5))
                            VStack(alignment: .leading) {
                                Text("\(group.others.count + 1) 张照片").font(.headline)
                                if let date = group.keeper.date { Text(date, style: .date).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct DuplicateGroupView: View {
    let groupID: String
    let organizer: Organizer
    let access: AccessStore
    @Environment(\.dismiss) private var dismiss
    @State private var inspecting: DuplicatePhoto?
    @State private var selected: Set<String> = []
    @State private var errorMessage: String?

    private var review: DuplicateReviewModel { organizer.duplicates }
    private var group: DuplicateGroup? { review.result?.groups.first { $0.id == groupID } }

    var body: some View {
        Group {
            if let group, let result = review.result {
                let eligible = Set(group.others.filter(result.canSelectForDeletion).map(\.id))
                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 16) {
                        ForEach([group.keeper] + group.others) { photo in
                            VStack(alignment: .leading, spacing: 4) {
                                Button { inspecting = photo } label: {
                                    SquareTile(id: photo.id, cloud: organizer.allowCloud)
                                }
                                .buttonStyle(.plain).accessibilityLabel("查看大图，\(label(for: photo))")
                                .overlay(alignment: .bottomTrailing) {
                                    if eligible.contains(photo.id) {
                                        Button { toggle(photo.id) } label: {
                                            Image(systemName: selected.contains(photo.id) ? "checkmark.circle.fill" : "circle")
                                                .font(.title2).symbolRenderingMode(.palette).foregroundStyle(.white, Color.accentColor)
                                                .shadow(radius: 2).frame(width: 44, height: 44).contentShape(Rectangle())
                                        }.buttonStyle(.plain)
                                        .accessibilityLabel(selected.contains(photo.id) ? "取消选择这张照片" : "选择这张照片待删除")
                                        .accessibilityAddTraits(selected.contains(photo.id) ? .isSelected : [])
                                    }
                                }
                                Text(label(for: photo)).font(.subheadline.bold())
                                details(photo).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.padding()
                }
                .disabled(review.deleting)
                .toolbar { ToolbarItem(placement: .topBarTrailing) {
                    if !eligible.isEmpty {
                        Button(selected == eligible ? "取消全选" : "全选可删项") { selected = selected == eligible ? [] : eligible }
                            .disabled(review.deleting)
                    }
                } }
                .safeAreaInset(edge: .bottom) {
                    if !eligible.isEmpty {
                        Button(role: .destructive) {
                            guard access.requireAccess() else { return }
                            review.previewDeletion(groupID: groupID, selected: selected)
                        } label: {
                            Label(review.deleting ? "正在删除…" : "核对删除 \(selected.count) 张", systemImage: "trash")
                                .frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent).tint(.red).disabled(selected.isEmpty || review.deleting)
                            .padding().background(.bar)
                    }
                }
            } else { ContentUnavailableView("这组已处理", systemImage: "checkmark.circle") }
        }
        .navigationTitle(group?.exact == true ? "文件内容相同" : "画面近似").navigationBarTitleDisplayMode(.inline)
        .sheet(item: $inspecting) { photo in
            NavigationStack {
                VStack(spacing: 12) {
                    PhotoTile(id: photo.id, cloud: organizer.allowCloud, fit: true, pixels: 1600)
                    details(photo).font(.subheadline).foregroundStyle(.secondary)
                    if review.result?.canSelectForDeletion(photo) == true {
                        Button {
                            toggle(photo.id)
                            inspecting = nil
                        } label: {
                            Label(selected.contains(photo.id) ? "取消选中" : "选作删除", systemImage: "checkmark.circle")
                        }
                    }
                }.padding()
                .navigationTitle(label(for: photo)).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { inspecting = nil } } }
            }
        }
        .sheet(item: Binding(get: { review.deletionPreview?.groupID == groupID ? review.deletionPreview : nil },
                             set: { if $0 == nil { review.cancelDeletion() } })) { plan in
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("将从「照片」中删除以下 \(plan.photos.count) 张照片。").font(.headline)
                        if plan.photos.contains(where: \.isShared) {
                            Text("删除共享照片会影响共享相册的所有参与者。").foregroundStyle(.secondary)
                        }
                        if !plan.exact { Text("这组照片画面近似，细节可能不同。").foregroundStyle(.secondary) }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 90))]) {
                            ForEach(plan.photos) { photo in SquareTile(id: photo.id, cloud: organizer.allowCloud) }
                        }
                    }.padding()
                }
                .navigationTitle("核对删除").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { review.cancelDeletion() } } }
                .safeAreaInset(edge: .bottom) {
                    Button(role: .destructive) { confirm(plan) } label: {
                        Label("确认删除 \(plan.photos.count) 张", systemImage: "trash").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).tint(.red).padding().background(.bar)
                }
            }
        }
        .onChange(of: group?.id) { _, id in if id == nil { dismiss() } }
        .onDisappear { if review.deletionPreview?.groupID == groupID { review.cancelDeletion() } }
        .alert("无法删除", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("好") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func toggle(_ id: String) {
        if !selected.insert(id).inserted { selected.remove(id) }
    }

    private func confirm(_ plan: DuplicateDeletionPlan) {
        Task {
            guard access.requireAccess(presentPurchase: false) else {
                review.cancelDeletion()
                access.presentationRequested = true
                return
            }
            do {
                let ids = try await review.confirmDeletion(id: plan.id, accessAllowed: true, writer: SystemDuplicateDeleter())
                guard !ids.isEmpty else { return }
                selected.subtract(ids)
                await organizer.didDelete(ids)
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func label(for photo: DuplicatePhoto) -> String {
        if photo.favorite || review.result?.keeperIDs.contains(photo.id) == true { return "建议保留" }
        if !photo.canDelete { return photo.isShared ? "共享照片 · 只读" : "照片只读" }
        if photo.isShared && group?.exact == true { return "相同的共享副本" }
        return group?.exact == true ? "可删除的副本" : "建议对比"
    }

    @ViewBuilder private func details(_ photo: DuplicatePhoto) -> some View {
        if photo.isShared { Label("共享相册", systemImage: "person.2") }
        if let date = photo.date { Text(date.formatted(date: .abbreviated, time: .standard)) }
        HStack(spacing: 5) {
            if photo.favorite { Image(systemName: "heart.fill").accessibilityLabel("已收藏") }
            if photo.live { Image(systemName: "livephoto").accessibilityLabel("实况照片") }
            Text("\(String(photo.width)) × \(String(photo.height))")
        }
    }
}
