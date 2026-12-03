import Photos
import SwiftUI

struct LibraryView: View {
    @Bindable var organizer: Organizer
    @Bindable var access: AccessStore
    @State private var showTargets = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    if organizer.authorization == .authorized {
                        scanSection
                        NavigationLink {
                            DuplicateReview(organizer: organizer, access: access)
                        } label: {
                            HStack {
                                Label("重复与相似照片", systemImage: "rectangle.on.rectangle.angled")
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption.bold())
                            }.contentShape(Rectangle())
                        }
                        if !organizer.targets.isEmpty { suggestionsSection }
                    } else {
                        ContentUnavailableView {
                            Label("连接照片图库", systemImage: "photo.on.rectangle.angled")
                        } description: {
                            Text("推荐在设备上生成。只有你选好照片并确认后，照片才会加入指定相册。")
                        } actions: {
                            if organizer.authorization == .notDetermined {
                                Button("选择照片访问权限") { Task { await organizer.requestPermission() } }
                                    .buttonStyle(.borderedProminent)
                            } else {
                                Button("打开照片访问设置") {
                                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                                }.buttonStyle(.bordered)
                            }
                        }
                        .padding(.top, 60)
                    }
                }.padding(.horizontal, 20).padding(.bottom, 30)
            }
            .navigationTitle("整理")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { access.presentationRequested = true } label: {
                        Image(systemName: "person.crop.circle").accessibilityLabel("试用和购买")
                    }
                }
            }
            .refreshable { await organizer.refresh() }
            .sheet(isPresented: $showTargets) { TargetPicker(organizer: organizer) }
            .sheet(isPresented: $access.presentationRequested) { AccessView(access: access) }
            .alert("无法完成操作", isPresented: Binding(get: { organizer.problem != nil },
                                                     set: { if !$0 { organizer.problem = nil } })) {
                Button("好") { organizer.problem = nil }
            } message: { Text(organizer.problem ?? "") }
        }
    }

    private var scanSection: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("照片图库").font(.title2.bold())
            Label("\(organizer.libraryCount.formatted()) 个项目", systemImage: "photo.stack")
                .font(.subheadline).foregroundStyle(.secondary)
            if !organizer.recent.isEmpty {
                HStack(spacing: 2) {
                    ForEach(organizer.recent, id: \.self) { id in
                        SquareTile(id: id, cloud: organizer.allowCloud)
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityLabel("最近的照片")
            }
            Divider()
            Button { showTargets = true } label: {
                HStack {
                    Label("参考相册", systemImage: "rectangle.stack")
                    Spacer()
                    Text(organizer.targets.isEmpty ? "选择" : "\(organizer.targets.count) 个")
                    Image(systemName: "chevron.right").font(.caption.bold())
                }.contentShape(Rectangle())
            }.disabled(organizer.isScanning || organizer.loading)
            if organizer.isScanning || organizer.statusText != nil {
                VStack(alignment: .leading, spacing: 6) {
                    if let p = organizer.progress, p.total > 0 {
                        ProgressView(value: Double(p.examined), total: Double(p.total))
                        Text("\(organizer.statusText ?? "") · \(p.examined.formatted()) / \(p.total.formatted())")
                        if p.deferred > 0 { Text("\(p.deferred) 项缩略图暂不可读，下次扫描会重试。") }
                        if p.weakMatches > 0 { Text("\(p.weakMatches.formatted()) 项没有明确匹配") }
                    } else { Text(organizer.statusText ?? "") }
                }.font(.footnote).foregroundStyle(.secondary)
            }
            Button {
                if organizer.isScanning { organizer.pause() }
                else if access.requireAccess() { organizer.start() }
            } label: {
                Label(organizer.isScanning ? "暂停分析" : "分析未归档项目",
                      systemImage: organizer.isScanning ? "pause.fill" : "sparkle.magnifyingglass")
                    .frame(maxWidth: .infinity).padding(.vertical, 5)
            }
            .buttonStyle(.borderedProminent)
            .disabled(organizer.targets.isEmpty || organizer.loading || organizer.approval.isWriting)
        }
    }

    private var suggestionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("归档建议").font(.title2.bold())
            let albums = organizer.chosenAlbums.filter { (organizer.counts[$0.id] ?? 0) > 0 }
            if albums.isEmpty {
                Text(organizer.isScanning ? "正在寻找候选项目…" : "暂无待核对的建议。")
                    .foregroundStyle(.secondary).font(.subheadline)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 14)], alignment: .leading, spacing: 20) {
                    ForEach(albums) { album in
                        NavigationLink {
                            AlbumReview(album: album, organizer: organizer, access: access)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                SquareTile(id: album.coverID, cloud: organizer.allowCloud)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                Text(album.title).font(.headline).lineLimit(1)
                                Text("\(organizer.counts[album.id] ?? 0) 个待核对").font(.caption).foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

struct TargetPicker: View {
    @Bindable var organizer: Organizer
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<String>
    @State private var query = ""

    init(organizer: Organizer) {
        self.organizer = organizer
        _chosen = State(initialValue: organizer.targets)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("允许从 iCloud 获取缩略图", isOn: $organizer.allowCloud)
                } footer: { Text("默认只分析本机可读取的项目。") }
                Section {
                    ForEach(organizer.albums.filter { query.isEmpty || $0.title.localizedStandardContains(query) }) { album in
                        Button {
                            if !chosen.insert(album.id).inserted { chosen.remove(album.id) }
                        } label: {
                            HStack {
                                PhotoTile(id: album.coverID, cloud: organizer.allowCloud)
                                    .frame(width: 48, height: 48).clipShape(RoundedRectangle(cornerRadius: 5))
                                VStack(alignment: .leading) {
                                    Text(album.title).foregroundStyle(.primary)
                                    HStack(spacing: 6) {
                                        if album.isShared { Label("共享相册", systemImage: "person.2") }
                                        Text("\(album.count) 个项目")
                                    }.foregroundStyle(.secondary).font(.caption)
                                }
                                Spacer()
                                Image(systemName: chosen.contains(album.id) ? "checkmark.circle.fill" : "circle")
                            }.contentShape(Rectangle())
                        }.disabled(album.count == 0)
                    }
                } header: { Text("以这些相册里的项目作参考") }
                if organizer.albums.allSatisfy({ $0.count == 0 }) {
                    Text("暂无可用示例。请在「照片」中检查普通相册或已加入的共享相册，再回来刷新。")
                        .foregroundStyle(.secondary)
                }
            }.navigationTitle("参考相册").searchable(text: $query, prompt: "搜索相册")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { Task { await organizer.setTargets(chosen); dismiss() } }
                }
            }
        }
    }
}
