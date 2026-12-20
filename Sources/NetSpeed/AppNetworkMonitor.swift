import Foundation
import AppKit

struct ChildSpeedInfo {
    let name: String
    let bytesPerSec: Double
}

struct ChildTrafficInfo {
    let name: String
    let totalBytes: UInt64
}

struct AppSpeedInfo {
    let id: String
    let name: String
    let icon: NSImage?
    let bytesPerSec: Double
    let children: [ChildSpeedInfo]
}

struct AppTrafficInfo {
    let id: String
    let name: String
    let icon: NSImage?
    let totalBytes: UInt64
    let children: [ChildTrafficInfo]
}

enum TrafficRange {
    case today
    case month
}

struct TrafficChartPoint {
    let date: Date
    let totalBytes: UInt64
}

final class AppNetworkMonitor {
    static let shared = AppNetworkMonitor()

    private static let systemServicesID = ProcessIdentityResolver.systemServicesID
    private static let systemServicesName = ProcessIdentityResolver.systemServicesDisplayName
    private static let nfsServiceID = ProcessIdentityResolver.nfsServiceID
    private static let nfsServiceName = ProcessIdentityResolver.nfsServiceDisplayName
    private static let maxPersistedChildrenPerIdentity = 20
    private let identityResolver = ProcessIdentityResolver()
    
    private var timer: Timer?
    private var pollingInterval: TimeInterval = 3
    private var previousProcessBytes: [Int32: (inBytes: UInt64, outBytes: UInt64)] = [:]
    private var previousKernelSocketBytes: [String: (inBytes: UInt64, outBytes: UInt64)] = [:]
    private var previousTime: Date = Date()
    private var isPolling = false
    
    // Stable Process Identity -> Real-time Speed (Bytes / sec)
    private(set) var realtimeSpeeds: [String: Double] = [:]
    // Stable Process Identity -> (Child Detail Label -> Real-time Speed)
    private var realtimeChildSpeeds: [String: [String: Double]] = [:]
    // Stable Process Identity -> App Icon
    private(set) var appIcons: [String: NSImage] = [:]
    // Stable Process Identity -> Display Name
    private var identityDisplayNames: [String: String] = [:]
    // Stable Process Identity -> Current Calendar Month Cumulative Bytes
    private(set) var monthlyUsage: [String: UInt64] = [:]
    // Stable Process Identity -> (Child Detail Label -> Monthly Cumulative Bytes)
    private var monthlyChildUsage: [String: [String: UInt64]] = [:]
    // Stable Process Identity -> Today's Cumulative Bytes
    private(set) var dailyUsage: [String: UInt64] = [:]
    // Stable Process Identity -> (Child Detail Label -> Daily Cumulative Bytes)
    private var dailyChildUsage: [String: [String: UInt64]] = [:]
    // Local hour start timestamp -> Cumulative Bytes
    private var hourlyUsage: [String: UInt64] = [:]
    
    private let defaults = UserDefaults.standard
    private let cycleStartDateKey = "NetSpeed_CycleStartDate"
    private let monthlyUsageKey = "NetSpeed_MonthlyUsage"
    private let monthlyChildUsageKey = "NetSpeed_MonthlyChildUsage_V1"
    private let monthStartDateKey = "NetSpeed_MonthStartDate_V3"
    private let dayStartDateKey = "NetSpeed_DayStartDate_V3"
    private let dailyUsageKey = "NetSpeed_DailyUsage_V3"
    private let dailyChildUsageKey = "NetSpeed_DailyChildUsage_V1"
    private let hourlyUsageKey = "NetSpeed_HourlyUsage_V3"
    private let identityDisplayNamesKey = "NetSpeed_IdentityDisplayNames_V1"
    private let stableIdentityMigrationKey = "NetSpeed_StableIdentityMigration_V1"
    private let legacyIdentityCleanupMigrationKey = "NetSpeed_LegacyIdentityCleanup_V1"
    private let kernelNFSMigrationKey = "NetSpeed_KernelNFSMigration_V1"
    private let recalibratedKey = "NetSpeed_Recalibrated_V2"
    private let calendar = Calendar.autoupdatingCurrent

    private init() {
        loadUsage()
        checkAndResetCycles()
        
        // One-time recalibration to clear corrupted development restart inflation
        if !defaults.bool(forKey: recalibratedKey) {
            resetMonth(startDate: startOfMonth(containing: Date()))
            defaults.set(true, forKey: recalibratedKey)
        }

        migrateLegacyV3UsageIfNeeded()
        migrateLegacySharedWebKitAndRefreshDisplayNamesIfNeeded()
    }
    
    func startMonitoring() {
        guard timer == nil else { return }
        installPollingTimer(interval: pollingInterval, pollImmediately: true)
    }
    
    func stopMonitoring() {
        timer?.invalidate()
        timer = nil
        saveUsage(includeIdentityMetadata: true)
    }

    func setDashboardVisible(_ isVisible: Bool) {
        let interval: TimeInterval = isVisible ? 1 : 3
        guard interval != pollingInterval else { return }
        pollingInterval = interval
        guard timer != nil else { return }
        installPollingTimer(interval: interval, pollImmediately: isVisible)
    }

    private func installPollingTimer(interval: TimeInterval, pollImmediately: Bool) {
        timer?.invalidate()
        let newTimer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.pollNettopAsync()
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
        if pollImmediately {
            pollNettopAsync()
        }
    }
    
    private func checkAndResetCycles() {
        let now = Date()

        let currentMonthStart = startOfMonth(containing: now)
        if let savedMonthStart = defaults.object(forKey: monthStartDateKey) as? Date {
            if !calendar.isDate(savedMonthStart, equalTo: currentMonthStart, toGranularity: .month) {
                resetMonth(startDate: currentMonthStart)
            }
        } else if let legacyStart = defaults.object(forKey: cycleStartDateKey) as? Date,
                  calendar.isDate(legacyStart, equalTo: now, toGranularity: .month) {
            // Preserve an existing 30-day total when it already belongs to this calendar month.
            defaults.set(currentMonthStart, forKey: monthStartDateKey)
        } else {
            resetMonth(startDate: currentMonthStart)
        }

        let currentDayStart = calendar.startOfDay(for: now)
        if let savedDayStart = defaults.object(forKey: dayStartDateKey) as? Date,
           calendar.isDate(savedDayStart, inSameDayAs: currentDayStart) {
            // The current daily bucket is still valid.
        } else {
            resetDay(startDate: currentDayStart)
        }

        pruneHourlyUsage(before: currentMonthStart)
    }

    private func startOfMonth(containing date: Date) -> Date {
        let components = calendar.dateComponents([.year, .month], from: date)
        return calendar.date(from: components) ?? calendar.startOfDay(for: date)
    }

    private func resetMonth(startDate: Date) {
        defaults.set(startDate, forKey: monthStartDateKey)
        defaults.set(startDate, forKey: cycleStartDateKey)
        monthlyUsage.removeAll()
        monthlyChildUsage.removeAll()
        defaults.set([String: String](), forKey: monthlyUsageKey)
        defaults.set([String: [String: String]](), forKey: monthlyChildUsageKey)
        pruneHourlyUsage(before: startDate)
    }

    private func resetDay(startDate: Date) {
        defaults.set(startDate, forKey: dayStartDateKey)
        dailyUsage.removeAll()
        dailyChildUsage.removeAll()
        defaults.set([String: String](), forKey: dailyUsageKey)
        defaults.set([String: [String: String]](), forKey: dailyChildUsageKey)
    }

    private func decodeUsage(forKey key: String) -> [String: UInt64] {
        guard let saved = defaults.dictionary(forKey: key) as? [String: String] else { return [:] }
        var usage: [String: UInt64] = [:]
        for (name, value) in saved {
            guard let bytes = UInt64(value) else { continue }
            usage[name, default: 0] += bytes
        }
        return usage
    }

    private func decodeChildUsage(forKey key: String) -> [String: [String: UInt64]] {
        guard let saved = defaults.dictionary(forKey: key) as? [String: [String: String]] else { return [:] }
        var result: [String: [String: UInt64]] = [:]
        for (stableID, children) in saved {
            var decoded: [String: UInt64] = [:]
            for (childName, value) in children {
                guard let bytes = UInt64(value), bytes > 0 else { continue }
                decoded[childName, default: 0] += bytes
            }
            if !decoded.isEmpty {
                result[stableID] = decoded
            }
        }
        return result
    }

    private func loadUsage() {
        monthlyUsage = decodeUsage(forKey: monthlyUsageKey)
        dailyUsage = decodeUsage(forKey: dailyUsageKey)
        monthlyChildUsage = decodeChildUsage(forKey: monthlyChildUsageKey)
        dailyChildUsage = decodeChildUsage(forKey: dailyChildUsageKey)
        hourlyUsage = decodeUsage(forKey: hourlyUsageKey)
        identityDisplayNames = defaults.dictionary(forKey: identityDisplayNamesKey) as? [String: String] ?? [:]
    }

    private func encodeUsage(_ usage: [String: UInt64], forKey key: String) {
        var toSave: [String: String] = [:]
        for (name, bytes) in usage {
            toSave[name] = String(bytes)
        }
        defaults.set(toSave, forKey: key)
    }

    private func encodeChildUsage(_ usage: [String: [String: UInt64]], forKey key: String) {
        var toSave: [String: [String: String]] = [:]
        for (stableID, children) in usage {
            let trimmed = children
                .filter { $0.value > 0 }
                .sorted { $0.value > $1.value }
                .prefix(Self.maxPersistedChildrenPerIdentity)
            if trimmed.isEmpty { continue }
            var childMap: [String: String] = [:]
            for (childName, bytes) in trimmed {
                childMap[childName] = String(bytes)
            }
            toSave[stableID] = childMap
        }
        defaults.set(toSave, forKey: key)
    }

    private func saveUsage(includeIdentityMetadata: Bool = false) {
        encodeUsage(monthlyUsage, forKey: monthlyUsageKey)
        encodeUsage(dailyUsage, forKey: dailyUsageKey)
        encodeChildUsage(monthlyChildUsage, forKey: monthlyChildUsageKey)
        encodeChildUsage(dailyChildUsage, forKey: dailyChildUsageKey)
        encodeUsage(hourlyUsage, forKey: hourlyUsageKey)
        if includeIdentityMetadata {
            defaults.set(identityDisplayNames, forKey: identityDisplayNamesKey)
        }
    }

    private func hourKey(for date: Date) -> String {
        let hourStart = calendar.dateInterval(of: .hour, for: date)?.start ?? date
        return String(Int(hourStart.timeIntervalSince1970))
    }

    private func pruneHourlyUsage(before cutoff: Date) {
        let cutoffTimestamp = Int(cutoff.timeIntervalSince1970)
        hourlyUsage = hourlyUsage.filter { key, _ in
            guard let timestamp = Int(key) else { return false }
            return timestamp >= cutoffTimestamp
        }
    }

    private func migrateLegacyV3UsageIfNeeded() {
        guard !defaults.bool(forKey: stableIdentityMigrationKey) else { return }

        var aliasIndex = identityResolver.installedApplicationAliasIndex()
        UsageIdentityMigration.addLegacyV3DiaAliases(to: &aliasIndex)
        dailyUsage = UsageIdentityMigration.migrate(dailyUsage, using: aliasIndex)
        monthlyUsage = UsageIdentityMigration.migrate(monthlyUsage, using: aliasIndex)

        let persistedStableIDs = Set(dailyUsage.keys).union(monthlyUsage.keys)
        for stableID in persistedStableIDs {
            if let displayName = aliasIndex.displayNames[stableID] {
                identityDisplayNames[stableID] = displayName
            }
        }

        saveUsage(includeIdentityMetadata: true)
        identityResolver.discardMigrationMetadataCaches()
        defaults.set(true, forKey: stableIdentityMigrationKey)
    }

    private func migrateLegacySharedWebKitAndRefreshDisplayNamesIfNeeded() {
        guard !defaults.bool(forKey: legacyIdentityCleanupMigrationKey) else { return }

        var didChange = false
        let systemID = Self.systemServicesID
        let legacyWebKitKeys = [
            "bundle:com.apple.webkit.networking",
            "process:com.apple.webkit.networking",
        ]

        // Older builds saved shared WebKit XPC traffic under com.apple.WebKit.Networking
        // instead of attributing it to the responsible host app. Fold that unattributable
        // historical total into System Services while preserving exact daily/monthly sums.
        for key in legacyWebKitKeys {
            if let bytes = dailyUsage.removeValue(forKey: key), bytes > 0 {
                dailyUsage[systemID, default: 0] += bytes
                dailyChildUsage[systemID, default: [:]]["WebKit Networking (legacy)", default: 0] += bytes
                didChange = true
            }
            if let bytes = monthlyUsage.removeValue(forKey: key), bytes > 0 {
                monthlyUsage[systemID, default: 0] += bytes
                monthlyChildUsage[systemID, default: [:]]["WebKit Networking (legacy)", default: 0] += bytes
                didChange = true
            }
            dailyChildUsage.removeValue(forKey: key)
            monthlyChildUsage.removeValue(forKey: key)
            appIcons.removeValue(forKey: key)
            if identityDisplayNames.removeValue(forKey: key) != nil {
                didChange = true
            }
        }

        // Refresh cached display names for installed .app bundles so entries previously
        // saved under a helper name (e.g., TrayHelper) resolve to the owning app name.
        let aliasIndex = identityResolver.installedApplicationAliasIndex()
        let persistedStableIDs = Set(dailyUsage.keys).union(monthlyUsage.keys)
        for stableID in persistedStableIDs where stableID.hasPrefix("bundle:") {
            if let resolvedName = aliasIndex.displayNames[stableID],
               identityDisplayNames[stableID] != resolvedName {
                identityDisplayNames[stableID] = resolvedName
                appIcons.removeValue(forKey: stableID)
                didChange = true
            }
        }

        if didChange {
            saveUsage(includeIdentityMetadata: true)
        }
        identityResolver.discardMigrationMetadataCaches()
        defaults.set(true, forKey: legacyIdentityCleanupMigrationKey)
    }

    func findAppIcon(appName: String, pid: Int32 = 0) -> NSImage {
        identityResolver.icon(appName: appName, pid: pid)
    }

    private func resolveProcessIdentity(pid: Int32, rawName: String) -> ProcessIdentity {
        identityResolver.resolve(pid: pid, rawName: rawName)
    }

    private func mergePreviouslyRecordedSystemServices(_ processNames: Set<String>) -> Bool {
        let systemServicesID = Self.systemServicesID
        var didChange = false

        var candidateKeys = Set<String>()
        for processName in processNames where processName != Self.systemServicesName {
            candidateKeys.insert(processName)
            candidateKeys.insert("process:\(IdentityAliasIndex.normalize(processName))")
        }

        for legacyKey in candidateKeys {
            if let bytes = dailyUsage.removeValue(forKey: legacyKey) {
                dailyUsage[systemServicesID, default: 0] += bytes
                let label = legacyKey.hasPrefix("process:")
                    ? String(legacyKey.dropFirst("process:".count))
                    : legacyKey
                dailyChildUsage[systemServicesID, default: [:]][label, default: 0] += bytes
                didChange = true
            }
            if let bytes = monthlyUsage.removeValue(forKey: legacyKey) {
                monthlyUsage[systemServicesID, default: 0] += bytes
                let label = legacyKey.hasPrefix("process:")
                    ? String(legacyKey.dropFirst("process:".count))
                    : legacyKey
                monthlyChildUsage[systemServicesID, default: [:]][label, default: 0] += bytes
                didChange = true
            }
            appIcons.removeValue(forKey: legacyKey)
            identityDisplayNames.removeValue(forKey: legacyKey)
        }

        if !processNames.isEmpty {
            appIcons[systemServicesID] = identityResolver.systemServicesIcon
            identityDisplayNames[systemServicesID] = Self.systemServicesName
        }
        return didChange
    }
    
    private func fetchKernelSocketRows() -> [(endpoint: String, bytesIn: UInt64, bytesOut: UInt64)] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        task.arguments = ["-L", "1", "-n", "-x", "-t", "external", "-p", "kernel_task", "-J", "bytes_in,bytes_out"]

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()

        guard (try? task.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard let output = String(data: data, encoding: .utf8) else { return [] }

        var rows: [(endpoint: String, bytesIn: UInt64, bytesOut: UInt64)] = []
        var insideKernelTask = false
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix(",") || trimmed.hasPrefix("bytes_in") {
                continue
            }
            let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false)
            guard parts.count >= 3 else { continue }
            let identifier = String(parts[0])

            if identifier == "kernel_task.0" {
                insideKernelTask = true
                continue
            }
            if insideKernelTask {
                if !identifier.contains("<->") {
                    break
                }
                guard let bytesIn = UInt64(parts[1]),
                      let bytesOut = UInt64(parts[2]) else { continue }
                rows.append((endpoint: identifier, bytesIn: bytesIn, bytesOut: bytesOut))
            }
        }
        return rows
    }

    private func migrateHistoricalKernelNFSIfNeeded(
        nfsBytesSeen: UInt64,
        totalKernelBytes: UInt64,
        nfsDetailLabel: String?
    ) -> Bool {
        guard !defaults.bool(forKey: kernelNFSMigrationKey),
              totalKernelBytes > 0,
              Double(nfsBytesSeen) / Double(totalKernelBytes) >= 0.90 else {
            return false
        }

        let systemID = Self.systemServicesID
        let nfsID = Self.nfsServiceID
        let targetDetail = nfsDetailLabel ?? "NFS Server"
        var didChange = false

        if let legacyDaily = dailyChildUsage[systemID]?.removeValue(forKey: "kernel_task"), legacyDaily > 0 {
            let currentSystem = dailyUsage[systemID, default: 0]
            dailyUsage[systemID] = currentSystem >= legacyDaily ? currentSystem - legacyDaily : 0
            dailyUsage[nfsID, default: 0] += legacyDaily
            dailyChildUsage[nfsID, default: [:]][targetDetail, default: 0] += legacyDaily
            didChange = true
        }
        if let legacyMonthly = monthlyChildUsage[systemID]?.removeValue(forKey: "kernel_task"), legacyMonthly > 0 {
            let currentSystem = monthlyUsage[systemID, default: 0]
            monthlyUsage[systemID] = currentSystem >= legacyMonthly ? currentSystem - legacyMonthly : 0
            monthlyUsage[nfsID, default: 0] += legacyMonthly
            monthlyChildUsage[nfsID, default: [:]][targetDetail, default: 0] += legacyMonthly
            didChange = true
        }

        if didChange {
            appIcons[nfsID] = identityResolver.nfsServiceIcon
            identityDisplayNames[nfsID] = Self.nfsServiceName
        }
        defaults.set(true, forKey: kernelNFSMigrationKey)
        return didChange
    }

    private func pollNettopAsync() {
        guard !isPolling else { return }
        isPolling = true

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }

            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
            task.arguments = ["-P", "-L", "1", "-n", "-x", "-t", "external", "-J", "bytes_in,bytes_out"]

            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = Pipe()

            do {
                try task.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()

                guard let output = String(data: data, encoding: .utf8) else {
                    DispatchQueue.main.async { self.isPolling = false }
                    return
                }

                let now = Date()
                let elapsed = now.timeIntervalSince(self.previousTime)
                guard elapsed > 0 else {
                    DispatchQueue.main.async { self.isPolling = false }
                    return
                }

                var currentProcessBytes: [Int32: (inBytes: UInt64, outBytes: UInt64)] = [:]
                var currentKernelSocketBytes: [String: (inBytes: UInt64, outBytes: UInt64)] = [:]
                var speedsByIdentity: [String: Double] = [:]
                var childSpeedsByIdentity: [String: [String: Double]] = [:]
                var deltasByIdentity: [String: UInt64] = [:]
                var childDeltasByIdentity: [String: [String: UInt64]] = [:]
                var resolvedIdentities: [String: ProcessIdentity] = [:]
                var systemServiceProcessNames: Set<String> = []
                var kernelNFSBytesSeen: UInt64 = 0
                var kernelTotalBytesSeen: UInt64 = 0
                var kernelNFSDetailLabel: String?

                let lines = output.components(separatedBy: .newlines)
                for line in lines {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty || trimmed.hasPrefix(",") || trimmed.hasPrefix("bytes_in") {
                        continue
                    }

                    let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false)
                    guard parts.count >= 3,
                          let bytesIn = UInt64(parts[1]),
                          let bytesOut = UInt64(parts[2]) else { continue }

                    let nameAndPID = String(parts[0])
                    guard let lastDotIndex = nameAndPID.lastIndex(of: "."),
                          let pid = Int32(nameAndPID[nameAndPID.index(after: lastDotIndex)...]) else { continue }

                    let rawName = String(nameAndPID[..<lastDotIndex])
                    currentProcessBytes[pid] = (bytesIn, bytesOut)

                    // Split kernel_task into socket-level services (e.g., NFS Share on port 2049)
                    // so LAN file sharing doesn't get buried inside System Services.
                    if pid == 0 || rawName == "kernel_task" {
                        let socketRows = self.fetchKernelSocketRows()
                        if !socketRows.isEmpty {
                            for socket in socketRows {
                                currentKernelSocketBytes[socket.endpoint] = (socket.bytesIn, socket.bytesOut)
                                let previous = self.previousKernelSocketBytes[socket.endpoint]
                                let deltaIn = previous.map { socket.bytesIn >= $0.inBytes ? socket.bytesIn - $0.inBytes : 0 } ?? 0
                                let deltaOut = previous.map { socket.bytesOut >= $0.outBytes ? socket.bytesOut - $0.outBytes : 0 } ?? 0
                                let deltaTotal = deltaIn + deltaOut

                                let identity = self.identityResolver.resolveKernelSocketIdentity(endpoint: socket.endpoint)
                                resolvedIdentities[identity.stableID] = identity

                                let socketTotal = socket.bytesIn + socket.bytesOut
                                kernelTotalBytesSeen += socketTotal
                                if identity.stableID == Self.nfsServiceID {
                                    kernelNFSBytesSeen += socketTotal
                                    kernelNFSDetailLabel = identity.detailLabel
                                }

                                let speed = Double(deltaTotal) / elapsed
                                speedsByIdentity[identity.stableID, default: 0] += speed
                                childSpeedsByIdentity[identity.stableID, default: [:]][identity.detailLabel, default: 0] += speed
                                deltasByIdentity[identity.stableID, default: 0] += deltaTotal
                                if deltaTotal > 0 {
                                    childDeltasByIdentity[identity.stableID, default: [:]][identity.detailLabel, default: 0] += deltaTotal
                                }
                            }
                            continue
                        }
                    }

                    let previous = self.previousProcessBytes[pid]
                    let deltaIn = previous.map { bytesIn >= $0.inBytes ? bytesIn - $0.inBytes : 0 } ?? 0
                    let deltaOut = previous.map { bytesOut >= $0.outBytes ? bytesOut - $0.outBytes : 0 } ?? 0
                    let deltaTotal = deltaIn + deltaOut

                    let identity = self.resolveProcessIdentity(pid: pid, rawName: rawName)
                    resolvedIdentities[identity.stableID] = identity
                    if identity.category == .systemServices {
                        systemServiceProcessNames.insert(rawName)
                        systemServiceProcessNames.insert(identity.detailLabel)
                    }

                    let speed = Double(deltaTotal) / elapsed
                    speedsByIdentity[identity.stableID, default: 0] += speed
                    childSpeedsByIdentity[identity.stableID, default: [:]][identity.detailLabel, default: 0] += speed
                    deltasByIdentity[identity.stableID, default: 0] += deltaTotal
                    if deltaTotal > 0 {
                        childDeltasByIdentity[identity.stableID, default: [:]][identity.detailLabel, default: 0] += deltaTotal
                    }
                }
                self.identityResolver.retainProcessIdentities(for: Set(currentProcessBytes.keys))

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.checkAndResetCycles()
                    self.previousProcessBytes = currentProcessBytes
                    self.previousKernelSocketBytes = currentKernelSocketBytes
                    self.previousTime = now

                    var currentRealtimeSpeeds: [String: Double] = [:]
                    var deltasPerIdentity: [String: UInt64] = [:]
                    var resolvedIcons: [String: NSImage] = [:]
                    var metadataChanged = false
                    for (stableID, identity) in resolvedIdentities {
                        currentRealtimeSpeeds[stableID, default: 0] += speedsByIdentity[stableID, default: 0]
                        deltasPerIdentity[stableID, default: 0] += deltasByIdentity[stableID, default: 0]
                        resolvedIcons[stableID] = identity.icon
                        if self.identityDisplayNames[stableID] != identity.displayName {
                            self.identityDisplayNames[stableID] = identity.displayName
                            metadataChanged = true
                        }
                    }
                    self.realtimeSpeeds = currentRealtimeSpeeds
                    self.realtimeChildSpeeds = childSpeedsByIdentity

                    for (name, icon) in resolvedIcons where self.appIcons[name] == nil {
                        self.appIcons[name] = icon
                    }

                    let migratedSystemServices = self.mergePreviouslyRecordedSystemServices(
                        systemServiceProcessNames
                    )
                    let migratedKernelNFS = self.migrateHistoricalKernelNFSIfNeeded(
                        nfsBytesSeen: kernelNFSBytesSeen,
                        totalKernelBytes: kernelTotalBytesSeen,
                        nfsDetailLabel: kernelNFSDetailLabel
                    )

                    var updatedUsage = false
                    for (stableID, delta) in deltasPerIdentity where delta > 0 {
                        self.dailyUsage[stableID, default: 0] += delta
                        self.monthlyUsage[stableID, default: 0] += delta
                        updatedUsage = true
                    }
                    for (stableID, children) in childDeltasByIdentity {
                        for (childName, delta) in children where delta > 0 {
                            self.dailyChildUsage[stableID, default: [:]][childName, default: 0] += delta
                            self.monthlyChildUsage[stableID, default: [:]][childName, default: 0] += delta
                        }
                    }
                    if updatedUsage {
                        let totalDelta = deltasPerIdentity.values.reduce(UInt64(0), +)
                        self.hourlyUsage[self.hourKey(for: now), default: 0] += totalDelta
                    }
                    if updatedUsage || migratedSystemServices || migratedKernelNFS || metadataChanged {
                        self.saveUsage(
                            includeIdentityMetadata: migratedSystemServices || migratedKernelNFS || metadataChanged
                        )
                    }
                    self.isPolling = false
                }
            } catch {
                DispatchQueue.main.async { self.isPolling = false }
            }
        }
    }
    
    func topRealtimeApps(limit: Int = 5) -> [AppSpeedInfo] {
        let sorted = realtimeSpeeds.map { (stableID, speed) in
            let displayName = identityDisplayNames[stableID] ?? stableID
            let icon = appIcons[stableID]
                ?? (stableID == Self.systemServicesID
                    ? identityResolver.systemServicesIcon
                    : stableID == Self.nfsServiceID
                        ? identityResolver.nfsServiceIcon
                        : findAppIcon(appName: displayName))
            let children = (realtimeChildSpeeds[stableID] ?? [:])
                .map { ChildSpeedInfo(name: $0.key, bytesPerSec: $0.value) }
                .sorted {
                    if $0.bytesPerSec != $1.bytesPerSec { return $0.bytesPerSec > $1.bytesPerSec }
                    return $0.name < $1.name
                }
            return AppSpeedInfo(
                id: stableID,
                name: displayName,
                icon: icon,
                bytesPerSec: speed,
                children: Array(children.prefix(12))
            )
        }.sorted { $0.bytesPerSec > $1.bytesPerSec }
        
        return Array(sorted.prefix(limit))
    }
    
    func topMonthlyApps(limit: Int = 5) -> [AppTrafficInfo] {
        topTrafficApps(range: .month, limit: limit)
    }

    func topTrafficApps(range: TrafficRange, limit: Int = 5) -> [AppTrafficInfo] {
        checkAndResetCycles()
        let source = range == .today ? dailyUsage : monthlyUsage
        let childSource = range == .today ? dailyChildUsage : monthlyChildUsage
        let sorted = source.map { (stableID, total) in
            let displayName = identityDisplayNames[stableID] ?? stableID
            let icon = appIcons[stableID]
                ?? (stableID == Self.systemServicesID
                    ? identityResolver.systemServicesIcon
                    : stableID == Self.nfsServiceID
                        ? identityResolver.nfsServiceIcon
                        : findAppIcon(appName: displayName))
            let children = (childSource[stableID] ?? [:])
                .filter { $0.value > 0 }
                .map { ChildTrafficInfo(name: $0.key, totalBytes: $0.value) }
                .sorted { $0.totalBytes > $1.totalBytes }
            return AppTrafficInfo(
                id: stableID,
                name: displayName,
                icon: icon,
                totalBytes: total,
                children: Array(children.prefix(12))
            )
        }.sorted { $0.totalBytes > $1.totalBytes }

        return Array(sorted.prefix(limit))
    }

    func totalTraffic(range: TrafficRange) -> UInt64 {
        checkAndResetCycles()
        let source = range == .today ? dailyUsage : monthlyUsage
        return source.values.reduce(UInt64(0), +)
    }

    func trafficChartPoints(range: TrafficRange) -> [TrafficChartPoint] {
        checkAndResetCycles()
        let now = Date()

        switch range {
        case .today:
            let start = calendar.startOfDay(for: now)
            return (0..<24).compactMap { offset in
                guard let date = calendar.date(byAdding: .hour, value: offset, to: start) else { return nil }
                return TrafficChartPoint(date: date, totalBytes: hourlyUsage[hourKey(for: date), default: 0])
            }

        case .month:
            let start = startOfMonth(containing: now)
            let dayCount = calendar.range(of: .day, in: .month, for: now)?.count ?? 30
            return (0..<dayCount).compactMap { dayOffset in
                guard let dayStart = calendar.date(byAdding: .day, value: dayOffset, to: start),
                      let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart) else { return nil }

                let lowerBound = Int(dayStart.timeIntervalSince1970)
                let upperBound = Int(nextDay.timeIntervalSince1970)
                let total = hourlyUsage.reduce(UInt64(0)) { partial, entry in
                    guard let timestamp = Int(entry.key), timestamp >= lowerBound, timestamp < upperBound else {
                        return partial
                    }
                    return partial + entry.value
                }
                return TrafficChartPoint(date: dayStart, totalBytes: total)
            }
        }
    }
}
