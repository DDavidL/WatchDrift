import SwiftUI
import SwiftData

@main
struct WatchDriftApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var ntpClock = NTPClockService.shared

    var sharedModelContainer: ModelContainer = {
        let schema = Schema([
            WatchArchive.self,
            TrackingSession.self,
            WatchSnapshot.self
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        do {
            return try ModelContainer(for: schema, configurations: [config])
        } catch {
            fatalError("无法初始化 SwiftData 数据库容器: \(error)")
        }
    }()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environment(ntpClock)
                .preferredColorScheme(.dark)
                .tint(HorologyTheme.champagneGold)
                .task {
                    await ntpClock.synchronizeIfNeeded()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        Task {
                            await ntpClock.synchronizeIfNeeded()
                        }
                    }
                }
        }
        .modelContainer(sharedModelContainer)
    }
}
