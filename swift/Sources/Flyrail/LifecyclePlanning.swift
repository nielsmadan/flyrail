import Foundation

package enum LifecyclePlanning {
    package static func overlaps(_ left: ResourcePath, _ right: ResourcePath) throws -> Bool {
        let first = try NativeFilesystem.components(left).map { portablePathKey(String(decoding: $0, as: UTF8.self)) }
        let second = try NativeFilesystem.components(right).map { portablePathKey(String(decoding: $0, as: UTF8.self)) }
        return zip(first, second).allSatisfy(==)
    }

    package static func overlapsManagement(_ path: ResourcePath, destination: ResourcePath) throws -> Bool {
        let parent = try NativeFilesystem.components(destination).dropLast().map(portableKey)
        let names = try NativeFilesystem.components(path)
        let selected = names.map(portableKey)
        if selected.count <= parent.count {
            return parent.starts(with: selected)
        }
        return selected.starts(with: parent) &&
            NativeTransactionDirectory.isTransactionName(String(decoding: names[parent.count], as: UTF8.self))
    }

    private static func portableKey(_ name: [UInt8]) -> String {
        portablePathKey(String(decoding: name, as: UTF8.self))
    }

    package static func requireStoreOutsideSources(bundle: FlyrailBundle?, target: InstallationTarget) throws {
        let stores = try NativeTransactionDirectory.storePaths(target.store)
        for source in bundle?.sourceRoots ?? [] where try stores.contains(where: { try overlaps(source, $0) }) {
            throw FlyrailValueError("state store overlaps bundle source")
        }
    }

    package static func references(_ rendered: RenderedBundle, index: IndexRecord?, target: InstallationTarget,
                                   bundle: FlyrailBundle?,
                                   group: NativeTransactionPlanning.Group) throws -> [ResourceRef]
    {
        try requireStoreOutsideSources(bundle: bundle, target: target)
        let stores = try NativeTransactionDirectory.storePaths(target.store)
        let sources = bundle?.sourceRoots ?? []
        let resources = destinationOrder(Array(Set(Array(group.artifacts.keys) + (index?.resources ?? []))))
        guard Set(resources.map(\.destination)).count == resources.count else {
            throw FlyrailValueError("resource kinds disagree at the same destination")
        }
        for resource in resources {
            if try stores.contains(where: {
                try overlaps(resource.destination, $0) || overlapsManagement($0, destination: resource.destination)
            }) {
                throw FlyrailValueError("state store overlaps a resource or authority")
            }
            for source in sources {
                if try overlapsManagement(source, destination: resource.destination) {
                    throw FlyrailValueError("resource authority overlaps bundle source")
                }
                for artifact in rendered.artifacts where group.byID[artifact.id] == resource {
                    let output = try artifact.subtree.map { try appendPath(resource.destination, $0) }
                        ?? resource.destination
                    if try overlaps(source, output) {
                        throw FlyrailValueError("resource output overlaps bundle source")
                    }
                }
            }
        }
        return resources
    }

    // swiftlint:disable:next function_parameter_count
    package static func build(bundleID: String, bundle: FlyrailBundle?, rendered: RenderedBundle,
                              target: InstallationTarget, acquisition: Acquisition,
                              replaceModified: Bool, loadout: Bool = false,
                              loadoutReads: [LoadoutRead] = []) throws -> LifecyclePreview
    {
        let index = try InstallationIndex.readRecord(bundleID: bundleID, target: target)
        guard loadout || index?.activation == nil else { throw LoadoutRetention.directMutation(target.store) }
        let group = try NativeTransactionPlanning.group(rendered)
        let refs = try references(rendered, index: index, target: target, bundle: bundle, group: group)
        let provenance = try LoadoutRetention.scopes(bundleID: bundleID, target: target, resources: refs)
        let evidence = try sourceRetirementEvidence(index?.activation, target: target, refs: refs, group: group)
        let states = try snapshots(refs, excluding: evidence.completed, store: target.store, bundleID: bundleID,
                                   desired: group.selectors)
        let receipts = refs.compactMap { states[$0]?.receipt }
        let scopedReceipts = loadout ? receipts.filter { group.artifacts[$0.resource] != nil } : receipts
        try LoadoutRetention.protectScopes(provenance, receipts: scopedReceipts, store: target.store)
        if loadout, let conflict = scopedReceipts.first(where: { receipt in
            receipt.claims.contains { claim in
                claim.bundleID == bundleID &&
                    !LoadoutRetention.matchesSource(claim, resource: receipt.resource, record: index)
            }
        }) {
            throw nativeFailure(.conflict, LoadoutRetention.scopeOwnership, conflict.resource.destination)
        }
        let needsRecovery = loadout && states.values.contains { !$0.recoveryPaths.isEmpty }
        let held = try previousRetention(
            index?.activation,
            evidence: evidence,
            target: target,
            recovering: needsRecovery,
        )
        let sourceClaims = try loadout && !needsRecovery
            ? LoadoutRetention.source(target: target, record: index, observed: (states, held),
                                      group: group, replaceModified: replaceModified)
            : LoadoutSourceClaims()
        let retirements = Dictionary(uniqueKeysWithValues: sourceClaims.retirements
            .map { ($0.resource, Set($0.claimIDs)) })
        var plans = try refs.compactMap { resource -> ResourcePlan? in
            guard let state = states[resource] else { return nil }
            let plan = try NativeResourcePlanner.plan(
                resource, state: state, store: target.store, bundleID: bundleID, bundle: bundle,
                rendered: rendered,
                artifacts: (group.artifacts[resource] ?? []).sorted { utf8Less($0.id, $1.id) },
                acquisition: acquisition, replaceModified: replaceModified,
                requirements: group.requirements, stableRequirements: group.stableRequirements,
                retireClaimIDs: loadout ? retirements[resource] ?? [] : nil,
            )
            if state.receipt == nil, InstallationIndex.expectsReceipt(index, resource: resource) {
                return try copy(plan, error: missingReceipt(resource))
            }
            return plan
        }
        try LoadoutRetention.protectRequirements(sourceClaims, plans: plans)
        let error: TargetError? = needsRecovery ? LoadoutRetention.recovery :
            (rendered.supported ? nil : unsupportedRequirements)
        if error == nil, plans.allSatisfy({ $0.error == nil }) {
            plans = try NativeTransactionPlanning.order(plans, rendered: rendered, byID: group.byID)
        }
        return try LifecyclePreview(
            bundleID: bundleID, bundle: bundle, rendered: rendered, target: target, acquisition: acquisition,
            replaceModified: replaceModified, index: nil,
            generation: NativeTransactionPlanning.generation(bundle, rendered: rendered, group: group),
            resources: plans, error: error, artifactsByResource: group.artifacts,
            loadoutReads: loadoutReads, indexRecord: index,
            loadoutPolicy: loadout ? .source(sourceClaims.retained) : nil,
            scopeIndexes: provenance, completedRetirements: evidence.completed,
        )
    }

    package static func snapshots(
        _ resources: [ResourceRef], excluding receipts: [Receipt], store: any StateStore, bundleID: String,
        desired: [ResourceRef: [String]] = [:],
    ) throws -> [ResourceRef: ResourceState] {
        let excluded = Set(receipts.map(\.resource))
        return try Dictionary(uniqueKeysWithValues: resources.filter { !excluded.contains($0) }.map {
            try ($0, ResourceAdmission.observe($0, store: store, bundleID: bundleID, desired: desired[$0] ?? []))
        })
    }

    private static func sourceRetirementEvidence(
        _ record: LoadoutIndex?, target: InstallationTarget, refs: [ResourceRef],
        group: NativeTransactionPlanning.Group,
    ) throws -> LoadoutRetirementEvidence {
        guard let record, record.phase == .cleanupPending else {
            return LoadoutRetirementEvidence(retained: [], completed: [])
        }
        guard try !LoadoutRetention.hasRecovery(refs, store: target.store) else { throw LoadoutRetention.recovery }
        return try LoadoutRetention.retained(record, target: target, acquiring: Set(group.artifacts.keys))
    }

    private static func previousRetention(
        _ record: LoadoutIndex?, evidence: LoadoutRetirementEvidence, target: InstallationTarget, recovering: Bool,
    ) throws -> [GenerationMember] {
        guard let record, record.phase != .cleanupPending, !recovering else { return evidence.retained }
        return try LoadoutRetention.retained(record, target: target).retained
    }

    package static var unsupportedRequirements: TargetError {
        TargetError(code: .unsupported, message: "rendered target has unsupported requirements")
    }

    package static func missingReceipt(_ resource: ResourceRef) -> TargetError {
        nativeFailure(.invalidState, "recorded ownership receipt is missing; restore metadata before retrying",
                      resource.destination)
    }

    package static func copy(_ plan: ResourcePlan, ancestors: [Ancestor]? = nil,
                             error: TargetError? = nil) throws -> ResourcePlan
    {
        try ResourcePlan(resource: plan.resource, before: plan.before, after: plan.after, previous: plan.previous,
                         receipt: plan.receipt, ancestors: ancestors ?? plan.ancestors,
                         transactionDirectory: plan.transactionDirectory, recoveryPaths: plan.recoveryPaths,
                         requireExisting: plan.requireExisting, error: error ?? plan.error,
                         selectors: plan.selectors)
    }

    package static func fresh(_ preview: LifecyclePreview, created: [Ancestor]) throws -> LifecyclePreview {
        try preview.loadoutReads.forEach { try $0.require() }
        let store = preview.target.store
        try requireRecordPreconditions(preview)
        let plans = try preview.resources.map { plan in
            let destination = plan.resource.destination
            try NativeObservation.requireResource(plan.resource, selectors: plan.selectors, revision: plan.before)
            let stored = try StateRecords.raw(store, key: StateKey.resource(destination, .receipt))
            guard try stored == plan.previous.map({ try StateCodec.encode($0) }) else {
                throw nativeFailure(.concurrentChange, "preview receipt changed", destination)
            }
            let recorded = try [ResourceRecord.preparation, .journal].map {
                try StateRecords.raw(store, key: StateKey.resource(destination, $0)) != nil
            }.contains(true)
            if recorded == plan.recoveryPaths.isEmpty {
                throw nativeFailure(.concurrentChange, "preview recovery changed", destination)
            }
            let staging = try TransactionLayout.stagingDirectory(plan.transactionDirectory)
            let current = try ResourceTransaction.planAncestors(plan)
            let approved = try plan.ancestors + created.filter { item in
                try (within(destination, item.path) || within(staging, item.path)) && !plan.ancestors.contains(item)
            }
            guard current.allSatisfy(approved.contains), approved.allSatisfy(current.contains) else {
                throw nativeFailure(.concurrentChange, "preview ancestor changed", staging)
            }
            return try copy(plan, ancestors: current)
        }
        return try LifecyclePreview(
            bundleID: preview.bundleID, bundle: preview.bundle, rendered: preview.rendered, target: preview.target,
            acquisition: preview.acquisition, replaceModified: preview.replaceModified, index: preview.index,
            generation: preview.generation,
            resources: plans, error: preview.error, artifactsByResource: preview.artifactsByResource,
            loadoutReads: preview.loadoutReads, indexRecord: preview.indexRecord, loadoutPolicy: preview.loadoutPolicy,
            scopeIndexes: preview.scopeIndexes, completedRetirements: preview.completedRetirements,
        )
    }

    package static func requireRecordPreconditions(_ preview: LifecyclePreview) throws {
        let store = preview.target.store
        try StateRecords.requireIndex(
            store, key: InstallationIndex.key(bundleID: preview.bundleID, target: preview.target),
            expected: preview.indexRecord,
        )
        let scopes = try LoadoutRetention.scopes(bundleID: preview.bundleID, target: preview.target,
                                                 resources: preview.lockResources)
        guard scopes == preview.scopeIndexes else {
            throw StateRecords.failure(store, .concurrentChange, "preview Loadout ownership changed")
        }
        switch preview.loadoutPolicy {
        case .confirmation: break
        case .source:
            let desired = preview.resources.filter { preview.artifactsByResource[$0.resource] != nil }
            try LoadoutRetention.protectScopes(scopes, receipts: desired.compactMap(\.previous), store: store)
        case nil:
            try LoadoutRetention.protectScopes(scopes, receipts: preview.resources.compactMap(\.previous), store: store)
        }
        if preview.loadoutPolicy != nil, let record = preview.indexRecord {
            let tracked = Set(record.resources)
            for plan in preview.resources where tracked.contains(plan.resource) && plan.previous != nil {
                try LoadoutRetention.requireAuthority(plan.resource, store: store)
            }
        }
        for receipt in preview.completedRetirements {
            let ref = receipt.resource
            let stored = try StateRecords.raw(store, key: StateKey.resource(ref.destination, .receipt))
            guard try stored == StateCodec.encode(receipt),
                  try !LoadoutRetention.hasRecovery([ref], store: store)
            else {
                throw nativeFailure(.concurrentChange, "preview retirement evidence changed", ref.destination)
            }
            try LoadoutRetention.requireAuthority(ref, store: store)
        }
    }

    private static func within(_ path: ResourcePath, _ ancestor: ResourcePath) throws -> Bool {
        try NativeFilesystem.components(path).starts(with: NativeFilesystem.components(ancestor))
    }
}
