import SwiftUI

struct SponsorBlockSettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @State private var addingSource = false

    private var missingBuiltIns: [String] {
        let existing = Set(settings.sponsorSources.map(\.address))
        return SponsorSource.builtInAddresses.filter { !existing.contains($0) }
    }

    @State private var clearing = false
    @State private var cleared = false
    var body: some View {
        Form {
            Section {
                Toggle("启用空降助手", isOn: $settings.sponsorBlockEnabled)
                Toggle("显示自动跳过提示", isOn: $settings.sponsorBlockNotifications)
                    .disabled(!settings.sponsorBlockEnabled)
            } footer: {
                Text("浏览卡片时用 BV 号的哈希前缀查询整片标签。播放或下载视频时使用 BV 号和分 P 标识获取片段。")
            }
            Section {
                ForEach($settings.sponsorSources) { $source in
                    Toggle(isOn: $source.enabled) {
                        Text(verbatim: String(source.address.dropFirst("https://".count)))
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .onDelete { settings.sponsorSources.remove(atOffsets: $0) }
                Button { addingSource = true } label: {
                    Label("添加来源", systemImage: "plus")
                }
                if !missingBuiltIns.isEmpty {
                    Button("补回已删除的内置来源") {
                        settings.sponsorSources += missingBuiltIns.map { SponsorSource(address: $0, enabled: false) }
                    }
                }
            } header: {
                Text("来源")
            } footer: {
                if settings.sponsorSourceServers.isEmpty {
                    Text("当前没有启用的来源，空降助手不会查询标记。")
                } else {
                    Text("同时查询已开启的来源，合并重复片段。向左轻扫可删除来源。")
                }
            }
            Section("片段类型") {
                ForEach(SponsorCategory.allCases) { category in
                    Picker(category.label, selection: Binding(
                        get: { settings.sponsorConfiguration.policy(for: category) },
                        set: { settings.setSponsorPolicy($0, for: category) }
                    )) {
                        ForEach(SponsorSkipPolicy.allCases) { policy in
                            Text(policy.label).tag(policy)
                        }
                    }
                }
            }
            if !settings.sponsorConfiguration.disabledVideos.isEmpty {
                Section("停用的视频") {
                    ForEach(settings.sponsorConfiguration.disabledVideos.sorted(), id: \.self) { bvid in
                        HStack {
                            Text(bvid)
                            Spacer()
                            Button("恢复") { settings.setSponsorDisabled(false, for: bvid) }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("恢复 \(bvid) 的空降助手")
                        }
                    }
                }
            }
            Section {
                Button(cleared ? "片段缓存已清理" : "清理片段缓存") {
                    clearing = true
                    Task {
                        await SponsorBlockRepository.forServers(settings.sponsorConfiguration.sourceServers).clear()
                        clearing = false
                        cleared = true
                    }
                }
                .disabled(clearing)
            } footer: {
                Text("已随离线视频保存的标记会保留。社区标记可能存在误差，可在播放提示中撤销，或为当前视频停用。")
            }
            Section {
                Link("空降助手社区维护版", destination: URL(string: "https://github.com/yingluom/BilibiliSponsorBlock")!)
                if settings.sponsorSources.contains(where: { $0.address == SponsorServer.community }) {
                    Link("社区标注数据与许可", destination: URL(string: SponsorServer.community + "/license")!)
                }
            }
        }
        .sheet(isPresented: $addingSource) { AddSponsorSourceView() }
        .navigationTitle("空降助手")
        .navigationBarTitleDisplayMode(.inline)
        .tint(IbiliTheme.accent)
    }
}

private struct AddSponsorSourceView: View {
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""

    private var address: String? { SponsorServer.normalize(draft) }
    private var duplicate: Bool { settings.sponsorSources.contains { $0.address == address } }

    var body: some View {
        SheetScaffold(title: "添加来源", showsDoneButton: false, leadingCancelTitle: "取消") {
            Form {
                Section {
                    TextField("https://example.com", text: $draft, axis: .vertical)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("服务地址")
                } footer: {
                    if duplicate {
                        Text("这个来源已在列表中。")
                    } else if !draft.isEmpty, address == nil {
                        Text("请输入完整的 HTTPS 地址，不含账号、密码、查询参数或片段。")
                    } else {
                        Text("支持兼容空降助手接口的 HTTPS 服务，可包含路径。添加后将立即启用。")
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") {
                        guard let address, !duplicate else { return }
                        settings.sponsorSources.append(SponsorSource(address: address, enabled: true))
                        dismiss()
                    }
                    .disabled(address == nil || duplicate)
                }
            }
        }
    }
}

struct SponsorBlockPlayerSheet: View {
    @ObservedObject var coordinator: SponsorBlockPlaybackCoordinator
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("启用空降助手", isOn: $settings.sponsorBlockEnabled)
                    if let key = coordinator.key, key.isValid {
                        Toggle("本视频停用", isOn: Binding(
                            get: { settings.sponsorConfiguration.disabledVideos.contains(key.bvid) },
                            set: { settings.setSponsorDisabled($0, for: key.bvid) }
                        ))
                        .disabled(!settings.sponsorBlockEnabled)
                    }
                    NavigationLink("片段类型与设置") { SponsorBlockSettingsView() }
                }
                Section {
                    HStack {
                        Text(coordinator.syncState.label)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if coordinator.syncState == .loading { ProgressView() }
                    }
                    if let date = coordinator.fetchedAt {
                        LabeledContent("上次同步") {
                            Text(date, format: .dateTime.month().day().hour().minute())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if coordinator.syncState != .offline && coordinator.syncState != .offlineEmpty {
                        Button("刷新标记", systemImage: "arrow.clockwise") { coordinator.refresh() }
                            .disabled(coordinator.syncState == .loading || coordinator.syncState == .disabled || coordinator.syncState == .unavailable)
                    }
                }
                if !coordinator.segments.isEmpty {
                    Section("社区标记") {
                        ForEach(coordinator.segments) { segment in
                            HStack(spacing: 12) {
                                Button {
                                    coordinator.preview(segment)
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(segment.category.label).foregroundStyle(.primary)
                                        Text(segment.timeLabel).monospacedDigit().foregroundStyle(.secondary)
                                        Text(settings.sponsorConfiguration.policy(for: segment.category).label)
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Button {
                                    coordinator.skip(segment)
                                    dismiss()
                                } label: {
                                    Image(systemName: "forward.end.fill")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("跳过\(segment.category.label)")
                            }
                            .disabled(!settings.sponsorConfiguration.isEnabled(for: coordinator.key?.bvid ?? ""))
                        }
                    }
                }
            }
            .navigationTitle("空降助手")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .tint(IbiliTheme.accent)
    }
}
