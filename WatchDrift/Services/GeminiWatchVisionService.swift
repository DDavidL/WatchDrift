import UIKit
import Vision

/// AI 表盘视觉识别结果（腕表具体型号 + 指针表显时间 + 表盘特写圆心坐标）
struct WatchVisionAnalysis: Equatable, Sendable {
    /// 识别出的中文腕表标题（如 "劳力士 探险家型 II"），未识别出则为 nil
    var watchTitle: String?
    /// 品牌名称（如 "劳力士 Rolex"）
    var brand: String?
    /// 型号或盘面特征补充（如 "Explorer II · Ref.226570 极地白盘"）
    var modelReference: String?
    /// 识别出的指针表显时间（无指针置信度时为 nil）
    var recognizedDialTime: DialTime?
    /// 识别出的表盘特写裁剪框
    var suggestedCropRect: NormalizedCropRect?
    /// 识别来源、实际调用模型及置信度/报错提示
    var statusMessage: String
    /// 是否真正由云端多模态大模型完成（false 表示离线或报错降级到了本地 OCR）
    var isFromGeminiAI: Bool
}

/// VPS 中转服务连通性与配额状态
struct ProxyHealthStatus: Equatable, Sendable {
    let latencyMs: Int
    let model: String
    let dailyLimit: Int
    let remainingToday: Int
    let geminiConfigured: Bool
}

/// 机械表视觉识别服务：
/// 1. 优先通过自建 VPS 中转服务 (`POST /v1/analyze-watch`，附带 Keychain 匿名设备 ID 限流头 + 1600px 高清图) 识别表款型号、指针读数与表盘边界；
/// 2. 若未配置 VPS 地址但本机存有调试 Gemini API Key，则直连 Google Gemini Interactions API；
/// 3. 离线或均未配置时，自动回退至 iOS 原生 Apple Vision 表盘铭文 OCR（明确区分来源，绝不静默伪装成云端 AI 结果）。
enum GeminiWatchVisionService {
    static let defaultModel = "gemini-4-hydrogen"
    static let availableModels = [
        "gemini-4-hydrogen",
        "gemini-4-neon",
        "gemini-4-carbon",
        "gemini-3.8-flash"
    ]

    private static let proxyURLDefaultsKey = "watchdrift.proxyBaseURL"

    static var selectedModel: String {
        get {
            let saved = UserDefaults.standard.string(forKey: "watchdrift.geminiModel") ?? defaultModel
            if saved == "gemini-helium" {
                return "gemini-4-hydrogen"
            }
            return availableModels.contains(saved) ? saved : defaultModel
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "watchdrift.geminiModel")
        }
    }

    /// 部署脚本自动注入 Info.plist 的默认 VPS 中转地址
    static var bundledDefaultProxyURL: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "WatchDriftDefaultProxyURL") as? String) ?? ""
        return normalizeBaseURL(raw)
    }

    /// 当前生效的 VPS 中转地址（优先读取用户在设置页手动填写/覆盖的地址，否则读取工程注入的默认地址）
    static var proxyBaseURL: String {
        get {
            if let saved = UserDefaults.standard.string(forKey: proxyURLDefaultsKey) {
                let cleaned = normalizeBaseURL(saved)
                if !cleaned.isEmpty {
                    return cleaned
                }
            }
            return bundledDefaultProxyURL
        }
        set {
            let cleaned = normalizeBaseURL(newValue)
            if cleaned.isEmpty {
                UserDefaults.standard.removeObject(forKey: proxyURLDefaultsKey)
            } else {
                UserDefaults.standard.set(cleaned, forKey: proxyURLDefaultsKey)
            }
        }
    }

    static func normalizeBaseURL(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if !trimmed.lowercased().hasPrefix("http://") && !trimmed.lowercased().hasPrefix("https://") {
            trimmed = "http://" + trimmed
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    /// 测试 VPS 中转服务连通性与当前设备今日剩余免费识别次数
    static func checkProxyHealth(overrideURL: String? = nil) async throws -> ProxyHealthStatus {
        let base = normalizeBaseURL(overrideURL ?? proxyBaseURL)
        guard !base.isEmpty, let url = URL(string: "\(base)/health") else {
            throw NSError(domain: "WatchDriftProxy", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先填写有效的 VPS 地址（如 http://IP:9356）"])
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10.0
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue(KeychainService.loadOrCreateAnonymousDeviceID(), forHTTPHeaderField: "X-Device-ID")

        let start = ProcessInfo.processInfo.systemUptime
        let (data, response) = try await URLSession.shared.data(for: request)
        let latencyMs = max(1, Int((ProcessInfo.processInfo.systemUptime - start) * 1000.0))

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "WatchDriftProxy", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "VPS 返回 HTTP \(http.statusCode)"])
        }

        struct HealthResponse: Decodable {
            let ok: Bool
            let model: String?
            let dailyLimitPerDevice: Int?
            let deviceRemainingToday: Int?
            let geminiConfigured: Bool?
        }

        let decoded = try JSONDecoder().decode(HealthResponse.self, from: data)
        return ProxyHealthStatus(
            latencyMs: latencyMs,
            model: decoded.model ?? defaultModel,
            dailyLimit: decoded.dailyLimitPerDevice ?? 30,
            remainingToday: decoded.deviceRemainingToday ?? 30,
            geminiConfigured: decoded.geminiConfigured ?? false
        )
    }

    /// 分析正向矫正后的表盘照片
    static func analyzeWatchPhoto(
        uprightImage: UIImage,
        referenceCaptureDate: Date
    ) async -> WatchVisionAnalysis {
        let activeProxy = proxyBaseURL
        if !activeProxy.isEmpty {
            do {
                return try await analyzeViaVPSProxy(
                    uprightImage: uprightImage,
                    proxyBaseURL: activeProxy,
                    model: selectedModel
                )
            } catch {
                var fallback = await analyzeWithLocalAppleVision(uprightImage: uprightImage)
                fallback.statusMessage = "⚠️ VPS 云端识别未成功（\(error.localizedDescription)），以下仅为本地离线 OCR 初筛"
                fallback.isFromGeminiAI = false
                return fallback
            }
        }

        let apiKey = KeychainService.loadGeminiAPIKey()
        if !apiKey.isEmpty {
            do {
                return try await analyzeWithGeminiInteractionsAPI(
                    uprightImage: uprightImage,
                    apiKey: apiKey,
                    model: selectedModel
                )
            } catch {
                var fallback = await analyzeWithLocalAppleVision(uprightImage: uprightImage)
                fallback.statusMessage = "⚠️ 直连 AI 失败（\(error.localizedDescription)），请确认已在设置中填入 VPS 中转地址"
                fallback.isFromGeminiAI = false
                return fallback
            }
        } else {
            return await analyzeWithLocalAppleVision(uprightImage: uprightImage)
        }
    }

    // MARK: - 1. 通过自建 VPS 中转服务调用（1600px 高清图 + 高推理档位 + 多用户设备限流）

    private static func analyzeViaVPSProxy(
        uprightImage: UIImage,
        proxyBaseURL: String,
        model: String
    ) async throws -> WatchVisionAnalysis {
        // 保留 1600px 高清细节，确保表圈 24h 数字、6点位系列小字、奔驰针与橙色 GMT 针清晰可辨
        let resized = PhotoStorageService.normalizeOrientation(uprightImage, maxPixelDimension: 1600)
        guard let jpegData = resized.jpegData(compressionQuality: 0.88) else {
            throw NSError(domain: "WatchDriftProxy", code: -1, userInfo: [NSLocalizedDescriptionKey: "表盘图片编码失败"])
        }

        guard let url = URL(string: "\(proxyBaseURL)/v1/analyze-watch") else {
            throw URLError(.badURL)
        }

        let bodyObj: [String: Any] = [
            "image_base64": jpegData.base64EncodedString(),
            "mime_type": "image/jpeg",
            "model": model
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // 适配 thinking_level = high 深度视觉推理耗时
        request.timeoutInterval = 65.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(KeychainService.loadOrCreateAnonymousDeviceID(), forHTTPHeaderField: "X-Device-ID")
        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if let errJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let serverMsg = errJson["error"] as? String, !serverMsg.isEmpty {
                throw NSError(domain: "WatchDriftProxy", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: serverMsg])
            }
            throw NSError(domain: "WatchDriftProxy", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }

        let decoded = try JSONDecoder().decode(ProxyAnalyzeResponse.self, from: data)
        return buildVisionAnalysis(from: decoded, uprightImage: uprightImage)
    }

    private struct ProxyQuotaInfo: Decodable {
        let limit: Int
        let used: Int
        let remaining: Int
    }

    private struct ProxyAnalyzeResponse: Decodable {
        let is_watch_detected: Bool
        let watch_title: String
        let brand: String
        let model_reference: String
        let time_readable: Bool
        let hour: Int
        let minute: Int
        let second: Double
        let dial_center_x: Double
        let dial_center_y: Double
        let dial_radius: Double
        let confidence_note: String
        let model_used: String?
        let latency_ms: Int?
        let quota: ProxyQuotaInfo?
    }

    private static func buildVisionAnalysis(
        from decoded: ProxyAnalyzeResponse,
        uprightImage: UIImage
    ) -> WatchVisionAnalysis {
        let titleTrimmed = decoded.watch_title.trimmingCharacters(in: .whitespacesAndNewlines)
        let brandTrimmed = decoded.brand.trimmingCharacters(in: .whitespacesAndNewlines)
        let refTrimmed = decoded.model_reference.trimmingCharacters(in: .whitespacesAndNewlines)

        var parsedTime: DialTime?
        if decoded.time_readable {
            parsedTime = DialTime(hour: decoded.hour, minute: decoded.minute, second: decoded.second)
        }

        var parsedCrop: NormalizedCropRect?
        if decoded.is_watch_detected,
           decoded.dial_radius >= 0.08,
           (0.05...0.95).contains(decoded.dial_center_x),
           (0.05...0.95).contains(decoded.dial_center_y) {
            let aspect = Double(uprightImage.size.width / max(uprightImage.size.height, 1.0))
            parsedCrop = NormalizedCropRect.fromCenter(
                cx: decoded.dial_center_x,
                cy: decoded.dial_center_y,
                radius: decoded.dial_radius,
                imageAspectRatio: aspect
            )
        }

        let modelTag: String = {
            if let m = decoded.model_used, let ms = decoded.latency_ms {
                return String(format: " [%@ · %.1fs]", m, Double(ms) / 1000.0)
            } else if let m = decoded.model_used {
                return " [\(m)]"
            }
            return ""
        }()
        let quotaSuffix = decoded.quota.map { "（今日余 \($0.remaining) 次）" } ?? ""

        let summary: String
        if !titleTrimmed.isEmpty && parsedTime != nil {
            summary = "✨ AI\(modelTag) 已识别「\(titleTrimmed)」及表显时间\(quotaSuffix)"
        } else if !titleTrimmed.isEmpty {
            summary = "✨ AI\(modelTag) 已识别表款「\(titleTrimmed)」\(quotaSuffix)，请放大确认秒数"
        } else if parsedTime != nil {
            summary = "✨ AI\(modelTag) 已初读指针时间\(quotaSuffix)，请放大微调秒数"
        } else {
            summary = decoded.confidence_note.isEmpty ? "请手动确认表显时分秒" : decoded.confidence_note
        }

        return WatchVisionAnalysis(
            watchTitle: titleTrimmed.isEmpty ? nil : titleTrimmed,
            brand: brandTrimmed.isEmpty ? nil : brandTrimmed,
            modelReference: refTrimmed.isEmpty ? nil : refTrimmed,
            recognizedDialTime: parsedTime,
            suggestedCropRect: parsedCrop,
            statusMessage: summary,
            isFromGeminiAI: true
        )
    }

    // MARK: - 2. 本机直连 Gemini Interactions REST API（开发备用）

    private static func analyzeWithGeminiInteractionsAPI(
        uprightImage: UIImage,
        apiKey: String,
        model: String
    ) async throws -> WatchVisionAnalysis {
        let resized = PhotoStorageService.normalizeOrientation(uprightImage, maxPixelDimension: 1600)
        guard let jpegData = resized.jpegData(compressionQuality: 0.88) else {
            throw NSError(domain: "GeminiWatchVision", code: -1, userInfo: [NSLocalizedDescriptionKey: "图片压缩失败"])
        }
        let base64Image = jpegData.base64EncodedString()

        let prompt = """
        你是一位资深高级机械腕表鉴定师与精密读时专家。请先核对表圈刻度（如固定24h钢圈=探险家型II、旋转潜水圈=潜航者水鬼）、指针形态（奔驰针、橙色24h GMT第四针、计时针）与日历放大镜，切勿因表盘印有所有劳力士共有的 OYSTER PERPETUAL 字样就误判为蚝式恒动！
        给出最具体准确的中文表款名 `watch_title`（如"劳力士 探险家型 II"）、12小时制走时指针读数（hour 1~12, minute 0~59, second 0.0~59.5）与表盘归一化中心坐标。
        """

        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "is_watch_detected": ["type": "boolean"],
                "watch_title": ["type": "string"],
                "brand": ["type": "string"],
                "model_reference": ["type": "string"],
                "time_readable": ["type": "boolean"],
                "hour": ["type": "integer"],
                "minute": ["type": "integer"],
                "second": ["type": "number"],
                "dial_center_x": ["type": "number"],
                "dial_center_y": ["type": "number"],
                "dial_radius": ["type": "number"],
                "confidence_note": ["type": "string"]
            ],
            "required": [
                "is_watch_detected", "watch_title", "brand", "model_reference",
                "time_readable", "hour", "minute", "second",
                "dial_center_x", "dial_center_y", "dial_radius", "confidence_note"
            ]
        ]

        let requestBody: [String: Any] = [
            "model": model,
            "store": false,
            "input": [
                ["type": "text", "text": prompt],
                [
                    "type": "image",
                    "data": base64Image,
                    "mime_type": "image/jpeg",
                    "resolution": "ultra_high"
                ]
            ],
            "generation_config": [
                "thinking_level": "high"
            ],
            "response_format": [
                "type": "text",
                "mime_type": "application/json",
                "schema": schema
            ]
        ]

        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions") else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 55.0
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2026-05-20", forHTTPHeaderField: "Api-Revision")
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let errBody = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "GeminiWatchVision", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(errBody.prefix(120))"])
        }

        guard let jsonText = extractOutputText(fromInteractionJSON: data),
              let payloadData = jsonText.data(using: .utf8) else {
            throw NSError(domain: "GeminiWatchVision", code: -2, userInfo: [NSLocalizedDescriptionKey: "响应解析为空"])
        }

        var decoded = try JSONDecoder().decode(ProxyAnalyzeResponse.self, from: payloadData)
        decoded = ProxyAnalyzeResponse(
            is_watch_detected: decoded.is_watch_detected,
            watch_title: decoded.watch_title,
            brand: decoded.brand,
            model_reference: decoded.model_reference,
            time_readable: decoded.time_readable,
            hour: decoded.hour,
            minute: decoded.minute,
            second: decoded.second,
            dial_center_x: decoded.dial_center_x,
            dial_center_y: decoded.dial_center_y,
            dial_radius: decoded.dial_radius,
            confidence_note: decoded.confidence_note,
            model_used: model,
            latency_ms: nil,
            quota: nil
        )
        return buildVisionAnalysis(from: decoded, uprightImage: uprightImage)
    }

    private static func extractOutputText(fromInteractionJSON data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let direct = root["output_text"] as? String, !direct.isEmpty {
            return direct
        }
        guard let steps = root["steps"] as? [[String: Any]] else {
            return nil
        }
        for step in steps.reversed() {
            guard (step["type"] as? String) == "model_output",
                  let contents = step["content"] as? [[String: Any]] else {
                continue
            }
            let texts = contents.compactMap { item -> String? in
                guard (item["type"] as? String) == "text" else { return nil }
                return item["text"] as? String
            }
            let joined = texts.joined()
            if !joined.isEmpty {
                return joined
            }
        }
        return nil
    }

    // MARK: - 3. 本地 Apple Vision 表盘铭文 OCR 离线兜底

    private static func analyzeWithLocalAppleVision(uprightImage: UIImage) async -> WatchVisionAnalysis {
        guard let cgImage = uprightImage.cgImage else {
            return WatchVisionAnalysis(
                watchTitle: nil,
                brand: nil,
                modelReference: nil,
                recognizedDialTime: nil,
                suggestedCropRect: nil,
                statusMessage: "请放大照片微调确认表显时间",
                isFromGeminiAI: false
            )
        }

        let recognizedStrings: [String] = await withCheckedContinuation { continuation in
            let request = VNRecognizeTextRequest { req, _ in
                let results = (req.results as? [VNRecognizedTextObservation]) ?? []
                let strings = results.compactMap { $0.topCandidates(1).first?.string }
                continuation.resume(returning: strings)
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
            } catch {
                continuation.resume(returning: [])
            }
        }

        let upperJoined = recognizedStrings.joined(separator: " ").uppercased()
        let matched = matchWatchCatalog(fromOCRText: upperJoined)

        let msg: String
        if let title = matched?.title {
            msg = "本地离线 OCR 初筛为「\(title)」（请在设置中确认 VPS 中转服务已连通以启用 AI 精准识别）"
        } else {
            msg = "提示：在「设置」确认 VPS 中转服务地址后可自动识别具体表款与指针读数"
        }

        return WatchVisionAnalysis(
            watchTitle: matched?.title,
            brand: matched?.brand,
            modelReference: matched?.ref,
            recognizedDialTime: nil,
            suggestedCropRect: nil,
            statusMessage: msg,
            isFromGeminiAI: false
        )
    }

    private static func matchWatchCatalog(fromOCRText text: String) -> (title: String, brand: String, ref: String)? {
        guard !text.isEmpty else { return nil }
        let rules: [(keywords: [String], title: String, brand: String, ref: String)] = [
            (["ROLEX", "EXPLORER II"], "劳力士 探险家型 II", "劳力士 Rolex", "Explorer II"),
            (["EXPLORER II"], "劳力士 探险家型 II", "劳力士 Rolex", "Explorer II"),
            (["ROLEX", "EXPLORER"], "劳力士 探险家型", "劳力士 Rolex", "Explorer"),
            (["SUBMARINER"], "劳力士 潜航者型", "劳力士 Rolex", "Submariner"),
            (["GMT-MASTER"], "劳力士 格林尼治型 II", "劳力士 Rolex", "GMT-Master II"),
            (["COSMOGRAPH", "DAYTONA"], "劳力士 宇宙计型迪通拿", "劳力士 Rolex", "Daytona"),
            (["DAYTONA"], "劳力士 宇宙计型迪通拿", "劳力士 Rolex", "Daytona"),
            (["DATEJUST"], "劳力士 日志型", "劳力士 Rolex", "Datejust"),
            // 注意：几乎所有劳力士表盘都印有 OYSTER PERPETUAL，仅凭 ROLEX 绝不武断归为蚝式恒动
            (["ROLEX"], "劳力士腕表（待确认系列）", "劳力士 Rolex", "Rolex"),
            (["SPEEDMASTER"], "欧米茄 超霸系列", "欧米茄 Omega", "Speedmaster"),
            (["SEAMASTER"], "欧米茄 海马系列", "欧米茄 Omega", "Seamaster"),
            (["CONSTELLATION"], "欧米茄 星座系列", "欧米茄 Omega", "Constellation"),
            (["OMEGA"], "欧米茄机械腕表", "欧米茄 Omega", "Omega"),
            (["TUDOR", "PELAGOS"], "帝舵 领潜型", "帝舵 Tudor", "Pelagos"),
            (["TUDOR"], "帝舵 碧湾/机械腕表", "帝舵 Tudor", "Tudor"),
            (["GRAND SEIKO"], "冠蓝狮 Grand Seiko", "冠蓝狮 Grand Seiko", "Grand Seiko"),
            (["SEIKO"], "精工机械腕表", "精工 Seiko", "Seiko"),
            (["IWC"], "万国表 IWC", "万国 IWC", "IWC Schaffhausen"),
            (["LONGINES"], "浪琴机械腕表", "浪琴 Longines", "Longines"),
            (["CARTIER"], "卡地亚机械腕表", "卡地亚 Cartier", "Cartier"),
            (["PATEK"], "百达翡丽机械腕表", "百达翡丽 Patek Philippe", "Patek Philippe"),
            (["AUDEMARS"], "爱彼 皇家橡树/机械表", "爱彼 Audemars Piguet", "Audemars Piguet"),
            (["VACHERON"], "江诗丹顿机械腕表", "江诗丹顿 Vacheron Constantin", "Vacheron Constantin"),
            (["BLANCPAIN"], "宝珀 五十噚/机械腕表", "宝珀 Blancpain", "Blancpain"),
            (["JAEGER"], "积家机械腕表", "积家 Jaeger-LeCoultre", "Jaeger-LeCoultre"),
            (["BREITLING"], "百年灵机械腕表", "百年灵 Breitling", "Breitling"),
            (["PANERAI"], "沛纳海机械腕表", "沛纳海 Panerai", "Panerai"),
            (["TISSOT"], "天梭机械腕表", "天梭 Tissot", "Tissot"),
            (["HAMILTON"], "汉米尔顿机械腕表", "汉米尔顿 Hamilton", "Hamilton")
        ]

        for rule in rules {
            if rule.keywords.allSatisfy({ text.contains($0) }) {
                return (rule.title, rule.brand, rule.ref)
            }
        }
        return nil
    }
}
