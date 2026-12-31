import SwiftUI
import SwiftData

/// 设置页：VPS 云端中转识别与限流配额自检、网络原子钟授时状态、超 10 天间隔阈值及演示工具
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(NTPClockService.self) private var ntpClock

    @Query private var allSessions: [TrackingSession]
    @Query private var allArchives: [WatchArchive]

    @State private var proxyBaseURLInput: String = ""
    @State private var proxyHealthResult: String?
    @State private var proxyHealthIsOK: Bool = false
    @State private var isTestingProxy: Bool = false

    @State private var showDirectKeyAdvanced: Bool = false
    @State private var geminiAPIKey: String = ""
    @State private var selectedModel: String = GeminiWatchVisionService.defaultModel
    @State private var longGapDays: Double = 10.0
    @State private var showClearAllConfirm = false

    private var anonymousDeviceIDPreview: String {
        let full = KeychainService.loadOrCreateAnonymousDeviceID()
        return String(full.prefix(18)) + "..."
    }

    var body: some View {
        NavigationStack {
            Form {
                // 1. VPS 云端中转识别（推荐·多用户限流架构）
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("VPS 中转服务地址（TCP 9356）")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        TextField("如 http://你的VPS公网IP:9356", text: $proxyBaseURLInput)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.subheadline, design: .monospaced))
                    }

                    Picker("识别模型", selection: $selectedModel) {
                        Text("gemini-helium（推荐 · 自动优选高速）").tag("gemini-helium")
                        Text("gemini-4-hydrogen（Gemini 4 通用高速）").tag("gemini-4-hydrogen")
                        Text("gemini-4-neon（旗舰高阶推理）").tag("gemini-4-neon")
                        Text("gemini-4-carbon（最强深度推理）").tag("gemini-4-carbon")
                        Text("gemini-3.5-flash-lite（极速高兼容）").tag("gemini-3.5-flash-lite")
                    }
                    .onChange(of: selectedModel) { _, newValue in
                        GeminiWatchVisionService.selectedModel = newValue
                    }

                    HStack {
                        Text("本机匿名限流 ID")
                        Spacer()
                        Text(anonymousDeviceIDPreview)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        saveAllCredentials()
                        Task {
                            await testVPSConnection()
                        }
                    } label: {
                        HStack {
                            if isTestingProxy {
                                ProgressView()
                                    .controlSize(.small)
                                    .padding(.trailing, 4)
                                Text("正在连接 VPS 中转服务...")
                            } else {
                                Label("保存并测试 VPS 连通性与今日剩余额度", systemImage: "bolt.horizontal.circle.fill")
                            }
                        }
                    }
                    .disabled(isTestingProxy)

                    if let proxyHealthResult {
                        Text(proxyHealthResult)
                            .font(.caption)
                            .foregroundStyle(proxyHealthIsOK ? HorologyTheme.lumeGreen : HorologyTheme.amberWarning)
                    }

                    DisclosureGroup("高级：本机直连 API Key（无 VPS 时备用）", isExpanded: $showDirectKeyAdvanced) {
                        SecureField("可选：本机直连 Gemini API Key", text: $geminiAPIKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .font(.footnote)
                } header: {
                    Text("AI 腕表型号与表盘指针识别（VPS 中转）")
                } footer: {
                    Text("运行 server/deploy_to_vps.sh 后，工程会自动带入你的 VPS 地址。Gemini API Key 仅保存在 VPS 服务器端，服务端按每台手机的 Keychain 匿名 ID 进行每日免费识别次数限流，符合未来多用户上架安全规范。")
                }

                // 2. 网络原子钟校准状态
                Section {
                    HStack {
                        Text("当前校准标准时刻")
                        Spacer()
                        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                            Text(HorologyTheme.formatAtomicTimeWithTenths(ntpClock.now()))
                                .font(.system(.body, design: .monospaced).weight(.bold))
                                .monospacedDigit()
                                .foregroundStyle(HorologyTheme.champagneGold)
                        }
                    }

                    HStack {
                        Text("授时状态")
                        Spacer()
                        Text(ntpStatusDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        Task {
                            await ntpClock.synchronizeNow()
                        }
                    } label: {
                        Label("立即重新同步网络原子钟", systemImage: "arrow.triangle.2.circlepath")
                    }
                } header: {
                    Text("网络标准时间（SNTP 原子钟校准）")
                } footer: {
                    Text("按下相机快门曝光瞬间自动锁定经网络时间服务器校准后的精确时刻，消除手机系统时钟自身偏差。")
                }

                // 3. 测算规则（超 10 天提醒新建记录）
                Section {
                    Stepper(value: $longGapDays, in: 3...30, step: 1) {
                        HStack {
                            Text("超长间隔新建建议阈值")
                            Spacer()
                            Text("\(Int(longGapDays)) 天")
                                .font(.body.monospacedDigit().weight(.semibold))
                                .foregroundStyle(HorologyTheme.champagneGold)
                        }
                    }
                    .onChange(of: longGapDays) { _, newValue in
                        UserDefaults.standard.set(newValue, forKey: "watchdrift.longGapThresholdDays")
                    }
                } header: {
                    Text("测算策略")
                } footer: {
                    Text("当同一条记录最新拍摄距离上一张照片超过 \(Int(longGapDays)) 天时，App 会提示可将刚拍的照片一键转为新记录起点，避免停走重调影响平均日差。")
                }

                // 4. 示例数据与清理工具
                Section("演示与数据管理") {
                    Button {
                        try? DemoDataGenerator.insertSampleRecords(into: modelContext, referenceNow: ntpClock.now())
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        dismiss()
                    } label: {
                        Label("载入示例测算记录（体验趋势图与待测卡片）", systemImage: "wand.and.stars")
                    }

                    if !allSessions.isEmpty {
                        Button(role: .destructive) {
                            showClearAllConfirm = true
                        } label: {
                            Label("清空全部记录与照片（\(allSessions.count) 条）", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        saveAllCredentials()
                        dismiss()
                    }
                }
            }
            .onAppear {
                proxyBaseURLInput = GeminiWatchVisionService.proxyBaseURL
                geminiAPIKey = KeychainService.loadGeminiAPIKey()
                selectedModel = GeminiWatchVisionService.selectedModel
                longGapDays = DriftCalculator.configuredLongGapThresholdDays
            }
            .alert("确认清空所有测算记录？", isPresented: $showClearAllConfirm) {
                Button("全部清空", role: .destructive) {
                    clearAllData()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("此操作不可撤销，将删除本地保存的所有表盘照片与腕表归档。")
            }
        }
    }

    private func saveAllCredentials() {
        GeminiWatchVisionService.proxyBaseURL = proxyBaseURLInput
        proxyBaseURLInput = GeminiWatchVisionService.proxyBaseURL
        KeychainService.saveGeminiAPIKey(geminiAPIKey)
    }

    private func testVPSConnection() async {
        isTestingProxy = true
        proxyHealthResult = nil
        do {
            let health = try await GeminiWatchVisionService.checkProxyHealth(overrideURL: proxyBaseURLInput)
            if health.geminiConfigured {
                proxyHealthIsOK = true
                proxyHealthResult = "✅ VPS 连通成功（延迟 \(health.latencyMs)ms）· 模型 \(health.model) · 本机今日剩余 \(health.remainingToday)/\(health.dailyLimit) 次"
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } else {
                proxyHealthIsOK = false
                proxyHealthResult = "⚠️ VPS 已连通（\(health.latencyMs)ms），但服务端尚未配置 GEMINI_API_KEY"
            }
        } catch {
            proxyHealthIsOK = false
            proxyHealthResult = "❌ 连接失败：\(error.localizedDescription)"
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
        isTestingProxy = false
    }

    private var ntpStatusDescription: String {
        switch ntpClock.syncState {
        case .idle:
            return "等待校准"
        case .syncing:
            return "正在连接时间服务器..."
        case .synced(let server, let offset, let delayMs, _):
            return String(format: "%@ · 偏差 %+.3fs · 延迟 %.0fms", server, offset, delayMs)
        case .fallbackLocal(let reason):
            return reason
        }
    }

    private func clearAllData() {
        for s in allSessions {
            PhotoStorageService.shared.deleteSessionFiles(s)
            modelContext.delete(s)
        }
        for a in allArchives {
            modelContext.delete(a)
        }
        try? modelContext.save()
    }
}
