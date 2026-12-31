import Darwin
@testable import Flyrail
import Foundation
import Testing

private struct Evidence: Equatable {
    let inode: ino_t
    let seconds: Int
    let nanoseconds: Int
    let mode: mode_t
    let content: Data?
}

private struct Neighborhood {
    let root: NativeTestRoot
    let source: URL
    let skills: URL

    init(neighbors: Bool = true) throws {
        root = try NativeTestRoot()
        source = root.url.appending(path: "loadout")
        skills = source.appending(path: "skills")
        try write("home/.config/loadout/config.toml", "source = '\(source.path)'\nprofile = 'default'\n")
        try write("loadout/loadout.toml", """
        [[source]]
        name = "local"
        path = "."

        [claude]
        instructions = []

        [codex]
        instructions = []

        """)
        guard neighbors else { return }
        try write("loadout/skills/neighbor/SKILL.md", document("neighbor", "1"))
        try link("neighbor/dangling", "missing")
        try link("dangling", "missing")
    }

    private func write(_ path: String, _ text: String) throws {
        let file = root.url.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func link(_ name: String, _ target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: skills.path + "/" + name, withDestinationPath: target)
    }

    func plan(_ version: String, _ names: String...) throws -> LoadoutPreview {
        let bundle = try FlyrailBundle(
            identity: BundleIdentity(id: "toolbox", version: version),
            artifacts: names.map { name in
                try .skill(SkillArtifact(id: name, name: name, content: TreeContent(entries: [
                    BundleEntry(path: "SKILL.md", data: Data(document(name, version).utf8)),
                ])))
            },
            assets: [], dependencies: [],
        )
        guard case let .available(setup) = try discoverLoadout(home: root.child("home")) else {
            throw FlyrailValueError("expected a usable setup")
        }
        return try previewLoadout(
            bundle: bundle, destination: setup.select(source: "local", harnesses: [.claude]), store: root.store,
            options: LoadoutOptions(platform: .macOS),
        )
    }

    func removal(_ installed: LoadoutPreview) throws -> LoadoutPreview {
        try previewLoadoutRemoval(bundleID: "toolbox", location: installed.location, store: root.store)
    }

    func recover(_ installed: LoadoutPreview) throws -> InstallationResult {
        try recoverLoadout(bundleID: "toolbox", location: installed.location, store: root.store).lifecycle
    }

    func text(_ name: String) throws -> String {
        try String(contentsOfFile: "\(skills.path)/\(name)/SKILL.md", encoding: .utf8)
    }

    func evidence() throws -> [String: Evidence] {
        let names = try FileManager.default.subpathsOfDirectory(atPath: skills.path)
        return try Dictionary(uniqueKeysWithValues: names.map { try ($0, evidence(skills.path + "/" + $0)) })
    }

    func containerIdentity() throws -> ino_t {
        try evidence(skills.path).inode
    }

    private func evidence(_ path: String) throws -> Evidence {
        var metadata = stat()
        try #require(lstat(path, &metadata) == 0)
        let content: Data? = switch metadata.st_mode & S_IFMT {
        case S_IFLNK: try Data(FileManager.default.destinationOfSymbolicLink(atPath: path).utf8)
        case S_IFREG: try Data(contentsOf: URL(fileURLWithPath: path))
        default: nil
        }
        return Evidence(inode: metadata.st_ino, seconds: metadata.st_mtimespec.tv_sec,
                        nanoseconds: metadata.st_mtimespec.tv_nsec, mode: metadata.st_mode, content: content)
    }

    func interrupted(_ plan: LoadoutPreview, seam: NativeTransactionSeam) throws {
        #expect(throws: NativeSimulatedCrash.self) {
            try LifecycleExecution.withPreviewLocks(plan.lifecycle, timeout: .zero) {
                try LifecycleExecution.run(plan.lifecycle, locks: $0, seam: seam)
            }
        }
    }
}

private func document(_ name: String, _ version: String) -> String {
    "---\nname: \(name)\ndescription: Version \(version)\n---\n"
}

@Test
func loadoutLifecycleLeavesNeighboringSkillsAndLinksAlone() throws {
    let space = try Neighborhood()
    defer { try? space.root.cleanup() }
    let before = try space.evidence()
    let container = try space.containerIdentity()
    let plans = try ["1", "2"].map { version in
        let plan = try space.plan(version, "probe")
        #expect(plan.applicable)
        #expect(applyLoadout(plan).lifecycle.status == .applied)
        #expect(try space.text("probe") == document("probe", version))
        #expect(try space.evidence().filter { !$0.key.contains("probe") } == before)
        return plan
    }
    #expect(try applyLoadout(space.removal(#require(plans.last))).lifecycle.status == .applied)
    #expect(try space.evidence() == before)
    #expect(try space.containerIdentity() == container)
}

@Test
func loadoutRefusesALinkAtTheSelectedSkillWithoutFollowingIt() throws {
    let space = try Neighborhood()
    defer { try? space.root.cleanup() }
    try space.link("probe", "neighbor")
    let before = try space.evidence()
    let plan = try space.plan("1", "probe")
    #expect(!plan.applicable)
    let error = applyLoadout(plan).lifecycle.error
    #expect(error?.code == .unsafePath)
    #expect(try error?.path == space.root.child("loadout/skills/probe"))
    #expect(try space.evidence() == before)
    #expect(try space.root.store.keys(prefix: "").isEmpty)
}

@Test
func interruptionBetweenTwoSkillsRestoresBothUnderOneReceipt() throws {
    let space = try Neighborhood()
    defer { try? space.root.cleanup() }
    let first = try space.plan("1", "alpha", "beta")
    #expect(applyLoadout(first).lifecycle.status == .applied)
    let before = try space.evidence()
    let skills = try space.root.child("loadout/skills")
    let receipt = try storedReceipt(skills, store: space.root.store)
    try space.interrupted(space.plan("2", "alpha", "beta"), seam: NativeTransactionSeam { boundary in
        if boundary == "staging", (try? space.text("alpha")) == document("alpha", "2") {
            throw NativeSimulatedCrash(boundary)
        }
    })
    #expect(try space.text("alpha") == document("alpha", "2"))
    #expect(!FileManager.default.fileExists(atPath: space.skills.appending(path: "beta").path))
    try space.link("late", "missing")
    #expect(try space.recover(first).status == .applied)
    try FileManager.default.removeItem(atPath: space.skills.path + "/late")
    #expect(try space.evidence() == before)
    #expect(try storedReceipt(skills, store: space.root.store) == receipt)
    #expect(try applyLoadout(space.plan("2", "alpha", "beta")).lifecycle.status == .applied)
    #expect(try space.text("beta") == document("beta", "2"))
}

@Test
func recoveryAfterTheCommitLeavesAReplacedContainerAlone() throws {
    let space = try Neighborhood(neighbors: false)
    defer { try? space.root.cleanup() }
    let first = try space.plan("1", "probe")
    #expect(applyLoadout(first).lifecycle.status == .applied)
    let skills = try space.root.child("loadout/skills")
    try space.interrupted(space.removal(first), seam: NativeTransactionSeam { boundary in
        if boundary == "receipt-committed", try storedReceipt(skills, store: space.root.store)?.claims.isEmpty == true {
            throw NativeSimulatedCrash(boundary)
        }
    })
    let files = FileManager.default
    let outside = space.source.appending(path: "elsewhere").path
    try #require(rmdir(space.skills.path) == 0)
    try files.createDirectory(atPath: outside, withIntermediateDirectories: false)
    try files.createSymbolicLink(atPath: space.skills.path, withDestinationPath: outside)
    #expect(try space.recover(first).error?.code == .unsafePath)
    #expect(try files.destinationOfSymbolicLink(atPath: space.skills.path) == outside)
    #expect(files.fileExists(atPath: outside))
    #expect(try transactionRecordKeys(space.root.store).isEmpty)
    try #require(unlink(space.skills.path) == 0)
    #expect(try space.recover(first).error == nil)
}

@Test
func directRemovalFinishesACommittedContainerBeforeReportingItUnsafe() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let skills = try root.child("skills")
    let bundle = try lifecycleSkills()
    let rendered = try SkillInspection.render(bundle, root: skills)
    #expect(try transactionWrite(bundle, rendered: rendered, target: root.target()).status == .applied)
    let (seam, fired) = crashSeam(at: "receipt-committed")
    #expect(throws: NativeSimulatedCrash.self) {
        try transactionRemove(bundle.identity.id, target: root.target(), seam: seam)
    }
    try #require(fired())
    try #require(rmdir(skills.displayString) == 0)
    try Data("foreign".utf8).write(to: URL(fileURLWithPath: skills.displayString))
    let result = try remove(bundleID: bundle.identity.id, target: root.target())
    #expect(result.error?.code == .unsafePath)
    #expect(try transactionRecordKeys(root.store).isEmpty)
    #expect(try Data(contentsOf: URL(fileURLWithPath: skills.displayString)) == Data("foreign".utf8))
}

private func ownedSkill(_ owner: String, in skills: ResourcePath) throws -> (FlyrailBundle, RenderedBundle) {
    try (transactionBundle("1", owner: owner), RenderedBundle(artifacts: [RenderedArtifact(
        id: owner, family: .skills, destination: skills,
        content: .tree(TreeContent(entries: [
            BundleEntry(path: "SKILL.md", data: Data(document(owner, "1").utf8)),
        ])), subtree: owner,
    )]))
}

@Test
func inspectionReportsAnotherOwnersDamagedSkillAsModified() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let skills = try root.child("skills")
    for owner in ["first", "second"] {
        let (bundle, rendered) = try ownedSkill(owner, in: skills)
        #expect(try sync(bundle: bundle, rendered: rendered, target: root.target()).status == .applied)
    }
    let link = try appendPath(skills, "second/link").displayString
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "missing")
    let observed = try inspectInstallation(bundleID: "first", target: root.target())
    #expect(observed.error == nil)
    #expect(observed.isCurrent)
    let claims = observed.resources.flatMap(\.claims)
    #expect(Dictionary(uniqueKeysWithValues: claims.map { ($0.bundleID, $0.status) }) == [
        "first": .current, "second": .modified,
    ])
}

@Test
func containerJournalRecordsOnlyTheSelectedSkill() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let skills = try root.child("skills")
    let (neighbor, renderedNeighbor) = try ownedSkill("neighbor", in: skills)
    #expect(try sync(bundle: neighbor, rendered: renderedNeighbor, target: root.target()).status == .applied)
    let (bundle, rendered) = try ownedSkill("probe", in: skills)
    let (seam, fired) = crashSeam(at: "prepare")
    #expect(throws: NativeSimulatedCrash.self) {
        try transactionWrite(bundle, rendered: rendered, target: root.target(), seam: seam)
    }
    try #require(fired())
    let journal = try #require(try StateRecords.journal(
        root.store, ResourceRef(destination: skills, kind: .skillContainer),
    )?.container)
    #expect(journal.changes.map(\.path) == ["probe"])
    #expect(journal.changes[0].staged.nodes.map(\.path) == ["", "SKILL.md"])
}

@Test(arguments: [true, false])
func publicationStopsWhenTheContainerIsReplacedBetweenTwoSkills(byALink: Bool) throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let skills = try root.child("skills")
    let outside = try root.child("outside").displayString
    let moved = try root.child("moved").displayString
    let files = FileManager.default
    try files.createDirectory(atPath: skills.displayString, withIntermediateDirectories: false)
    try files.createDirectory(atPath: outside, withIntermediateDirectories: false)
    let rendered = try RenderedBundle(artifacts: ["alpha", "beta"].map { name in
        try #require(ownedSkill(name, in: skills).1.artifacts.first)
    })
    let alpha = try appendPath(skills, "alpha").displayString
    let result = try transactionWrite(
        transactionBundle("1"), rendered: rendered, target: root.target(),
        seam: NativeTransactionSeam { boundary in
            guard boundary == "staging", files.fileExists(atPath: alpha) else { return }
            try files.moveItem(atPath: skills.displayString, toPath: moved)
            if byALink {
                try files.createSymbolicLink(atPath: skills.displayString, withDestinationPath: outside)
            } else {
                try files.createDirectory(atPath: skills.displayString, withIntermediateDirectories: false)
            }
        },
    )
    #expect(result.resources.map(\.status) == [.incomplete])
    #expect(try files.contentsOfDirectory(atPath: moved) == ["alpha"])
    #expect(try files.contentsOfDirectory(atPath: skills.displayString).isEmpty)
    #expect(try files.contentsOfDirectory(atPath: outside).isEmpty)
}

@Test(arguments: ["parent", "staged"])
func publicationStopsWhenACreatedDirectoryIsReplaced(_ replaced: String) throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let skills = try root.child("skills")
    let namespace = try appendPath(skills, "team")
    let moved = try root.child("moved").displayString
    let files = FileManager.default
    let (bundle, _) = try ownedSkill("probe", in: skills)
    let rendered = try RenderedBundle(artifacts: [RenderedArtifact(
        id: "probe", family: .skills, destination: skills,
        content: .tree(TreeContent(entries: [BundleEntry(path: "SKILL.md", data: Data())])), subtree: "team/probe",
    )])
    let result = try transactionWrite(
        bundle, rendered: rendered, target: root.target(),
        seam: NativeTransactionSeam { boundary in
            guard boundary == "rename", files.fileExists(atPath: skills.displayString),
                  !files.fileExists(atPath: namespace.displayString), !files.fileExists(atPath: moved)
            else { return }
            let directory = try #require(try storedPreparation(skills, store: root.store)).directory
            let path = try replaced == "parent" ? skills : appendPath(directory, "staging/directory-1")
            try files.moveItem(atPath: path.displayString, toPath: moved)
            try files.createDirectory(atPath: path.displayString, withIntermediateDirectories: false)
        },
    )
    #expect(result.resources.map(\.status) == [.incomplete])
    #expect(!files.fileExists(atPath: namespace.displayString))
    #expect(try files.contentsOfDirectory(atPath: moved).isEmpty)
}

@Test
func unrelatedEntriesDoNotCountTowardsTheNodeLimit() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let skills = try root.child("skills")
    let files = FileManager.default
    for name in ["probe", "team/probe"] + (0 ..< 8).flatMap({ ["other-\($0)", "team/other-\($0)"] }) {
        try files.createDirectory(
            atPath: appendPath(skills, name).displayString, withIntermediateDirectories: true,
        )
    }
    var limits = NativeLimits.default
    limits.maximumNodes = 4
    let observed = try NativeObservation.container(skills, selectors: ["probe", "team/probe"], limits: limits)
    #expect(observed.revision.nodes.map(\.path) == ["", "probe", "team", "team/probe"])
    let error = #expect(throws: TargetError.self) {
        try NativeObservation.container(skills, selectors: ["team"], limits: limits)
    }
    #expect(error?.code == .unsupported)
}

@Test(arguments: ["rollback", "cleanup-node", "cleanup"])
func anInterruptedRollbackResumesBesideANewContainer(_ boundary: String) throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let skills = try root.child("skills")
    let (bundle, rendered) = try ownedSkill("probe", in: skills)
    #expect(throws: NativeSimulatedCrash.self) {
        try transactionWrite(bundle, rendered: rendered, target: root.target(), seam: crashSeam(at: "publish").0)
    }
    let ref = try ResourceRef(destination: skills, kind: .skillContainer)
    let (seam, fired) = crashSeam(at: boundary)
    #expect(throws: NativeSimulatedCrash.self) {
        try ResourceTransaction.recover(ref, store: root.store, seam: seam)
    }
    try #require(fired())
    let foreign = try appendPath(skills, "foreign").displayString
    try FileManager.default.createDirectory(atPath: foreign, withIntermediateDirectories: true)
    try ResourceTransaction.recover(ref, store: root.store)
    #expect(try transactionRecordKeys(root.store).isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: skills.displayString) == ["foreign"])
}

@Test
func mergedSkillsMustAgreeOnTheirCommonDirectories() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let skills = try root.child("skills")
    for name in ["alpha", "beta"] {
        try FileManager.default.createDirectory(
            atPath: appendPath(skills, name).displayString, withIntermediateDirectories: true,
        )
    }
    let alpha = try NativeObservation.container(skills, selectors: ["alpha"]).revision
    let beta = try NativeObservation.container(skills, selectors: ["beta"]).revision
    #expect(try ResourceAdmission.merged([alpha, beta], at: skills).nodes.map(\.path) == ["", "alpha", "beta"])
    try #require(chmod(skills.displayString, 0o700) == 0)
    let changed = try NativeObservation.container(skills, selectors: ["beta"]).revision
    let error = #expect(throws: TargetError.self) { try ResourceAdmission.merged([alpha, changed], at: skills) }
    #expect(error?.code == .concurrentChange)
    #expect(error?.path == skills)
}
