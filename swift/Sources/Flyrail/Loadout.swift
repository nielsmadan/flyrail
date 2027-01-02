import Foundation

public struct LoadoutDiagnostic: Error, Sendable, Hashable {
    public let code: String
    public let message: String
    public let path: ResourcePath

    package init(_ code: String, _ message: String, _ path: ResourcePath) {
        self.code = code
        self.message = message
        self.path = path
    }
}

public struct LoadoutSource: Sendable, Hashable {
    public let name: String
    public let path: ResourcePath
    public let uses: Set<String>
    public let declaredIn: ResourcePath
    public let overrides: [String: Set<String>]
}

public struct LoadoutHarness: Sendable, Hashable {
    public let agent: Agent
    public let slices: Set<String>
}

public struct LoadoutSelector: Sendable, Hashable {
    public let agent: Agent
    public let category: String
    public let manifest: ResourcePath
    public let key: [String]
    public let entries: [String]
    public let substitutions: [String: String]
    package let array: Bool
    package let destinations: Int
    package let allProfiles: Bool
}

public enum LoadoutDiscovery: Sendable {
    case absent(registry: ResourcePath)
    case available(LoadoutSetup)
    case invalid(registry: ResourcePath, diagnostic: LoadoutDiagnostic)
}

public struct LoadoutSetup: Sendable {
    public let registry: ResourcePath
    public let root: ResourcePath
    public let profile: String
    package let home: ResourcePath
    package let manifest: LoadoutManifest
    package let conditions: [LoadoutRead]

    public var profileChain: [ResourcePath] {
        manifest.chain
    }

    public var sources: [LoadoutSource] {
        manifest.sources
    }

    public var harnesses: [LoadoutHarness] {
        manifest.harnesses
    }

    public var selectors: [LoadoutSelector] {
        manifest.selectors
    }

    package func hasSlice(_ item: LoadoutSlice) -> Bool {
        harnesses.contains { $0.agent == item.agent && $0.slices.contains(item.category) }
    }

    public func eligibleSources(bundle: FlyrailBundle, harnesses: [Agent]) -> [LoadoutSource] {
        let needed = loadoutRequiredSlices(bundle, harnesses: harnesses)
        guard !harnesses.isEmpty, loadoutHooksSupported(bundle, harnesses: harnesses),
              needed.allSatisfy({ harnesses.contains($0.agent) && hasSlice($0) && !manifest.customRoutes.contains($0) })
        else {
            return []
        }
        return sources.filter { source in needed.allSatisfy { source.uses.contains($0.category) } }
    }

    public func select(
        source name: String, harnesses: [Agent], acceptSharedScope: Bool = false,
    ) throws -> LoadoutDestination {
        guard let source = sources.first(where: { exactTextEqual($0.name, name) }) else {
            throw FlyrailValueError("Select a declared Loadout source, found no source \(name)")
        }
        guard !harnesses.isEmpty, Set(harnesses).count == harnesses.count else {
            throw FlyrailValueError("Select one or more distinct Loadout harnesses")
        }
        return LoadoutDestination(setup: self, source: source,
                                  harnesses: harnesses.sorted { $0.rawValue < $1.rawValue },
                                  acceptSharedScope: acceptSharedScope)
    }
}

public struct LoadoutDestination: Sendable {
    public let setup: LoadoutSetup
    public let source: LoadoutSource
    public let harnesses: [Agent]
    public let acceptSharedScope: Bool

    public var location: LoadoutLocation {
        LoadoutLocation(
            discoveredRoot: setup.root,
            profile: setup.profile,
            sourceName: source.name,
            sourcePath: source.path,
        )
    }
}

public struct LoadoutLocation: Sendable, Hashable {
    public let root: ResourcePath
    public let profile: String
    public let sourceName: String
    public let sourcePath: ResourcePath

    public init(root: ResourcePath, profile: String, sourceName: String, sourcePath: ResourcePath) throws {
        _ = try loadoutAbsolute(root)
        _ = try loadoutAbsolute(sourcePath)
        guard (try? loadoutProfileFile(root, profile)) != nil else {
            throw FlyrailValueError("Profile must name a sibling manifest")
        }
        guard !sourceName.isEmpty, !sourceName.contains("/"), !sourceName.contains("\\"),
              !sourceName.utf8.contains(0)
        else {
            throw FlyrailValueError("Select one Loadout source name")
        }
        self.init(discoveredRoot: root, profile: profile, sourceName: sourceName, sourcePath: sourcePath)
    }

    fileprivate init(discoveredRoot: ResourcePath, profile: String, sourceName: String, sourcePath: ResourcePath) {
        root = discoveredRoot
        self.profile = profile
        self.sourceName = sourceName
        self.sourcePath = sourcePath
    }

    public func installation(store: any StateStore) throws -> InstallationTarget {
        try InstallationTarget(store: store, context: [
            ("destination", "loadout"), ("root", root.displayString), ("profile", profile),
            ("source-name", sourceName), ("source-path", sourcePath.displayString),
        ])
    }

    public static func == (left: Self, right: Self) -> Bool {
        left.root == right.root && left.sourcePath == right.sourcePath &&
            exactTextEqual(left.profile, right.profile) && exactTextEqual(left.sourceName, right.sourceName)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(root)
        hasher.combine(sourcePath)
        hashExactText(profile, into: &hasher)
        hashExactText(sourceName, into: &hasher)
    }
}

public struct LoadoutImpact: Sendable, Hashable {
    public let category: String
    public let path: ResourcePath
    public let harnesses: [Agent]
    public let shared: Bool
}

public struct LoadoutOptions: Sendable, Hashable {
    public let platform: Platform
    public let hookRuntime: HookRuntime?
    public let executionRoot: ResourcePath?
    public let replaceModified: Bool

    public init(platform: Platform, hookRuntime: HookRuntime? = nil, executionRoot: ResourcePath? = nil,
                replaceModified: Bool = false)
    {
        self.platform = platform
        self.hookRuntime = hookRuntime
        self.executionRoot = executionRoot
        self.replaceModified = replaceModified
    }
}

public struct LoadoutPreview: Sendable, Hashable {
    public let location: LoadoutLocation
    public let lifecycle: LifecyclePreview
    public let impact: [LoadoutImpact]
    public let diagnostic: LoadoutDiagnostic?

    public var applicable: Bool {
        lifecycle.applicable
    }

    public var scopeNotice: String {
        "Other profiles and projects using this source may also receive its content."
    }
}

public struct LoadoutResult: Sendable, Hashable {
    public let location: LoadoutLocation
    public let lifecycle: InstallationResult

    public var syncRequired: Bool {
        lifecycle.status != .failed
    }
}

public struct LoadoutRetainedSkillPolicy: Sendable, Hashable, Comparable {
    public let skill: String
    public let manifest: ResourcePath
    public let profile: String
    public let profileManifest: ResourcePath
    public let sourceName: String
    public let skillPath: ResourcePath

    public static func == (left: Self, right: Self) -> Bool {
        left.manifest == right.manifest && left.profileManifest == right.profileManifest &&
            left.skillPath == right.skillPath && exactTextEqual(left.skill, right.skill) &&
            exactTextEqual(left.profile, right.profile) && exactTextEqual(left.sourceName, right.sourceName)
    }

    public func hash(into hasher: inout Hasher) {
        hashExactText(skill, into: &hasher)
        hasher.combine(manifest)
        hashExactText(profile, into: &hasher)
        hasher.combine(profileManifest)
        hashExactText(sourceName, into: &hasher)
        hasher.combine(skillPath)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        let pairs: [(String, String)] = [
            (lhs.manifest.displayString, rhs.manifest.displayString),
            (lhs.skill, rhs.skill),
            (lhs.profile, rhs.profile),
            (lhs.profileManifest.displayString, rhs.profileManifest.displayString),
            (lhs.sourceName, rhs.sourceName),
            (lhs.skillPath.displayString, rhs.skillPath.displayString),
        ]
        for (left, right) in pairs where !exactTextEqual(left, right) {
            return utf8Less(left, right)
        }
        return false
    }
}

public struct LoadoutRemovalInspection: Sendable, Hashable {
    public let location: LoadoutLocation
    public let retainedPolicies: [LoadoutRetainedSkillPolicy]
    public let diagnostic: LoadoutDiagnostic?
}

public func discoverLoadout(
    home: ResourcePath, configHome: ResourcePath? = nil, environment: [String: String] = [:],
) throws -> LoadoutDiscovery {
    _ = try loadoutAbsolute(home)
    let base: ResourcePath = if let configHome {
        configHome
    } else if let configured = environment["XDG_CONFIG_HOME"], !configured.isEmpty {
        try ResourcePath(configured)
    } else {
        try appendPath(home, ".config")
    }
    let registry = try appendPath(loadoutAbsolute(base), "loadout/config.toml")
    do {
        guard let setup = try readLoadout(home: home, registry: registry) else {
            return .absent(registry: registry)
        }
        return .available(setup)
    } catch let error as LoadoutDiagnostic {
        return .invalid(registry: registry, diagnostic: error)
    } catch let error as TargetError {
        let code = error.code == .concurrentChange ? "concurrent-change" : "invalid-source"
        return .invalid(registry: registry, diagnostic: LoadoutDiagnostic(code, error.message, error.path ?? registry))
    }
}

private func readLoadout(home: ResourcePath, registry: ResourcePath) throws -> LoadoutSetup? {
    var inputs = LoadoutInputs()
    guard let data = try inputs.table(registry, code: "invalid-registry") else { return nil }
    let invalid = LoadoutDiagnostic(
        "invalid-registry",
        "Registration needs a valid source and optional profile",
        registry,
    )
    guard Set(data.keys).isSubset(of: ["source", "profile", "harnesses"]),
          let raw = loadoutText(data["source"]),
          let path = try? loadoutSourcePath(raw, home: home)
    else { throw invalid }
    let profile = loadoutText(data["profile"]) ?? "default"
    guard data["profile"] == nil || loadoutText(data["profile"]) == profile && !profile.isEmpty else { throw invalid }
    if let raw = data["harnesses"] {
        let defaults = try loadoutStrings(raw, registry, "harnesses", code: "invalid-registry")
        guard !defaults.isEmpty, Set(defaults).count == defaults.count,
              defaults.allSatisfy({ loadoutAgent($0) != nil })
        else {
            throw LoadoutDiagnostic("invalid-registry", "Registration harnesses must be unique known names", registry)
        }
    }
    let root = try inputs.directory(path)
    let manifest = try LoadoutManifest.read(root: root, profile: profile, home: home, inputs: &inputs)
    let conditions = inputs.conditions
    try conditions.forEach { try $0.require() }
    return LoadoutSetup(registry: registry, root: root, profile: profile, home: home,
                        manifest: manifest, conditions: conditions)
}

package func loadoutSyncNotice(_ bundleID: String) throws -> Notice {
    try Notice(artifactID: bundleID, kind: .activation,
               message: "Run Loadout sync to reflect these source changes. Confirm activation once all " +
                   "affected consumers have stopped using superseded runtime assets.", code: "loadout-sync-required")
}

public func previewLoadout(
    bundle: FlyrailBundle, destination: LoadoutDestination, store: any StateStore, options: LoadoutOptions,
) throws -> LoadoutPreview {
    let location = destination.location
    let target = try location.installation(store: store)
    var rendering = LoadoutSourceRender(bundle: bundle, destination: destination, options: options)
    let id = bundle.identity.id
    do {
        try destination.setup.conditions.forEach { try $0.require() }
        let rendered = try rendering.render(prefix: LoadoutRetention.scopePrefix(target.contextDigest))
        let conditions = destination.setup.conditions + rendering.inputs.conditions
        try conditions.forEach { try $0.require() }
        let planned = try lifecyclePreview(
            bundleID: id, bundle: bundle, rendered: rendered, target: target,
            acquisition: .conflict, replaceModified: options.replaceModified, loadout: true, loadoutReads: conditions,
        )
        return LoadoutPreview(location: location, lifecycle: planned, impact: rendering.impacts,
                              diagnostic: loadoutPlanDiagnostic(planned.error))
    } catch {
        let issue: LoadoutDiagnostic
        let failure: TargetError
        if let diagnostic = error as? LoadoutDiagnostic {
            issue = diagnostic
            failure = TargetError(code: .unsupported, message: issue.message, path: issue.path)
        } else if let problem = error as? TargetError, problem.code == .concurrentChange {
            issue = LoadoutDiagnostic("concurrent-change", problem.message, problem.path ?? destination.setup.registry)
            failure = problem
        } else {
            issue = LoadoutDiagnostic("source-plan", String(describing: error), destination.source.path)
            failure = TargetError(code: .invalidState, message: issue.message, path: issue.path)
        }
        let lifecycle = try LifecyclePreview(
            bundleID: id, bundle: bundle, rendered: .empty, target: target, acquisition: .conflict,
            replaceModified: options.replaceModified, index: nil, generation: nil, resources: [], error: failure,
            loadoutPolicy: .source([]),
        )
        return LoadoutPreview(location: location, lifecycle: lifecycle, impact: rendering.impacts, diagnostic: issue)
    }
}

private func loadoutPlanDiagnostic(_ error: TargetError?) -> LoadoutDiagnostic? {
    guard let error, let path = error.path else { return nil }
    switch error.message {
    case LoadoutRetention.scopeOwnership: return LoadoutDiagnostic("source-ownership", error.message, path)
    case LoadoutRetention.mutableRequirement: return LoadoutDiagnostic(
            "mutable-runtime-dependency",
            error.message,
            path,
        )
    default: return nil
    }
}

public func previewLoadoutRemoval(
    bundleID: String, location: LoadoutLocation, store: any StateStore, replaceModified: Bool = false,
) throws -> LoadoutPreview {
    let rendered = try RenderedBundle(artifacts: [], notices: [loadoutSyncNotice(bundleID)])
    let planned = try lifecyclePreview(
        bundleID: bundleID, bundle: nil, rendered: rendered, target: location.installation(store: store),
        acquisition: .conflict, replaceModified: replaceModified, loadout: true,
    )
    return LoadoutPreview(location: location, lifecycle: planned, impact: [],
                          diagnostic: loadoutPlanDiagnostic(planned.error))
}

private let nonProfileTOML: [String] = ["mcp.toml", "permissions.toml", "mcp-permissions.toml"]

private struct RetiringPolicyKey: Hashable, Comparable {
    let manifest: ResourcePath
    let skill: String

    static func == (left: Self, right: Self) -> Bool {
        left.manifest == right.manifest && exactTextEqual(left.skill, right.skill)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(manifest)
        hashExactText(skill, into: &hasher)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.manifest != rhs.manifest {
            return utf8Less(lhs.manifest.displayString, rhs.manifest.displayString)
        }
        return utf8Less(lhs.skill, rhs.skill)
    }
}

private func isBlockingLifecycleCode(_ code: ErrorCode) -> Bool {
    code == .recoveryNeeded || code == .invalidState || code == .ioError || code == .busy
}

private func hasLifecycleBlock(_ lifecycle: LifecyclePreview) -> Bool {
    if let code = lifecycle.error?.code, isBlockingLifecycleCode(code) {
        return true
    }
    return lifecycle.resources.contains { item in
        !item.recoveryPaths.isEmpty || (item.error.map { isBlockingLifecycleCode($0.code) } ?? false)
    }
}

private enum PolicyCollectionResult {
    case policies(Set<RetiringPolicyKey>, Set<ResourcePath>)
    case diagnostic(LoadoutDiagnostic)
    case storeFailure(TargetError)
}

private func canonicalSafe(_ path: ResourcePath) -> ResourcePath {
    (try? NativeTransactionDirectory.physicalLocation(path)) ?? path
}

private func collectRetiringPolicies(
    bundleID: String, location: LoadoutLocation, target: InstallationTarget,
) -> PolicyCollectionResult {
    let canonicalRoot = canonicalSafe(location.root)
    var retiring: Set<RetiringPolicyKey> = []
    var ownedDirs: Set<ResourcePath> = []
    var diagnostic: LoadoutDiagnostic?
    var failure: TargetError?
    LoadoutActivation.withObservationLocks(bundleID: bundleID, target: target, timeout: .zero) { record, refs in
        guard let record else { return }
        for resource in refs {
            let receipt: Receipt?
            do {
                receipt = try StateRecords.read(
                    target.store, key: StateKey.resource(resource.destination, .receipt), as: Receipt.self,
                    tag: "Receipt",
                )
            } catch {
                failure = NativeTransactionExecution.detail(error)
                return
            }
            guard let receipt else { continue }
            guard receipt.resource == resource else {
                failure = TargetError(
                    code: .invalidState,
                    message: "Receipt does not match recorded resource authority",
                    path: resource.destination,
                )
                return
            }
            let owned = receipt.claims.filter { LoadoutRetention.matchesSource($0, resource: resource, record: record) }
            guard !owned.isEmpty else { continue }
            switch resource.kind {
            case .document:
                let canonicalParent = parentPath(resource.destination).map(canonicalSafe)
                guard canonicalParent == canonicalRoot,
                      resource.destination.displayString.lowercased().hasSuffix(".toml")
                else { continue }
                let canonicalDest = canonicalSafe(resource.destination)
                guard parentPath(canonicalDest) == canonicalRoot else {
                    diagnostic = LoadoutDiagnostic(
                        "escaped-path",
                        "Policy manifest escapes global Loadout root",
                        resource.destination,
                    )
                    return
                }
                for item in owned {
                    if case let .structured(selector) = item.claim.selector,
                       item.claim.kind == .structured,
                       selector.parts.count == 2,
                       case let .key(first) = selector.parts[0],
                       case let .key(second) = selector.parts[1],
                       first.name == "skills"
                    {
                        retiring.insert(RetiringPolicyKey(manifest: canonicalDest, skill: second.name))
                    }
                }
            case .skillContainer:
                for item in owned {
                    if case let .subtree(name) = item.claim.selector, item.claim.kind == .subtree,
                       let subdir = try? appendPath(resource.destination, name)
                    {
                        ownedDirs.insert(canonicalSafe(subdir))
                    }
                }
            case .tree:
                ownedDirs.insert(canonicalSafe(resource.destination))
            }
        }
    } onFailure: { _, error in
        failure = error
    }
    if let diagnostic {
        return .diagnostic(diagnostic)
    }
    if let failure {
        return .storeFailure(failure)
    }
    return .policies(retiring, ownedDirs)
}

private func scanSkillCandidate(
    source: LoadoutSource, relative: String, ownedDirs: Set<ResourcePath>, inputs: inout LoadoutInputs,
) throws -> ResourcePath? {
    let candidate = try appendPath(source.path, relative)
    let physicalCandidate: ResourcePath
    do {
        if try hasDanglingPrefix(candidate) {
            throw LoadoutDiagnostic(
                "invalid-source",
                "Dangling Loadout input at \(candidate.displayString)",
                candidate,
            )
        }
        physicalCandidate = try NativeTransactionDirectory.physicalLocation(candidate)
    } catch let diagnostic as LoadoutDiagnostic {
        throw diagnostic
    } catch {
        throw LoadoutDiagnostic("invalid-source", "Cannot read \(candidate.displayString): \(error)", candidate)
    }
    if ownedDirs.contains(where: { loadoutContains($0, physicalCandidate) }) {
        return nil
    }
    let (seen, data) = try inputs.read(candidate, code: "invalid-source")
    guard data != nil else {
        if seen.identity != nil {
            throw LoadoutDiagnostic("invalid-source", "Expected a source file at \(candidate.displayString)", candidate)
        }
        return nil
    }
    return seen.physical
}

private func observeProfileSubdirectories(_ root: ResourcePath, inputs: inout LoadoutInputs) throws {
    let children = try FileManager.default.contentsOfDirectory(atPath: root.displayString).sorted(by: utf8Less)
    for childName in children where !childName.hasPrefix(".") && childName.lowercased().hasSuffix(".toml") {
        let child = try appendPath(root, childName)
        var meta = stat()
        if (try? NativeFilesystem.withName(child.platformBytes) { lstat($0, &meta) }) == 0,
           meta.st_mode & S_IFMT == S_IFDIR
        {
            _ = try inputs.read(child, code: "invalid-profile", within: root)
        }
    }
}

private func scanProfilePolicies(
    profileName: String, root: ResourcePath, home: ResourcePath,
    scope: (retiring: [RetiringPolicyKey], ownedDirs: Set<ResourcePath>), inputs: inout LoadoutInputs,
) throws -> [LoadoutRetainedSkillPolicy] {
    let manifest = try LoadoutManifest.read(root: root, profile: profileName, home: home, inputs: &inputs)
    guard manifest.harnesses.contains(where: { $0.slices.contains("skills") }),
          let profileManifest = manifest.chain.first
    else { return [] }
    let participating = manifest.sources.filter { $0.uses.contains("skills") }
    var matches: [LoadoutRetainedSkillPolicy] = []
    for item in scope.retiring {
        guard manifest.chain.contains(item.manifest),
              let declarations = manifest.policies[item.skill],
              declarations.contains(item.manifest)
        else { continue }
        for source in participating {
            for relative in ["skills/\(item.skill)/SKILL.md", "skills/\(item.skill).local/SKILL.md"] {
                if let skillPath = try scanSkillCandidate(
                    source: source, relative: relative, ownedDirs: scope.ownedDirs, inputs: &inputs,
                ) {
                    matches.append(LoadoutRetainedSkillPolicy(
                        skill: item.skill, manifest: item.manifest, profile: profileName,
                        profileManifest: profileManifest, sourceName: source.name, skillPath: skillPath,
                    ))
                }
            }
        }
    }
    return matches
}

private func scanRetainedPolicies(
    location: LoadoutLocation, home: ResourcePath,
    retiring: Set<RetiringPolicyKey>, ownedDirs: Set<ResourcePath>,
) throws -> ([LoadoutRetainedSkillPolicy], [LoadoutRead]) {
    var inputs = LoadoutInputs()
    let root = try inputs.directory(location.root)
    let policyManifests = Set(retiring.map(\.manifest))
    let sortedManifests = policyManifests.sorted { utf8Less($0.displayString, $1.displayString) }
    let policyNames = Set(policyManifests.map { $0.filePath.lastComponent?.string ?? "" })
    let ignore = Set(nonProfileTOML.filter { !policyNames.contains($0) })
    let names = try inputs.listing(root, ignore: ignore)
    for manifestPath in sortedManifests {
        let filename = manifestPath.filePath.lastComponent?.string ?? ""
        if !names.contains(filename) {
            throw LoadoutDiagnostic(
                "invalid-manifest",
                "Missing policy manifest \(manifestPath.displayString)",
                manifestPath,
            )
        }
    }
    let defaultFile = try canonicalSafe(appendPath(root, "loadout.toml"))
    let nonProfileFiles = try Set(ignore.map { try canonicalSafe(appendPath(root, $0)) })
    try observeProfileSubdirectories(root, inputs: &inputs)
    let sortedRetiring = retiring.sorted()
    var found: Set<LoadoutRetainedSkillPolicy> = []
    for name in names {
        let entry = try appendPath(root, name)
        let code = name == "loadout.toml" ? "invalid-manifest" : "invalid-profile"
        guard let table = try inputs.table(entry, code: code, within: root) else {
            throw LoadoutDiagnostic("concurrent-change", "Profile disappeared during scan", entry)
        }
        let physicalEntry = try inputs.physical(entry)
        guard parentPath(physicalEntry) == root else {
            throw LoadoutDiagnostic(
                "escaped-path",
                "Profile manifest must be a sibling of loadout.toml",
                entry,
            )
        }
        let physicalIsDefault = physicalEntry == defaultFile
        if nonProfileFiles.contains(physicalEntry), !policyManifests.contains(physicalEntry) {
            continue
        }
        if !physicalIsDefault, table["extends"] == nil, !policyManifests.contains(physicalEntry) {
            continue
        }
        let profileName = physicalIsDefault ? "default" : String(name.dropLast(5))
        if !physicalIsDefault, (try? loadoutProfileFile(root, profileName)).map(canonicalSafe) != physicalEntry {
            continue
        }
        let matches = try scanProfilePolicies(
            profileName: profileName, root: root, home: home,
            scope: (retiring: sortedRetiring, ownedDirs: ownedDirs), inputs: &inputs,
        )
        found.formUnion(matches)
    }
    let conditions = inputs.conditions
    for condition in conditions {
        try condition.require()
    }
    let preconditions = conditions.filter { condition in
        !ownedDirs.contains(where: { loadoutContains($0, condition.physical) })
    }
    return (found.sorted(), preconditions)
}

private func removalGuardState(
    bundleID: String, location: LoadoutLocation, store: any StateStore, home: ResourcePath,
) throws -> (LoadoutRemovalInspection, [LoadoutRead], TargetError?) {
    try validateIdentifier(bundleID, label: "bundle id")
    let canonicalHome = try loadoutAbsolute(home)
    let target = try location.installation(store: store)
    let (retiring, ownedDirs): (Set<RetiringPolicyKey>, Set<ResourcePath>)
    switch collectRetiringPolicies(bundleID: bundleID, location: location, target: target) {
    case let .policies(foundRetiring, foundOwned):
        (retiring, ownedDirs) = (foundRetiring, foundOwned)
    case let .diagnostic(diagnostic):
        return (LoadoutRemovalInspection(location: location, retainedPolicies: [], diagnostic: diagnostic), [], nil)
    case let .storeFailure(error):
        let diagnostic = LoadoutDiagnostic("invalid-state", error.message, error.path ?? location.root)
        return (LoadoutRemovalInspection(location: location, retainedPolicies: [], diagnostic: diagnostic), [], error)
    }
    guard !retiring.isEmpty else {
        return (LoadoutRemovalInspection(location: location, retainedPolicies: [], diagnostic: nil), [], nil)
    }
    do {
        let (retained, preconditions) = try scanRetainedPolicies(
            location: location, home: canonicalHome, retiring: retiring, ownedDirs: ownedDirs,
        )
        return (
            LoadoutRemovalInspection(location: location, retainedPolicies: retained, diagnostic: nil),
            preconditions,
            nil,
        )
    } catch let diagnostic as LoadoutDiagnostic {
        return (LoadoutRemovalInspection(location: location, retainedPolicies: [], diagnostic: diagnostic), [], nil)
    } catch let error as TargetError {
        let code = error.code == .concurrentChange ? "concurrent-change" : "invalid-source"
        let diagnostic = LoadoutDiagnostic(code, error.message, error.path ?? location.root)
        return (LoadoutRemovalInspection(location: location, retainedPolicies: [], diagnostic: diagnostic), [], nil)
    } catch {
        let diagnostic = LoadoutDiagnostic("invalid-source", String(describing: error), location.root)
        return (LoadoutRemovalInspection(location: location, retainedPolicies: [], diagnostic: diagnostic), [], nil)
    }
}

public func inspectLoadoutRemoval(
    bundleID: String, location: LoadoutLocation, store: any StateStore, home: ResourcePath,
) throws -> LoadoutRemovalInspection {
    try removalGuardState(bundleID: bundleID, location: location, store: store, home: home).0
}

private func blockedRemovalPreview(
    _ location: LoadoutLocation, bundleID: String, target: InstallationTarget,
    replaceModified: Bool, failure: (TargetError, LoadoutDiagnostic),
) throws -> LoadoutPreview {
    let lifecycle = try LifecyclePreview(
        bundleID: bundleID, bundle: nil, rendered: .empty, target: target, acquisition: .conflict,
        replaceModified: replaceModified, index: nil, generation: nil, resources: [], error: failure.0,
        loadoutPolicy: .source([]),
    )
    return LoadoutPreview(location: location, lifecycle: lifecycle, impact: [], diagnostic: failure.1)
}

public func previewLoadoutGuardedRemoval(
    bundleID: String, location: LoadoutLocation, store: any StateStore, home: ResourcePath,
    replaceModified: Bool = false,
) throws -> LoadoutPreview {
    try validateIdentifier(bundleID, label: "bundle id")
    _ = try loadoutAbsolute(home)
    let target = try location.installation(store: store)
    let rendered = try RenderedBundle(artifacts: [], notices: [loadoutSyncNotice(bundleID)])
    let planned = try lifecyclePreview(
        bundleID: bundleID, bundle: nil, rendered: rendered, target: target,
        acquisition: .conflict, replaceModified: replaceModified, loadout: true,
    )
    if hasLifecycleBlock(planned) {
        return LoadoutPreview(location: location, lifecycle: planned, impact: [],
                              diagnostic: loadoutPlanDiagnostic(planned.error))
    }
    let (inspection, preconditions, storeError) = try removalGuardState(
        bundleID: bundleID, location: location, store: store, home: home,
    )
    if let storeError {
        let diagnostic = LoadoutDiagnostic("invalid-state", storeError.message, storeError.path ?? location.root)
        return try blockedRemovalPreview(location, bundleID: bundleID, target: target,
                                         replaceModified: replaceModified, failure: (storeError, diagnostic))
    }
    if let first = inspection.retainedPolicies.first {
        let message = "Skill policy for '\(first.skill)' is still used by source '\(first.sourceName)' in profile '\(first.profile)'"
        let diagnostic = LoadoutDiagnostic("skill-policy-retained", message, first.skillPath)
        let error = TargetError(code: .conflict, message: message, path: first.skillPath)
        return try blockedRemovalPreview(location, bundleID: bundleID, target: target,
                                         replaceModified: replaceModified, failure: (error, diagnostic))
    }
    if let diagnostic = inspection.diagnostic {
        let code: ErrorCode = diagnostic.code == "concurrent-change" ? .concurrentChange : .unsupported
        let error = TargetError(code: code, message: diagnostic.message, path: diagnostic.path)
        return try blockedRemovalPreview(location, bundleID: bundleID, target: target,
                                         replaceModified: replaceModified, failure: (error, diagnostic))
    }
    let guarded = try planned.withLoadoutReads(preconditions)
    return LoadoutPreview(location: location, lifecycle: guarded, impact: [],
                          diagnostic: loadoutPlanDiagnostic(guarded.error))
}

public func applyLoadout(_ plan: LoadoutPreview, lockTimeout: Duration = .zero) -> LoadoutResult {
    let prepared = plan.lifecycle
    let result: InstallationResult
    if case .source = prepared.loadoutPolicy, prepared.applicable {
        result = applyLifecycle(prepared, lockTimeout: lockTimeout)
    } else {
        let problem = prepared.error ?? prepared.resources.compactMap(\.error).first ??
            TargetError(code: .recoveryNeeded, message: "Recover the Loadout source installation and preview again")
        result = InstallationInspection.failed(prepared.bundleID, target: prepared.target, error: problem)
    }
    return LoadoutResult(location: plan.location, lifecycle: result)
}

public func inspectLoadout(
    bundleID: String, location: LoadoutLocation, store: any StateStore,
) throws -> InstallationObservation {
    try inspectInstallation(bundleID: bundleID, target: location.installation(store: store))
}

public func recoverLoadout(
    bundleID: String, location: LoadoutLocation, store: any StateStore, lockTimeout: Duration = .zero,
) throws -> LoadoutResult {
    try LoadoutResult(location: location, lifecycle: recoverInstallation(
        bundleID: bundleID, target: location.installation(store: store), lockTimeout: lockTimeout,
    ))
}
