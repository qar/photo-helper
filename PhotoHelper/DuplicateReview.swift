import SwiftUI

@MainActor @Observable
final class DuplicateReviewModel {
    private(set) var scope = DuplicateScope.all
    private(set) var progress = DuplicateProgress()
    private(set) var result: DuplicateResult?
    private(set) var running = false
    private(set) var stopping = false
    private(set) var problem: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    private var generation = 0

    func setScope(_ next: DuplicateScope) {
        guard next != scope else { return }
        clear()
        scope = next
    }

    func start(engine: LibraryEngine, cloud: Bool) {
        guard task == nil else { return }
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
                }.disabled(review.running)
                Button {
                    if review.running { review.pause() }
                    else if access.requireAccess() { review.start(engine: organizer.engine, cloud: organizer.allowCloud) }
                } label: {
                    Label(actionTitle, systemImage: review.running ? "pause.circle" : "magnifyingglass")
                }
                .disabled(review.stopping)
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
                        DuplicateGroupView(group: group, cloud: organizer.allowCloud)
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
    let group: DuplicateGroup
    let cloud: Bool
    @State private var inspecting: DuplicatePhoto?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 16) {
                ForEach([group.keeper] + group.others) { photo in
                    Button { inspecting = photo } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            SquareTile(id: photo.id, cloud: cloud)
                            Text(label(for: photo)).font(.subheadline.bold())
                            details(photo).font(.caption).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain)
                }
            }.padding()
        }
        .navigationTitle(group.exact ? "文件内容相同" : "画面近似").navigationBarTitleDisplayMode(.inline)
        .sheet(item: $inspecting) { photo in
            NavigationStack {
                VStack(spacing: 12) {
                    PhotoTile(id: photo.id, cloud: cloud, fit: true, pixels: 1600)
                    details(photo).font(.subheadline).foregroundStyle(.secondary)
                }.padding()
                .navigationTitle(label(for: photo)).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { inspecting = nil } } }
            }
        }
    }

    private func label(for photo: DuplicatePhoto) -> String {
        if photo.id == group.keeper.id || photo.favorite { return "建议保留" }
        if photo.isShared && group.exact { return "相同的共享副本" }
        return group.exact ? "可删除的副本" : "建议对比"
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
