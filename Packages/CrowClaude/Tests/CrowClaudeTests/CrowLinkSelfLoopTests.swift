import Foundation
import Testing
import CrowCore
@testable import CrowClaude

/// #1646: `{devRoot}/.claude/bin/crow` ended up as a symlink to itself, and
/// every hook failed with "Too many levels of symbolic links".
///
/// Inside an agent session `{devRoot}/.claude/bin` is first on PATH. A process
/// with no sibling `crow` (a test runner) looked `crow` up on PATH, found the
/// link it was about to rewrite, and pointed the link at itself.
@Suite("crow CLI link never points at itself")
struct CrowLinkSelfLoopTests {
    /// A temp dev root whose `.claude/bin/crow` link points at a working
    /// "installed" crow, the shape of a healthy operator machine.
    private struct Fixture {
        let root: URL
        let devRoot: String
        let link: String
        let installed: String
        let fallbackLink: String

        init() throws {
            let fm = FileManager.default
            root = fm.temporaryDirectory.appendingPathComponent("crow-1646-\(UUID().uuidString)")
            devRoot = root.appendingPathComponent("dev").path
            let binDir = (devRoot as NSString).appendingPathComponent(".claude/bin")
            try fm.createDirectory(atPath: binDir, withIntermediateDirectories: true)
            installed = try Self.makeExecutable(in: root.appendingPathComponent("installed").path)
            link = (binDir as NSString).appendingPathComponent("crow")
            try fm.createSymbolicLink(atPath: link, withDestinationPath: installed)
            fallbackLink = root.appendingPathComponent("fallback/bin/crow").path
        }

        static func makeExecutable(in dir: String) throws -> String {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let path = (dir as NSString).appendingPathComponent("crow")
            try "#!/bin/sh\nexit 0\n".write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            return path
        }

        func cleanUp() { try? FileManager.default.removeItem(at: root) }

        var inode: UInt64? {
            (try? FileManager.default.attributesOfItem(atPath: link)[.systemFileNumber] as? NSNumber)?
                .uint64Value
        }

        /// The link resolves to an executable and none of its hops is itself.
        func expectHealthy(sourceLocation: SourceLocation = #_sourceLocation) throws {
            #expect(FileManager.default.isExecutableFile(atPath: link), sourceLocation: sourceLocation)
            let chain = ClaudeHookConfigWriter.symlinkChain(from: link)
            #expect(chain.count == Set(chain).count, "link loops: \(chain)", sourceLocation: sourceLocation)
            let destination = try FileManager.default.destinationOfSymbolicLink(atPath: link)
            #expect(ClaudeHookConfigWriter.canonicalLocation(destination)
                    != ClaudeHookConfigWriter.canonicalLocation(link), sourceLocation: sourceLocation)
        }
    }

    // MARK: - The issue's acceptance test

    /// No sibling `crow`, and a PATH whose first entry is `{devRoot}/.claude/bin`
    /// holding a working link: resolution must leave a link that reaches an
    /// executable, never one that points at itself.
    @Test func agentShellPATHNeverProducesASelfLink() throws {
        let fx = try Fixture()
        defer { fx.cleanUp() }
        let otherInstall = try Fixture.makeExecutable(in: fx.root.appendingPathComponent("other").path)
        let binDir = (fx.devRoot as NSString).appendingPathComponent(".claude/bin")

        let found = ClaudeHookConfigWriter.appCrowBinary(
            executablePath: fx.root.appendingPathComponent("runner/swiftpm-testing-helper").path,
            searchPATH: "\(binDir):\((otherInstall as NSString).deletingLastPathComponent)",
            fallbackCandidates: [])
        #expect(found == otherInstall, "the managed link on PATH must be skipped")

        let resolved = ClaudeHookConfigWriter.resolveCrowBinary(
            devRoot: fx.devRoot, appCrowPath: found, stableFallbackLink: fx.fallbackLink)

        #expect(resolved == fx.link)
        try fx.expectHealthy()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fx.link) == otherInstall)
    }

    /// The same PATH with nothing but the managed link on it: there is no app
    /// binary to point at, so the working link is kept as it is rather than
    /// deleted.
    @Test func onlyTheManagedLinkOnPATHKeepsTheLinkAsItIs() throws {
        let fx = try Fixture()
        defer { fx.cleanUp() }
        let before = fx.inode

        let found = ClaudeHookConfigWriter.appCrowBinary(
            executablePath: fx.root.appendingPathComponent("runner/swiftpm-testing-helper").path,
            searchPATH: (fx.devRoot as NSString).appendingPathComponent(".claude/bin"),
            fallbackCandidates: [])
        #expect(found == nil)

        #expect(ClaudeHookConfigWriter.materializeCrowSymlink(at: fx.link, target: found) == fx.link)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fx.link) == fx.installed)
        #expect(fx.inode == before)
        try fx.expectHealthy()
    }

    // MARK: - materializeCrowSymlink refuses a target that loops back

    /// What the old `appCrowBinary()` handed over: the link's own path.
    @Test func refusesTheLinkItselfAsTarget() throws {
        let fx = try Fixture()
        defer { fx.cleanUp() }
        let before = fx.inode

        #expect(ClaudeHookConfigWriter.ensureCrowCLISymlink(devRoot: fx.devRoot, appCrowPath: fx.link) == fx.link)

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fx.link) == fx.installed)
        #expect(fx.inode == before, "a refused target must leave the link alone, not relink it")
        try fx.expectHealthy()
    }

    /// `~/.local/bin/crow → {devRoot}/.claude/bin/crow`: pointing the link at
    /// it would make a two-link cycle.
    @Test func refusesATargetThatSymlinksToTheLink() throws {
        let fx = try Fixture()
        defer { fx.cleanUp() }
        let otherDir = fx.root.appendingPathComponent("local-bin").path
        try FileManager.default.createDirectory(atPath: otherDir, withIntermediateDirectories: true)
        let other = (otherDir as NSString).appendingPathComponent("crow")
        try FileManager.default.createSymbolicLink(atPath: other, withDestinationPath: fx.link)
        let before = fx.inode

        #expect(ClaudeHookConfigWriter.ensureCrowCLISymlink(devRoot: fx.devRoot, appCrowPath: other) == fx.link)

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fx.link) == fx.installed)
        #expect(fx.inode == before)
        try fx.expectHealthy()
    }

    /// The link reached through a symlinked parent directory is still the link.
    @Test func refusesTheLinkReachedThroughASymlinkedDirectory() throws {
        let fx = try Fixture()
        defer { fx.cleanUp() }
        let alias = fx.root.appendingPathComponent("alias").path
        try FileManager.default.createSymbolicLink(
            atPath: alias, withDestinationPath: (fx.devRoot as NSString).appendingPathComponent(".claude/bin"))
        let before = fx.inode

        let target = (alias as NSString).appendingPathComponent("crow")
        #expect(ClaudeHookConfigWriter.ensureCrowCLISymlink(devRoot: fx.devRoot, appCrowPath: target) == fx.link)

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fx.link) == fx.installed)
        #expect(fx.inode == before)
    }

    /// A relative link back to itself, spelled differently, is the same cycle.
    @Test func refusesARelativeLinkBackToTheLink() throws {
        let fx = try Fixture()
        defer { fx.cleanUp() }
        let otherDir = fx.root.appendingPathComponent("rel").path
        try FileManager.default.createDirectory(atPath: otherDir, withIntermediateDirectories: true)
        let other = (otherDir as NSString).appendingPathComponent("crow")
        try FileManager.default.createSymbolicLink(atPath: other, withDestinationPath: "../dev/./.claude/bin/crow")
        #expect(FileManager.default.isExecutableFile(atPath: other))

        #expect(ClaudeHookConfigWriter.ensureCrowCLISymlink(devRoot: fx.devRoot, appCrowPath: other) == fx.link)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fx.link) == fx.installed)
    }

    /// The stable fallback link gets the same protection.
    @Test func fallbackLinkRefusesItselfToo() throws {
        let fx = try Fixture()
        defer { fx.cleanUp() }
        let fallbackDir = (fx.fallbackLink as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: fallbackDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: fx.fallbackLink, withDestinationPath: fx.installed)

        #expect(ClaudeHookConfigWriter.materializeCrowSymlink(at: fx.fallbackLink, target: fx.fallbackLink)
                == fx.fallbackLink)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fx.fallbackLink) == fx.installed)
    }

    // MARK: - Healing and keeping

    /// A link already stuck pointing at itself (the state #1646 left behind)
    /// is replaced once a real target exists.
    @Test func healsALinkThatAlreadyPointsAtItself() throws {
        let fx = try Fixture()
        defer { fx.cleanUp() }
        try FileManager.default.removeItem(atPath: fx.link)
        try FileManager.default.createSymbolicLink(atPath: fx.link, withDestinationPath: fx.link)
        #expect(!FileManager.default.isExecutableFile(atPath: fx.link))

        #expect(ClaudeHookConfigWriter.ensureCrowCLISymlink(devRoot: fx.devRoot, appCrowPath: fx.installed) == fx.link)

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fx.link) == fx.installed)
        try fx.expectHealthy()
    }

    /// Self-loop plus nothing better to point at: the broken link is removed,
    /// as any broken link is, so it can't shadow a working PATH install.
    @Test func removesASelfLinkWhenThereIsNoTarget() throws {
        let fx = try Fixture()
        defer { fx.cleanUp() }
        try FileManager.default.removeItem(atPath: fx.link)
        try FileManager.default.createSymbolicLink(atPath: fx.link, withDestinationPath: fx.link)

        #expect(ClaudeHookConfigWriter.materializeCrowSymlink(at: fx.link, target: fx.link) == nil)
        #expect((try? FileManager.default.attributesOfItem(atPath: fx.link)) == nil)
    }

    @Test func keepsAWorkingLinkWhenTheTargetIsNotExecutable() throws {
        let fx = try Fixture()
        defer { fx.cleanUp() }
        let missing = fx.root.appendingPathComponent("gone/crow").path

        #expect(ClaudeHookConfigWriter.materializeCrowSymlink(at: fx.link, target: missing) == fx.link)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fx.link) == fx.installed)
    }

    // MARK: - appCrowBinary skips managed links

    /// A PATH install that is itself a link into some dev root's managed link
    /// is not the app's binary.
    @Test func appCrowBinarySkipsAnEntryThatLinksIntoAManagedLink() throws {
        let fx = try Fixture()
        defer { fx.cleanUp() }
        let localBin = fx.root.appendingPathComponent("local-bin").path
        try FileManager.default.createDirectory(atPath: localBin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: (localBin as NSString).appendingPathComponent("crow"), withDestinationPath: fx.link)
        let real = try Fixture.makeExecutable(in: fx.root.appendingPathComponent("real").path)

        let found = ClaudeHookConfigWriter.appCrowBinary(
            executablePath: fx.root.appendingPathComponent("runner/xctest").path,
            searchPATH: localBin,
            fallbackCandidates: [real])
        #expect(found == real)
    }

    /// The sibling of the running executable still wins when it is a real binary.
    @Test func appCrowBinaryPrefersARealSibling() throws {
        let fx = try Fixture()
        defer { fx.cleanUp() }
        let appDir = fx.root.appendingPathComponent("app").path
        let sibling = try Fixture.makeExecutable(in: appDir)

        let found = ClaudeHookConfigWriter.appCrowBinary(
            executablePath: (appDir as NSString).appendingPathComponent("crowd"),
            searchPATH: (fx.devRoot as NSString).appendingPathComponent(".claude/bin"),
            fallbackCandidates: [])
        #expect(found == sibling)
    }

    @Test func managedLinkDetection() throws {
        let fx = try Fixture()
        defer { fx.cleanUp() }
        #expect(ClaudeHookConfigWriter.isManagedCrowLink(fx.link))
        #expect(ClaudeHookConfigWriter.isManagedCrowLink(ClaudeHookConfigWriter.liveStableFallbackLinkPath()))
        #expect(ClaudeHookConfigWriter.isManagedCrowLink(ClaudeHookConfigWriter.stableFallbackLinkPath()))
        #expect(!ClaudeHookConfigWriter.isManagedCrowLink(fx.installed))
        #expect(!ClaudeHookConfigWriter.isManagedCrowLink(fx.root.appendingPathComponent("usr/local/bin/crow").path))
    }

    // MARK: - Test isolation (ADR 0012)

    /// A test process resolves the stable fallback link into the temp
    /// directory, so `resolveCrowBinary(devRoot: nil)` from a test never
    /// retargets the operator's real `~/.local/share/crow/bin/crow`.
    @Test func stableFallbackLinkIsATempPathUnderTests() {
        let path = ClaudeHookConfigWriter.stableFallbackLinkPath()
        #expect(path != ClaudeHookConfigWriter.liveStableFallbackLinkPath())
        #expect(path.hasPrefix(NSTemporaryDirectory()))
    }
}
