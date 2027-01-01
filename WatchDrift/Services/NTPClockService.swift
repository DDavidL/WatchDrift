import Foundation
import Network
import Observation

/// 网络原子钟（SNTP v4 + ContinuousClock 连续单调时钟锚定）授时校准服务
/// 注意：iOS 上 ProcessInfo.systemUptime 在锁屏休眠期间会暂停计时，因此必须使用跨休眠连续递增的 ContinuousClock，
/// 并与 (Date() + latestOffsetSeconds) 做实时一致性保护，彻底消除锁屏唤醒后快门时间戳滞后问题。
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

    /// 跨休眠连续递增时钟锚点
    private var anchorAtomicUnix: TimeInterval?
    private var anchorContinuousInstant: ContinuousClock.Instant?
    private var latestOffsetSeconds: Double = 0.0
    private var lastSyncInstant: ContinuousClock.Instant?

    /// 优先队列：兼顾全球及中国大陆极速授时（阿里云与 Apple NTP）
    private let ntpServers: [String] = [
        "ntp.aliyun.com",
        "time.apple.com",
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

    /// 主线程高精度获取当前原子钟时刻
    func now() -> Date {
        let offsetAdjustedSystemNow = Date().addingTimeInterval(latestOffsetSeconds)
        if let baseUnix = anchorAtomicUnix, let baseInstant = anchorContinuousInstant {
            let elapsed = Self.secondsBetween(baseInstant, and: ContinuousClock.now)
            let continuousDate = Date(timeIntervalSince1970: baseUnix + elapsed)
            // 双重校验：正常情况下两者误差 < 0.05s；若极端系统休眠唤醒导致偏差 > 1.5s，优先信任 offset 校准后的系统硬件实时钟(RTC)
            if abs(continuousDate.timeIntervalSince(offsetAdjustedSystemNow)) <= 1.5 {
                return continuousDate
            }
        }
        return offsetAdjustedSystemNow
    }

    /// 若未同步或距上次同步超过 5 分钟，自动发起校准
    func synchronizeIfNeeded() async {
        if let last = lastSyncInstant,
           Self.secondsBetween(last, and: ContinuousClock.now) < 300,
           isSynced {
            return
        }
        await synchronizeNow()
    }

    /// 立即向网络时间服务器发起校准
    func synchronizeNow() async {
        syncState = .syncing

        for host in ntpServers {
            if let sample = await Self.querySNTP(host: host, timeoutSeconds: 2.0) {
                self.anchorAtomicUnix = sample.atomicUnixAtMidpoint
                self.anchorContinuousInstant = sample.instantAtMidpoint
                self.latestOffsetSeconds = sample.offsetSeconds
                self.lastSyncInstant = ContinuousClock.now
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
            self.anchorContinuousInstant = httpSample.instantAtMidpoint
            self.latestOffsetSeconds = httpSample.offsetSeconds
            self.lastSyncInstant = ContinuousClock.now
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

    nonisolated private static func secondsBetween(
        _ start: ContinuousClock.Instant,
        and end: ContinuousClock.Instant
    ) -> Double {
        let d = start.duration(to: end)
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
}

// MARK: - 底层 SNTP v4 UDP 协议实现

extension NTPClockService {
    struct TimeSyncSample: Sendable {
        let offsetSeconds: Double
        let roundTripDelaySeconds: Double
        let atomicUnixAtMidpoint: TimeInterval
        let instantAtMidpoint: ContinuousClock.Instant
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
                    var packet = [UInt8](repeating: 0, count: 48)
                    packet[0] = 0x23

                    let t0Unix = Date().timeIntervalSince1970
                    let u0 = ContinuousClock.now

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
                            let u3 = ContinuousClock.now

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

                            let localSpan = secondsBetween(u0, and: u3)
                            let offset = ((t1Unix - t0Unix) + (t2Unix - t3Unix)) / 2.0
                            let rtt = max(0.0, localSpan - max(0.0, t2Unix - t1Unix))
                            let midpointAtomic = (t1Unix + t2Unix) / 2.0
                            let midpointInstant = u0.advanced(by: .seconds(localSpan / 2.0))

                            let sample = TimeSyncSample(
                                offsetSeconds: offset,
                                roundTripDelaySeconds: rtt,
                                atomicUnixAtMidpoint: midpointAtomic,
                                instantAtMidpoint: midpointInstant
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
        let u0 = ContinuousClock.now

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let u3 = ContinuousClock.now
            let t3Unix = Date().timeIntervalSince1970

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

            let localSpan = secondsBetween(u0, and: u3)
            let serverUnix = serverDate.timeIntervalSince1970 + 0.5
            let localMid = (t0Unix + t3Unix) / 2.0
            let offset = serverUnix - localMid
            return TimeSyncSample(
                offsetSeconds: offset,
                roundTripDelaySeconds: max(0.0, localSpan),
                atomicUnixAtMidpoint: serverUnix,
                instantAtMidpoint: u0.advanced(by: .seconds(localSpan / 2.0))
            )
        } catch {
            return nil
        }
    }
}
