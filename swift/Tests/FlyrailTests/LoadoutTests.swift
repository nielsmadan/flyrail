@testable import Flyrail
import Foundation
import Testing

private struct LoadoutVector: Decodable {
    let name: String
    let files: [String: String]
    let env: [String: String]?
    let status: String
    let code: String?
    let profile: String?
    let chain: [String]?
    let sources: [String]?
    let sourcePaths: [String]?
    let harnesses: [String]?
    let instructionPath: String?
    let instructionKey: [String]?
}

private struct LoadoutGuardRetained: Decodable {
    let skill: String
    let manifest: String
    let profile: String
    let profileManifest: String
    let sourceName: String
    let skillPath: String
}

private struct LoadoutGuardMove: Decodable {
    let from: String
    let to: String
}

private struct LoadoutGuardMutations: Decodable {
    let delete: [String]?
    let move: [LoadoutGuardMove]?
    let write: [String: String]?
    let symlink: [String: String]?
}

private struct LoadoutGuardVector: Decodable {
    let name: String
    let files: [String: String]
    let source: String
    let harnesses: [String]
    let afterInstall: LoadoutGuardMutations?
    let replaceModified: Bool
    let code: String?
    let retained: [LoadoutGuardRetained]
    let policyKept: Bool
    let policyManifest: String?
}

private struct LoadoutVectors: Decodable {
    let discovery: [LoadoutVector]
    let mcpPreviews: [LoadoutMCPVector]
    let skillLifecycles: [LoadoutSkillVector]
    let skillRemovalGuards: [LoadoutGuardVector]
}

private struct LoadoutSkillVector: Decodable {
    let name: String
    let files: [String: String]
    let harnesses: [String]
    let updatedHarnesses: [String]
    let code: String?
    let installed: String?
    let updated: String?
}

private struct LoadoutMCPVector: Decodable {
    let name: String
    let files: [String: String]
    let harnesses: [String]
    let code: String?
    let envReference: Bool?
}

private func loadoutVectors() throws -> LoadoutVectors {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let fixture = try #require(Bundle.module.url(
        forResource: "loadout",
        withExtension: "json",
        subdirectory: "Fixtures",
    ))
    return try decoder.decode(LoadoutVectors.self, from: Data(contentsOf: fixture))
}

private func sourceFile(_ root: NativeTestRoot, _ path: String, _ data: String) throws {
    let file = root.url.appending(path: path)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(data.replacingOccurrences(of: "{root}", with: root.url.path).utf8).write(to: file)
}

@Test
func loadoutUsesSharedDiscoveryVectors() throws {
    let vectors = try loadoutVectors()
    for vector in vectors.discovery {
        let root = try NativeTestRoot()
        defer { try? root.cleanup() }
        for (path, text) in vector.files {
            try sourceFile(root, path, text)
        }
        let env = vector.env?.mapValues { $0.replacingOccurrences(of: "{root}", with: root.url.path) } ?? [:]
        let found = try discoverLoadout(home: root.child("home"), environment: env)
        switch found {
        case .absent:
            #expect(vector.status == "absent", Comment(rawValue: vector.name))
        case let .invalid(_, diagnostic):
            #expect(vector.status == "invalid", Comment(rawValue: "\(vector.name): \(diagnostic)"))
            #expect(diagnostic.code == vector.code)
        case let .available(setup):
            #expect(vector.status == "available", Comment(rawValue: vector.name))
            #expect(setup.profile == vector.profile)
            let chain = try vector.chain?.map { try NativeTransactionDirectory.physicalLocation(root.child($0)) }
            #expect(setup.profileChain == chain)
            #expect(setup.sources.map(\.name) == vector.sources)
            if let paths = vector.sourcePaths {
                let expected = try paths.map { try NativeTransactionDirectory.physicalLocation(root.child($0)) }
                #expect(setup.sources.map(\.path) == expected)
            }
            #expect(setup.harnesses.map(\.agent.rawValue) == vector.harnesses)
            if let path = vector.instructionPath {
                let selector = try #require(setup.selectors.first)
                #expect(setup.selectors.count == 1)
                let expected = try NativeTransactionDirectory.physicalLocation(root.child(path))
                #expect(selector.manifest == expected)
                #expect(selector.key == vector.instructionKey)
            }
        }
    }
}

@Test
func loadoutUsesSharedMCPPreviewVectors() throws {
    for vector in try loadoutVectors().mcpPreviews {
        let root = try NativeTestRoot()
        defer { try? root.cleanup() }
        for (path, text) in vector.files {
            try sourceFile(root, path, text)
        }
        guard case let .available(setup) = try discoverLoadout(home: root.child("home")) else {
            Issue.record(Comment(rawValue: "Expected a usable setup for \(vector.name)"))
            continue
        }
        let selected = try setup.select(
            source: "local",
            harnesses: vector.harnesses.map { try #require(Agent(rawValue: $0)) },
        )
        let env = try vector.envReference == true ? [EnvironmentEntry(
            name: "TOKEN",
            value: .reference(EnvRef("REVIEW_TOKEN")),
        )] : []
        let command = try Command(argv: [.text("review")], env: env)
        let artifact = try MCPArtifact(id: "server", name: "review", transport: .stdio(command))
        let bundle = try FlyrailBundle(
            identity: BundleIdentity(id: "toolbox", version: "1"),
            artifacts: [.mcp(artifact)],
            assets: [],
            dependencies: [],
        )
        let plan = try previewLoadout(
            bundle: bundle,
            destination: selected,
            store: root.store,
            options: LoadoutOptions(platform: .macOS),
        )
        #expect(plan.diagnostic?.code == vector.code, Comment(rawValue: vector.name))
        #expect(plan.applicable == (vector.code == nil), Comment(rawValue: vector.name))
    }
}

@Test
func loadoutUsesSharedSkillLifecycleVectors() throws {
    let bundle = try FlyrailBundle(
        identity: BundleIdentity(id: "toolbox", version: "1"),
        artifacts: [.skill(SkillArtifact(id: "skill", name: "review", content: TreeContent(entries: [
            BundleEntry(path: "SKILL.md", data: Data("---\nname: review\ndescription: Review\n---\n".utf8)),
        ])))],
        assets: [],
        dependencies: [],
    )
    for vector in try loadoutVectors().skillLifecycles {
        let root = try NativeTestRoot()
        defer { try? root.cleanup() }
        for (path, text) in vector.files {
            try sourceFile(root, path, text)
        }
        func plan(_ harnesses: [String]) throws -> LoadoutPreview {
            guard case let .available(setup) = try discoverLoadout(home: root.child("home")) else {
                throw FlyrailValueError("Expected a usable setup for \(vector.name)")
            }
            let selected = try setup.select(
                source: "local",
                harnesses: harnesses.map { try #require(Agent(rawValue: $0)) },
            )
            return try previewLoadout(bundle: bundle, destination: selected, store: root.store,
                                      options: LoadoutOptions(platform: .macOS))
        }
        func apply(_ plan: LoadoutPreview, _ expected: String?) throws {
            #expect(applyLoadout(plan).lifecycle.status == .applied, Comment(rawValue: vector.name))
            let manifest = root.url.appending(path: "setup/loadout.toml")
            #expect(try String(contentsOf: manifest, encoding: .utf8) == expected, Comment(rawValue: vector.name))
        }
        let first = try plan(vector.harnesses)
        #expect(first.diagnostic?.code == vector.code, Comment(rawValue: vector.name))
        guard vector.code == nil else {
            continue
        }
        try apply(first, vector.installed)
        try apply(plan(vector.updatedHarnesses), vector.updated)
        try apply(
            previewLoadoutRemoval(bundleID: "toolbox", location: first.location, store: root.store),
            vector.files["setup/loadout.toml"],
        )
    }
}

private func loadoutBundle(version: String, instruction: String) throws -> FlyrailBundle {
    try FlyrailBundle(
        identity: BundleIdentity(id: "loadout-probe", version: version),
        artifacts: [
            .instruction(InstructionArtifact(id: "guide", text: instruction)),
            .mcp(MCPArtifact(id: "server", name: "review-http", transport: .http(
                HttpTransport(url: "https://example.test/mcp", bearerToken: EnvRef("REVIEW_TOKEN")),
            ))),
            .skill(SkillArtifact(id: "skill", name: "review", content: TreeContent(entries: [
                BundleEntry(path: "SKILL.md", data: Data("---\nname: review\ndescription: Review\n---\n".utf8)),
                BundleEntry(path: "assets/input.bin", data: Data([0, 255])),
            ]))),
        ], assets: [], dependencies: [],
    )
}

@Test func loadoutOwnsSourceEditsAndRejectsStaleRegistration() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let registration = "home/.config/loadout/config.toml"
    let source = "source/loadout.toml"
    let valid = "source = '{root}/source'\n"
    let manifest = "# keep me\n[[source]]\nname='local'\npath='.'\n[claude]\ninstructions=[]\n[codex]\ninstructions=[]\n"
    try sourceFile(root, registration, valid)
    try sourceFile(root, source, manifest)
    let home = try root.child("home")
    func plan(_ bundle: FlyrailBundle, _ agents: [Agent]) throws -> LoadoutPreview {
        guard case let .available(setup) = try discoverLoadout(home: home) else {
            throw FlyrailValueError("Expected a synthetic Loadout setup")
        }
        return try previewLoadout(bundle: bundle, destination: setup.select(source: "local", harnesses: agents),
                                  store: root.store, options: LoadoutOptions(platform: .macOS))
    }
    let bundle = try loadoutBundle(version: "1", instruction: "Read the diff.")
    let denied = try plan(bundle, [.claude])
    #expect(denied.diagnostic?.code == "shared-scope")
    let agents: [Agent] = [.claude, .codex]
    let stale = try plan(bundle, agents)
    try sourceFile(root, registration, valid + "# changed\n")
    let staleResult = applyLoadout(stale)
    #expect(staleResult.lifecycle.error?.code == .concurrentChange)
    let first = try plan(bundle, agents)
    let applied = applyLoadout(first)
    #expect(applied.lifecycle.status == .applied, Comment(rawValue: String(describing: applied.lifecycle.error)))
    #expect(applied.syncRequired)
    #expect(try Data(contentsOf: root.url.appending(path: "source/skills/review/assets/input.bin")) == Data([0, 255]))
    let table = try String(contentsOf: root.url.appending(path: "source/mcp.toml"), encoding: .utf8)
    #expect(table.contains("auth_env_var = \"REVIEW_TOKEN\""))
    #expect(try applyLoadout(plan(bundle, agents)).lifecycle.status == .unchanged)
    let upgraded = try applyLoadout(plan(loadoutBundle(version: "2", instruction: "Review the patch."), agents))
    #expect(upgraded.lifecycle.status == .applied)
    try sourceFile(root, registration, "source = '~/missing'\n")
    let observed = try inspectLoadout(bundleID: bundle.identity.id, location: first.location, store: root.store)
    #expect(observed.isCurrent)
    let removed = try applyLoadout(previewLoadoutRemoval(
        bundleID: bundle.identity.id,
        location: first.location,
        store: root.store,
    ))
    #expect(removed.lifecycle.status == .applied)
    #expect(removed.syncRequired)
    #expect(try String(contentsOf: root.url.appending(path: source), encoding: .utf8) == manifest)
}

private func loadoutCaseAliasing() -> Bool {
    let cache = stateRepositoryRoot().appending(path: ".cache")
    try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let probe = cache.appending(path: "flyrail-case-probe")
    guard FileManager.default.createFile(atPath: probe.path, contents: Data("probe".utf8)) else { return false }
    defer { try? FileManager.default.removeItem(at: probe) }
    return FileManager.default.fileExists(atPath: cache.appending(path: "FLYRAIL-CASE-PROBE").path)
}

private func loadoutCaseAliasSkill(_ version: String) throws -> FlyrailBundle {
    try FlyrailBundle(
        identity: BundleIdentity(id: "toolbox", version: version),
        artifacts: [.skill(SkillArtifact(id: "skill", name: "review", content: TreeContent(entries: [
            BundleEntry(path: "SKILL.md", data: Data("---\nname: review\ndescription: Review\n---\n".utf8)),
        ])))],
        assets: [], dependencies: [],
    )
}

@Test(.enabled(if: loadoutCaseAliasing(), "case-alias routing needs a case-insensitive filesystem"))
func loadoutCaseAliasRegistrationAppliesUpdatesAndRemovesInOnePass() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let sourceURL = root.url.appending(path: "source")
    try FileManager.default.createDirectory(
        at: sourceURL.appending(path: "extra"), withIntermediateDirectories: true,
    )
    let source = try ResourcePath(sourceURL.path)
    let nested = try ResourcePath(sourceURL.appending(path: "extra").path)
    let manifest = "[[source]]\nname = 'local'\npath = '.'\n"
        + "[[source]]\nname = 'spare'\npath = './Extra'\n[claude]\n[codex]\n"
    try Data(manifest.utf8).write(to: sourceURL.appending(path: "loadout.toml"))
    try sourceFile(root, "home/.config/loadout/config.toml", "source = '\(root.url.path)/Source'\n")
    func chosen() throws -> LoadoutDestination {
        guard case let .available(setup) = try discoverLoadout(home: root.child("home")) else {
            throw FlyrailValueError("Expected a usable case-alias setup")
        }
        #expect(setup.root == source)
        #expect(setup.sources.map(\.path) == [source, nested])
        let selected = try setup.select(source: "local", harnesses: [.claude, .codex])
        #expect(selected.location.root == source)
        #expect(selected.location.sourcePath == source)
        return selected
    }
    let installed = manifest + "[skills]\n[skills.review]\nharnesses = [\"claude\", \"codex\"]\nrender = false\n"
    let first = try previewLoadout(bundle: loadoutCaseAliasSkill("1"), destination: chosen(),
                                   store: root.store, options: LoadoutOptions(platform: .macOS))
    #expect(first.diagnostic == nil)
    #expect(applyLoadout(first).lifecycle.status == .applied)
    #expect(try String(contentsOf: sourceURL.appending(path: "loadout.toml"), encoding: .utf8) == installed)
    #expect(FileManager.default.fileExists(atPath: sourceURL.appending(path: "skills/review/SKILL.md").path))
    let upgrade = try previewLoadout(bundle: loadoutCaseAliasSkill("2"), destination: chosen(),
                                     store: root.store, options: LoadoutOptions(platform: .macOS))
    #expect(applyLoadout(upgrade).lifecycle.status == .applied)
    let removal = try previewLoadoutRemoval(bundleID: "toolbox", location: first.location, store: root.store)
    #expect(applyLoadout(removal).lifecycle.status == .applied)
    #expect(try String(contentsOf: sourceURL.appending(path: "loadout.toml"), encoding: .utf8) == manifest)
    #expect(!FileManager.default.fileExists(atPath: sourceURL.appending(path: "skills/review/SKILL.md").path))
}

@Test(.enabled(if: loadoutCaseAliasing(), "case-alias routing needs a case-insensitive filesystem"))
func loadoutCaseAliasManifestFileNameAppliesInOnePass() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let sourceURL = root.url.appending(path: "source")
    try FileManager.default.createDirectory(at: sourceURL, withIntermediateDirectories: true)
    let manifest = "[[source]]\nname = 'local'\npath = '.'\n[claude]\n[codex]\n"
    try Data(manifest.utf8).write(to: sourceURL.appending(path: "Loadout.toml"))
    try sourceFile(root, "home/.config/loadout/config.toml", "source = '\(sourceURL.path)'\n")
    guard case let .available(setup) = try discoverLoadout(home: root.child("home")) else {
        throw FlyrailValueError("Expected a usable case-alias setup")
    }
    #expect(try setup.profileChain == [ResourcePath(sourceURL.appending(path: "Loadout.toml").path)])
    let selected = try setup.select(source: "local", harnesses: [.claude, .codex])
    let first = try previewLoadout(bundle: loadoutCaseAliasSkill("1"), destination: selected,
                                   store: root.store, options: LoadoutOptions(platform: .macOS))
    #expect(first.diagnostic == nil)
    #expect(applyLoadout(first).lifecycle.status == .applied)
    let installed = try String(contentsOf: sourceURL.appending(path: "Loadout.toml"), encoding: .utf8)
    #expect(installed.contains("[skills.review]"))
    let removal = try previewLoadoutRemoval(bundleID: "toolbox", location: first.location, store: root.store)
    #expect(applyLoadout(removal).lifecycle.status == .applied)
    #expect(try String(contentsOf: sourceURL.appending(path: "Loadout.toml"), encoding: .utf8) == manifest)
}

@Test(.enabled(if: loadoutCaseAliasing(), "case-alias routing needs a case-insensitive filesystem"))
func loadoutCaseAliasRegistrationPreservesLinkAndAbsentInputRules() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let realURL = root.url.appending(path: "real/source")
    try FileManager.default.createDirectory(at: realURL, withIntermediateDirectories: true)
    let source = try ResourcePath(realURL.path)
    let manifest = "[[source]]\nname = 'local'\npath = '.'\n[claude]\n[codex]\n"
    try Data(manifest.utf8).write(to: realURL.appending(path: "loadout.toml"))
    try FileManager.default.createSymbolicLink(
        atPath: root.url.appending(path: "alias").path,
        withDestinationPath: root.url.appending(path: "real").path,
    )
    try sourceFile(root, "home/.config/loadout/config.toml", "source = '\(root.url.path)/alias/Source'\n")
    guard case let .available(setup) = try discoverLoadout(home: root.child("home")) else {
        throw FlyrailValueError("Expected a usable case-alias setup")
    }
    #expect(setup.root == source)
    let command = try Command(argv: [.text("review")], env: [])
    let bundle = try FlyrailBundle(
        identity: BundleIdentity(id: "toolbox", version: "1"),
        artifacts: [.mcp(MCPArtifact(id: "server", name: "review", transport: .stdio(command)))],
        assets: [], dependencies: [],
    )
    let plan = try previewLoadout(
        bundle: bundle,
        destination: setup.select(source: "local", harnesses: [.claude, .codex]),
        store: root.store,
        options: LoadoutOptions(platform: .linux),
    )
    #expect(plan.diagnostic == nil)
    #expect(applyLoadout(plan).lifecycle.status == .applied)
    let definitions = try String(contentsOf: realURL.appending(path: "mcp.toml"), encoding: .utf8)
    #expect(definitions.contains("command = \"review\""))
    try FileManager.default.createSymbolicLink(
        atPath: realURL.appending(path: "work.toml").path,
        withDestinationPath: realURL.appending(path: "not-there.toml").path,
    )
    try sourceFile(root, "home/.config/loadout/config.toml",
                   "source = '\(root.url.path)/alias/Source'\nprofile = 'work'\n")
    guard case let .invalid(_, diagnostic) = try discoverLoadout(home: root.child("home")) else {
        throw FlyrailValueError("Expected a broken case-alias setup")
    }
    #expect(diagnostic.code == "invalid-profile")
}

@Test(.enabled(if: loadoutCaseAliasing(), "case-alias routing needs a case-insensitive filesystem"))
func loadoutCaseAliasSliceDestinationsAreRejected() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let sourceURL = root.url.appending(path: "source")
    try FileManager.default.createDirectory(at: sourceURL.appending(path: "Skills"), withIntermediateDirectories: true)
    let manifest = "[[source]]\nname = 'local'\npath = '.'\n[claude]\n[codex]\n"
    try Data(manifest.utf8).write(to: sourceURL.appending(path: "loadout.toml"))
    try Data().write(to: sourceURL.appending(path: "Mcp.toml"))
    try sourceFile(root, "home/.config/loadout/config.toml", "source = '\(sourceURL.path)'\n")
    guard case let .available(setup) = try discoverLoadout(home: root.child("home")) else {
        throw FlyrailValueError("Expected a usable case-alias setup")
    }
    let selected = try setup.select(source: "local", harnesses: [.claude, .codex])
    let command = try Command(argv: [.text("review")], env: [])
    let mcpBundle = try FlyrailBundle(
        identity: BundleIdentity(id: "toolbox", version: "1"),
        artifacts: [.mcp(MCPArtifact(id: "server", name: "review", transport: .stdio(command)))],
        assets: [], dependencies: [],
    )
    let mcpPlan = try previewLoadout(
        bundle: mcpBundle, destination: selected, store: root.store, options: LoadoutOptions(platform: .macOS),
    )
    #expect(!mcpPlan.applicable)
    #expect(mcpPlan.diagnostic?.code == "escaped-path")
    let skillPlan = try previewLoadout(
        bundle: loadoutCaseAliasSkill("1"), destination: selected, store: root.store,
        options: LoadoutOptions(platform: .macOS),
    )
    #expect(!skillPlan.applicable)
    #expect(skillPlan.diagnostic?.code == "escaped-path")
}

@Test
func loadoutDanglingRegistryParentSymlinkReportsInvalidRegistry() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let configParent = root.url.appending(path: "home/.config")
    try FileManager.default.createDirectory(at: configParent, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        atPath: configParent.appending(path: "loadout").path,
        withDestinationPath: root.url.appending(path: "missing-registry").path,
    )
    guard case let .invalid(_, diagnostic) = try discoverLoadout(home: root.child("home")) else {
        throw FlyrailValueError("Expected an invalid registry diagnostic")
    }
    #expect(diagnostic.code == "invalid-registry")
}

private func applyGuardMutations(_ root: NativeTestRoot, _ mutations: LoadoutGuardMutations?) throws {
    guard let mutations else { return }
    let fm = FileManager.default
    for rel in mutations.delete ?? [] {
        let target = root.url.appending(path: rel)
        if fm.fileExists(atPath: target.path) || (try? fm.destinationOfSymbolicLink(atPath: target.path)) != nil {
            try fm.removeItem(at: target)
        }
    }
    for move in mutations.move ?? [] {
        let destination = root.url.appending(path: move.to)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: root.url.appending(path: move.from), to: destination)
    }
    for (rel, content) in mutations.write ?? [:] {
        let rendered = content.replacingOccurrences(of: "{root}", with: root.url.path)
        try sourceFile(root, rel, rendered)
    }
    for (rel, targetRel) in mutations.symlink ?? [:] {
        let link = root.url.appending(path: rel)
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: root.url.appending(path: targetRel).path)
    }
}

@Test
func loadoutSharedSkillRemovalGuards() throws {
    let vectors = try loadoutVectors()
    let bundle = try loadoutCaseAliasSkill("1")
    for vector in vectors.skillRemovalGuards {
        let root = try NativeTestRoot()
        defer { try? root.cleanup() }
        for (path, contents) in vector.files {
            try sourceFile(root, path, contents.replacingOccurrences(of: "{root}", with: root.url.path))
        }
        let home = try root.child("home")
        guard case let .available(setup) = try discoverLoadout(home: home) else {
            throw FlyrailValueError("Expected available setup for \(vector.name)")
        }
        let agents = try vector.harnesses.map { name in
            guard let agent = Agent(rawValue: name) else { throw FlyrailValueError("Invalid agent \(name)") }
            return agent
        }
        let destination = try setup.select(source: vector.source, harnesses: agents)
        let first = try previewLoadout(
            bundle: bundle, destination: destination, store: root.store, options: LoadoutOptions(platform: .macOS),
        )
        #expect(applyLoadout(first).lifecycle.status == .applied, "\(vector.name)")
        try applyGuardMutations(root, vector.afterInstall)
        let inspection = try inspectLoadoutRemoval(
            bundleID: bundle.identity.id, location: first.location, store: root.store, home: home,
        )
        let expectedRetained = try vector.retained.map { item in
            let manifest = try NativeTransactionDirectory.physicalLocation(root.child(item.manifest))
            let profileManifest = try NativeTransactionDirectory.physicalLocation(root.child(item.profileManifest))
            let path = try NativeTransactionDirectory.physicalLocation(root.child(item.skillPath))
            return (item.skill, manifest, item.profile, profileManifest, item.sourceName, path)
        }
        let actualRetained = inspection.retainedPolicies.map {
            ($0.skill, $0.manifest, $0.profile, $0.profileManifest, $0.sourceName, $0.skillPath)
        }
        #expect(actualRetained.count == expectedRetained.count, "\(vector.name)")
        for (actual, expected) in zip(actualRetained, expectedRetained) {
            #expect(actual == expected, "\(vector.name)")
        }
        let expectedInspectionCode = vector.code == "skill-policy-retained" ? nil : vector.code
        #expect(inspection.diagnostic?.code == expectedInspectionCode, "\(vector.name)")
        let plan = try previewLoadoutGuardedRemoval(
            bundleID: bundle.identity.id, location: first.location, store: root.store,
            home: home, replaceModified: vector.replaceModified,
        )
        #expect(plan.diagnostic?.code == vector.code, "\(vector.name)")
        if let code = vector.code {
            #expect(!plan.applicable, "\(vector.name)")
            if code == "skill-policy-retained", let firstRetained = expectedRetained.first {
                let message = "Skill policy for '\(firstRetained.0)' is still used by source '\(firstRetained.4)' in profile '\(firstRetained.2)'"
                #expect(plan.diagnostic?.message == message, "\(vector.name)")
                #expect(plan.diagnostic?.path == firstRetained.5, "\(vector.name)")
                #expect(plan.lifecycle.error?.code == .conflict, "\(vector.name)")
            } else {
                let expectedError: ErrorCode = code == "concurrent-change" ? .concurrentChange : .unsupported
                #expect(plan.lifecycle.error?.code == expectedError, "\(vector.name)")
            }
            #expect(applyLoadout(plan).lifecycle.status == .failed, "\(vector.name)")
        } else {
            #expect(plan.applicable, "\(vector.name)")
            #expect(applyLoadout(plan).lifecycle.status == .applied, "\(vector.name)")
            let ownedSkill = first.location.sourcePath.displayString + "/skills/review/SKILL.md"
            #expect(!FileManager.default.fileExists(atPath: ownedSkill), "\(vector.name)")
        }
        let policyRel = vector.policyManifest ?? "setup/loadout.toml"
        let manifest = try String(contentsOf: root.url.appending(path: policyRel), encoding: .utf8)
        #expect(manifest.contains("skills.review") == vector.policyKept, "\(vector.name)")
    }
}

@Test
func loadoutGuardedRemovalDetectsConcurrentChanges() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    try sourceFile(root, "home/.config/loadout/config.toml", "source = '\(root.url.path)/setup'\n")
    try sourceFile(
        root, "setup/loadout.toml",
        "[[source]]\nname = 'local'\npath = '.'\n[[source]]\nname = 'shared'\npath = '../shared'\n[claude]\n",
    )
    try FileManager.default.createDirectory(at: root.url.appending(path: "shared"), withIntermediateDirectories: true)
    let home = try root.child("home")
    guard case let .available(setup) = try discoverLoadout(home: home) else {
        throw FlyrailValueError("Expected available setup")
    }
    let destination = try setup.select(source: "local", harnesses: [.claude])
    let first = try previewLoadout(
        bundle: loadoutCaseAliasSkill("1"), destination: destination, store: root.store,
        options: LoadoutOptions(platform: .macOS),
    )
    #expect(applyLoadout(first).lifecycle.status == .applied)

    let planProfile = try previewLoadoutGuardedRemoval(
        bundleID: "toolbox", location: first.location, store: root.store, home: home,
    )
    #expect(planProfile.applicable)
    try sourceFile(root, "work-ext/skills/review/SKILL.md", "# review\n")
    try sourceFile(
        root,
        "setup/work.toml",
        "extends = 'default'\n[[source]]\nname = 'work-ext'\npath = '../work-ext'\n",
    )
    let resultProfile = applyLoadout(planProfile).lifecycle
    #expect(resultProfile.status == .failed)
    #expect(resultProfile.error?.code == .concurrentChange)
    #expect(try String(contentsOf: root.url.appending(path: "setup/loadout.toml"), encoding: .utf8)
        .contains("skills.review"))

    try FileManager.default.removeItem(at: root.url.appending(path: "setup/work.toml"))
    let planSkill = try previewLoadoutGuardedRemoval(
        bundleID: "toolbox", location: first.location, store: root.store, home: home,
    )
    #expect(planSkill.applicable)
    try sourceFile(root, "shared/skills/review/SKILL.md", "# review\n")
    let resultSkill = applyLoadout(planSkill).lifecycle
    #expect(resultSkill.status == .failed)
    #expect(resultSkill.error?.code == .concurrentChange)
    #expect(try String(contentsOf: root.url.appending(path: "setup/loadout.toml"), encoding: .utf8)
        .contains("skills.review"))
}
