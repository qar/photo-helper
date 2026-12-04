import Photos
import SwiftUI

struct LibraryView: View {
    @Bindable var organizer: Organizer
    @Bindable var access: AccessStore
    @State private var showTargets = false
    @State private var confirmDiscard = false
    @State private var pendingDiscard: PendingDiscard?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL

    private struct PendingDiscard {
        let targets: Set<String>
        let count: Int
    }

    private var pendingAlbums: [AlbumInfo] {
        organizer.chosenAlbums.filter { organizer.pendingAlbums[$0.id] != nil }
    }

    var body: some View {
        Group {
            if organizer.authorization == .authorized {
                TabView {
                    NavigationStack {
                        archivePage
                            .navigationTitle("相册归档")
                            .toolbar { ToolbarItem(placement: .topBarTrailing) { settings } }
                    }
                    .tabItem { Label("归档", systemImage: "rectangle.stack") }

                    NavigationStack {
                        DuplicateReview(organizer: organizer, access: access)
                            .toolbar { ToolbarItem(placement: .topBarTrailing) { settings } }
                    }
                    .tabItem { Label("查重", systemImage: "square.on.square") }
                }
            } else {
                NavigationStack {
                    permissionPage
                        .navigationTitle("相册助手")
                        .toolbar { ToolbarItem(placement: .topBarTrailing) { settings } }
                }
            }
        }
        .sheet(isPresented: $access.presentationRequested) { AccessView(access: access) }
        .alert("临时相册已创建", isPresented: Binding(get: { organizer.approval.createdTemporaryAlbum != nil },
                                             set: { if !$0 { organizer.approval.createdTemporaryAlbum = nil } }),
               presenting: organizer.approval.createdTemporaryAlbum) { _ in
            Button("好", role: .cancel) { organizer.approval.createdTemporaryAlbum = nil }
        } message: { title in
            Text("在系统「照片」中打开「\(title)」，全选后点「分享 → 添加到共享相簿」。")
        }
        .alert("无法完成操作", isPresented: Binding(get: { organizer.problem != nil },
                                                 set: { if !$0 { organizer.problem = nil } })) {
            Button("好") { organizer.problem = nil }
        } message: { Text(organizer.problem ?? "") }
    }

    private var settings: some View {
        Menu {
            Toggle(isOn: $organizer.allowCloud) {
                Label("从 iCloud 读取缩略图", systemImage: "icloud.and.arrow.down")
            }
            .disabled(organizer.isScanning || organizer.duplicates.running)
            Button { access.presentationRequested = true } label: {
                Label("试用与买断", systemImage: "person.crop.circle")
            }
        } label: {
            Image(systemName: "gearshape").accessibilityLabel("设置")
        }
    }

    private var permissionPage: some View {
        ContentUnavailableView {
            Label("连接照片图库", systemImage: "photo.on.rectangle.angled")
        } description: {
            Text("推荐在设备上生成。归档和删除都需要你选择照片并确认。")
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
    }

    private var archivePage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                archiveOverview
                Divider()
                scanSection
                if !organizer.targets.isEmpty {
                    Divider()
                    suggestionsSection
                }
            }.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .refreshable { await organizer.refresh() }
        .sheet(isPresented: $showTargets) { TargetPicker(organizer: organizer) }
    }

    @ViewBuilder private var archiveOverview: some View {
        switch organizer.archiveCountState {
        case .counting:
            ProgressView("正在统计未归档项目…").frame(maxWidth: .infinity, alignment: .leading)
        case .unavailable:
            Button { Task { await organizer.refresh() } } label: {
                Label("重新统计未归档项目", systemImage: "arrow.clockwise")
            }
        case let .ready(counts):
            let summary = VStack(alignment: .leading, spacing: 4) {
                Text("\(counts.unfiled, format: .number) 项未归档")
                    .font(.title.bold()).monospacedDigit().accessibilityAddTraits(.isHeader)
                Text("已归档 \(counts.filed, format: .number) 项 · 图库共 \(counts.total, format: .number) 项")
                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            ViewThatFits(in: .horizontal) {
                if !typeSize.isAccessibilitySize && !organizer.recent.isEmpty {
                    HStack(spacing: 12) {
                        summary.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                        HStack(spacing: 2) {
                            ForEach(organizer.recent.prefix(3), id: \.self) { id in
                                PhotoTile(id: id, cloud: organizer.allowCloud).frame(width: 32, height: 32)
                            }
                        }.clipShape(RoundedRectangle(cornerRadius: 6)).accessibilityHidden(true)
                    }
                }
                summary
            }
        }
    }

    private var scanSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("归档分析").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            if organizer.targets.isEmpty {
                Text("尚未加入相册的照片和视频。").font(.subheadline).foregroundStyle(.secondary)
                Button { showTargets = true } label: {
                    Label("选择参考相册", systemImage: "rectangle.stack.badge.plus")
                        .frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large).disabled(organizer.loading)
            } else {
                Button { showTargets = true } label: {
                    HStack(spacing: 8) {
                        Label("参考相册", systemImage: "rectangle.stack")
                        Spacer()
                        Text(referenceSummary).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(organizer.isScanning || organizer.loading || organizer.isDiscarding)
                if let progress = organizer.progress, organizer.isScanning || organizer.scanPaused ||
                    (organizer.statusText != nil && !progress.reel.ids.isEmpty) {
                    ArchiveScanView(progress: progress, albums: organizer.chosenAlbums,
                                    cloud: organizer.allowCloud, paused: organizer.scanPaused,
                                    finished: !organizer.isScanning && !organizer.scanPaused)
                } else if organizer.scanPaused {
                    Text("上次分析已暂停").font(.subheadline.weight(.semibold))
                }
                if let status = organizer.statusText { scanStatus(status) }
                let action = Button {
                    if organizer.isScanning { organizer.pause() }
                    else if access.requireAccess() { organizer.start() }
                } label: {
                    Label(organizer.isScanning ? "暂停分析" : (organizer.scanPaused ? "继续分析" : "分析未归档项目"),
                          systemImage: organizer.isScanning ? "pause" : "sparkle.magnifyingglass")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .disabled(organizer.loading || organizer.isDiscarding || organizer.approval.isWriting || organizer.duplicates.deleting ||
                          (organizer.isScanning && organizer.scanPaused))
                if organizer.isScanning || pendingAlbums.isEmpty { action.buttonStyle(.borderedProminent) }
                else { action.buttonStyle(.bordered) }
                if organizer.isScanning || organizer.scanPaused {
                    Button(role: .destructive) {
                        organizer.pause()
                        confirmDiscard = true
                    } label: {
                        Label(organizer.isDiscarding ? "正在放弃分析…" : "放弃本次分析", systemImage: "xmark.circle")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }.disabled(organizer.isDiscarding || organizer.approval.isWriting)
                }
            }
        }
        .confirmationDialog("放弃本次分析？", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("确认放弃", role: .destructive) { Task { await organizer.discardCurrentScan() } }
            Button("保留进度", role: .cancel) { }
        } message: {
            Text("本次分析将结束，本轮新增的待核对建议会撤回。")
        }
    }

    private var referenceSummary: String {
        let chosen = organizer.chosenAlbums
        let unavailable = organizer.targets.count - chosen.count
        if unavailable > 0 { return "\(organizer.targets.count) 个相册，\(unavailable) 个暂不可用" }
        return chosen.count == 1 ? chosen[0].title : "\(organizer.targets.count) 个相册"
    }

    @ViewBuilder private func scanStatus(_ status: String) -> some View {
        if let p = organizer.progress, p.total > 0 {
            VStack(alignment: .leading, spacing: 6) {
                let summary = Text("\(status) · \(p.examined) / \(p.total) 项").monospacedDigit()
                if p.deferred > 0 || p.weakMatches > 0 {
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 4) {
                            if p.deferred > 0 { Text("\(p.deferred) 项缩略图暂不可读，下次扫描会重试。") }
                            if p.weakMatches > 0 { Text("\(p.weakMatches) 项没有明确匹配") }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    } label: { summary }
                } else { summary }
            }.font(.footnote).foregroundStyle(.secondary)
        } else { Text(status).font(.footnote).foregroundStyle(.secondary) }
    }

    private var suggestionsSection: some View {
        let count = organizer.pendingAlbums.values.reduce(0) { $0 + $1.count }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("归档建议").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                if count > 0 {
                    Text("\(count) 项待核对")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if count > 0 && !organizer.isScanning && !organizer.scanPaused {
                Button("放弃全部待核对建议", role: .destructive) {
                    pendingDiscard = PendingDiscard(targets: organizer.targets, count: count)
                }
                .frame(minHeight: 44)
                .disabled(organizer.isDiscarding || organizer.approval.isWriting || organizer.loading)
            }
            if pendingAlbums.isEmpty {
                Text(count > 0 ? "对应的参考相册暂不可用。" : (organizer.isScanning ? "正在寻找候选项目…" : "暂无待核对的建议。"))
                    .font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 8)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(pendingAlbums) { album in
                        NavigationLink {
                            AlbumReview(album: album, organizer: organizer, access: access)
                                .toolbar(.hidden, for: .tabBar)
                        } label: {
                            HStack(spacing: 12) {
                                PhotoTile(id: organizer.pendingAlbums[album.id]?.previewID, cloud: organizer.allowCloud)
                                    .frame(width: 54, height: 54).clipShape(RoundedRectangle(cornerRadius: 6))
                                Text(album.title).font(.headline).multilineTextAlignment(.leading)
                                Spacer(minLength: 6)
                                Text("\(organizer.pendingAlbums[album.id]?.count ?? 0) 项").font(.subheadline).foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                            }.padding(.vertical, 7).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(organizer.isDiscarding)
                    }
                }
            }
        }
        .confirmationDialog("放弃全部 \(pendingDiscard?.count ?? 0) 条待核对建议？",
                            isPresented: Binding(get: { pendingDiscard != nil }, set: { if !$0 { pendingDiscard = nil } }),
                            titleVisibility: .visible, presenting: pendingDiscard) { scope in
            Button("确认放弃全部", role: .destructive) {
                Task { await organizer.discardPendingSuggestions(targets: scope.targets, count: scope.count) }
            }
            Button("取消", role: .cancel) { }
        } message: { _ in Text("范围包含当前参考相册的全部待核对建议。照片和相册会保留。") }
    }
}

struct TargetPicker: View {
    @Bindable var organizer: Organizer
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<String>
    @State private var query = ""
    @State private var confirmChange = false

    init(organizer: Organizer) {
        self.organizer = organizer
        _chosen = State(initialValue: Set(organizer.chosenAlbums.map(\.id)))
    }

    var body: some View {
        NavigationStack {
            List {
                let matches = organizer.albums.filter { query.isEmpty || $0.title.localizedStandardContains(query) }
                albumSection("普通相册", albums: matches.filter { !$0.isShared })
                albumSection("共享相册", albums: matches.filter(\.isShared))
                if matches.isEmpty {
                    if query.isEmpty {
                        Text("暂无参考相册。请在「照片」中检查普通相册或已加入的共享相册。").foregroundStyle(.secondary)
                    } else { ContentUnavailableView.search(text: query) }
                }
            }
            .navigationTitle("参考相册").navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索相册")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        if organizer.scanPaused && chosen != organizer.targets { confirmChange = true }
                        else { applySelection() }
                    }
                    .confirmationDialog("更换参考相册？", isPresented: $confirmChange, titleVisibility: .visible) {
                        Button("更换参考相册", role: .destructive) { applySelection() }
                        Button("取消", role: .cancel) { }
                    } message: {
                        Text("当前分析将结束，现有建议将清空。下次分析会按新选的相册生成建议。")
                    }
                }
            }
        }
    }

    private func applySelection() {
        Task { await organizer.setTargets(chosen); dismiss() }
    }

    @ViewBuilder private func albumSection(_ title: String, albums: [AlbumInfo]) -> some View {
        if !albums.isEmpty {
            Section(title) {
                ForEach(albums) { album in
                    Button {
                        if !chosen.insert(album.id).inserted { chosen.remove(album.id) }
                    } label: {
                        HStack(spacing: 12) {
                            PhotoTile(id: album.coverID, cloud: organizer.allowCloud)
                                .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 5))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(album.title)
                                if album.isShared {
                                    Text("\(album.count) 个项目 · \(album.canAddContent ? "可直接归档" : "仅可作参考")")
                                        .foregroundStyle(.secondary).font(.caption)
                                } else {
                                    Text("\(album.count) 个项目").foregroundStyle(.secondary).font(.caption)
                                }
                            }
                            Spacer()
                            Image(systemName: chosen.contains(album.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(chosen.contains(album.id) ? Color.accentColor : Color.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(album.count == 0)
                        .accessibilityAddTraits(chosen.contains(album.id) ? .isSelected : [])
                }
            }
        }
    }
}
