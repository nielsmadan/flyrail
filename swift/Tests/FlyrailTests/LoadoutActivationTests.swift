@testable import Flyrail
import Foundation
import Testing

private func activationFixtureData() throws -> Data {
    let path = try #require(Bundle.module.url(forResource: "loadout-activation", withExtension: "json",
                                              subdirectory: "Fixtures"))
    return try Data(contentsOf: path)
}

private struct ActivationStateVectors: Decodable {
    struct Record: Decodable {
        let name: String
        let key: String
        let decode: String?
        let error: String?
        let utf8: String
    }

    let records: [Record]
}

@Test
func loadoutActivationValidatesSharedIndexRecords() throws {
    let fixture = try JSONDecoder().decode(ActivationStateVectors.self, from: activationFixtureData())
    for vector in fixture.records {
        let store = MemoryStore()
        let raw = Data(vector.utf8.utf8)
        let label = Comment(rawValue: vector.name)
        if let tag = vector.decode {
            let canonical = try StateCodec.transcode(raw)
            #expect(canonical == raw, label)
            #expect(try stateRecordTag(JSONParser.parse(canonical)) == tag, label)
            if tag == "Index" {
                #expect(try StateCodec.transcode(Data(raw.dropLast())) == raw, label)
            }
        } else {
            #expect(throws: FlyrailValueError.self, label) { try StateCodec.transcode(raw) }
            #expect(throws: FlyrailValueError.self, label) { try StateCodec.decode(raw, as: LoadoutIndex.self) }
        }
        #expect(try store.write(vector.key, value: raw, expected: nil), label)
        if vector.error == nil {
            let read = try InstallationIndex.readRecord(store, key: vector.key, loadout: true)
            let index = try #require(read, label)
            #expect(try StateCodec.encode(index) == raw, label)
        } else {
            #expect(throws: TargetError(code: .invalidState, message: "Loadout activation index is invalid"), label) {
                try InstallationIndex.readRecord(store, key: vector.key, loadout: true)
            }
        }
    }
}

private struct ActivationFixture {
    let root: NativeTestRoot
    let destination: LoadoutDestination
    let manifest: [String: Any]
    let versions: [String: [String: String]]
    let assetPaths: [String: String]

    init(_ root: NativeTestRoot, enableInstructions: Bool = false) throws {
        self.root = root
        let json = try #require(JSONSerialization.jsonObject(with: activationFixtureData()) as? [String: Any])
        manifest = try #require(json["bundle_manifest"] as? [String: Any])
        versions = try #require(json["bundle_versions"] as? [String: [String: String]])
        let assets = try #require(json["assets"] as? [String: [String: Any]])
        assetPaths = assets.compactMapValues { $0["path"] as? String }
        let files = try #require(json["files"] as? [String: String])
        for (path, text) in files {
            let file = root.url.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let content = enableInstructions && path == "home/setup/loadout.toml" ? text + "instructions = []\n" : text
            try Data(content.utf8).write(to: file)
        }
        guard case let .available(setup) = try discoverLoadout(home: root.child("home")) else {
            throw FlyrailValueError("expected activation setup")
        }
        destination = try setup.select(source: "local", harnesses: [.claude])
    }

    var location: LoadoutLocation {
        destination.location
    }

    func bundle(_ version: String, mcpName: String? = nil, assetsFrom: String? = nil) throws -> FlyrailBundle {
        var metadata = manifest
        metadata["version"] = version
        if let mcpName {
            var artifacts = try #require(metadata["artifacts"] as? [[String: Any]])
            try #require(artifacts.count == 1)
            artifacts[0]["name"] = mcpName
            metadata["artifacts"] = artifacts
        }
        let entries = try #require(versions[assetsFrom ?? version])
        return try FlyrailBundle(manifest: JSONSerialization.data(withJSONObject: metadata),
                                 entries: entries.map { try BundleEntry(path: $0.key, data: Data($0.value.utf8)) })
    }

    func preview(_ version: String, mcpName: String? = nil, assetsFrom: String? = nil) throws -> LoadoutPreview {
        try preview(bundle(version, mcpName: mcpName, assetsFrom: assetsFrom))
    }

    func preview(_ bundle: FlyrailBundle) throws -> LoadoutPreview {
        try previewLoadout(bundle: bundle, destination: destination, store: root.store,
                           options: LoadoutOptions(platform: .macOS))
    }

    func index() throws -> Index {
        let target = try location.installation(store: root.store)
        return try #require(try InstallationIndex.readRecord(bundleID: "activation", target: target)?.activation?.index)
    }

    func observation() throws -> LoadoutActivationObservation {
        try inspectLoadoutActivation(bundleID: "activation", location: location, store: root.store)
    }

    func confirmation(_ token: LoadoutActivationToken) throws -> LoadoutConfirmationPreview {
        try previewLoadoutConfirmation(token: token, location: location, store: root.store)
    }

    func asset(_ id: String) throws -> URL {
        try root.url.appending(path: #require(assetPaths[id]))
    }

    func publish(_ version: String) throws -> LoadoutActivationToken {
        let result = try applyLoadout(preview(version)).lifecycle
        #expect(result.status == .applied, Comment(rawValue: String(describing: result.error)))
        return try #require(observation().token)
    }
}

private func interruptLoadoutSource(_ plan: LoadoutPreview, at boundary: String) throws {
    let lifecycle = plan.lifecycle
    let (seam, fired) = crashSeam(at: boundary)
    #expect(throws: NativeSimulatedCrash(boundary)) {
        try LifecycleExecution.withPreviewLocks(lifecycle, timeout: .zero) {
            try LifecycleExecution.run(lifecycle, locks: $0, seam: seam)
        }
    }
    try #require(fired())
}

private func directMCP(_ name: String, id: String, path: ResourcePath) throws -> RenderedBundle {
    let value = SemanticValue.object([
        ("transport", .scalar(.text("stdio"))),
        ("command", .scalar(.text("fixture-direct"))),
    ])
    let content = try StructuredContent(format: .toml, selector: Selector(parts: [.key(Key(name))]), value: value)
    return try RenderedBundle(artifacts: [
        RenderedArtifact(id: id, family: .mcp, destination: path, content: .structured(content)),
    ])
}

@Test
func loadoutActivationRetainsOldBytesUntilTheObservedTokenIsConfirmed() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    let first = try fixture.publish("A")
    let second = try fixture.publish("B")
    let original = try fixture.asset("A")
    let newer = try fixture.asset("B")
    let common = try fixture.asset("common")
    #expect(try Data(contentsOf: original.appending(path: "server.txt")) == Data("runtime A\n".utf8))
    #expect(try fixture.observation().retainedAssets == [ResourcePath(common.path), ResourcePath(original.path)])
    #expect(try fixture.confirmation(first).lifecycle.error?.message == "Loadout activation token is stale")
    let plan = try fixture.confirmation(second)
    #expect(applyPreview(plan.lifecycle).error?.message == "Use the Loadout lifecycle to mutate this installation")
    let confirmed = applyLoadoutConfirmation(plan)
    #expect(confirmed.lifecycle.status == .applied)
    #expect(confirmed.activation.phase == .confirmed)
    #expect(confirmed.activation.token == second)
    #expect(!FileManager.default.fileExists(atPath: original.path))
    #expect(try Data(contentsOf: newer.appending(path: "server.txt")) == Data("runtime B\n".utf8))
    #expect(try Data(contentsOf: common.appending(path: "common.txt")) == Data("common runtime\n".utf8))
    #expect(try applyLoadoutConfirmation(fixture.confirmation(second)).lifecycle.status == .unchanged)
    #expect(try applyLoadout(fixture.preview("B")).lifecycle.status == .unchanged)
    #expect(try fixture.observation().token == second)
}

@Test
func loadoutActivationReconcilesCommittedRetirementsWithoutObservingTheirReplacement() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    _ = try fixture.publish("A")
    let token = try fixture.publish("B")
    let plan = try fixture.confirmation(token)
    let seam = NativeTransactionSeam { phase in
        if phase == "index-completion" {
            throw NativeSimulatedCrash(phase)
        }
    }
    #expect(throws: NativeSimulatedCrash.self) {
        try LoadoutActivation.apply(plan, timeout: .zero, seam: seam)
    }
    let previous = try fixture.asset("A")
    try Data("foreign replacement".utf8).write(to: previous)
    let afterCrash = try fixture.observation()
    #expect(afterCrash.phase == .cleanupPending)
    #expect(afterCrash.token == token)
    #expect(try afterCrash.retainedAssets == [ResourcePath(fixture.asset("common").path)])
    let recovered = try recoverLoadout(bundleID: "activation", location: fixture.location, store: root.store)
    #expect(recovered.lifecycle.status == .applied)
    let observed = try fixture.observation()
    #expect(observed.phase == .confirmed)
    #expect(observed.token == token)
    #expect(try Data(contentsOf: previous) == Data("foreign replacement".utf8))
}

@Test
func loadoutActivationFencesGenericMutationAndNewScopeMembership() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    let source = try fixture.preview("A")
    let direct = try root.target()
    let bundle = try fixture.bundle("A")
    let earlier = try preview(bundle: bundle, rendered: source.lifecycle.rendered, target: direct)
    #expect(applyPreview(source.lifecycle).error?.message == "Use the Loadout lifecycle to mutate this installation")
    _ = try fixture.publish("A")
    let stale = applyPreview(earlier)
    #expect(stale.error?.message == "preview Loadout ownership changed")
    let fresh = try preview(bundle: bundle, rendered: source.lifecycle.rendered, target: direct)
    #expect(fresh.error?.message == "This bundle already owns the resource through another installation scope")
    let mutation = remove(bundleID: "activation", target: source.lifecycle.target)
    #expect(mutation.error?.message == "Use the Loadout lifecycle to mutate this installation")
    #expect(try fixture.observation().phase == .pending)
}

@Test
func loadoutActivationIgnoresHostMetadataAndValidatesMatchingIndexKeys() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    let direct = try root.target()
    let bundle = try fixture.bundle("A")
    let digest = String(repeating: "a", count: 64)
    let hostKeys = ["host-metadata", "\(digest)/host-metadata", String(repeating: "g", count: 64)]
    let data = Data("host metadata".utf8)
    for suffix in hostKeys {
        try #require(try root.store.write("index/activation/\(suffix)", value: data, expected: nil))
    }
    let source = try fixture.preview("A")
    #expect(source.applicable)
    #expect(try preview(bundle: bundle, rendered: source.lifecycle.rendered, target: direct).applicable)

    try #require(try root.store.write("index/activation/\(digest)", value: data, expected: nil))
    #expect(try fixture.preview("A").lifecycle.error?.code == .invalidState)
    #expect(try preview(bundle: bundle, rendered: source.lifecycle.rendered, target: direct)
        .error?.code == .invalidState)
}

@Test(arguments: [false, true])
func loadoutActivationInspectionRequiresMatchingActiveAuthority(_ mismatched: Bool) throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    _ = try fixture.publish("A")
    _ = try fixture.publish("B")
    let path = try root.child("home/setup/mcp.toml")
    let source = try inspectLoadout(bundleID: "activation", location: fixture.location, store: root.store)
    #expect(source.isCurrent)
    #expect(try source.resources.map(\.destination) == [ResourcePath(fixture.asset("common").path),
                                                        ResourcePath(fixture.asset("B").path), path])

    let authority = try #require(try StateRecords.authority(root.store, path))
    let key = try StateKey.resource(path, .authority)
    if mismatched {
        let other = try ResourceRef(destination: path, kind: .tree)
        try StateRecords.write(root.store, key: key, value: other, expected: authority)
    } else {
        try StateRecords.delete(root.store, key: key, expected: authority)
    }
    let observation = try inspectLoadout(bundleID: "activation", location: fixture.location, store: root.store)
    #expect(!observation.isCurrent)
    let expected = TargetError(
        code: .invalidState,
        message: "Loadout activation claim disagrees with recorded ownership",
        path: path,
    )
    #expect(observation.resources.first { $0.destination == path }?.error == expected)
    #expect(try fixture.observation().error == expected)
}

@Test(arguments: [false, true])
func loadoutActivationRecoveryRequiresRetainedOwnershipBeforeSettlingJournals(_ interrupted: Bool) throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    _ = try fixture.publish("A")
    _ = try fixture.publish("B")
    if interrupted {
        try interruptLoadoutSource(fixture.preview("C"), at: "prepare")
        try #require(transactionRecordKeys(root.store).contains { $0.hasSuffix("/journal") })
    }

    let path = try ResourcePath(fixture.asset("A").path)
    let receipt = try #require(try storedReceipt(path, store: root.store))
    try #require(receipt.claims.count == 1)
    let empty = try Receipt(resource: receipt.resource, transactionID: receipt.transactionID)
    let key = try StateKey.resource(path, .receipt)
    try StateRecords.write(root.store, key: key, value: empty, expected: receipt)
    let records = try storeContents(root.store)

    let result = try recoverLoadout(bundleID: "activation", location: fixture.location, store: root.store)
    #expect(result.lifecycle.status == .failed)
    #expect(result.lifecycle.error == TargetError(code: .invalidState,
                                                  message: "Loadout activation claim disagrees with recorded ownership",
                                                  path: path))
    #expect(try storeContents(root.store) == records)

    try StateRecords.write(root.store, key: key, value: receipt, expected: empty)
    let recovered = try recoverLoadout(bundleID: "activation", location: fixture.location, store: root.store)
    #expect(recovered.lifecycle.status == (interrupted ? .applied : .unchanged))
    #expect(try transactionRecordKeys(root.store) == [])
}

@Test
func loadoutActivationKeepsReconciledRetirementPathsWhenAnActiveSnapshotFails() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    _ = try fixture.publish("A")
    let token = try fixture.publish("B")
    let preview = try fixture.confirmation(token)
    let (seam, fired) = crashSeam(at: "index-completion")
    #expect(throws: NativeSimulatedCrash("index-completion")) {
        try LoadoutActivation.apply(preview, timeout: .zero, seam: seam)
    }
    try #require(fired())
    let key = StateKey.index(bundleID: token.bundleID, contextDigest: token.contextDigest)
    let envelope = try #require(try root.store.read(key))
    let common = try ResourcePath(fixture.asset("common").path)
    #expect(try fixture.observation().retainedAssets == [common])
    let url = root.url.appending(path: "home/setup/mcp.toml")
    let copy = root.url.appending(path: "source-copy.toml")
    try FileManager.default.moveItem(at: url, to: copy)
    try FileManager.default.createSymbolicLink(at: url, withDestinationURL: copy)

    let observation = try fixture.observation()
    #expect(observation.phase == .cleanupPending)
    #expect(observation.token == nil)
    #expect(observation.error?.code == .unsafePath)
    #expect(try observation.error?.path == ResourcePath(url.path))
    #expect(observation.retainedAssets == [common])
    #expect(try root.store.read(key) == envelope)
}

@Test(arguments: [false, true])
func loadoutActivationCarriesPublishedClaimsAcrossInterruptedAdmissions(_ hasCurrent: Bool) throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    let path = try root.child("home/setup/mcp.toml")
    if hasCurrent {
        try #require(applyLoadout(fixture.preview("A", mcpName: "server-a")).lifecycle.status == .applied)
    }
    try interruptLoadoutSource(fixture.preview("B", mcpName: "server-b"), at: "index-completion")
    let first = try fixture.index()
    #expect(first.current?.version == (hasCurrent ? "A" : nil))
    let published = try #require(first.pending)
    #expect(published.version == "B")
    let receipt = try #require(try storedReceipt(path, store: root.store))
    let claim = try #require(receipt.claims.first)
    #expect(claim.version == "B")
    #expect(published.membership.first { $0.resource == receipt.resource }?.claimIDs == [claim.claimID])
    let activeIDs = first.current?.membership.first { $0.resource == receipt.resource }?.claimIDs ?? []
    let carriedIDs = (activeIDs + [claim.claimID]).sorted(by: utf8Less)
    let anchor = first.current ?? published
    let sourceURL = root.url.appending(path: "home/setup/mcp.toml")
    let sourceBytes = try Data(contentsOf: sourceURL)

    try interruptLoadoutSource(fixture.preview("C", mcpName: "server-c"), at: "resource-precondition")
    let second = try fixture.index()
    #expect(second.current == first.current)
    #expect(second.pending?.version == "C")
    let previous = try #require(second.previous)
    #expect(previous.version == anchor.version)
    #expect(previous.bundleDigest == anchor.bundleDigest)
    #expect(previous.renderDigest == anchor.renderDigest)
    #expect(previous.membership.first { $0.resource == receipt.resource }?.claimIDs == carriedIDs)
    #expect(previous.membership.map(\.resource) == destinationOrder(previous.membership.map(\.resource)))
    let neverPublished = try ResourcePath(fixture.asset("C").path)
    #expect(second.pending?.membership.contains { $0.resource.destination == neverPublished } == true)
    #expect(try storedReceipt(neverPublished, store: root.store) == nil)
    let key = StateKey.index(bundleID: second.bundleID, contextDigest: second.contextDigest)
    let bytes = try #require(try root.store.read(key))
    let recovered = try recoverLoadout(bundleID: "activation", location: fixture.location, store: root.store)
    #expect(recovered.lifecycle.status == .unchanged)
    #expect(try root.store.read(key) == bytes)

    let next = try fixture.preview("D", mcpName: "server-d", assetsFrom: "B")
    try interruptLoadoutSource(next, at: "resource-precondition")
    let third = try fixture.index()
    #expect(third.current == first.current)
    #expect(third.pending?.version == "D")
    #expect(third.previous == previous)
    #expect(third.residual.contains { $0.destination == neverPublished })
    #expect(try storedReceipt(neverPublished, store: root.store) == nil)
    let direct = try root.target()
    let bundle = try fixture.bundle("A")
    let expected = TargetError(code: .conflict, message: LoadoutRetention.scopeOwnership, path: path)
    for name in ["server-b", "direct"] {
        let rendered = try directMCP(name, id: "direct", path: path)
        #expect(try preview(bundle: bundle, rendered: rendered, target: direct).error == expected)
        #expect(try sync(bundle: bundle, rendered: rendered, target: direct).error == expected)
    }
    #expect(try storedReceipt(path, store: root.store) == receipt)
    #expect(try Data(contentsOf: sourceURL) == sourceBytes)

    if hasCurrent {
        let retry = try fixture.preview("D", mcpName: "server-d", assetsFrom: "B")
        try #require(applyLoadout(retry).lifecycle.status == .applied)
        #expect(try fixture.index().current?.version == "D")
    } else {
        let removal = try previewLoadoutRemoval(bundleID: "activation", location: fixture.location, store: root.store)
        try #require(applyLoadout(removal).lifecycle.status == .applied)
        #expect(try fixture.index().current == nil)
        let source = try String(decoding: Data(contentsOf: sourceURL), as: UTF8.self)
        #expect(source.contains("[user]"))
        #expect(!source.contains("[server-b]"))
    }
    let settled = try fixture.index()
    #expect(settled.previous == nil)
    #expect(settled.pending == nil)
    #expect(settled.residual.isEmpty)
    let token = try #require(fixture.observation().token)
    if !hasCurrent {
        let asset = try fixture.asset("B")
        #expect(try Data(contentsOf: asset.appending(path: "server.txt")) == Data("runtime B\n".utf8))
        let confirmation = try applyLoadoutConfirmation(fixture.confirmation(token))
        #expect(confirmation.lifecycle.status == .applied)
        #expect(confirmation.activation.phase == .confirmed)
        #expect(!FileManager.default.fileExists(atPath: asset.path))
    }
}

@Test
func loadoutActivationKeepsUnpublishedPromotionsOutOfPrevious() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    _ = try fixture.publish("A")
    _ = try fixture.publish("B")
    let a = try ResourcePath(fixture.asset("A").path)

    try interruptLoadoutSource(fixture.preview("C", assetsFrom: "A"), at: "resource-precondition")
    let pending = try fixture.index()
    #expect(pending.pending?.membership.contains { $0.resource.destination == a } == true)
    #expect(try storedReceipt(a, store: root.store)?.claims.first?.version == "A")

    try interruptLoadoutSource(fixture.preview("D", assetsFrom: "B"), at: "resource-precondition")
    let subsequent = try fixture.index()
    #expect(subsequent.current == pending.current)
    #expect(subsequent.previous == pending.current)
    #expect(try fixture.observation().retainedAssets.contains(a))
}

private enum UnpublishedLoadoutSelection: CaseIterable {
    case disjoint
    case residualOnly
    case differentGeneration
    case droppedResource
}

@Test(arguments: UnpublishedLoadoutSelection.allCases)
private func loadoutActivationLeavesIndependentDirectClaimsRemovable(_ selection: UnpublishedLoadoutSelection) throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root, enableInstructions: true)
    let path = try root.child("home/setup/mcp.toml")
    let url = root.url.appending(path: "home/setup/mcp.toml")
    let baseline = try Data(contentsOf: url)
    let bundle = try fixture.bundle("A")
    let direct = try root.target()
    let target = try fixture.location.installation(store: root.store)
    let artifactID = try selection == .disjoint || selection == .droppedResource
        ? "direct"
        : LoadoutRetention.scopePrefix(target.contextDigest) + "direct"
    let rendered = try directMCP("direct", id: artifactID, path: path)

    let sameSelector = selection == .differentGeneration
    let plan = try fixture.preview("A", mcpName: sameSelector ? "direct" : "activation-review")
    try interruptLoadoutSource(plan, at: "resource-precondition")
    try #require(sync(bundle: bundle, rendered: rendered, target: direct).status == .applied)
    let before = try Data(contentsOf: url)
    let receipt = try #require(try storedReceipt(path, store: root.store))
    let claim = try #require(receipt.claims.first)
    #expect(claim.artifactID == artifactID)

    let initial = try fixture.index()
    let pending = try #require(initial.pending)
    let ids = try #require(pending.membership.first { $0.resource == receipt.resource }?.claimIDs)
    #expect(initial.current == nil)
    #expect(initial.previous == nil)
    #expect(initial.residual.contains(receipt.resource))
    #expect(ids.contains(claim.claimID) == sameSelector)
    #expect(pending.renderDigest != claim.renderDigest)
    #expect(try previewRemoval(bundleID: "activation", target: direct).applicable)

    let next = try transactionBundle("B", owner: "activation")
    if selection == .residualOnly || sameSelector {
        try interruptLoadoutSource(fixture.preview(next), at: "resource-precondition")
        let subsequent = try fixture.index()
        #expect(subsequent.current == nil)
        #expect(subsequent.previous == nil)
        #expect(subsequent.pending?.version == "B")
        #expect(subsequent.pending?.membership.contains { $0.resource == receipt.resource } == false)
        #expect(subsequent.residual.contains(receipt.resource))
    }
    let directIndexKey = try InstallationIndex.key(bundleID: "activation", target: direct)
    let receiptKey = try StateKey.resource(path, .receipt)
    let directIndex = try #require(try root.store.read(directIndexKey))
    let receiptBytes = try #require(try root.store.read(receiptKey))
    let sourcePlan = if selection == .droppedResource {
        try fixture.preview(next)
    } else {
        try previewLoadoutRemoval(bundleID: "activation", location: fixture.location, store: root.store)
    }
    let result = applyLoadout(sourcePlan).lifecycle
    try #require(result.status == .applied)
    #expect(result.observation.isCurrent == (selection == .droppedResource))
    #expect(try fixture.index().previous == nil)
    #expect(try fixture.index().residual.isEmpty)
    #expect(try root.store.read(receiptKey) == receiptBytes)
    #expect(try root.store.read(directIndexKey) == directIndex)
    #expect(try Data(contentsOf: url) == before)
    #expect(try inspectInstallation(bundleID: "activation", target: direct).isCurrent)

    let removal = try previewRemoval(bundleID: "activation", target: direct)
    try #require(applyPreview(removal).status == .applied)
    #expect(try Data(contentsOf: url) == baseline)
}

@Test
func loadoutActivationRemovalPreservesSiblingProfileClaims() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    let first = try fixture.preview("A", mcpName: "pending")
    try interruptLoadoutSource(first, at: "resource-precondition")
    let prior = try previewLoadoutRemoval(bundleID: "activation", location: first.location, store: root.store)

    try Data("extends = 'default'\n".utf8).write(to: root.url.appending(path: "home/setup/work.toml"))
    try Data("source = '~/setup'\nprofile = 'work'\n".utf8)
        .write(to: root.url.appending(path: "home/.config/loadout/config.toml"))
    guard case let .available(setup) = try discoverLoadout(home: root.child("home")) else {
        throw FlyrailValueError("expected sibling Loadout setup")
    }
    let destination = try setup.select(source: "local", harnesses: [.claude], acceptSharedScope: true)
    let sibling = try previewLoadout(bundle: fixture.bundle("A", mcpName: "work"),
                                     destination: destination, store: root.store,
                                     options: LoadoutOptions(platform: .macOS))
    #expect(first.location != sibling.location)
    try #require(applyLoadout(sibling).lifecycle.status == .applied)
    let activated = try inspectLoadoutActivation(bundleID: "activation", location: sibling.location, store: root.store)
    let token = try #require(activated.token)
    let before = try storeContents(root.store)
    let url = root.url.appending(path: "home/setup/mcp.toml")
    let payload = try Data(contentsOf: url)

    let stale = applyLoadout(prior).lifecycle
    #expect(stale.error?.code == .concurrentChange)
    #expect(stale.error?.message == "preview Loadout ownership changed")
    let removal = try previewLoadoutRemoval(bundleID: "activation", location: first.location, store: root.store)
    try #require(applyLoadout(removal).lifecycle.status == .applied)
    let firstKey = try InstallationIndex.key(bundleID: "activation", target: first.lifecycle.target)
    let after = try storeContents(root.store)
    #expect(after.filter { $0.key != firstKey } == before.filter { $0.key != firstKey })
    #expect(try Data(contentsOf: url) == payload)
    #expect(try inspectLoadout(bundleID: "activation", location: sibling.location, store: root.store).isCurrent)
    #expect(try inspectLoadoutActivation(bundleID: "activation", location: sibling.location, store: root.store)
        .token == token)
}

@Test(arguments: [false, true])
func loadoutActivationRejectsUnmatchedClaimsOnDesiredResources(_ sameSelector: Bool) throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    let initial = try fixture.preview("A")
    try interruptLoadoutSource(initial, at: "resource-precondition")
    let bundle = try fixture.bundle("A")
    let path = try root.child("home/setup/mcp.toml")
    let id = try LoadoutRetention.scopePrefix(initial.lifecycle.target.contextDigest) + "direct"
    let rendered = try directMCP(sameSelector ? "activation-review" : "direct", id: id, path: path)
    let direct = try root.target()
    try #require(sync(bundle: bundle, rendered: rendered, target: direct).status == .applied)
    let url = root.url.appending(path: "home/setup/mcp.toml")
    let before = try Data(contentsOf: url)
    let records = try storeContents(root.store)

    let preview = try fixture.preview("A")
    let expected = TargetError(code: .conflict, message: LoadoutRetention.scopeOwnership, path: path)
    #expect(preview.diagnostic?.code == "source-ownership")
    #expect(preview.lifecycle.error == expected)
    let result = applyLoadout(preview).lifecycle
    #expect(result.status == .failed)
    #expect(result.error == expected)
    #expect(try storeContents(root.store) == records)
    #expect(try Data(contentsOf: url) == before)
    #expect(try inspectInstallation(bundleID: "activation", target: direct).isCurrent)
}

@Test
func loadoutActivationRemovalPreservesUnmatchedPendingRuntime() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    let initial = try fixture.preview("A")
    try interruptLoadoutSource(initial, at: "resource-precondition")
    let asset = try fixture.asset("common")
    let path = try ResourcePath(asset.path)
    let runtime = try #require(initial.lifecycle.rendered.artifacts.first { $0.destination == path })
    let rendered = try RenderedBundle(artifacts: [runtime])
    let direct = try root.target()
    let bundle = try fixture.bundle("A")
    try #require(sync(bundle: bundle, rendered: rendered, target: direct).status == .applied)
    let receipt = try #require(try storedReceipt(path, store: root.store))
    let claim = try #require(receipt.claims.first)
    let pending = try #require(fixture.index().pending)
    #expect(pending.membership.first { $0.resource == receipt.resource }?.claimIDs == [claim.claimID])
    #expect(pending.version == claim.version)
    #expect(pending.bundleDigest == claim.bundleDigest)
    #expect(pending.renderDigest != claim.renderDigest)
    let key = try StateKey.resource(path, .receipt)
    let originalReceipt = try #require(try root.store.read(key))
    let indexKey = try InstallationIndex.key(bundleID: "activation", target: direct)
    let originalIndex = try #require(try root.store.read(indexKey))

    let removal = try previewLoadoutRemoval(bundleID: "activation", location: fixture.location, store: root.store)
    try #require(applyLoadout(removal).lifecycle.status == .applied)
    let observation = try fixture.observation()
    #expect(observation.retainedAssets.isEmpty)
    let token = try #require(observation.token)
    let confirmation = try applyLoadoutConfirmation(fixture.confirmation(token))
    #expect(confirmation.activation.phase == .confirmed)
    #expect(try root.store.read(key) == originalReceipt)
    #expect(try root.store.read(indexKey) == originalIndex)
    #expect(try Data(contentsOf: asset.appending(path: "common.txt")) == Data("common runtime\n".utf8))
    #expect(try inspectInstallation(bundleID: "activation", target: direct).isCurrent)
    let directRemoval = try previewRemoval(bundleID: "activation", target: direct)
    try #require(applyPreview(directRemoval).status == .applied)
    #expect(!FileManager.default.fileExists(atPath: asset.path))
}

@Test
func loadoutActivationRemovalRejectsStrandingPreservedClaims() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    let target = try fixture.location.installation(store: root.store)
    let scope = try LoadoutRetention.scopePrefix(target.contextDigest)
    let path = try root.child("home/setup/mcp.toml")
    let required = try directMCP("required", id: scope + "required", path: path)
    let dependent = try directMCP("dependent", id: scope + "dependent", path: path)
    let rendered = try RenderedBundle(
        artifacts: required.artifacts + dependent.artifacts,
        dependencies: [Dependency(dependent: scope + "dependent", required: scope + "required")],
    )
    let direct = try root.target()
    try #require(sync(bundle: fixture.bundle("A"), rendered: rendered, target: direct).status == .applied)
    let receipt = try #require(try storedReceipt(path, store: root.store))
    let owned = try #require(receipt.claims.first { $0.artifactID == scope + "required" })
    let held = try ClaimRequirement(destination: path, claimID: owned.claimID)
    #expect(receipt.claims.first { $0.artifactID == scope + "dependent" }?.requirements == [held])
    let current = try Generation(version: owned.version, bundleDigest: owned.bundleDigest,
                                 renderDigest: owned.renderDigest, membership: [
                                     GenerationMember(resource: receipt.resource, claimIDs: [owned.claimID]),
                                 ])
    let index = try Index(bundleID: "activation", contextDigest: target.contextDigest, current: current)
    let envelope = try LoadoutIndex(index: index, activationID: randomTransactionID(), phase: .pending, retained: [])
    try StateRecords.write(root.store, key: InstallationIndex.key(bundleID: "activation", target: target),
                           value: IndexRecord.loadout(envelope), expected: nil)
    let records = try storeContents(root.store)
    let url = root.url.appending(path: "home/setup/mcp.toml")
    let before = try Data(contentsOf: url)

    let preview = try previewLoadoutRemoval(bundleID: "activation", location: fixture.location, store: root.store)
    let expected = TargetError(code: .conflict, message: "cannot retire an asset with an active reference", path: path)
    #expect(preview.lifecycle.error == expected)
    #expect(applyLoadout(preview).lifecycle.error == expected)
    #expect(try storeContents(root.store) == records)
    #expect(try Data(contentsOf: url) == before)
}

@Test(arguments: [LoadoutActivationPhase.pending, .cleanupPending])
func loadoutActivationContentionReportsTheLockedPhase(_ phase: LoadoutActivationPhase) throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    _ = try fixture.publish("A")
    let token = try fixture.publish("B")
    if phase == .cleanupPending {
        let initial = try fixture.confirmation(token)
        let (seam, fired) = crashSeam(at: "index-admitted")
        #expect(throws: NativeSimulatedCrash("index-admitted")) {
            try LoadoutActivation.apply(initial, timeout: .zero, seam: seam)
        }
        try #require(fired())
    }
    let observed = try fixture.observation()
    #expect(observed.phase == phase)
    let plan = try fixture.confirmation(token)
    try #require(plan.applicable)
    let other = try DirectoryStore(ResourcePath(root.stateURL.path))
    let records = try storeContents(root.store)
    let asset = try ResourcePath(fixture.asset("A").path)

    do {
        let lock = try other.lock(StateKey.resourceLock(asset), timeout: .zero)
        defer { lock.release() }
        let busy = applyLoadoutConfirmation(plan)
        #expect(busy.lifecycle.status == .failed)
        #expect(busy.lifecycle.error?.code == .busy)
        #expect(busy.activation.error == busy.lifecycle.error)
        #expect(busy.activation.phase == phase)
        #expect(busy.activation.token == nil)
        #expect(busy.activation.retainedAssets == observed.retainedAssets)
    }
    do {
        let lock = try other.lock(StateKey.index(bundleID: token.bundleID, contextDigest: token.contextDigest),
                                  timeout: .zero)
        defer { lock.release() }
        let busy = applyLoadoutConfirmation(plan)
        #expect(busy.lifecycle.status == .failed)
        #expect(busy.lifecycle.error?.code == .busy)
        #expect(busy.activation.error == busy.lifecycle.error)
        #expect(busy.activation.phase == .untracked)
        #expect(busy.activation.token == nil)
        #expect(busy.activation.retainedAssets.isEmpty)
    }
    #expect(try storeContents(root.store) == records)
    #expect(applyLoadoutConfirmation(plan).activation.phase == .confirmed)
}

private struct RoutedActivationFixture {
    let root: NativeTestRoot
    let location: LoadoutLocation
    let target: InstallationTarget
    let source: ResourcePath
    let runtime: ResourcePath
    let prefix: String

    init(_ root: NativeTestRoot) throws {
        self.root = root
        let sourceRoot = try root.child("source")
        location = try LoadoutLocation(root: sourceRoot, profile: "default", sourceName: "local",
                                       sourcePath: sourceRoot)
        target = try location.installation(store: root.store)
        source = try root.child("source/route.txt")
        runtime = try root.child("source/.flyrail-assets/runtime")
        prefix = try LoadoutRetention.scopePrefix(target.contextDigest)
    }

    func plan(_ version: String, route: Content, mode: DependencyMode?) throws -> LoadoutPreview {
        let bundle = try transactionBundle(version)
        let sourceID = prefix + "routing"
        let runtimeID = prefix + "runtime"
        let rendered = try RenderedBundle(
            artifacts: [
                RenderedArtifact(id: sourceID, family: .instructions, destination: source, content: route),
                RenderedArtifact(id: runtimeID, family: .instructions, destination: runtime,
                                 content: .file(FileContent(data: Data("runtime".utf8), mode: .readable))),
            ],
            dependencies: mode.map { try [Dependency(dependent: runtimeID, required: sourceID, mode: $0)] } ?? [],
        )
        let lifecycle = try lifecyclePreview(bundleID: bundle.identity.id, bundle: bundle, rendered: rendered,
                                             target: target, acquisition: .conflict, replaceModified: false,
                                             loadout: true)
        return LoadoutPreview(location: location, lifecycle: lifecycle, impact: [], diagnostic: nil)
    }

    func activation() throws -> LoadoutActivationObservation {
        try inspectLoadoutActivation(bundleID: "team", location: location, store: root.store)
    }
}

@Test
func loadoutActivationLetsUnheldRuntimesUpdateStableRoutesAndProtectsTheirOldEdges() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try RoutedActivationFixture(root)
    let before = Content.file(FileContent(data: Data("A".utf8), mode: .readable))
    let after = Content.file(FileContent(data: Data("B".utf8), mode: .readable))
    try #require(applyLoadout(fixture.plan("1", route: before, mode: .stableReference)).lifecycle.status == .applied)
    #expect(try applyLoadout(fixture.plan("2", route: after, mode: .stableReference)).lifecycle.status == .applied)
    let token = try #require(fixture.activation().token)
    let discardedEdge = try fixture.plan("3", route: after, mode: nil)
    #expect(discardedEdge.lifecycle.error == TargetError(
        code: .unsupported,
        message: LoadoutRetention.mutableRequirement,
        path: fixture.source,
    ))
    #expect(applyLoadout(discardedEdge).lifecycle.status == .failed)
    #expect(try fixture.activation().token == token)
    #expect(try Data(contentsOf: root.url.appending(path: "source/route.txt")) == Data("B".utf8))
}

@Test
func loadoutActivationProtectsRevisionBoundSelections() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try RoutedActivationFixture(root)
    let before = try Content.section(SectionContent(marker: "routing", text: "A"))
    let after = try Content.section(SectionContent(marker: "routing", text: "B"))
    try #require(applyLoadout(fixture.plan("1", route: before, mode: .revision)).lifecycle.status == .applied)
    let update = try fixture.plan("2", route: after, mode: .revision)
    #expect(update.lifecycle.error == TargetError(code: .unsupported, message: LoadoutRetention.mutableRequirement,
                                                  path: fixture.source))
    let source = try inspectLoadout(bundleID: "team", location: fixture.location, store: root.store)
    #expect(source.version == "1")
    #expect(source.isCurrent)
}

private final class UnexpectedActivationIO: StateStore {
    func read(_ key: String) throws -> Data? {
        try reject(key)
    }

    func write(_ key: String, value _: Data, expected _: Data?) throws -> Bool {
        try reject(key)
    }

    func delete(_ key: String, expected _: Data) throws -> Bool {
        try reject(key)
    }

    func keys(prefix: String) throws -> [String] {
        try reject(prefix)
    }

    func lock(_ name: String, timeout _: Duration) throws -> StoreLock {
        try reject(name)
    }

    private func reject<T>(_ key: String) throws -> T {
        Issue.record("unexpected activation store access: \(key)")
        throw FlyrailValueError("unexpected activation store access")
    }
}

@Test
func loadoutActivationRejectsWrongScopeAndFailedSourcePreviewBeforeStoreAccess() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    let token = try fixture.publish("A")
    let otherScope = try LoadoutActivationToken(bundleID: token.bundleID,
                                                contextDigest: String(repeating: "0", count: 64),
                                                activationID: token.activationID)
    let store = UnexpectedActivationIO()
    let wrong = try previewLoadoutConfirmation(token: otherScope, location: fixture.location, store: store)
    let expected = TargetError(
        code: .conflict,
        message: "Loadout activation token belongs to another installation scope",
    )
    #expect(wrong.lifecycle.error == expected)
    let rejected = applyLoadoutConfirmation(wrong)
    #expect(rejected.lifecycle.error == expected)
    #expect(rejected.activation.error == expected)
    let command = try Command(argv: [.text("server")], cwd: .text("assets"))
    let bundle = try FlyrailBundle(
        identity: BundleIdentity(id: "activation", version: "1"),
        artifacts: [.mcp(MCPArtifact(id: "server", name: "example", transport: .stdio(command)))],
        assets: [], dependencies: [],
    )
    let unsupported = try previewLoadout(bundle: bundle, destination: fixture.destination, store: store,
                                         options: LoadoutOptions(platform: .macOS))
    #expect(unsupported.diagnostic?.code == "mcp-cwd")
    #expect(applyPreview(unsupported.lifecycle).error?
        .message == "Use the Loadout lifecycle to mutate this installation")
}

@Test
func loadoutActivationReportsMalformedOwnedSourceAsModified() throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let fixture = try ActivationFixture(root)
    let token = try fixture.publish("A")
    let url = root.url.appending(path: "home/setup/mcp.toml")
    try Data("broken = [".utf8).write(to: url)
    let observation = try fixture.observation()
    let expected = try TargetError(code: .modified, message: "Loadout activation requires intact owned content",
                                   path: ResourcePath(url.path))
    #expect(observation.error == expected)
    #expect(observation.phase == .pending)
    #expect(observation.token == nil)
    #expect(try fixture.confirmation(token).lifecycle.error == expected)
}
