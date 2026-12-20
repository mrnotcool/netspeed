import Foundation
import AppKit
import Darwin
import UniformTypeIdentifiers

struct ProcessIdentity {
    enum Category {
        case application
        case systemServices
        case executable
    }

    let stableID: String
    let displayName: String
    let icon: NSImage
    let bundleURL: URL?
    let aliases: Set<String>
    let category: Category
    let detailLabel: String

    init(
        stableID: String,
        displayName: String,
        icon: NSImage,
        bundleURL: URL?,
        aliases: Set<String>,
        category: Category,
        detailLabel: String = ""
    ) {
        self.stableID = stableID
        self.displayName = displayName
        self.icon = icon
        self.bundleURL = bundleURL
        self.aliases = aliases
        self.category = category
        self.detailLabel = detailLabel.isEmpty ? displayName : detailLabel
    }
}

struct LaunchAgentEntry {
    let label: String
    let associatedBundleIdentifiers: [String]
    let resolvedExecutablePath: String?
    let resolvedScriptPath: String?
}

final class ProcessIdentityResolver {
    private struct CachedProcessIdentity {
        let startSeconds: UInt64
        let startMicroseconds: UInt64
        let rawName: String
        let identity: ProcessIdentity
    }

    private struct LaunchAgentCache {
        let loadedAt: Date
        let byExecutablePath: [String: [LaunchAgentEntry]]
        let byScriptPath: [String: LaunchAgentEntry]
        let bundleURLByIdentifier: [String: URL]
    }

    private struct NFSMountCache {
        let loadedAt: Date
        let mounts: [(client: String, exportPath: String)]
        let exportPaths: [String]
    }

    private typealias ResponsiblePIDFunction = @convention(c) (pid_t) -> pid_t

    private static let responsiblePIDFunction: ResponsiblePIDFunction? = {
        guard let handle = dlopen(nil, RTLD_NOW),
              let symbol = dlsym(handle, "responsibility_get_pid_responsible_for_pid") else {
            return nil
        }
        return unsafeBitCast(symbol, to: ResponsiblePIDFunction.self)
    }()

    static let systemServicesID = "system-services"
    static let systemServicesDisplayName = "System Services"
    static let nfsServiceID = "kernel-service:nfs"
    static let nfsServiceDisplayName = "NFS Share"

    private static let systemInternalPathPrefixes = [
        "/System/Library/",
        "/System/Cryptexes/",
        "/System/Volumes/Preboot/Cryptexes/",
        "/Library/Apple/System/Library/",
    ]

    private static let systemServicePathPrefixes = systemInternalPathPrefixes + [
        "/usr/libexec/",
        "/usr/sbin/",
        "/sbin/",
        "/bin/",
        "/usr/local/libexec/",
    ]

    private static let interpreterNames: Set<String> = [
        "node", "nodejs", "bun", "deno",
        "python", "python2", "python3",
        "ruby", "perl", "php", "java",
        "sh", "bash", "zsh", "osascript",
        "tsx", "ts-node",
    ]

    private static let interpreterFlagsWithValue: Set<String> = [
        "-r", "--require", "--preload", "--loader", "--import",
        "--env-file", "--env-file-if-exists", "--config", "--conditions",
        "--cwd", "--experimental-loader", "-e", "--eval", "-p", "--print",
        "-c", "-W", "-X", "-I", "--target", "--token", "-t",
        "--password", "--secret", "--key", "-cp", "-classpath", "--module-path",
    ]

    private static let genericScriptFilenames: Set<String> = [
        "index", "main", "daemon", "server", "app", "cli", "run", "start",
        "entry", "worker", "bot", "agent", "bridge", "autostart", "launcher",
        "host", "service", "bootstrap", "bundle", "mod",
    ]

    private static let genericDirectoryNames: Set<String> = [
        "dist", "build", "out", "bin", "src", "lib", "scripts", "script",
        "app", "pkg", "cjs", "esm", "mjs", "js", "ts", "node_modules",
        "libexec", "share", "opt", "var", "tmp", "usr", "local", "home", "users",
    ]

    private static let xpcAppNameSuffixes = [
        " Networking",
        " Web Content",
        " Graphics and Media",
    ]

    private static let launchAgentCacheTTL: TimeInterval = 300
    private static let nfsMountCacheTTL: TimeInterval = 60

    let systemServicesIcon = ProcessIdentityResolver.coreTypesIcon(
        named: "ToolbarCustomizeIcon.icns",
        fallbackSymbolName: "wrench.and.screwdriver.fill"
    )
    let nfsServiceIcon = ProcessIdentityResolver.systemExtensionIcon(
        at: "/System/Library/ExtensionKit/Extensions/Network.appex",
        fallbackCoreTypesName: "GenericNetworkIcon.icns",
        fallbackSymbolName: "globe"
    )
    private let cacheLock = NSLock()
    private var identityCache: [String: ProcessIdentity] = [:]
    private var bundleURLCache: [String: [URL]] = [:]
    private var appInfoCache: [String: [String: Any]] = [:]
    private var missingAppInfoPaths: Set<String> = []
    private var applicationIconCache: [String: NSImage] = [:]
    private var namedIconCache: [String: NSImage] = [:]
    private var processIdentityCache: [Int32: CachedProcessIdentity] = [:]
    private var launchAgentCache: LaunchAgentCache?
    private var nfsMountCache: NFSMountCache?

    func resolve(pid: Int32, rawName: String) -> ProcessIdentity {
        let processInfo = getProcessInfo(pid: pid).flatMap { info in
            (info.pbi_start_tvsec == 0 && info.pbi_start_tvusec == 0) ? nil : info
        }
        if let processInfo {
            cacheLock.lock()
            if let cached = processIdentityCache[pid],
               cached.startSeconds == processInfo.pbi_start_tvsec,
               cached.startMicroseconds == processInfo.pbi_start_tvusec,
               cached.rawName == rawName {
                cacheLock.unlock()
                return cached.identity
            }
            cacheLock.unlock()
        }

        func cache(_ identity: ProcessIdentity) -> ProcessIdentity {
            guard let processInfo else { return identity }
            let cached = CachedProcessIdentity(
                startSeconds: processInfo.pbi_start_tvsec,
                startMicroseconds: processInfo.pbi_start_tvusec,
                rawName: rawName,
                identity: identity
            )
            cacheLock.lock()
            processIdentityCache[pid] = cached
            cacheLock.unlock()
            return identity
        }

        if pid == 0 || rawName == "kernel_task" {
            return cache(systemServicesIdentity(rawName: rawName, detailLabel: "kernel_task"))
        }

        let executablePath = getExecutablePath(pid: pid)
        let fullName = Self.fullExecutableName(executablePath: executablePath, rawName: rawName)
        let isSystemInternal = executablePath.map { Self.isSystemInternalPath($0) } ?? false

        // 1. Prefer the app bundle that directly owns the executable (excluding
        //    /System/Library/* XPC/helpers so responsible app attribution wins first).
        if let executablePath,
           !isSystemInternal,
           let bundleURL = Self.owningApplicationBundleURL(containingExecutableAt: executablePath) {
            return cache(applicationIdentity(bundleURL: bundleURL, detailLabel: fullName))
        }

        // Lazy argv inspection only for non-app, non-system-internal executables.
        var cachedArguments: [String]?
        func processArguments() -> [String] {
            if let cachedArguments { return cachedArguments }
            let args = getProcessArguments(pid: pid) ?? []
            cachedArguments = args
            return args
        }

        var cachedDetailLabel: String?
        func computedDetailLabel() -> String {
            if let cachedDetailLabel { return cachedDetailLabel }
            let label: String
            if isSystemInternal {
                label = fullName
            } else {
                let args = processArguments()
                if let script = Self.scriptLabel(executableName: fullName, arguments: args) {
                    label = "\(script) (\(fullName))"
                } else {
                    label = fullName
                }
            }
            cachedDetailLabel = label
            return label
        }

        // 2. macOS responsible PID attribution (handles WebKit Networking XPC,
        //    magpie-bun, language_server, and child scripts launched by an app).
        if let responsiblePID = getResponsiblePID(pid: pid),
           responsiblePID > 1,
           responsiblePID != pid,
           let identity = resolveApplicationIdentity(forPID: responsiblePID, detailLabel: computedDetailLabel()) {
            return cache(identity)
        }

        // 3. Fallback for WebKit/XPC helpers whose localizedName carries the host app name.
        if let runningApp = NSRunningApplication(processIdentifier: pid),
           let localizedName = runningApp.localizedName,
           let hostIdentity = resolveHostApplication(forXPCName: localizedName, detailLabel: localizedName) {
            return cache(hostIdentity)
        }

        // 4. Parent PID chain walk checking both executable bundle paths and NSRunningApplication.
        var currentPID = pid
        var depth = 0
        while depth < 8 && currentPID > 1 {
            guard let parentPID = getParentPID(pid: currentPID), parentPID > 1 else { break }
            if let identity = resolveApplicationIdentity(forPID: parentPID, detailLabel: computedDetailLabel()) {
                return cache(identity)
            }
            currentPID = parentPID
            depth += 1
        }

        // 5. System daemon executables go straight to System Services with full name.
        if let executablePath, Self.isSystemServiceExecutable(at: executablePath) {
            return cache(systemServicesIdentity(rawName: rawName, detailLabel: fullName))
        }

        // 6. Inspect arguments and LaunchAgent/LaunchDaemon plists for orphaned tools/scripts.
        let args = processArguments()
        if let argBundleURL = Self.owningApplicationBundleURL(inArguments: args),
           FileManager.default.fileExists(atPath: argBundleURL.path) {
            return cache(applicationIdentity(bundleURL: argBundleURL, detailLabel: computedDetailLabel()))
        }

        let launchAgentMatch = matchLaunchAgent(executablePath: executablePath, arguments: args)
        if let match = launchAgentMatch,
           let bundleURL = resolveBundleURL(forIdentifiers: match.associatedBundleIdentifiers) {
            let detail = Self.systemServiceDetailLabel(
                executableName: fullName,
                arguments: args,
                launchAgentLabel: match.label
            )
            return cache(applicationIdentity(bundleURL: bundleURL, detailLabel: detail))
        }

        // 7. Anything that cannot be attributed to a real app is consolidated into
        //    System Services (never showing a bare terminal icon), preserving a
        //    disambiguated detail label for tooltips and breakdown inspection.
        let detail = Self.systemServiceDetailLabel(
            executableName: fullName,
            arguments: args,
            launchAgentLabel: launchAgentMatch?.label
        )
        return cache(systemServicesIdentity(rawName: rawName, detailLabel: detail))
    }

    func retainProcessIdentities(for processIDs: Set<Int32>) {
        cacheLock.lock()
        processIdentityCache = processIdentityCache.filter { processIDs.contains($0.key) }
        cacheLock.unlock()
    }

    func icon(appName: String, pid: Int32 = 0) -> NSImage {
        if appName == Self.systemServicesDisplayName {
            return systemServicesIcon
        }
        if appName == Self.nfsServiceDisplayName {
            return nfsServiceIcon
        }

        if pid > 0,
           let executablePath = getExecutablePath(pid: pid),
           !Self.isSystemInternalPath(executablePath),
           let bundleURL = Self.owningApplicationBundleURL(containingExecutableAt: executablePath) {
            return iconForApplication(at: bundleURL)
        }

        if pid > 0,
           let responsiblePID = getResponsiblePID(pid: pid),
           responsiblePID > 1,
           responsiblePID != pid,
           let identity = resolveApplicationIdentity(forPID: responsiblePID, detailLabel: appName) {
            return identity.icon
        }

        if pid > 0,
           let runningApp = NSRunningApplication(processIdentifier: pid),
           let icon = runningApp.icon {
            return icon
        }

        if pid > 0 {
            var currentPID = pid
            var depth = 0
            while depth < 8 && currentPID > 1 {
                guard let parentPID = getParentPID(pid: currentPID), parentPID > 1 else { break }
                if let identity = resolveApplicationIdentity(forPID: parentPID, detailLabel: appName) {
                    return identity.icon
                }
                currentPID = parentPID
                depth += 1
            }
        }

        let targetName = normalize(appName)
        cacheLock.lock()
        if let cached = namedIconCache[targetName] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        func cacheNamedIcon(_ icon: NSImage) -> NSImage {
            cacheLock.lock()
            namedIconCache[targetName] = icon
            cacheLock.unlock()
            return icon
        }

        for runningApp in NSWorkspace.shared.runningApplications {
            if let localizedName = runningApp.localizedName,
               normalize(localizedName) == targetName,
               let icon = runningApp.icon {
                return cacheNamedIcon(icon)
            }
        }

        for directory in applicationSearchDirectories() {
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for outerURL in children where outerURL.pathExtension.lowercased() == "app" {
                if appBundleURLs(at: outerURL).contains(where: {
                    applicationNameMatches(appName, bundleURL: $0)
                }) {
                    return cacheNamedIcon(iconForApplication(at: outerURL))
                }
            }
        }

        return cacheNamedIcon(systemServicesIcon)
    }

    func installedApplicationAliasIndex() -> IdentityAliasIndex {
        var index = IdentityAliasIndex()
        index.add(
            stableID: Self.systemServicesID,
            displayName: Self.systemServicesDisplayName,
            aliases: [Self.systemServicesDisplayName]
        )

        for directory in applicationSearchDirectories() {
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for outerURL in children where outerURL.pathExtension.lowercased() == "app" {
                let identityURL = applicationIdentityBundleURL(at: outerURL)
                let info = appInfoDictionary(at: identityURL)
                let bundleIdentifier = info?["CFBundleIdentifier"] as? String
                let stableID = Self.stableID(
                    bundleIdentifier: bundleIdentifier,
                    bundleURL: identityURL
                )
                let displayName = applicationDisplayName(at: identityURL)
                let aliases = applicationAliases(at: identityURL)
                    .union(applicationAliases(at: outerURL))
                    .union([outerURL.deletingPathExtension().lastPathComponent])
                index.add(stableID: stableID, displayName: displayName, aliases: aliases)
            }
        }

        return index
    }

    func discardMigrationMetadataCaches() {
        cacheLock.lock()
        bundleURLCache.removeAll(keepingCapacity: false)
        appInfoCache.removeAll(keepingCapacity: false)
        missingAppInfoPaths.removeAll(keepingCapacity: false)
        cacheLock.unlock()
    }

    func resolveKernelSocketIdentity(endpoint: String) -> ProcessIdentity {
        let port = Self.kernelSocketPort(fromEndpoint: endpoint)
        let protoLabel = Self.kernelSocketProtocolLabel(fromEndpoint: endpoint)

        if port == 2049 {
            let info = loadNFSMountCacheIfNeeded()
            let detail = Self.nfsDetailLabel(
                mounts: info.mounts,
                exportPaths: info.exportPaths,
                protoLabel: protoLabel
            )
            return ProcessIdentity(
                stableID: Self.nfsServiceID,
                displayName: Self.nfsServiceDisplayName,
                icon: nfsServiceIcon,
                bundleURL: nil,
                aliases: [Self.nfsServiceDisplayName, detail, "NFS"],
                category: .executable,
                detailLabel: detail
            )
        }

        if port == 319 || port == 320 {
            return systemServicesIdentity(
                rawName: "kernel_task",
                detailLabel: "PTP Time Sync (kernel_task)"
            )
        }

        let detail = protoLabel.isEmpty ? "kernel_task" : "kernel_task (\(protoLabel))"
        return systemServicesIdentity(rawName: "kernel_task", detailLabel: detail)
    }

    // MARK: - Pure Attribution Helpers (Unit-Testable)

    static func kernelSocketPort(fromEndpoint endpoint: String) -> Int? {
        guard let arrowRange = endpoint.range(of: "<->") else { return nil }
        let localPart = endpoint[..<arrowRange.lowerBound].trimmingCharacters(in: .whitespaces)
        let addressPart = localPart.split(separator: " ", omittingEmptySubsequences: true).last.map(String.init) ?? localPart
        guard let separatorIndex = addressPart.lastIndex(where: { $0 == ":" || $0 == "." }) else { return nil }
        let portString = addressPart[addressPart.index(after: separatorIndex)...]
        return Int(portString)
    }

    static func kernelSocketProtocolLabel(fromEndpoint endpoint: String) -> String {
        let trimmed = endpoint.trimmingCharacters(in: .whitespaces)
        let proto = trimmed.split(separator: " ", omittingEmptySubsequences: true).first.map(String.init)?.uppercased() ?? ""
        if let port = kernelSocketPort(fromEndpoint: endpoint) {
            return proto.isEmpty ? "port \(port)" : "\(proto) \(port)"
        }
        return proto
    }

    static func parseNFSMounts(fromShowmountOutput output: String) -> [(client: String, exportPath: String)] {
        var results: [(client: String, exportPath: String)] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("All mounts on ") { continue }

            let client: String
            let exportPath: String
            if line.hasPrefix("["),
               let closing = line.range(of: "]:") {
                client = String(line[line.index(after: line.startIndex)..<closing.lowerBound])
                exportPath = String(line[closing.upperBound...]).trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                client = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                exportPath = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            } else {
                continue
            }

            if !client.isEmpty && !exportPath.isEmpty {
                results.append((client: client, exportPath: exportPath))
            }
        }
        return results
    }

    static func parseNFSExportPaths(fromExportsFile content: String) -> [String] {
        var paths: [String] = []
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }

            let exportPath: String
            if line.hasPrefix("\""),
               let endQuote = line.dropFirst().firstIndex(of: "\"") {
                exportPath = String(line[line.index(after: line.startIndex)..<endQuote])
            } else if let firstSpace = line.firstIndex(where: { $0.isWhitespace }) {
                exportPath = String(line[..<firstSpace])
            } else {
                exportPath = line
            }

            if exportPath.hasPrefix("/") && !paths.contains(exportPath) {
                paths.append(exportPath)
            }
        }
        return paths
    }

    static func nfsDetailLabel(
        mounts: [(client: String, exportPath: String)],
        exportPaths: [String],
        protoLabel: String
    ) -> String {
        if !mounts.isEmpty {
            var uniqueClients: [String] = []
            var uniqueShares: [String] = []
            for mount in mounts {
                if !uniqueClients.contains(mount.client) {
                    uniqueClients.append(mount.client)
                }
                let shareName = URL(fileURLWithPath: mount.exportPath).lastPathComponent
                if !shareName.isEmpty && !uniqueShares.contains(shareName) {
                    uniqueShares.append(shareName)
                }
            }
            let clientSummary: String
            if uniqueClients.count == 1 {
                clientSummary = uniqueClients[0]
            } else if uniqueClients.count == 2 {
                clientSummary = "\(uniqueClients[0]), \(uniqueClients[1])"
            } else {
                clientSummary = "\(uniqueClients.count) clients"
            }
            if uniqueShares.count == 1 {
                return "\(clientSummary) · \(uniqueShares[0])"
            }
            if !uniqueShares.isEmpty {
                return "\(clientSummary) · \(uniqueShares.count) shares"
            }
            return clientSummary
        }

        if !exportPaths.isEmpty {
            let names = exportPaths.map { URL(fileURLWithPath: $0).lastPathComponent }.filter { !$0.isEmpty }
            if names.count == 1 {
                return protoLabel.isEmpty ? names[0] : "\(names[0]) (\(protoLabel))"
            }
            if names.count > 1 {
                return protoLabel.isEmpty ? "\(names.count) exports" : "\(names.count) exports (\(protoLabel))"
            }
        }

        return protoLabel.isEmpty ? "NFS Server" : "NFS Server (\(protoLabel))"
    }

    private func loadNFSMountCacheIfNeeded() -> NFSMountCache {
        let now = Date()
        cacheLock.lock()
        if let existing = nfsMountCache,
           now.timeIntervalSince(existing.loadedAt) < Self.nfsMountCacheTTL {
            cacheLock.unlock()
            return existing
        }
        cacheLock.unlock()

        var mounts: [(client: String, exportPath: String)] = []
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/showmount")
        task.arguments = ["-a"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        if (try? task.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            if let output = String(data: data, encoding: .utf8) {
                mounts = Self.parseNFSMounts(fromShowmountOutput: output)
            }
        }

        var exportPaths: [String] = []
        if let content = try? String(contentsOfFile: "/etc/exports", encoding: .utf8) {
            exportPaths = Self.parseNFSExportPaths(fromExportsFile: content)
        }

        let cache = NFSMountCache(loadedAt: now, mounts: mounts, exportPaths: exportPaths)
        cacheLock.lock()
        nfsMountCache = cache
        cacheLock.unlock()
        return cache
    }

    static func isSystemInternalPath(_ path: String) -> Bool {
        let standardizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        return systemInternalPathPrefixes.contains { standardizedPath.hasPrefix($0) }
    }

    static func isSystemServiceExecutable(at path: String) -> Bool {
        let standardizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        return systemServicePathPrefixes.contains { standardizedPath.hasPrefix($0) }
    }

    static func fullExecutableName(executablePath: String?, rawName: String) -> String {
        guard let executablePath, !executablePath.isEmpty else {
            return rawName
        }
        let name = URL(fileURLWithPath: executablePath).lastPathComponent
        return name.isEmpty ? rawName : name
    }

    static func isInterpreterName(_ executableName: String) -> Bool {
        let lower = executableName.lowercased()
        if interpreterNames.contains(lower) {
            return true
        }
        if lower.hasSuffix("-bun") || lower.hasSuffix("-node") || lower.hasSuffix("-deno") {
            return true
        }
        if lower.hasPrefix("python3.") || lower.hasPrefix("python2.") || lower.hasPrefix("node@") {
            return true
        }
        return false
    }

    static func scriptPath(from arguments: [String], executableName: String) -> String? {
        guard isInterpreterName(executableName), arguments.count > 1 else {
            return nil
        }
        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--" {
                index += 1
                break
            }
            if arg == "-jar", index + 1 < arguments.count {
                return arguments[index + 1]
            }
            if arg == "-m" {
                return nil
            }
            if interpreterFlagsWithValue.contains(arg) {
                index += 2
                continue
            }
            if arg.hasPrefix("-") {
                index += 1
                continue
            }
            // Skip runtime subcommands like `bun run <script>` or `deno run <script>`.
            if (arg == "run" || arg == "exec" || arg == "serve" || arg == "start"),
               !arg.contains("/"),
               index + 1 < arguments.count {
                index += 1
                continue
            }
            return arg
        }
        if index < arguments.count, !arguments[index].hasPrefix("-") {
            return arguments[index]
        }
        return nil
    }

    static func scriptLabel(executableName: String, arguments: [String]) -> String? {
        guard isInterpreterName(executableName), arguments.count > 1 else {
            return nil
        }

        // Check python -m <module> first.
        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "-m", index + 1 < arguments.count {
                let module = arguments[index + 1]
                if !module.isEmpty && !module.hasPrefix("-") {
                    return module
                }
            }
            if interpreterFlagsWithValue.contains(arg) {
                index += 2
                continue
            }
            if arg.hasPrefix("-") {
                index += 1
                continue
            }
            break
        }

        guard let target = scriptPath(from: arguments, executableName: executableName),
              !target.isEmpty else {
            return nil
        }

        return friendlyScriptName(fromPath: target)
    }

    static func friendlyScriptName(fromPath path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        let baseName = url.deletingPathExtension().lastPathComponent
        let cleanBase = baseName.trimmingCharacters(in: CharacterSet(charactersIn: "."))

        if !cleanBase.isEmpty && !genericScriptFilenames.contains(cleanBase.lowercased()) {
            return cleanBase
        }

        let directoryComponents = url.deletingLastPathComponent().pathComponents
            .filter { $0 != "/" && !$0.isEmpty }
        for component in directoryComponents.reversed() {
            let clean = component.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if clean.isEmpty { continue }
            if genericDirectoryNames.contains(clean.lowercased()) { continue }
            return clean
        }

        return nil
    }

    static func owningApplicationBundleURL(inArguments arguments: [String]) -> URL? {
        guard arguments.count > 1 else { return nil }
        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            if interpreterFlagsWithValue.contains(arg) {
                index += 2
                continue
            }
            if arg.hasPrefix("/"),
               !isSystemInternalPath(arg),
               let bundleURL = owningApplicationBundleURL(containingExecutableAt: arg) {
                return bundleURL
            }
            index += 1
        }
        return nil
    }

    static func friendlyLaunchAgentLabel(_ label: String) -> String {
        let prefixes = ["homebrew.mxcl.", "com.", "org.", "net.", "io.", "dev."]
        for prefix in prefixes where label.lowercased().hasPrefix(prefix) {
            let stripped = String(label.dropFirst(prefix.count))
            if !stripped.isEmpty {
                return stripped
            }
        }
        return label
    }

    static func systemServiceDetailLabel(
        executableName: String,
        arguments: [String],
        launchAgentLabel: String?
    ) -> String {
        if let launchAgentLabel, !launchAgentLabel.isEmpty {
            let shortLabel = friendlyLaunchAgentLabel(launchAgentLabel)
            if shortLabel.lowercased() == executableName.lowercased() {
                return executableName
            }
            return "\(shortLabel) (\(executableName))"
        }
        if let script = scriptLabel(executableName: executableName, arguments: arguments) {
            return "\(script) (\(executableName))"
        }
        return executableName
    }

    static func owningApplicationBundleURL(containingExecutableAt path: String) -> URL? {
        let components = path.components(separatedBy: "/")
        let appIndices = components.indices.filter {
            components[$0].lowercased().hasSuffix(".app")
        }
        guard let outerIndex = appIndices.first else { return nil }

        let identityIndex = appIndices.last { index in
            guard index > outerIndex else { return false }
            return components[outerIndex...index].contains("Wrapper")
                || components[outerIndex...index].contains("WrappedBundle")
        } ?? outerIndex

        let appPath = "/" + components[1...identityIndex].joined(separator: "/")
        return URL(fileURLWithPath: appPath, isDirectory: true)
    }

    static func stableID(bundleIdentifier: String?, bundleURL: URL) -> String {
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            return "bundle:\(bundleIdentifier.lowercased())"
        }
        return "bundle-path:\(bundleURL.standardizedFileURL.path.lowercased())"
    }

    // MARK: - Private Resolution Helpers

    private func normalize(_ value: String) -> String {
        IdentityAliasIndex.normalize(value)
    }

    private func systemServicesIdentity(rawName: String, detailLabel: String) -> ProcessIdentity {
        ProcessIdentity(
            stableID: Self.systemServicesID,
            displayName: Self.systemServicesDisplayName,
            icon: systemServicesIcon,
            bundleURL: nil,
            aliases: [rawName, detailLabel, Self.systemServicesDisplayName],
            category: .systemServices,
            detailLabel: detailLabel
        )
    }

    private func resolveApplicationIdentity(forPID targetPID: Int32, detailLabel: String) -> ProcessIdentity? {
        if let targetPath = getExecutablePath(pid: targetPID),
           let bundleURL = Self.owningApplicationBundleURL(containingExecutableAt: targetPath),
           !Self.isSystemInternalPath(bundleURL.path) {
            return applicationIdentity(bundleURL: bundleURL, detailLabel: detailLabel)
        }

        if let runningApp = NSRunningApplication(processIdentifier: targetPID),
           let outerURL = runningApp.bundleURL {
            if outerURL.pathExtension.lowercased() == "app",
               !Self.isSystemInternalPath(outerURL.path) {
                return applicationIdentity(
                    bundleURL: applicationIdentityBundleURL(at: outerURL),
                    detailLabel: detailLabel
                )
            }
            if let owningURL = Self.owningApplicationBundleURL(containingExecutableAt: outerURL.path),
               !Self.isSystemInternalPath(owningURL.path) {
                return applicationIdentity(bundleURL: owningURL, detailLabel: detailLabel)
            }
        }

        return nil
    }

    private func resolveHostApplication(forXPCName localizedName: String, detailLabel: String) -> ProcessIdentity? {
        guard let suffix = Self.xpcAppNameSuffixes.first(where: { localizedName.hasSuffix($0) }) else {
            return nil
        }
        let candidateName = normalize(String(localizedName.dropLast(suffix.count)))
        guard !candidateName.isEmpty else { return nil }

        for app in NSWorkspace.shared.runningApplications {
            guard let appName = app.localizedName,
                  normalize(appName) == candidateName,
                  let bundleURL = app.bundleURL,
                  bundleURL.pathExtension.lowercased() == "app" else { continue }
            return applicationIdentity(
                bundleURL: applicationIdentityBundleURL(at: bundleURL),
                detailLabel: detailLabel
            )
        }
        return nil
    }

    private func applicationIdentity(bundleURL: URL, detailLabel: String = "") -> ProcessIdentity {
        let identityURL = applicationIdentityBundleURL(at: bundleURL)
        let cacheKey = identityURL.resolvingSymlinksInPath().standardizedFileURL.path

        cacheLock.lock()
        let baseIdentity: ProcessIdentity
        if let cached = identityCache[cacheKey] {
            baseIdentity = cached
            cacheLock.unlock()
        } else {
            cacheLock.unlock()
            let displayName = applicationDisplayName(at: identityURL)
            let info = appInfoDictionary(at: identityURL)
            let bundleIdentifier = info?["CFBundleIdentifier"] as? String
            let stableID = Self.stableID(bundleIdentifier: bundleIdentifier, bundleURL: identityURL)

            let created = ProcessIdentity(
                stableID: stableID,
                displayName: displayName,
                icon: iconForApplication(at: identityURL),
                bundleURL: identityURL,
                aliases: applicationAliases(at: identityURL),
                category: .application,
                detailLabel: displayName
            )

            cacheLock.lock()
            if let cached = identityCache[cacheKey] {
                baseIdentity = cached
            } else {
                identityCache[cacheKey] = created
                baseIdentity = created
            }
            cacheLock.unlock()
        }

        let finalDetail = detailLabel.isEmpty ? baseIdentity.displayName : detailLabel
        if finalDetail == baseIdentity.detailLabel {
            return baseIdentity
        }
        return ProcessIdentity(
            stableID: baseIdentity.stableID,
            displayName: baseIdentity.displayName,
            icon: baseIdentity.icon,
            bundleURL: baseIdentity.bundleURL,
            aliases: baseIdentity.aliases,
            category: baseIdentity.category,
            detailLabel: finalDetail
        )
    }

    private func getResponsiblePID(pid: Int32) -> Int32? {
        guard let fn = Self.responsiblePIDFunction else { return nil }
        let responsible = fn(pid)
        return responsible > 0 ? responsible : nil
    }

    private func getProcessInfo(pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size))
        return result == size ? info : nil
    }

    private func getParentPID(pid: Int32) -> Int32? {
        getProcessInfo(pid: pid).map { Int32($0.pbi_ppid) }
    }

    private func getExecutablePath(pid: Int32) -> String? {
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: Int(MAXPATHLEN))
        defer { buffer.deallocate() }
        guard proc_pidpath(pid, buffer, UInt32(MAXPATHLEN)) > 0 else { return nil }
        return String(cString: buffer)
    }

    private func getProcessArguments(pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0,
              size >= MemoryLayout<Int32>.size,
              size <= 1_048_576 else { return nil }

        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0,
              size >= MemoryLayout<Int32>.size else { return nil }

        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc > 0, argc <= 1024 else { return nil }

        var index = MemoryLayout<Int32>.size
        // Skip executable path string and trailing NUL padding.
        while index < size && buffer[index] != 0 { index += 1 }
        while index < size && buffer[index] == 0 { index += 1 }

        var args: [String] = []
        args.reserveCapacity(Int(min(argc, 64)))
        for _ in 0..<argc {
            guard index < size else { break }
            let start = index
            while index < size && buffer[index] != 0 { index += 1 }
            if let arg = String(bytes: buffer[start..<index], encoding: .utf8) {
                args.append(arg)
            }
            while index < size && buffer[index] == 0 { index += 1 }
        }
        return args
    }

    // MARK: - LaunchAgent / LaunchDaemon Index

    private func loadLaunchAgentCacheIfNeeded() -> LaunchAgentCache {
        let now = Date()
        cacheLock.lock()
        if let existing = launchAgentCache,
           now.timeIntervalSince(existing.loadedAt) < Self.launchAgentCacheTTL {
            cacheLock.unlock()
            return existing
        }
        cacheLock.unlock()

        let directories = [
            "\(NSHomeDirectory())/Library/LaunchAgents",
            "/Library/LaunchAgents",
            "/Library/LaunchDaemons",
        ]

        var byExecutablePath: [String: [LaunchAgentEntry]] = [:]
        var byScriptPath: [String: LaunchAgentEntry] = [:]

        for dir in directories {
            let dirURL = URL(fileURLWithPath: dir, isDirectory: true)
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for fileURL in files where fileURL.pathExtension.lowercased() == "plist" {
                guard let data = try? Data(contentsOf: fileURL),
                      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
                      let dict = plist as? [String: Any],
                      let label = dict["Label"] as? String,
                      !label.isEmpty else { continue }

                var associatedIDs: [String] = []
                if let single = dict["AssociatedBundleIdentifiers"] as? String {
                    associatedIDs = [single]
                } else if let list = dict["AssociatedBundleIdentifiers"] as? [String] {
                    associatedIDs = list
                }

                let programArgs = (dict["ProgramArguments"] as? [String]) ?? []
                let rawExecutable = (dict["Program"] as? String) ?? programArgs.first
                let resolvedExec = rawExecutable.map {
                    URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
                }
                let execName = resolvedExec.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
                let rawScript = Self.scriptPath(from: programArgs, executableName: execName)
                let resolvedScript = rawScript.map {
                    URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
                }

                let entry = LaunchAgentEntry(
                    label: label,
                    associatedBundleIdentifiers: associatedIDs,
                    resolvedExecutablePath: resolvedExec,
                    resolvedScriptPath: resolvedScript
                )

                if let resolvedExec {
                    byExecutablePath[resolvedExec, default: []].append(entry)
                }
                if let resolvedScript {
                    byScriptPath[resolvedScript] = entry
                }
            }
        }

        var bundleURLByIdentifier: [String: URL] = [:]
        for directory in applicationSearchDirectories() {
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for outerURL in children where outerURL.pathExtension.lowercased() == "app" {
                let identityURL = applicationIdentityBundleURL(at: outerURL)
                if let identifier = appInfoDictionary(at: identityURL)?["CFBundleIdentifier"] as? String,
                   !identifier.isEmpty {
                    bundleURLByIdentifier[identifier.lowercased()] = identityURL
                }
            }
        }

        let cache = LaunchAgentCache(
            loadedAt: now,
            byExecutablePath: byExecutablePath,
            byScriptPath: byScriptPath,
            bundleURLByIdentifier: bundleURLByIdentifier
        )

        cacheLock.lock()
        launchAgentCache = cache
        cacheLock.unlock()
        return cache
    }

    private func matchLaunchAgent(executablePath: String?, arguments: [String]) -> LaunchAgentEntry? {
        guard let executablePath else { return nil }
        let cache = loadLaunchAgentCacheIfNeeded()
        let resolvedExec = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().standardizedFileURL.path
        let execName = URL(fileURLWithPath: resolvedExec).lastPathComponent

        if let rawScript = Self.scriptPath(from: arguments, executableName: execName) {
            let resolvedScript = URL(fileURLWithPath: rawScript).resolvingSymlinksInPath().standardizedFileURL.path
            if let entry = cache.byScriptPath[resolvedScript] {
                return entry
            }
        }

        if let candidates = cache.byExecutablePath[resolvedExec], candidates.count == 1 {
            return candidates.first
        }

        return nil
    }

    private func resolveBundleURL(forIdentifiers identifiers: [String]) -> URL? {
        guard !identifiers.isEmpty else { return nil }
        let cache = loadLaunchAgentCacheIfNeeded()
        for identifier in identifiers {
            if let url = cache.bundleURLByIdentifier[identifier.lowercased()] {
                return url
            }
        }
        return nil
    }

    // MARK: - Bundle & Icon Helpers

    private func applicationIdentityBundleURL(at outerURL: URL) -> URL {
        appBundleURLs(at: outerURL).first {
            $0.path != outerURL.path && isIOSApplicationBundle(at: $0)
        } ?? outerURL
    }

    private func applicationDisplayName(at bundleURL: URL) -> String {
        let dictionaries = [
            Bundle(url: bundleURL)?.localizedInfoDictionary,
            appInfoDictionary(at: bundleURL),
        ]

        for dictionary in dictionaries {
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let value = dictionary?[key] as? String,
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return value
                }
            }
        }
        return bundleURL.deletingPathExtension().lastPathComponent
    }

    private func applicationAliases(at bundleURL: URL) -> Set<String> {
        var aliases: Set<String> = [
            bundleURL.deletingPathExtension().lastPathComponent,
            applicationDisplayName(at: bundleURL),
        ]

        if let info = appInfoDictionary(at: bundleURL) {
            for key in ["CFBundleDisplayName", "CFBundleName", "CFBundleExecutable"] {
                if let value = info[key] as? String, !value.isEmpty {
                    aliases.insert(value)
                }
            }
            if let identifier = info["CFBundleIdentifier"] as? String {
                aliases.insert(identifier)
                if let lastComponent = identifier.split(separator: ".").last {
                    aliases.insert(String(lastComponent))
                }
            }
        }
        return aliases
    }

    private func applicationSearchDirectories() -> [URL] {
        let paths = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/Library/Input Methods",
            "\(NSHomeDirectory())/Applications",
        ]
        return paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func appBundleURLs(at outerURL: URL) -> [URL] {
        let cacheKey = outerURL.resolvingSymlinksInPath().standardizedFileURL.path
        cacheLock.lock()
        if let cached = bundleURLCache[cacheKey] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        var urls: [URL] = []

        func appendIfNeeded(_ url: URL) {
            let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL
            guard resolvedURL.pathExtension.lowercased() == "app",
                  FileManager.default.fileExists(atPath: resolvedURL.path),
                  !urls.contains(where: { $0.path == resolvedURL.path }) else { return }
            urls.append(resolvedURL)
        }

        appendIfNeeded(outerURL.appendingPathComponent("WrappedBundle"))

        let wrapperURL = outerURL.appendingPathComponent("Wrapper", isDirectory: true)
        if let children = try? FileManager.default.contentsOfDirectory(
            at: wrapperURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for child in children where child.pathExtension.lowercased() == "app" {
                appendIfNeeded(child)
            }
        }

        appendIfNeeded(outerURL)

        cacheLock.lock()
        if let cached = bundleURLCache[cacheKey] {
            cacheLock.unlock()
            return cached
        }
        bundleURLCache[cacheKey] = urls
        cacheLock.unlock()
        return urls
    }

    private func appInfoDictionary(at bundleURL: URL) -> [String: Any]? {
        let cacheKey = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        cacheLock.lock()
        if let cached = appInfoCache[cacheKey] {
            cacheLock.unlock()
            return cached
        }
        if missingAppInfoPaths.contains(cacheKey) {
            cacheLock.unlock()
            return nil
        }
        cacheLock.unlock()

        let infoURLs = [
            bundleURL.appendingPathComponent("Contents/Info.plist"),
            bundleURL.appendingPathComponent("Info.plist"),
        ]

        for infoURL in infoURLs {
            guard let data = try? Data(contentsOf: infoURL),
                  let propertyList = try? PropertyListSerialization.propertyList(from: data, format: nil),
                  let dictionary = propertyList as? [String: Any] else { continue }

            cacheLock.lock()
            appInfoCache[cacheKey] = dictionary
            cacheLock.unlock()
            return dictionary
        }

        cacheLock.lock()
        missingAppInfoPaths.insert(cacheKey)
        cacheLock.unlock()
        return nil
    }

    private func isIOSApplicationBundle(at bundleURL: URL) -> Bool {
        guard let info = appInfoDictionary(at: bundleURL) else { return false }
        return (info["LSRequiresIPhoneOS"] as? Bool == true) || info["UIDeviceFamily"] != nil
    }

    private func applicationNameMatches(_ appName: String, bundleURL: URL) -> Bool {
        let target = normalize(appName)
        return !target.isEmpty && applicationAliases(at: bundleURL).contains {
            normalize($0) == target
        }
    }

    private func declaredIconNames(in object: Any) -> [String] {
        if let dictionary = object as? [String: Any] {
            return dictionary.flatMap { key, value -> [String] in
                var names: [String] = []
                if key == "CFBundleIconName" || key.hasPrefix("CFBundleIconFile") {
                    if let name = value as? String {
                        names.append(name)
                    } else if let values = value as? [String] {
                        names.append(contentsOf: values)
                    }
                }
                names.append(contentsOf: declaredIconNames(in: value))
                return names
            }
        }
        if let array = object as? [Any] {
            return array.flatMap { declaredIconNames(in: $0) }
        }
        return []
    }

    static func opaqueContentMetrics(
        of image: NSImage,
        sampleSize: Int = 64,
        alphaThreshold: CGFloat = 0.15
    ) -> (normalizedRect: NSRect, cornersOpaque: Bool)? {
        guard sampleSize > 4,
              image.size.width > 0,
              image.size.height > 0,
              let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: sampleSize,
                  pixelsHigh: sampleSize,
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              ),
              let context = NSGraphicsContext(bitmapImageRep: rep) else {
            return nil
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: sampleSize, height: sampleSize).fill()
        image.draw(
            in: NSRect(x: 0, y: 0, width: sampleSize, height: sampleSize),
            from: .zero,
            operation: .copy,
            fraction: 1
        )
        NSGraphicsContext.restoreGraphicsState()

        var minX = sampleSize
        var maxX = -1
        var minY = sampleSize
        var maxY = -1
        for y in 0..<sampleSize {
            for x in 0..<sampleSize {
                let alpha = rep.colorAt(x: x, y: y)?.alphaComponent ?? 0
                if alpha > alphaThreshold {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        guard maxX >= minX, maxY >= minY else { return nil }

        let size = CGFloat(sampleSize)
        // NSBitmapImageRep colorAt(x:y:) uses a top-left origin; convert to bottom-left NSImage space.
        let rect = NSRect(
            x: CGFloat(minX) / size,
            y: CGFloat(sampleSize - 1 - maxY) / size,
            width: CGFloat(maxX - minX + 1) / size,
            height: CGFloat(maxY - minY + 1) / size
        )

        let cornerCoords = [
            (0, 0),
            (sampleSize - 1, 0),
            (0, sampleSize - 1),
            (sampleSize - 1, sampleSize - 1),
        ]
        let cornersOpaque = cornerCoords.allSatisfy { x, y in
            (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.85
        }
        return (rect, cornersOpaque)
    }

    static func normalizedAppIcon(_ image: NSImage) -> NSImage {
        let side = max(image.size.width, image.size.height, 128)
        guard image.size.width > 0,
              image.size.height > 0,
              let metrics = opaqueContentMetrics(of: image) else {
            return image
        }

        let contentRect = metrics.normalizedRect
        let targetSpan: CGFloat = 0.824

        // Full-bleed unpadded square icons (e.g. wrapped iOS app PNGs):
        // inset and mask to a native macOS squircle matching standard optical size.
        if contentRect.width >= 0.96 && contentRect.height >= 0.96 && metrics.cornersOpaque {
            let canvasSize = NSSize(width: side, height: side)
            let drawSide = side * targetSpan
            let inset = (side - drawSide) / 2
            let iconRect = NSRect(x: inset, y: inset, width: drawSide, height: drawSide)
            let cornerRadius = iconRect.width * 0.225

            let normalized = NSImage(size: canvasSize, flipped: false) { _ in
                NSGraphicsContext.saveGraphicsState()
                defer { NSGraphicsContext.restoreGraphicsState() }

                NSBezierPath(
                    roundedRect: iconRect,
                    xRadius: cornerRadius,
                    yRadius: cornerRadius
                ).addClip()
                NSGraphicsContext.current?.imageInterpolation = .high
                image.draw(in: iconRect, from: .zero, operation: .copy, fraction: 1)
                return true
            }
            normalized.isTemplate = false
            return normalized
        }

        // Already within standard macOS optical padding (~76%–88%), including Mac Catalyst
        // apps like Infuse/Messages/Maps that declare UIDeviceFamily: keep original untouched.
        let maxSpan = max(contentRect.width, contentRect.height)
        if maxSpan >= 0.76 && maxSpan <= 0.88 {
            return image
        }

        // Over-padded (tiny) or unpadded transparent icons: recenter and scale visible
        // content uniformly to match macOS standard icon proportions.
        let sourceRect = NSRect(
            x: contentRect.minX * image.size.width,
            y: contentRect.minY * image.size.height,
            width: contentRect.width * image.size.width,
            height: contentRect.height * image.size.height
        )
        let maxSourceDim = max(sourceRect.width, sourceRect.height)
        guard maxSourceDim > 0 else { return image }

        let scale = (side * targetSpan) / maxSourceDim
        let destSize = NSSize(width: sourceRect.width * scale, height: sourceRect.height * scale)
        let destRect = NSRect(
            x: (side - destSize.width) / 2,
            y: (side - destSize.height) / 2,
            width: destSize.width,
            height: destSize.height
        )
        let canvasSize = NSSize(width: side, height: side)
        let normalized = NSImage(size: canvasSize, flipped: false) { _ in
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current?.imageInterpolation = .high
            image.draw(in: destRect, from: sourceRect, operation: .copy, fraction: 1)
            return true
        }
        normalized.isTemplate = false
        return normalized
    }

    private func declaredIcon(at bundleURL: URL) -> NSImage? {
        guard let info = appInfoDictionary(at: bundleURL) else { return nil }
        let resourceURLs = [
            bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true),
            bundleURL.appendingPathComponent("Resources", isDirectory: true),
            bundleURL,
        ]

        for declaredName in declaredIconNames(in: info) {
            let name = (declaredName as NSString).deletingPathExtension
            let originalExtension = (declaredName as NSString).pathExtension
            let filenames = originalExtension.isEmpty
                ? ["\(name)@3x.png", "\(name)@2x.png", "\(name).png", "\(name).icns", name]
                : [declaredName]

            for resourceURL in resourceURLs {
                for filename in filenames {
                    let iconURL = resourceURL.appendingPathComponent(filename)
                    if let image = NSImage(contentsOf: iconURL),
                       Self.opaqueContentMetrics(of: image) != nil {
                        return Self.normalizedAppIcon(image)
                    }
                }
            }
        }
        return nil
    }

    private func iconForApplication(at outerURL: URL) -> NSImage {
        let cacheKey = outerURL.resolvingSymlinksInPath().standardizedFileURL.path
        cacheLock.lock()
        if let cached = applicationIconCache[cacheKey] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let bundleURLs = appBundleURLs(at: outerURL)
        let icon: NSImage
        for bundleURL in bundleURLs {
            if let declaredIcon = declaredIcon(at: bundleURL) {
                icon = declaredIcon
                cacheLock.lock()
                applicationIconCache[cacheKey] = icon
                cacheLock.unlock()
                return icon
            }
        }
        icon = Self.normalizedAppIcon(
            NSWorkspace.shared.icon(forFile: (bundleURLs.first ?? outerURL).path)
        )
        cacheLock.lock()
        applicationIconCache[cacheKey] = icon
        cacheLock.unlock()
        return icon
    }

    private static func systemExtensionIcon(
        at path: String,
        fallbackCoreTypesName: String,
        fallbackSymbolName: String
    ) -> NSImage {
        if FileManager.default.fileExists(atPath: path) {
            return NSWorkspace.shared.icon(forFile: path)
        }
        return coreTypesIcon(named: fallbackCoreTypesName, fallbackSymbolName: fallbackSymbolName)
    }

    private static func coreTypesIcon(named filename: String, fallbackSymbolName: String) -> NSImage {
        let path = "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/\(filename)"
        if let image = NSImage(contentsOfFile: path) {
            return image
        }

        if #available(macOS 11.0, *),
           let symbolImage = NSImage(systemSymbolName: fallbackSymbolName, accessibilityDescription: nil) {
            return symbolImage.withSymbolConfiguration(.init(pointSize: 16, weight: .regular)) ?? symbolImage
        }

        return NSWorkspace.shared.icon(for: .unixExecutable)
    }
}
