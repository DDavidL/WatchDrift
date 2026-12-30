# 时差计（WatchDrift）— 机械表走时误差测算 iOS 原生应用

基于 **SwiftUI + SwiftData + AVFoundation + Swift Charts + Network (SNTP) + Gemini Multimodal API / Apple Vision** 构建的原生 iOS 机械表走时日差测算工程（零第三方库依赖，Xcode 打开即编译）。

---

## 一、核心方案细化与设计亮点

1. **首页双态与卡片设计 (`HomeView`)**
   - **空状态（无记录）**：居中呈现机械表刻度视觉徽章、顶部 `0.1s` 级实时跳动的网络原子钟状态胶囊，以及醒目的香槟金 **「添加新测算记录」** 主按钮。
   - **有记录状态**：
     - 顶部支持按 **腕表表盒归档** 快捷筛选（可查看同一块表历史多轮测算的平均日差）。
     - 每张记录卡片清晰展示：**表盘特写镜头**（带金属表圈质感描边）、**腕表标题**（如 `劳力士 探险家型 II`）、**起始日期** 以及 **误差值区域**：
       - **尚无误差值（仅拍了第 1 张起始照片）**：在误差值处展示醒目可点击的 **「拍摄表盘计算误差」** 按钮（点击直接拉起相机追加第 2 张采样）。
       - **已有误差值（≥2 张照片）**：醒目展示 **平均日差（如 `+1.8 秒/天`）**、**COSC 天文台等级徽章**、**累计总误差（如 `累计 +5.0 秒`）**，并附带 **「再拍测差」** 快捷入口。

2. **光学快门瞬间锁定网络原子钟时间 (`NTPClockService` + `WatchCameraManager`)**
   - 启动时通过 UDP 向 `time.apple.com` / `ntp.aliyun.com` / `time.cloudflare.com` / `pool.ntp.org` 发起 **SNTP v4** 授时校准（若局域网屏蔽 UDP 123 端口则自动降级为 HTTPS `Date` 头授时），并锚定系统单调时钟 `systemUptime`，彻底消除手机本地时间偏差与中途改时干扰。
   - 在 `AVCapturePhotoCaptureDelegate.photoOutput(_:willCapturePhotoFor:)` **光学快门真正开启曝光的那一毫秒** 锁定原子钟时间，消除后续图像编码延迟。
   - 取景器提供圆形表盘对准环、点击对焦防反光测光，以及 **`2x 微距推荐`** 焦段切换（避免手机贴近拍摄遮挡光线在蓝宝石表镜上投下阴影）。

3. **AI 表款识别、表盘特写自动裁剪与高倍放大微调 (`GeminiWatchVisionService` + `CaptureReviewView`)**
   - **云端多模态识别**：配置 Gemini API Key 后，自动调用 `gemini-helium`（支持切换 `gemini-4-neon` / `gemini-4-carbon`）识别腕表品牌与具体型号作为标题（如 `劳力士 探险家型 II`，并专门针对探险家二橙色 24h GMT 副针、计时大秒针做了防误读提示）、自动定位表盘圆心裁剪高清特写、初读表盘时分秒。
   - **离线本地兜底**：未配置 API Key 或离线时，自动启用 iOS 原生 `Vision` (`VNRecognizeTextRequest`) 读取表盘英文铭文（如 `ROLEX EXPLORER II`、`OMEGA SPEEDMASTER` 等）自动映射为中文表款标题。
   - **高倍放大 + `±0.5s` 触感微调**：定格照片支持 `1x ~ 6x` 双指缩放拖拽核对秒针位置，配合 `-5s / -1s / -0.5s / +0.5s / +1s / +5s` 步进按钮与「对齐快门时分秒」快捷按钮，2 秒内即可将读数精度锁定在 `0.5 秒` 内。

4. **12 小时制圆周相位解缠算法与多维趋势图 (`DriftCalculator` + `SessionDetailView`)**
   - 自动处理 12 小时表盘跨正午/午夜循环折叠（`[-21600s, +21600s)` 圆周有符号最短差）：**即使起始拍摄时手表并未对准标准时间（甚至快慢几分钟或处于异地时区），也无需先调表即可 100% 精确算出真实走时误差**。
   - 详情页内置 Apple **Swift Charts** 走时趋势图，支持切换 **「累计误差曲线 (秒)」** 与 **「分段日差波动 (秒/天，含 COSC `-4 ~ +6 s/d` 绿色天文台达标带)」**，当采样 ≥3 次时额外计算最小二乘线性回归拟合日差，并支持对任意历史照片事后修正读数自动重算。

5. **超 10 天长间隔智能新建引导**
   - 当同一条记录最新拍摄时间距上一张照片超过 **10 天**（可在设置中按 `3~30 天` 自定义）时，实时预览卡片会高亮提醒，且点击保存时弹出贴心选项：
     - **「以此照片创建新记录测算误差（推荐）」**：**无需重拍**，直接将刚才拍下的照片、原子钟时刻、表显读数与该腕表归档一键保存为全新记录的起点！
     - **「仍继续追加到当前记录」**：确认手表期间一直正常走时未停走时继续累加。

---

## 二、目录结构

```text
WatchDrift/
├── WatchDrift.xcodeproj/             # 标准 Xcode 工程与共享编译 Scheme
└── WatchDrift/
    ├── Info.plist                    # 中文显示名「时差计」与相机权限说明
    ├── App/
    │   └── WatchDriftApp.swift       # SwiftData 容器初始化与生命周期自动原子钟校准
    ├── Models/
    │   ├── DialTime.swift            # 12小时制 0.5s 精度表显时间与归一化表盘裁剪框
    │   ├── HorologyStandard.swift    # COSC/超卓天文台评级与走时报告数据结构
    │   └── WatchModels.swift         # WatchArchive / TrackingSession / WatchSnapshot
    ├── Services/
    │   ├── NTPClockService.swift     # SNTP v4 UDP 网络原子钟 + 单调时钟锚定
    │   ├── DriftCalculator.swift     # 12h 相位解缠测差引擎、线性回归与超 10 天检测
    │   ├── PhotoStorageService.swift # EXIF 正向矫正、表盘特写裁剪与 NSCache 图片存储
    │   ├── GeminiWatchVisionService.swift # Gemini Interactions API + Apple Vision OCR
    │   ├── WatchCameraManager.swift  # AVFoundation 光学快门锁时相机 + 模拟器仿真表盘
    │   ├── KeychainService.swift     # iOS 系统钥匙串安全保存 API Key
    │   └── DemoDataGenerator.swift   # 一键演示数据生成器
    ├── Utilities/
    │   └── Theme.swift               # 高级制表深色香槟金视觉主题与数值格式化
    ├── Views/
    │   ├── Components/               # AtomicClockBadge, DialCloseupView, 高倍缩放检视器
    │   ├── Home/HomeView.swift       # 首页空状态、最近记录卡片与表盒归档筛选栏
    │   ├── Capture/                  # 相机取景器、定格放大微调确认页与滚轮选择器
    │   ├── Session/SessionDetailView.swift # 误差看板、Swift Charts 趋势图与时间轴
    │   ├── Archive/WatchArchiveViews.swift # 腕表表盒多轮测算汇总对比
    │   └── Settings/SettingsView.swift     # 授时校准、Gemini Key 与测算策略设置
    └── Resources/Assets.xcassets/    # 1024x1024 定制机械表图标与主题色
```

---

## 三、在 Mac 上用 Xcode 编译安装到 iPhone 步骤

1. **打开工程**：在 Mac 上双击打开 `WatchDrift/WatchDrift.xcodeproj`（支持 Xcode 15 / Xcode 16 及以上，目标系统 **iOS 17.0+**，无任何第三方 SPM 依赖下载等待）。
2. **配置开发者签名（Signing）**：
   - 在左侧导航栏点击顶层蓝色 `WatchDrift` 工程图标 → 选择 Targets 下的 `WatchDrift` → 切换到 **Signing & Capabilities** 标签页。
   - 勾选 **Automatically manage signing**。
   - 在 **Team** 下拉框选择你的 Apple ID（个人免费 Apple ID 或付费开发者账号均可）。
   - 将 **Bundle Identifier** 修改为你个人唯一的标识（例如 `com.你的名字.watchdrift`）。
3. **连接真机运行**：
   - 用数据线连接 iPhone（或在同局域网无线连接），在 Xcode 顶部设备栏选择你的 iPhone，按下 **`Cmd + R`** 编译安装。
   - *首次使用个人免费证书提示*：若 iPhone 提示“不受信任的开发者”，前往 iPhone **「设置 → 通用 → VPN 与设备管理」** 信任你的开发者证书，并在 **「设置 → 隐私与安全性 → 开发者模式」** 开启开发者模式即可。
   - *无真机快速体验*：工程内置了**模拟器高仿真极地白探险家二机械表盘渲染器**与 `+1天 / +3天 / +12天(超10天提醒)` 时间跨度联调面板，在 Mac 上直接选任意 iPhone Simulator 按 `Cmd + R` 即可完整测试全部流程！
4. **开启 AI 自动表款与读时（可选）**：
   - 打开 App 右上角 **「设置」**，粘贴从 Google AI Studio 获取的 Gemini API Key（加密保存在系统 Keychain 中，默认使用高速 `gemini-helium` 模型）。
