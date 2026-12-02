import SwiftUI

struct AlbumReview: View {
    let album: AlbumInfo
    @Bindable var organizer: Organizer
    let access: AccessStore
    @State private var items: [Suggestion] = []
    @State private var selected: Set<String> = []
    @State private var limit = 60
    @State private var target: AlbumInfo?
    @State private var loadRevision = 0
    @State private var message: String?
    @State private var lastSkipped: Set<String> = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("\(organizer.counts[album.id] ?? 0) 个建议 · 已选 \(selected.count) 项")
                    .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 16)
                if items.isEmpty {
                    ContentUnavailableView("暂无候选项目", systemImage: "checkmark.circle")
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
                    ForEach(items) { item in
                        Button {
                            if !selected.insert(item.id).inserted { selected.remove(item.id) }
                        } label: {
                            SquareTile(id: item.id, cloud: organizer.allowCloud)
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                        .font(.title3).symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, Color.accentColor)
                                        .shadow(radius: 2).padding(5)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("拍摄于 \(Date(timeIntervalSince1970: item.date).formatted(date: .abbreviated, time: .shortened))")
                        .accessibilityAddTraits(selected.contains(item.id) ? .isSelected : [])
                    }
                }
                if limit < (organizer.counts[album.id] ?? 0) {
                    Button("显示更多") { limit += 60 }.frame(maxWidth: .infinity)
                }
            }.padding(.vertical, 10)
        }
        .navigationTitle(album.title).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("略过所选建议") { changeSkipped(selected, skip: true) }.disabled(selected.isEmpty)
                    Button("撤销上次略过") { changeSkipped(lastSkipped, skip: false) }.disabled(lastSkipped.isEmpty)
                } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("建议选项") }
                .disabled(organizer.isScanning)
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                Menu {
                    ForEach(organizer.chosenAlbums) { candidate in
                        Button(candidate.title) { target = candidate }
                    }
                } label: {
                    Label("目标相册 · \((target ?? album).title)", systemImage: "rectangle.stack")
                        .font(.subheadline)
                }
                Button {
                    guard access.requireAccess(), let destination = organizer.albums.first(where: { $0.id == (target ?? album).id }) else { return }
                    organizer.approval.present(album: destination, items: items.filter { selected.contains($0.id) })
                } label: {
                    Text("预览所选 \(selected.count) 项").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).disabled(selected.isEmpty || organizer.isScanning)
                if organizer.isScanning { Text("暂停分析后可预览并归档").font(.caption).foregroundStyle(.secondary) }
            }.padding(.horizontal).padding(.vertical, 8).background(.bar)
        }
        .task(id: "\(limit)-\(organizer.counts[album.id] ?? 0)-\(loadRevision)") {
            do {
                let result = try await organizer.engine.suggestions(for: album.id, targets: organizer.targets, limit: limit)
                guard !Task.isCancelled else { return }
                items = result
                selected.formIntersection(Set(result.map(\.id)))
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
                                selected.removeAll()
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
                selected.subtract(ids)
                await organizer.refresh()
                loadRevision += 1
            } catch { message = error.localizedDescription }
        }
    }
}
