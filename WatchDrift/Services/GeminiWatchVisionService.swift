import UIKit
import Vision

/// AI 表盘视觉识别结果（腕表具体型号 + 指针表显时间 + 表盘特写圆心坐标）
struct WatchVisionAnalysis: Equatable, Sendable {
    /// 识别出的中文腕表标题（如 "劳力士 探险家型 II"），未识别出则为 nil
    var watchTitle: String?
    /// 品牌名称（如 "劳力士 Rolex"）
    var brand: String?
    /// 型号或盘面特征补充（如 "Explorer II · 白盘橙针"）
    var modelReference: String?
    /// 识别出的指针表显时间（无指针置信度时为 nil）
    var recognizedDialTime: DialTime?
    /// 识别出的表盘特写裁剪框
    var suggestedCropRect: NormalizedCropRect?
    /// 识别来源及置信度提示
    var statusMessage: String
    /// 是否由云端多模态大模型完成
    var isFromGeminiAI: Bool
}

/// 机械表视觉识别服务：优先调用 Gemini Interactions API (`gemini-helium`) 识别表款型号、指针读数与表盘边界；
/// 若未配置 API Key 或处于离线环境，则自动回退至 iOS 原生 Apple Vision 表盘铭文 OCR 识别常见腕表品牌系列。
enum GeminiWatchVisionService {
    static let defaultModel = "gemini-helium"
    static let availableModels = [
        "gemini-helium",
        "gemini-4-neon",
        "gemini-4-carbon"
    ]

    static var selectedModel: String {
        get {
            let saved = UserDefaults.standard.string(forKey: "watchdrift.geminiModel") ?? defaultModel
            return availableModels.contains(saved) ? saved : defaultModel
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "watchdrift.geminiModel")
        }
    }

    /// 分析正向矫正后的表盘照片
    static func analyzeWatchPhoto(
        uprightImage: UIImage,
        referenceCaptureDate: Date
    ) async -> WatchVisionAnalysis {
        let apiKey = KeychainService.loadGeminiAPIKey()
        if !apiKey.isEmpty {
            do {
                return try await analyzeWithGeminiInteractionsAPI(
                    uprightImage: uprightImage,
                    apiKey: apiKey,
                    model: selectedModel
                )
            } catch {
                // 云端识别异常时无缝降级到本地 Vision OCR，同时提示错误摘要
                var fallback = await analyzeWithLocalAppleVision(uprightImage: uprightImage)
                fallback.statusMessage = "AI 云端识别未就绪（\(error.localizedDescription)），已使用本地文字识别，请核对指针秒数"
                return fallback
            }
        } else {
            return await analyzeWithLocalAppleVision(uprightImage: uprightImage)
        }
    }

    // MARK: - Gemini Interactions REST API (v1beta / 2026-05-20)

    private static func analyzeWithGeminiInteractionsAPI(
        uprightImage: UIImage,
        apiKey: String,
        model: String
    ) async throws -> WatchVisionAnalysis {
        let resized = PhotoStorageService.normalizeOrientation(uprightImage, maxPixelDimension: 1080)
        guard let jpegData = resized.jpegData(compressionQuality: 0.84) else {
            throw NSError(domain: "GeminiWatchVision", code: -1, userInfo: [NSLocalizedDescriptionKey: "图片压缩失败"])
        }
        let base64Image = jpegData.base64EncodedString()

        let prompt = """
        你是一位资深瑞士与日本高级机械腕表鉴定师与精密读时专家。请仔细观察这张腕表照片并提取以下信息：
        1. 腕表身份识别：观察表盘 Logo、系列铭文、指针形状（如奔驰针、雪花针、阔箭针、太妃针）、表圈刻度（如 24 小时固定钢圈、陶瓷潜水圈、测速计 Tachymeter）、日历放大镜等特征，给出最准确的中文常见表款名称作为 `watch_title`（例如："劳力士 探险家型 II"、"劳力士 潜航者型黑水鬼"、"欧米茄 超霸专业月球表"、"帝舵 碧湾 1958"、"万国 葡萄牙计时"、"浪琴 康卡斯潜水"、"冠蓝狮 雪花盘"）。若只能确定品牌无法确定具体系列，只填品牌中文名；若完全看不出品牌，返回空字符串。
        2. 表盘指针精确读时（12 小时制）：
           - 仔细区分【时针】（较短）、【分针】（较长）与【正常走时秒针】（细长中置秒针，或小三针/计时表盘上的独立常动小秒针）。
           - 注意：切勿把 GMT 24 小时副针（例如探险家型 II 的橙色大箭头 24 小时针）或停在 12 点位的计时码表大秒针误认为当前走时时针或秒针！
           - `hour` 范围 1~12，`minute` 范围 0~59，`second` 范围 0.0~59.5（精确到 0.5 秒）。
        3. 表盘主体特写定位：给出圆形/方形表盘（包含外圈表圈 Bezel）在整张图中的归一化中心坐标 `dial_center_x` (0.0~1.0)、`dial_center_y` (0.0~1.0) 以及归一化半径 `dial_radius` (0.05~0.5)。
        """

        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "is_watch_detected": ["type": "boolean"],
                "watch_title": ["type": "string", "description": "中文表款名称，如：劳力士 探险家型 II"],
                "brand": ["type": "string", "description": "品牌中英文，如：劳力士 Rolex"],
                "model_reference": ["type": "string", "description": "系列或参考型号特征，如：Explorer II Ref.226570 白盘"],
                "time_readable": ["type": "boolean"],
                "hour": ["type": "integer", "description": "12小时制时针读数 1-12"],
                "minute": ["type": "integer", "description": "分针读数 0-59"],
                "second": ["type": "number", "description": "秒针读数 0.0-59.5"],
                "dial_center_x": ["type": "number", "description": "表盘中心归一化横坐标 0.0-1.0"],
                "dial_center_y": ["type": "number", "description": "表盘中心归一化纵坐标 0.0-1.0"],
                "dial_radius": ["type": "number", "description": "表盘包含表圈的归一化半径 0.1-0.5"],
                "confidence_note": ["type": "string", "description": "简短读时与鉴定说明"]
            ],
            "required": [
                "is_watch_detected",
                "watch_title",
                "brand",
                "model_reference",
                "time_readable",
                "hour",
                "minute",
                "second",
                "dial_center_x",
                "dial_center_y",
                "dial_radius",
                "confidence_note"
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
                    "mime_type": "image/jpeg"
                ]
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
        request.timeoutInterval = 22.0
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2026-05-20", forHTTPHeaderField: "Api-Revision")
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let errBody = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(
                domain: "GeminiWatchVision",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(errBody.prefix(120))"]
            )
        }

        guard let jsonText = extractOutputText(fromInteractionJSON: data),
              let payloadData = jsonText.data(using: .utf8) else {
            throw NSError(domain: "GeminiWatchVision", code: -2, userInfo: [NSLocalizedDescriptionKey: "响应解析为空"])
        }

        let decoded = try JSONDecoder().decode(GeminiStructuredPayload.self, from: payloadData)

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

        let summary: String
        if !titleTrimmed.isEmpty && parsedTime != nil {
            summary = "AI 已识别「\(titleTrimmed)」及表显时间，建议放大核对秒针位置"
        } else if parsedTime != nil {
            summary = "AI 已初读指针时间，请放大照片微调确认秒数"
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

    private struct GeminiStructuredPayload: Decodable {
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
    }

    /// 从 Interactions REST JSON 的 `steps`（`model_output` -> `content` -> `text`）或顶层 `output_text` 提取文本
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
        // 取最后一个 model_output step 中的所有 text 拼接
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

    // MARK: - 本地 Apple Vision 表盘铭文 OCR 离线兜底

    private static func analyzeWithLocalAppleVision(uprightImage: UIImage) async -> WatchVisionAnalysis {
        guard let cgImage = uprightImage.cgImage else {
            return WatchVisionAnalysis(
                watchTitle: nil,
                brand: nil,
                modelReference: nil,
                recognizedDialTime: nil,
                suggestedCropRect: nil,
                statusMessage: "未配置 Gemini API Key，请放大照片微调表显时间（可在设置中开启 AI 识别）",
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
            msg = "本地 OCR 识别到表盘铭文「\(title)」（在设置中填入 Gemini Key 可开启 AI 自动指针读时）"
        } else {
            msg = "提示：在右上角「设置」填入 Gemini API Key 可自动读表盘时间与型号；当前可放大微调秒数"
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
            (["ROLEX"], "劳力士蚝式恒动腕表", "劳力士 Rolex", "Oyster Perpetual"),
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
