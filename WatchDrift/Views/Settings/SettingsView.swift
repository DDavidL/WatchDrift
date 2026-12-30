import SwiftUI
import SwiftData

/// 设置页：网络原子钟授时状态、Gemini AI Key 配置、超 10 天间隔提醒阈值与演示数据工具
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(NTPClockService.self) private var ntpClock

    @Query private var allSessions: [TrackingSession]
    @Query private var allArchives: [WatchArchive]

    @State private var geminiAPIKey: String = ""
    @State private var selectedModel: String = GeminiWatchVisionService.defaultModel
    @State private var longGapDays: Double = 10.0
    @State private var keySavedToast = false
    @State private var showClearAllConfirm = false

    var body: some View {
        NavigationStack {
            Form {
                // 1. 网络原子钟校准状态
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

                // 2. Gemini 多模态表盘识别配置
                Section {
                    SecureField("粘贴 Gemini API Key（AI Studio 获取）", text: $geminiAPIKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Picker("识别模型", selection: $selectedModel) {
                        Text("gemini-helium（推荐·快速精准）").tag("gemini-helium")
                        Text("gemini-4-neon（高阶视觉）").tag("gemini-4-neon")
                        Text("gemini-4-carbon（深度推理）").tag("gemini-4-carbon")
                    }
                    .onChange(of: selectedModel) { _, newValue in
                        GeminiWatchVisionService.selectedModel = newValue
                    }

                    Button {
                        KeychainService.saveGeminiAPIKey(geminiAPIKey)
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        keySavedToast = true
                    } label: {
                        HStack {
                            Label("保存 API Key 至系统钥匙串", systemImage: "key.fill")
                            Spacer()
                            if keySavedToast {
                                Text("已保存")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(HorologyTheme.lumeGreen)
                            }
                        }
                    }
                } header: {
                    Text("AI 腕表型号与表盘指针识别")
                } footer: {
                    Text("配置 Gemini API Key 后，拍照会自动识别具体表款名称（如“劳力士 探险家型 II”）、自动框选表盘特写并初读指针时分秒；未配置时自动启用 iOS 本地离线 OCR 识别表盘英文品牌铭文，由你放大照片微调秒数。")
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
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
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
