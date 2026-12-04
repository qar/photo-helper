import SwiftUI

struct ReviewSelection {
    private(set) var items: [Suggestion] = []
    var selected: Set<String> = []

    var allSelected: Bool { !items.isEmpty && selected.count == items.count }
    var selectedItems: [Suggestion] { items.filter { selected.contains($0.id) } }

    mutating func replace(with fresh: [Suggestion]) {
        items = fresh
        if !selected.isEmpty { selected.formIntersection(fresh.map(\.id)) }
    }

    mutating func toggle(_ item: Suggestion) {
        if !selected.insert(item.id).inserted { selected.remove(item.id) }
    }

    mutating func toggleAll() {
        if allSelected { selected.removeAll() }
        else { selected = Set(items.map(\.id)) }
    }
}

struct AlbumReview: View {
    let album: AlbumInfo
    @Bindable var organizer: Organizer
    let access: AccessStore
    @State private var queue = ReviewSelection()
    @State private var limit = 60
    @State private var targetID: String?
    @State private var temporaryTitle = ""
    @State private var loadRevision = 0
    @State private var message: String?
    @State private var lastSkipped: Set<String> = []
    @State private var retraction: [Suggestion] = []
    @State private var confirmRetraction = false
    private var total: Int { organizer.pendingAlbums[album.id]?.count ?? 0 }
    private var destination: AlbumInfo? {
        organizer.filingAlbums.first { $0.id == (targetID ?? album.id) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("\(total) 个建议 · 已选 \(queue.selected.count) 项")
                    .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 16)
                if organizer.isScanning {
                    Text("暂停分析后可全选、预览和归档").font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16)
                }
                if queue.items.isEmpty && total == 0 {
                    ContentUnavailableView("暂无候选项目", systemImage: "checkmark.circle")
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
                    ForEach(queue.items.prefix(limit)) { item in
                        Button {
                            queue.toggle(item)
                        } label: {
                            SquareTile(id: item.id, cloud: organizer.allowCloud)
                                .overlay(alignment: .bottomTrailing) {
                                    PhotoSelectionMark(selected: queue.selected.contains(item.id)).padding(5)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("拍摄于 \(Date(timeIntervalSince1970: item.date).formatted(date: .abbreviated, time: .shortened))")
                        .accessibilityAddTraits(queue.selected.contains(item.id) ? .isSelected : [])
                    }
                }.disabled(organizer.approval.isWriting)
                if limit < total {
                    Button("显示更多") { limit += 60 }.frame(maxWidth: .infinity)
                }
            }.padding(.vertical, 10)
        }
        .navigationTitle(album.title).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(queue.allSelected ? "取消全选" : "全选") { queue.toggleAll() }
                    .disabled(organizer.isScanning || organizer.approval.isWriting || total == 0 || queue.items.count != total)
                Menu {
                    Button("略过所选建议") { changeSkipped(queue.selected, skip: true) }.disabled(queue.selected.isEmpty)
                    Button("撤销上次略过") { changeSkipped(lastSkipped, skip: false) }.disabled(lastSkipped.isEmpty)
                    Button("撤回所选建议", role: .destructive) {
                        retraction = queue.selectedItems
                        confirmRetraction = true
                    }.disabled(queue.selected.isEmpty)
                } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("建议选项") }
                .disabled(organizer.isScanning || organizer.approval.isWriting)
                .confirmationDialog("撤回所选的 \(retraction.count) 条归档建议？",
                                    isPresented: $confirmRetraction, titleVisibility: .visible) {
                    Button("撤回建议", role: .destructive) { retract(retraction) }
                    Button("取消", role: .cancel) { }
                } message: { Text("这些照片可以在下次分析时重新匹配。") }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !queue.selected.isEmpty || organizer.approval.isWriting { filingBar }
        }
        .task(id: "\(album.id)-\(organizer.isScanning ? limit : 0)-\(total)-\(loadRevision)") {
            do {
                let result = try await organizer.engine.suggestions(for: album.id, targets: organizer.targets,
                                                                    limit: organizer.isScanning ? limit : nil)
                guard !Task.isCancelled else { return }
                queue.replace(with: result)
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
        .sheet(item: Binding(get: { organizer.approval.preview }, set: { if $0 == nil { organizer.approval.cancel() } })) { plan in
            filingPreview(plan)
        }
        .onDisappear { organizer.approval.cancel() }
        .alert("无法完成操作", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好") { message = nil }
        } message: { Text(message ?? "") }
    }

    private var filingBar: some View {
        VStack(spacing: 6) {
            Menu {
                Button { previewTemporaryAlbum() } label: {
                    Label("创建临时相册", systemImage: "rectangle.stack.badge.plus")
                }
                Section("普通相册") {
                    ForEach(organizer.filingAlbums.filter { !$0.isShared }) { candidate in
                        Button(candidate.title) { targetID = candidate.id }
                    }
                }
                Section("共享相册") {
                    ForEach(organizer.sharedAlbums) { candidate in
                        Button(candidate.canAddContent ? candidate.title : "\(candidate.title) · 仅可作参考") {
                            targetID = candidate.id
                        }
                            .disabled(!candidate.canAddContent)
                    }
                }
            } label: {
                Label(destination.map { "目标相册 · " + $0.title } ?? "选择目标相册", systemImage: "rectangle.stack")
                    .font(.subheadline)
            }.disabled(organizer.approval.isWriting || organizer.isScanning)
            if targetID == nil, album.isShared, destination == nil {
                Text("iOS 允许相册助手读取「\(album.title)」，但未开放直接添加照片的权限。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if organizer.filingAlbums.isEmpty {
                Text("暂无可直接添加项目的相册").font(.caption).foregroundStyle(.secondary)
            }
            Button {
                if let destination {
                    guard access.requireAccess() else { return }
                    organizer.approval.present(.existing(destination), items: queue.selectedItems)
                } else { previewTemporaryAlbum() }
            } label: {
                if organizer.approval.isWriting {
                    ProgressView("正在归档…").frame(maxWidth: .infinity)
                } else if destination == nil {
                    Label("创建临时相册", systemImage: "rectangle.stack.badge.plus").frame(maxWidth: .infinity)
                } else {
                    Text("预览所选 \(queue.selected.count) 项").frame(maxWidth: .infinity)
                }
            }.buttonStyle(.borderedProminent).disabled(queue.selected.isEmpty || organizer.isScanning || organizer.approval.isWriting)
        }.padding(.horizontal).padding(.vertical, 8).background(.bar)
    }

    private func previewTemporaryAlbum() {
        guard access.requireAccess() else { return }
        let base = "待共享 · " + album.title
        var name = base
        var number = 2
        while albumNameInUse(name) {
            name = "\(base)（\(number)）"
            number += 1
        }
        temporaryTitle = name
        organizer.approval.present(.temporary(title: name), items: queue.selectedItems)
    }

    private func albumNameInUse(_ title: String) -> Bool {
        organizer.albums.contains { $0.title.localizedCaseInsensitiveCompare(title) == .orderedSame }
    }

    private func filingPreview(_ plan: FilingPlan) -> some View {
        let confirmLabel: String
        let titleConflict: Bool
        let canConfirm: Bool
        switch plan.destination {
        case let .existing(target):
            confirmLabel = "确认加入「\(target.title)」"
            titleConflict = false
            canConfirm = true
        case .temporary:
            confirmLabel = "确认创建并加入 \(plan.items.count) 项"
            let name = temporaryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            titleConflict = albumNameInUse(name)
            canConfirm = !name.isEmpty && !titleConflict
        }
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch plan.destination {
                    case let .existing(target):
                        Text(target.title).font(.title.bold())
                        Text(target.isShared
                             ? "以下 \(plan.items.count) 项将与这个共享相册的参与者共享。"
                             : "即将把以下 \(plan.items.count) 项加入这个相册。原图会保留在图库中。")
                            .foregroundStyle(.secondary)
                    case .temporary:
                        VStack(alignment: .leading, spacing: 8) {
                            Text("临时相册名称").font(.headline)
                            TextField("相册名称", text: $temporaryTitle)
                                .textFieldStyle(.roundedBorder).submitLabel(.done)
                            if titleConflict {
                                Text("已有同名相册，请换个名称。").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        Text("以下 \(plan.items.count) 项将加入系统「照片」中的新普通相册。共享时由你确认发布。")
                            .foregroundStyle(.secondary)
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 3), spacing: 3) {
                        ForEach(plan.items) { item in
                            SquareTile(id: item.id, cloud: organizer.allowCloud)
                        }
                    }
                }.padding()
            }
            .navigationTitle("核对归档").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button("取消") { organizer.approval.cancel() }
            } }
            .safeAreaInset(edge: .bottom) {
                Button {
                    Task {
                        do {
                            guard access.requireAccess(presentPurchase: false) else {
                                organizer.approval.cancel(); access.presentationRequested = true; return
                            }
                            guard try await organizer.approval.confirm(id: plan.id, accessAllowed: true,
                                                                      writer: SystemAlbumWriter(),
                                                                      temporaryTitle: temporaryTitle) else { return }
                            queue.selected.removeAll()
                            await organizer.didFile(plan.items)
                            loadRevision += 1
                        } catch { message = error.localizedDescription }
                    }
                } label: { Text(confirmLabel).frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).disabled(!canConfirm).padding().background(.bar)
            }
        }
    }

    private func changeSkipped(_ ids: Set<String>, skip: Bool) {
        Task {
            do {
                try await organizer.engine.setSkipped(ids, skipped: skip, targets: organizer.targets)
                lastSkipped = skip ? ids : []
                queue.selected.subtract(ids)
                await organizer.refreshSuggestions()
                loadRevision += 1
            } catch { message = error.localizedDescription }
        }
    }

    private func retract(_ items: [Suggestion]) {
        Task {
            do {
                try await organizer.engine.discardSuggestions(items)
                queue.selected.subtract(items.map(\.id))
                await organizer.refreshSuggestions()
                loadRevision += 1
            } catch { message = error.localizedDescription }
        }
    }
}
