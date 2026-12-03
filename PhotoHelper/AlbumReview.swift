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
    @State private var loadRevision = 0
    @State private var message: String?
    @State private var lastSkipped: Set<String> = []
    private var total: Int { organizer.counts[album.id] ?? 0 }
    private var destination: AlbumInfo? {
        organizer.filingAlbums.first { $0.id == (targetID ?? album.id) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("\(total) 个建议 · 已选 \(queue.selected.count) 项")
                    .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 16)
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
                                    Image(systemName: queue.selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                        .font(.title3).symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, Color.accentColor)
                                        .shadow(radius: 2).padding(5)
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
                } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("建议选项") }
                .disabled(organizer.isScanning || organizer.approval.isWriting)
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                Menu {
                    ForEach(organizer.filingAlbums) { candidate in
                        Button(candidate.title) { targetID = candidate.id }
                    }
                } label: {
                    Label(destination.map { "目标相册 · " + $0.title } ?? "选择归档到的普通相册", systemImage: "rectangle.stack")
                        .font(.subheadline)
                }.disabled(organizer.approval.isWriting || organizer.filingAlbums.isEmpty)
                if organizer.filingAlbums.isEmpty {
                    Text("请先在「照片」中创建一个普通相册。").font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    guard access.requireAccess(), let destination else { return }
                    organizer.approval.present(album: destination, items: queue.selectedItems)
                } label: {
                    if organizer.approval.isWriting {
                        ProgressView("正在归档…").frame(maxWidth: .infinity)
                    } else {
                        Text("预览所选 \(queue.selected.count) 项").frame(maxWidth: .infinity)
                    }
                }.buttonStyle(.borderedProminent).disabled(destination == nil || queue.selected.isEmpty || organizer.isScanning || organizer.approval.isWriting)
                if organizer.isScanning { Text("暂停分析后可全选、预览和归档").font(.caption).foregroundStyle(.secondary) }
            }.padding(.horizontal).padding(.vertical, 8).background(.bar)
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
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(plan.album.title).font(.title.bold())
                        Text("即将把以下 \(plan.items.count) 项加入这个相册。原图会保留在图库中。")
                            .foregroundStyle(.secondary)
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
                                                                          writer: SystemAlbumWriter()) else { return }
                                queue.selected.removeAll()
                                await organizer.didFile(plan.items)
                                loadRevision += 1
                            } catch { message = error.localizedDescription }
                        }
                    } label: { Text("确认加入「\(plan.album.title)」").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).padding().background(.bar)
                }
            }
        }
        .onDisappear { organizer.approval.cancel() }
        .alert("无法完成操作", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好") { message = nil }
        } message: { Text(message ?? "") }
    }

    private func changeSkipped(_ ids: Set<String>, skip: Bool) {
        Task {
            do {
                try await organizer.engine.setSkipped(ids, skipped: skip, targets: organizer.targets)
                lastSkipped = skip ? ids : []
                queue.selected.subtract(ids)
                await organizer.refresh()
                loadRevision += 1
            } catch { message = error.localizedDescription }
        }
    }
}
