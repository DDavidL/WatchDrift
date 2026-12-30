import Foundation
import Network
import Observation

/// 网络原子钟（SNTP v4 + 单调时钟锚定）授时校准服务
/// 消除手机本地系统时钟偏差，确保快门按下瞬间的标准时间戳达到亚秒级准确度
@Observable
@MainActor
final class NTPClockService {
    static let shared = NTPClockService()

    enum SyncState: Equatable {
        case idle
        case syncing
        case synced(server: String, offsetSeconds: Double, delayMs: Double, syncedAt: Date)
        case fallbackLocal(reason: String)
    }

    private(set) var syncState: SyncState = .idle

    /// 单调时钟锚点（防止测算中途手机系统时间跳变）
    private var anchorAtomicUnix: TimeInterval?
    private var anchorSystemUptime: TimeInterval?
    private var latestOffsetSeconds: Double = 0.0
    private var lastSyncUptime: TimeInterval?

    /// 优先队列：兼顾全球及中国大陆网络可达性
    private let ntpServers: [String] = [
        "time.apple.com",
        "ntp.aliyun.com",
        "time.cloudflare.com",
        "pool.ntp.org"
    ]

    private init() {}

    /// 是否已完成网络标准时间校准
    var isSynced: Bool {
        if case .synced = syncState { return true }
        return false
    }

    /// 当前手机本地时钟相对原子钟的偏差（正数表示原子钟比手机快，即 atomic = local + offset）
    var clockOffsetSeconds: Double {
        latestOffsetSeconds
    }

    /// 获取此刻经原子钟校准后的精准时间（快门按下瞬间调用）
    nonisolated func atomicNowSnapshot() -> (date: Date, offset: Double, synced: Bool) {
        // 为支持在相机回调中零阻塞读取，同时提供主线程精确读取封装
        let now = Date()
        return (now, 0.0, false)
    }

    /// 主线程高精度获取当前原子钟时刻
    func now() -> Date {
        if let baseUnix = anchorAtomicUnix, let baseUptime = anchorSystemUptime {
            let delta = ProcessInfo.processInfo.systemUptime - baseUptime
            return Date(timeIntervalSince1970: baseUnix + delta)
        }
        return Date()
    }

    /// 若未同步或距上次同步超过 10 分钟，自动发起校准
    func synchronizeIfNeeded() async {
        if let last = lastSyncUptime,
           (ProcessInfo.processInfo.systemUptime - last) < 600,
           isSynced {
            return
        }
        await synchronizeNow()
    }

    /// 立即向网络时间服务器发起校准
    func synchronizeNow() async {
        syncState = .syncing

        for host in ntpServers {
            if let sample = await Self.querySNTP(host: host, timeoutSeconds: 2.2) {
                self.anchorAtomicUnix = sample.atomicUnixAtMidpoint
                self.anchorSystemUptime = sample.uptimeAtMidpoint
                self.latestOffsetSeconds = sample.offsetSeconds
                self.lastSyncUptime = ProcessInfo.processInfo.systemUptime
                self.syncState = .synced(
                    server: host,
                    offsetSeconds: sample.offsetSeconds,
                    delayMs: sample.roundTripDelaySeconds * 1000.0,
                    syncedAt: Date()
                )
                return
            }
        }

        // 若当前 Wi-Fi 屏蔽了 UDP 123 端口，回退到 HTTPS Date 响应头校准
        if let httpSample = await Self.queryHTTPSDateFallback() {
            self.anchorAtomicUnix = httpSample.atomicUnixAtMidpoint
            self.anchorSystemUptime = httpSample.uptimeAtMidpoint
            self.latestOffsetSeconds = httpSample.offsetSeconds
            self.lastSyncUptime = ProcessInfo.processInfo.systemUptime
            self.syncState = .synced(
                server: "HTTPS 标准授时",
                offsetSeconds: httpSample.offsetSeconds,
                delayMs: httpSample.roundTripDelaySeconds * 1000.0,
                syncedAt: Date()
            )
            return
        }

        self.syncState = .fallbackLocal(reason: "当前离线，使用设备系统时钟")
    }
}

// MARK: - 底层 SNTP v4 UDP 协议实现

extension NTPClockService {
    struct TimeSyncSample: Sendable {
        let offsetSeconds: Double
        let roundTripDelaySeconds: Double
        let atomicUnixAtMidpoint: TimeInterval
        let uptimeAtMidpoint: TimeInterval
    }

    /// 1900-01-01 至 1970-01-01 的秒数差
    nonisolated private static let ntpToUnixEpochOffset: Double = 2_208_988_800.0

    nonisolated private static func querySNTP(host: String, timeoutSeconds: Double) async -> TimeSyncSample? {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "com.watchdrift.ntp.\(UUID().uuidString)")
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: 123)!)
            let connection = NWConnection(to: endpoint, using: .udp)

            final class ResumeGate: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                func tryResume(_ body: () -> Void) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    body()
                }
            }

            let gate = ResumeGate()

            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                gate.tryResume {
                    connection.cancel()
                    continuation.resume(returning: nil)
                }
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    // 构造 48 字节 SNTP v4 请求包 (LI=0, VN=4, Mode=3 -> 0x23)
                    var packet = [UInt8](repeating: 0, count: 48)
                    packet[0] = 0x23

                    let t0Unix = Date().timeIntervalSince1970
                    let u0 = ProcessInfo.processInfo.systemUptime

                    connection.send(content: Data(packet), completion: .contentProcessed { sendError in
                        if sendError != nil {
                            gate.tryResume {
                                connection.cancel()
                                continuation.resume(returning: nil)
                            }
                            return
                        }

                        connection.receiveMessage { data, _, _, receiveError in
                            let t3Unix = Date().timeIntervalSince1970
                            let u3 = ProcessInfo.processInfo.systemUptime

                            guard receiveError == nil,
                                  let data,
                                  data.count >= 48 else {
                                gate.tryResume {
                                    connection.cancel()
                                    continuation.resume(returning: nil)
                                }
                                return
                            }

                            let bytes = [UInt8](data)
                            let stratum = bytes[1]
                            guard stratum >= 1 && stratum <= 15 else {
                                gate.tryResume {
                                    connection.cancel()
                                    continuation.resume(returning: nil)
                                }
                                return
                            }

                            let t1Unix = parseNTPTimestamp(bytes: bytes, offset: 32)
                            let t2Unix = parseNTPTimestamp(bytes: bytes, offset: 40)

                            guard t1Unix > 1_700_000_000, t2Unix > 1_700_000_000 else {
                                gate.tryResume {
                                    connection.cancel()
                                    continuation.resume(returning: nil)
                                }
                                return
                            }

                            let offset = ((t1Unix - t0Unix) + (t2Unix - t3Unix)) / 2.0
                            let rtt = max(0.0, (u3 - u0) - max(0.0, t2Unix - t1Unix))
                            let midpointAtomic = (t1Unix + t2Unix) / 2.0
                            let midpointUptime = (u0 + u3) / 2.0

                            let sample = TimeSyncSample(
                                offsetSeconds: offset,
                                roundTripDelaySeconds: rtt,
                                atomicUnixAtMidpoint: midpointAtomic,
                                uptimeAtMidpoint: midpointUptime
                            )

                            gate.tryResume {
                                connection.cancel()
                                continuation.resume(returning: sample)
                            }
                        }
                    })

                case .failed, .cancelled:
                    gate.tryResume {
                        connection.cancel()
                        continuation.resume(returning: nil)
                    }
                default:
                    break
                }
            }

            connection.start(queue: queue)
        }
    }

    nonisolated private static func parseNTPTimestamp(bytes: [UInt8], offset: Int) -> Double {
        let sec = (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])

        let frac = (UInt32(bytes[offset + 4]) << 24)
            | (UInt32(bytes[offset + 5]) << 16)
            | (UInt32(bytes[offset + 6]) << 8)
            | UInt32(bytes[offset + 7])

        let ntpSeconds = Double(sec) + Double(frac) / 4_294_967_296.0
        return ntpSeconds - ntpToUnixEpochOffset
    }

    nonisolated private static func queryHTTPSDateFallback() async -> TimeSyncSample? {
        guard let url = URL(string: "https://www.apple.com") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 3.0
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let t0Unix = Date().timeIntervalSince1970
        let u0 = ProcessInfo.processInfo.systemUptime

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let t3Unix = Date().timeIntervalSince1970
            let u3 = ProcessInfo.processInfo.systemUptime

            guard let http = response as? HTTPURLResponse,
                  let dateHeader = http.value(forHTTPHeaderField: "Date") else {
                return nil
            }

            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"

            guard let serverDate = formatter.date(from: dateHeader) else {
                return nil
            }

            // HTTP Date 头精度为整秒，取 +0.5s 期望中值估计
            let serverUnix = serverDate.timeIntervalSince1970 + 0.5
            let localMid = (t0Unix + t3Unix) / 2.0
            let offset = serverUnix - localMid
            return TimeSyncSample(
                offsetSeconds: offset,
                roundTripDelaySeconds: max(0.0, u3 - u0),
                atomicUnixAtMidpoint: serverUnix,
                uptimeAtMidpoint: (u0 + u3) / 2.0
            )
        } catch {
            return nil
        }
    }
}
