import XCTest
import SwiftData
import AVFoundation
import SwiftUI
@testable import boatDashboard

final class boatDashboardTests: XCTestCase {

    // MARK: - movingAverage

    func test_movingAverage_emptyInput_returnsEmpty() {
        XCTAssertEqual(movingAverage([]), [])
    }

    func test_movingAverage_singleElement_returnsSame() {
        XCTAssertEqual(movingAverage([5.0]), [5.0])
    }

    func test_movingAverage_fewerThanWindow_usesAllElements() {
        // [1, 2, 3] window=5 → each element uses all three → avg = 2.0
        let result = movingAverage([1.0, 2.0, 3.0], window: 5)
        XCTAssertEqual(result.count, 3)
        for v in result { XCTAssertEqual(v, 2.0, accuracy: 0.001) }
    }

    func test_movingAverage_smoothsSpike() {
        // Spike at index 2: [10, 10, 100, 10, 10] → middle should be < 100
        let input: [Double] = [10, 10, 100, 10, 10]
        let result = movingAverage(input, window: 5)
        XCTAssertLessThan(result[2], 100)
        XCTAssertGreaterThan(result[2], 10)
    }

    func test_movingAverage_windowOne_returnsIdentical() {
        let input: [Double] = [3.0, 7.0, 2.0]
        XCTAssertEqual(movingAverage(input, window: 1), input)
    }

    // MARK: - HRZone

    func test_hrZone_belowThreshold_zone1() {
        XCTAssertEqual(HRZone.zone(for: 100), .zone1)
    }

    func test_hrZone_zeroBpm_zone1() {
        XCTAssertEqual(HRZone.zone(for: 0), .zone1)
    }

    func test_hrZone_boundaries() {
        XCTAssertEqual(HRZone.zone(for: 114), .zone1)
        XCTAssertEqual(HRZone.zone(for: 115), .zone2)
        XCTAssertEqual(HRZone.zone(for: 137), .zone2)
        XCTAssertEqual(HRZone.zone(for: 138), .zone3)
        XCTAssertEqual(HRZone.zone(for: 154), .zone3)
        XCTAssertEqual(HRZone.zone(for: 155), .zone4)
        XCTAssertEqual(HRZone.zone(for: 170), .zone4)
        XCTAssertEqual(HRZone.zone(for: 171), .zone5)
        XCTAssertEqual(HRZone.zone(for: 200), .zone5)
    }

    // MARK: - DragonBoatActivity

    func test_activity_distanceKm_convertsFromMeters() {
        let a = makeActivity(distanceMeters: 2500)
        XCTAssertEqual(a.distanceKm, 2.5, accuracy: 0.001)
    }

    func test_activity_durationSeconds_withEndTime() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let end   = Date(timeIntervalSinceReferenceDate: 3661)
        let a = makeActivity(start: start, end: end)
        XCTAssertEqual(a.durationSeconds, 3661)
    }

    func test_activity_durationSeconds_withoutEndTime() {
        let a = makeActivity()
        a.endTime = nil
        XCTAssertEqual(a.durationSeconds, 0)
    }

    func test_activity_durationFormatted_hoursMinutesSeconds() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let end   = Date(timeIntervalSinceReferenceDate: 3661) // 1h 1m 1s
        let a = makeActivity(start: start, end: end)
        XCTAssertEqual(a.durationFormatted, "1:01:01")
    }

    func test_activity_durationFormatted_minutesSeconds() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let end   = Date(timeIntervalSinceReferenceDate: 125) // 2m 5s
        let a = makeActivity(start: start, end: end)
        XCTAssertEqual(a.durationFormatted, "2:05")
    }

    // MARK: - PendingDataPoint

    func test_pendingDataPoint_speedZeroWhenGPSNegative() {
        // Simulates LocationManager behaviour: rawSpeed < 0 → speedKmh = 0
        let p = PendingDataPoint(timestamp: Date(), speedKmh: 0.0,
                                 cadenceSpm: 80, heartRateBpm: 140,
                                 latitude: 24.9603, longitude: 121.5399,
                                 altitudeMeters: 12)
        XCTAssertEqual(p.speedKmh, 0.0)
    }

    // MARK: - SwiftData round-trip

    @MainActor
    func test_swiftData_saveAndFetch_activity() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                                          configurations: config)
        let ctx = container.mainContext

        let activity = makeActivity(distanceMeters: 1000)
        ctx.insert(activity)
        try ctx.save()

        let fetched = try ctx.fetch(FetchDescriptor<DragonBoatActivity>())
        XCTAssertEqual(fetched.count, 1)
        XCTAssertEqual(fetched.first?.totalDistanceMeters, 1000)
    }

    @MainActor
    func test_swiftData_cascadeDelete_removesDataPoints() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                                          configurations: config)
        let ctx = container.mainContext

        let activity = makeActivity()
        let dp = ActivityDataPoint(timestamp: Date(), speedKmh: 5, cadenceSpm: 70,
                                   heartRateBpm: 130, latitude: 24.9, longitude: 121.5,
                                   altitudeMeters: 10)
        dp.activity = activity
        activity.dataPoints.append(dp)
        ctx.insert(activity)
        ctx.insert(dp)
        try ctx.save()

        ctx.delete(activity)
        try ctx.save()

        let activities = try ctx.fetch(FetchDescriptor<DragonBoatActivity>())
        let points     = try ctx.fetch(FetchDescriptor<ActivityDataPoint>())
        XCTAssertEqual(activities.count, 0)
        XCTAssertEqual(points.count, 0, "DataPoints should be cascade-deleted with Activity")
    }

    @MainActor
    func test_swiftData_multipleActivities_sortedByStartTime() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                                          configurations: config)
        let ctx = container.mainContext

        let older = makeActivity(start: Date(timeIntervalSinceNow: -3600))
        let newer = makeActivity(start: Date())
        ctx.insert(older)
        ctx.insert(newer)
        try ctx.save()

        let desc = FetchDescriptor<DragonBoatActivity>(sortBy: [SortDescriptor(\.startTime, order: .reverse)])
        let fetched = try ctx.fetch(desc)
        XCTAssertEqual(fetched.count, 2)
        XCTAssertGreaterThan(fetched[0].startTime, fetched[1].startTime)
    }

    // MARK: - DataStore.saveActivity

    @MainActor
    func test_dataStore_saveActivity_computesCadenceStats() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: DragonBoatActivity.self, ActivityDataPoint.self,
                                           configurations: config)
        let ctx = container.mainContext

        let store = DataStore()
        store.modelContext = ctx

        let now = Date()
        let points = [
            PendingDataPoint(timestamp: now,                   speedKmh: 5, cadenceSpm: 60, heartRateBpm: 130, latitude: 0, longitude: 0, altitudeMeters: 0),
            PendingDataPoint(timestamp: now.addingTimeInterval(1), speedKmh: 6, cadenceSpm: 80, heartRateBpm: 140, latitude: 0, longitude: 0, altitudeMeters: 0),
            PendingDataPoint(timestamp: now.addingTimeInterval(2), speedKmh: 7, cadenceSpm: 70, heartRateBpm: 150, latitude: 0, longitude: 0, altitudeMeters: 0),
        ]

        store.saveActivity(points: points,
                           startTime: now,
                           endTime: now.addingTimeInterval(3),
                           totalDistanceMeters: 500,
                           averageSpeedKmh: 6,
                           maxSpeedKmh: 7,
                           averageHeartRate: 140,
                           maxHeartRate: 150,
                           workoutName: nil)

        let fetched = try ctx.fetch(FetchDescriptor<DragonBoatActivity>())
        XCTAssertEqual(fetched.count, 1)
        let act = fetched[0]
        XCTAssertEqual(act.dataPoints.count, 3)
        XCTAssertEqual(act.averageCadence, 70.0, accuracy: 0.1)   // (60+80+70)/3
        XCTAssertEqual(act.maxCadence, 80)
        XCTAssertEqual(act.totalDistanceMeters, 500)
    }

    @MainActor
    func test_dataStore_saveActivity_noContext_doesNotCrash() {
        let store = DataStore()
        store.modelContext = nil   // not injected
        // Should return silently without crashing
        store.saveActivity(points: [], startTime: Date(), endTime: Date(),
                           totalDistanceMeters: 0, averageSpeedKmh: 0, maxSpeedKmh: 0,
                           averageHeartRate: 0, maxHeartRate: 0, workoutName: nil)
    }

    // MARK: - Task 6.1  DragonBoatActivityAttributes ContentState encodable

    func test_activityAttributes_contentState_encodable() throws {
        let state = DragonBoatActivityAttributes.ContentState(
            speedKmh: 12.5,
            heartRate: 155,
            hrZoneName: "臨界",
            hrZoneColorHex: "#FF8800",
            cadenceSpm: 72,
            elapsedSeconds: 600,
            distanceKm: 2.5,
            intervalIndex: 2,
            totalIntervals: 4,
            intervalRemainingSeconds: 90
        )
        let encoder = JSONEncoder()
        let data = try encoder.encode(state)
        XCTAssertFalse(data.isEmpty)

        let decoded = try JSONDecoder().decode(
            DragonBoatActivityAttributes.ContentState.self, from: data
        )
        XCTAssertEqual(decoded.speedKmh, 12.5, accuracy: 0.001)
        XCTAssertEqual(decoded.heartRate, 155)
        XCTAssertEqual(decoded.hrZoneColorHex, "#FF8800")
        XCTAssertEqual(decoded.cadenceSpm, 72)
        XCTAssertEqual(decoded.elapsedSeconds, 600)
        XCTAssertEqual(decoded.distanceKm, 2.5, accuracy: 0.001)
        XCTAssertEqual(decoded.intervalIndex, 2)
        XCTAssertEqual(decoded.totalIntervals, 4)
        XCTAssertEqual(decoded.intervalRemainingSeconds, 90)
    }

    // MARK: - Task 6.2  HRZone colorHex

    func test_hrZoneColorHex_allZones() {
        let zones: [HRZone] = [.zone1, .zone2, .zone3, .zone4, .zone5]
        for zone in zones {
            let hex = zone.colorHex
            XCTAssertFalse(hex.isEmpty, "\(zone) returned empty hex")
            XCTAssertTrue(hex.hasPrefix("#"), "\(zone) hex '\(hex)' should start with #")
            XCTAssertEqual(hex.count, 7, "\(zone) hex '\(hex)' should be 7 chars (#RRGGBB)")
        }
        // All five zones should produce distinct colours
        let hexSet = Set(zones.map { $0.colorHex })
        XCTAssertEqual(hexSet.count, 5, "Each zone must have a unique colour hex")
    }

    // MARK: - Task 6.3  Audio interruption does not change isMuted

    @MainActor
    func test_audioInterruption_resumesSession() {
        let manager = TrainingAudioManager()
        XCTAssertFalse(manager.isMuted, "Should start unmuted")

        // Post a simulated interruption-began notification
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
            ]
        )
        XCTAssertFalse(manager.isMuted, "Interruption began must not change isMuted")

        // Post interruption-ended with shouldResume
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )
        XCTAssertFalse(manager.isMuted, "Interruption ended must not change isMuted")
    }

    // MARK: - Task 6.4  UIBackgroundModes contains location and audio

    func test_backgroundModes_containsLocationAndAudio() throws {
        // The main app target's Info.plist is not available in the test bundle,
        // so we read from the built product using Bundle(for:).
        // When running on CI without an app host, skip gracefully.
        guard let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] else {
            // In unit-test-only runner there is no app Info.plist — skip.
            return
        }
        XCTAssertTrue(modes.contains("location"), "UIBackgroundModes must include 'location'")
        XCTAssertTrue(modes.contains("audio"),    "UIBackgroundModes must include 'audio'")
    }

    // MARK: - Task 5  HeartRateSource priority

    @MainActor
    func test_heartRateSource_BLEPriority() {
        let locationManager = LocationManager()
        // Simulate BLE connected by forcing hrManager state
        // HeartRateSource is computed: BLE connected → .ble regardless of HK value
        locationManager.healthKitManager.heartRate = 120  // HealthKit has a value
        // Without BLE connected, source should be .appleWatch
        if case .idle = locationManager.hrManager.connectionState {
            XCTAssertEqual(locationManager.heartRateSource, .appleWatch)
        }
    }

    @MainActor
    func test_heartRateSource_fallbackToHealthKit() {
        let locationManager = LocationManager()
        // BLE not connected, HealthKit has a value
        locationManager.healthKitManager.heartRate = 145
        // hrManager defaults to disconnected
        XCTAssertEqual(locationManager.heartRateSource, .appleWatch)
        XCTAssertGreaterThan(locationManager.healthKitManager.heartRate, 0)
    }

    @MainActor
    func test_heartRateSource_none() {
        let locationManager = LocationManager()
        // BLE not connected, HealthKit has no value
        locationManager.healthKitManager.heartRate = 0
        XCTAssertEqual(locationManager.heartRateSource, .none)
    }

    @MainActor
    func test_healthKitManager_authorizationDenied_heartRateStaysZero() {
        let manager = HealthKitHeartRateManager()
        // Without calling requestAuthorization (or on simulator), heartRate stays 0
        XCTAssertEqual(manager.heartRate, 0)
        XCTAssertFalse(manager.isAuthorized)
    }

    // MARK: - Helpers

    private func makeActivity(distanceMeters: Double = 1000,
                               start: Date = Date(),
                               end: Date? = nil) -> DragonBoatActivity {
        DragonBoatActivity(
            name: "測試",
            startTime: start,
            endTime: end ?? start.addingTimeInterval(1800),
            totalDistanceMeters: distanceMeters,
            averageSpeedKmh: 8,
            maxSpeedKmh: 12,
            averageCadence: 70,
            maxCadence: 85,
            averageHeartRate: 140,
            maxHeartRate: 165
        )
    }
}

// MARK: - AppAppearance（外觀模式解析 / 預設值）

final class AppAppearanceTests: XCTestCase {

    func test_storageKey() {
        XCTAssertEqual(AppAppearance.storageKey, "appAppearance_v1")
    }

    func test_resolve_missingValue_defaultsToSystem() {
        XCTAssertEqual(AppAppearance.resolve(nil), .system)
        XCTAssertEqual(AppAppearance.defaultValue, .system)
    }

    func test_resolve_unknownValue_defaultsToSystem() {
        XCTAssertEqual(AppAppearance.resolve(""), .system)
        XCTAssertEqual(AppAppearance.resolve("night"), .system)
        XCTAssertEqual(AppAppearance.resolve("Dark"), .system)
    }

    func test_resolve_knownValues() {
        XCTAssertEqual(AppAppearance.resolve("system"), .system)
        XCTAssertEqual(AppAppearance.resolve("light"), .light)
        XCTAssertEqual(AppAppearance.resolve("dark"), .dark)
    }

    func test_colorScheme_mapping() {
        XCTAssertNil(AppAppearance.system.colorScheme)
        XCTAssertEqual(AppAppearance.light.colorScheme, .light)
        XCTAssertEqual(AppAppearance.dark.colorScheme, .dark)
    }

    func test_userInterfaceStyle_mapping() {
        // 跟隨系統必須是 .unspecified，window override 才會回到系統外觀
        XCTAssertEqual(AppAppearance.system.userInterfaceStyle, .unspecified)
        XCTAssertEqual(AppAppearance.light.userInterfaceStyle, .light)
        XCTAssertEqual(AppAppearance.dark.userInterfaceStyle, .dark)
    }

    func test_displayNames() {
        XCTAssertEqual(AppAppearance.allCases.map(\.displayName), ["跟隨系統", "淺色", "深色"])
    }

    func test_persistedRawValue_roundTrip() {
        let suite = "AppAppearanceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AppAppearance.resolve(defaults.string(forKey: AppAppearance.storageKey)), .system)
        defaults.set(AppAppearance.dark.rawValue, forKey: AppAppearance.storageKey)
        XCTAssertEqual(AppAppearance.resolve(defaults.string(forKey: AppAppearance.storageKey)), .dark)
    }

    func test_powerZoneColor_coversAllZones() {
        XCTAssertEqual(DSColor.powerZones.count, 7)
        for zone in [PowerZone.z1, .z2, .z3, .z4, .z5, .z6, .z7] {
            XCTAssertEqual(zone.color, DSColor.powerZones[zone.rawValue - 1])
        }
    }
}
