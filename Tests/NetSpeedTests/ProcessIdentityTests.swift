import XCTest
@testable import NetSpeed

final class ProcessIdentityTests: XCTestCase {
    func testStableIDUsesBundleIdentifierAcrossBundlePathChanges() {
        let first = ProcessIdentityResolver.stableID(
            bundleIdentifier: "com.example.product",
            bundleURL: URL(fileURLWithPath: "/Applications/Example.app")
        )
        let second = ProcessIdentityResolver.stableID(
            bundleIdentifier: "com.example.product",
            bundleURL: URL(fileURLWithPath: "/Applications/示例.app")
        )

        XCTAssertEqual(first, second)
        XCTAssertEqual(first, "bundle:com.example.product")
    }

    func testLocalizedNamesMigrateToOneStableIdentity() {
        var index = IdentityAliasIndex()
        index.add(
            stableID: "bundle:com.example.product",
            displayName: "示例",
            aliases: ["Example", "示例"]
        )

        let migrated = UsageIdentityMigration.migrate(
            ["Example": 40, "示例": 60],
            using: index
        )

        XCTAssertEqual(migrated, ["bundle:com.example.product": 100])
    }

    func testConflictingAliasRemainsUnchanged() {
        var index = IdentityAliasIndex()
        index.add(stableID: "bundle:one", displayName: "One", aliases: ["Helper"])
        index.add(stableID: "bundle:two", displayName: "Two", aliases: ["Helper"])

        let migrated = UsageIdentityMigration.migrate(["Helper": 75], using: index)

        XCTAssertEqual(migrated, ["Helper": 75])
    }

    func testLegacyMigrationIsIdempotent() {
        var index = IdentityAliasIndex()
        index.add(stableID: "bundle:com.example.product", displayName: "Example", aliases: ["Example"])

        let first = UsageIdentityMigration.migrate(["Example": 25], using: index)
        let second = UsageIdentityMigration.migrate(first, using: index)

        XCTAssertEqual(first, second)
    }

    func testLegacyDiaHelperAliasIsIsolatedToMigration() {
        var index = IdentityAliasIndex()
        index.add(stableID: "bundle:company.thebrowser", displayName: "Dia", aliases: ["Dia"])
        UsageIdentityMigration.addLegacyV3DiaAliases(to: &index)

        let migrated = UsageIdentityMigration.migrate(["Browser Helper": 25], using: index)

        XCTAssertEqual(migrated, ["bundle:company.thebrowser": 25])
    }

    func testWrappedIOSExecutableUsesInnerApplicationBundle() {
        let executable = "/Applications/rednote.app/Wrapper/discover.app/discover"

        let bundleURL = ProcessIdentityResolver.owningApplicationBundleURL(
            containingExecutableAt: executable
        )

        XCTAssertEqual(bundleURL?.path, "/Applications/rednote.app/Wrapper/discover.app")
    }

    func testRegularHelperUsesOwningOuterApplicationBundle() {
        let executable = "/Applications/Dia.app/Contents/Frameworks/Browser Helper.app/Contents/MacOS/Browser Helper"

        let bundleURL = ProcessIdentityResolver.owningApplicationBundleURL(
            containingExecutableAt: executable
        )

        XCTAssertEqual(bundleURL?.path, "/Applications/Dia.app")
    }

    func testFullExecutableNameReplacesTruncatedNettopName() {
        let resolved = ProcessIdentityResolver.fullExecutableName(
            executablePath: "/usr/libexec/AirPlayXPCHelper",
            rawName: "AirPlayXPCHelpe"
        )
        XCTAssertEqual(resolved, "AirPlayXPCHelper")
    }

    func testSystemServicePrefixesIncludeSbinAndCryptexes() {
        XCTAssertTrue(ProcessIdentityResolver.isSystemServiceExecutable(at: "/sbin/nfsd"))
        XCTAssertTrue(ProcessIdentityResolver.isSystemServiceExecutable(
            at: "/System/Volumes/Preboot/Cryptexes/OS/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking"
        ))
        XCTAssertFalse(ProcessIdentityResolver.isSystemInternalPath("/System/Applications/Passwords.app/Contents/MacOS/Passwords"))
        XCTAssertFalse(ProcessIdentityResolver.isSystemInternalPath("/Applications/Dia.app/Contents/MacOS/Dia"))
    }

    func testScriptLabelDisambiguatesGenericDaemonFiles() {
        let label = ProcessIdentityResolver.scriptLabel(
            executableName: "node",
            arguments: [
                "/opt/homebrew/opt/node@22/bin/node",
                "/Users/example/.claude/skills/claude-to-im-skill/dist/daemon.mjs",
            ]
        )
        XCTAssertEqual(label, "claude-to-im-skill")
    }

    func testScriptLabelSkipsBunSubcommandAndPreloadFlag() {
        let label = ProcessIdentityResolver.scriptLabel(
            executableName: "magpie-bun",
            arguments: [
                "/Users/example/.cache/magpie/bun/1.4.5/magpie-bun",
                "run",
                "--preload",
                "/Users/example/.cache/magpie/plugin-host/opens-abc.js",
                "/Users/example/.cache/magpie/plugin-host/host-xyz.js",
            ]
        )
        XCTAssertEqual(label, "host-xyz")
    }

    func testScriptLabelSupportsPythonModule() {
        let label = ProcessIdentityResolver.scriptLabel(
            executableName: "python3",
            arguments: ["/usr/bin/python3", "-m", "http.server", "8080"]
        )
        XCTAssertEqual(label, "http.server")
    }

    func testOwningAppBundleFromArgumentsIgnoresSystemInternalAndFlags() {
        let bundleURL = ProcessIdentityResolver.owningApplicationBundleURL(inArguments: [
            "node",
            "--config",
            "/System/Library/foo.app/Contents/Resources/cfg.json",
            "/Applications/MyTool.app/Contents/Resources/worker.js",
        ])
        XCTAssertEqual(bundleURL?.path, "/Applications/MyTool.app")
    }

    func testSystemServiceDetailLabelPrefersLaunchAgentLabel() {
        let detail = ProcessIdentityResolver.systemServiceDetailLabel(
            executableName: "cloudflared",
            arguments: ["/opt/homebrew/bin/cloudflared", "tunnel", "run"],
            launchAgentLabel: "com.sparcar.comment-tunnel"
        )
        XCTAssertEqual(detail, "sparcar.comment-tunnel (cloudflared)")
    }

    func testShouldShowBreakdownOnlyWhenUseful() {
        XCTAssertFalse(TrafficDashboardViewController.shouldShowBreakdown(parentName: "Dia", childNames: ["Dia"]))
        XCTAssertTrue(TrafficDashboardViewController.shouldShowBreakdown(parentName: "Dia", childNames: ["Browser Helper (Aperitif)"]))
        XCTAssertTrue(TrafficDashboardViewController.shouldShowBreakdown(parentName: "System Services", childNames: ["mDNSResponder"]))
        XCTAssertTrue(TrafficDashboardViewController.shouldShowBreakdown(parentName: "magpie", childNames: ["magpie", "magpie-bun"]))
    }

    func testKernelSocketPortParsesIPv4AndIPv6Endpoints() {
        XCTAssertEqual(ProcessIdentityResolver.kernelSocketPort(fromEndpoint: "udp4 *:2049<->*:*"), 2049)
        XCTAssertEqual(ProcessIdentityResolver.kernelSocketPort(fromEndpoint: "tcp4 10.0.0.2:2049<->10.0.0.5:51234"), 2049)
        XCTAssertEqual(ProcessIdentityResolver.kernelSocketPort(fromEndpoint: "udp6 *.319<->*.*"), 319)
        XCTAssertEqual(ProcessIdentityResolver.kernelSocketPort(fromEndpoint: "udp6 ::.2049<->*.*"), 2049)
        XCTAssertNil(ProcessIdentityResolver.kernelSocketPort(fromEndpoint: "invalid"))
    }

    func testParseNFSMountsHandlesSpacesAndIPv6() {
        let output = """
        All mounts on localhost:
        nas.local:/Volumes/External Drive/media
        [fe80::1]:/Users/alice/Videos
        """
        let mounts = ProcessIdentityResolver.parseNFSMounts(fromShowmountOutput: output)
        XCTAssertEqual(mounts.count, 2)
        XCTAssertEqual(mounts[0].client, "nas.local")
        XCTAssertEqual(mounts[0].exportPath, "/Volumes/External Drive/media")
        XCTAssertEqual(mounts[1].client, "fe80::1")
        XCTAssertEqual(mounts[1].exportPath, "/Users/alice/Videos")
    }

    func testParseNFSExportPathsIgnoresComments() {
        let content = """
        # comment line
        "/Volumes/Data/Movies" -ro -alldirs 10.0.0.5
        /Users/alice/Public -ro
        """
        let paths = ProcessIdentityResolver.parseNFSExportPaths(fromExportsFile: content)
        XCTAssertEqual(paths, ["/Volumes/Data/Movies", "/Users/alice/Public"])
    }

    func testNFSDetailLabelIsGenericAndHumanReadable() {
        XCTAssertEqual(
            ProcessIdentityResolver.nfsDetailLabel(
                mounts: [(client: "10.0.0.5", exportPath: "/Volumes/Data/Movies")],
                exportPaths: [],
                protoLabel: "UDP 2049"
            ),
            "10.0.0.5 · Movies"
        )
        XCTAssertEqual(
            ProcessIdentityResolver.nfsDetailLabel(
                mounts: [],
                exportPaths: ["/Users/alice/Videos"],
                protoLabel: "UDP 2049"
            ),
            "Videos (UDP 2049)"
        )
        XCTAssertEqual(
            ProcessIdentityResolver.nfsDetailLabel(
                mounts: [],
                exportPaths: [],
                protoLabel: "UDP 2049"
            ),
            "NFS Server (UDP 2049)"
        )
    }

    func testNormalizedAppIconInsetsFullBleedIOSSquare() {
        let size = NSSize(width: 128, height: 128)
        let fullBleed = NSImage(size: size, flipped: false) { rect in
            NSColor.systemRed.setFill()
            rect.fill()
            return true
        }
        let normalized = ProcessIdentityResolver.normalizedAppIcon(fullBleed)
        let metrics = ProcessIdentityResolver.opaqueContentMetrics(of: normalized)
        XCTAssertNotNil(metrics)
        XCTAssertFalse(metrics!.cornersOpaque)
        XCTAssertGreaterThan(metrics!.normalizedRect.width, 0.78)
        XCTAssertLessThan(metrics!.normalizedRect.width, 0.87)
    }

    func testNormalizedAppIconPreservesStandardMacOSPaddedIcon() {
        let size = NSSize(width: 128, height: 128)
        let padded = NSImage(size: size, flipped: false) { _ in
            NSColor.clear.setFill()
            NSRect(origin: .zero, size: size).fill()
            NSColor.systemBlue.setFill()
            NSBezierPath(roundedRect: NSRect(x: 12, y: 12, width: 104, height: 104), xRadius: 22, yRadius: 22).fill()
            return true
        }
        let normalized = ProcessIdentityResolver.normalizedAppIcon(padded)
        XCTAssertTrue(normalized === padded)
    }

    func testNormalizedAppIconExpandsOverPaddedIcon() {
        let size = NSSize(width: 128, height: 128)
        let tiny = NSImage(size: size, flipped: false) { _ in
            NSColor.clear.setFill()
            NSRect(origin: .zero, size: size).fill()
            NSColor.systemOrange.setFill()
            NSBezierPath(roundedRect: NSRect(x: 28, y: 28, width: 72, height: 72), xRadius: 16, yRadius: 16).fill()
            return true
        }
        let normalized = ProcessIdentityResolver.normalizedAppIcon(tiny)
        let metrics = ProcessIdentityResolver.opaqueContentMetrics(of: normalized)
        XCTAssertNotNil(metrics)
        XCTAssertGreaterThan(metrics!.normalizedRect.width, 0.78)
        XCTAssertLessThan(metrics!.normalizedRect.width, 0.87)
    }
}
