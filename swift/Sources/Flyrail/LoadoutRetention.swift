import Foundation

package struct ScopedLoadoutIndex: Sendable, Hashable {
    package let key: String
    package let record: LoadoutIndex
}

package struct LoadoutRetirementEvidence: Sendable, Hashable {
    package let retained: [GenerationMember]
    package let completed: [Receipt]
}

package struct LoadoutSourceClaims {
    package var retained: [GenerationMember] = []
    package var retirements: [GenerationMember] = []
    package var mutableRequirements: Set<ClaimRequirement> = []
}

package enum LoadoutRetention {
    package static let recovery = TargetError(
        code: .recoveryNeeded, message: "Recover the Loadout installation and observe activation again",
    )
    package static let scopeOwnership = "This bundle already owns the resource through another installation scope"
    package static let mutableRequirement = "A retained Loadout runtime depends on a mutable source claim"

    package static func directMutation(_ store: any StateStore) -> TargetError {
        StateRecords.failure(store, .conflict, "Use the Loadout lifecycle to mutate this installation")
    }

    package static func scopePrefix(_ digest: String) -> String {
        String(digest.prefix(32)) + "-"
    }

    package static func scopes(
        bundleID: String, target: InstallationTarget, resources: [ResourceRef],
    ) throws -> [ScopedLoadoutIndex] {
        guard !resources.isEmpty else { return [] }
        let destinations = Set(resources.map(\.destination))
        let own = try InstallationIndex.key(bundleID: bundleID, target: target)
        let prefix = StateKey.index(bundleID: bundleID, contextDigest: "")
        let keys = try StateRecords.keys(target.store, prefix: prefix)
        return try keys.sorted(by: utf8Less).compactMap { key in
            guard key != own, key.hasPrefix(prefix),
                  (try? hexadecimalIdentity(String(key.dropFirst(prefix.count)))) != nil,
                  let record = try InstallationIndex.readRecord(target.store, key: key)?.activation,
                  record.resources.contains(where: { destinations.contains($0.destination) })
            else { return nil }
            return ScopedLoadoutIndex(key: key, record: record)
        }
    }

    package static func protectScopes(
        _ scopes: [ScopedLoadoutIndex], receipts: [Receipt], store: any StateStore,
    ) throws {
        for scope in scopes {
            for receipt in receipts where receipt.claims.contains(where: {
                matches($0, resource: receipt.resource, index: scope.record.index, retained: scope.record.retained)
            }) {
                try requireAuthority(receipt.resource, store: store)
                throw nativeFailure(.conflict, scopeOwnership, receipt.resource.destination)
            }
        }
    }

    private static func inScope(_ claim: OwnedClaim, index: Index) -> Bool {
        claim.bundleID == index.bundleID && claim.artifactID.hasPrefix(scopePrefix(index.contextDigest))
    }

    private static func attributedTo(_ claim: OwnedClaim, generation: Generation) -> Bool {
        exactTextEqual(claim.version, generation.version) && claim.bundleDigest == generation.bundleDigest &&
            claim.renderDigest == generation.renderDigest
    }

    private static func matches(
        _ claim: OwnedClaim, resource: ResourceRef, index: Index, retained: [GenerationMember] = [],
    ) -> Bool {
        guard inScope(claim, index: index) else { return false }
        let containsClaim: (GenerationMember) -> Bool = { member in
            member.resource == resource && member.claimIDs.contains(claim.claimID)
        }
        if index.current?.membership.contains(where: containsClaim) == true ||
            index.previous?.membership.contains(where: containsClaim) == true ||
            retained.contains(where: containsClaim)
        {
            return true
        }
        guard let pending = index.pending else { return false }
        return attributedTo(claim, generation: pending) && pending.membership.contains(where: containsClaim)
    }

    package static func matchesSource(_ claim: OwnedClaim, resource: ResourceRef, record: IndexRecord?) -> Bool {
        guard let record else { return false }
        return matches(claim, resource: resource, index: record.index, retained: record.activation?.retained ?? [])
    }

    package static func sourcePrevious(_ index: Index?, receipts: [Receipt]) throws -> Generation? {
        guard let index, let descriptor = index.current ?? index.previous ?? index.pending else { return nil }
        var membership = Dictionary(uniqueKeysWithValues: (index.current?.membership ?? []).map {
            ($0.resource, Set($0.claimIDs))
        })
        var added = false
        for receipt in receipts {
            let resource = receipt.resource
            let existing = membership[resource] ?? []
            let published = receipt.claims.filter { claim in
                !existing.contains(claim.claimID) && matches(claim, resource: resource, index: index)
            }.map(\.claimID)
            guard !published.isEmpty else { continue }
            membership[resource] = existing.union(published)
            added = true
        }
        guard added else { return index.current }
        let members = try destinationOrder(Array(membership.keys)).map { resource in
            try GenerationMember(resource: resource, claimIDs: (membership[resource] ?? []).sorted(by: utf8Less))
        }
        return try Generation(version: descriptor.version, bundleDigest: descriptor.bundleDigest,
                              renderDigest: descriptor.renderDigest, membership: members)
    }

    private static func runtimeRoot(_ target: InstallationTarget) throws -> ResourcePath? {
        let context = Dictionary(uniqueKeysWithValues: target.context)
        guard context["destination"] == "loadout", let path = context["source-path"] else { return nil }
        return try appendPath(ResourcePath(path), ".flyrail-assets")
    }

    private static func isRuntime(_ root: ResourcePath?, path: ResourcePath, kind: Ownership) -> Bool {
        guard let root, kind == .file || kind == .tree else { return false }
        return path.platformBytes.starts(with: root.platformBytes + [47])
    }

    private static func invalidClaim(_ path: ResourcePath) -> TargetError {
        nativeFailure(.invalidState, "Loadout activation claim disagrees with recorded ownership", path)
    }

    package static func requireAuthority(_ resource: ResourceRef, store: any StateStore) throws {
        guard try StateRecords.authority(store, resource.destination) == resource else {
            throw invalidClaim(resource.destination)
        }
    }

    package static func hasRecovery(_ resources: [ResourceRef], store: any StateStore) throws -> Bool {
        try resources.contains { resource in
            try StateRecords.raw(store, key: StateKey.resource(resource.destination, .preparation)) != nil ||
                StateRecords.raw(store, key: StateKey.resource(resource.destination, .journal)) != nil
        }
    }

    package static func retained(
        _ record: LoadoutIndex, target: InstallationTarget, acquiring: Set<ResourceRef> = [],
    ) throws -> LoadoutRetirementEvidence {
        let root = try runtimeRoot(target)
        let active = try keys(record.index.current?.membership ?? [])
        let source = Set(record.index.resources)
        var remaining: [GenerationMember] = []
        var completed: [Receipt] = []
        for member in record.retained {
            let resource = member.resource
            let path = resource.destination
            let kind: Ownership = resource.kind == .document ? .file : .tree
            guard resource.kind == .document || resource.kind == .tree,
                  isRuntime(root, path: path, kind: kind),
                  try member.claimIDs == [Claim(kind: kind, selector: .whole).identity(destination: path)]
            else { throw invalidClaim(path) }
            guard let receipt = try ResourceAdmission.storedReceipt(resource, store: target.store) else {
                throw LifecyclePlanning.missingReceipt(resource)
            }
            try requireAuthority(resource, store: target.store)
            let pair = try ClaimRequirement(destination: path, claimID: member.claimIDs[0])
            let claim = receipt.claims.first { $0.claimID == pair.claimID }
            if claim == nil, record.phase == .cleanupPending, !active.contains(pair) {
                if !source.contains(resource), !acquiring.contains(resource) {
                    completed.append(receipt)
                }
                continue
            }
            guard let claim, inScope(claim, index: record.index), claim.claim.kind == kind else {
                throw invalidClaim(path)
            }
            remaining.append(member)
        }
        return LoadoutRetirementEvidence(retained: remaining, completed: completed)
    }

    private static func keys(_ membership: [GenerationMember]) throws -> Set<ClaimRequirement> {
        try Set(membership.flatMap { member in
            try member.claimIDs.map { try ClaimRequirement(destination: member.resource.destination, claimID: $0) }
        })
    }

    private static func payloadClaims(_ snapshots: [ResourceRef: ResourceState]) throws
        -> [ClaimRequirement: OwnedClaim]
    {
        try Dictionary(uniqueKeysWithValues: snapshots.flatMap { resource, state in
            try (state.receipt?.claims ?? []).map {
                try (ClaimRequirement(destination: resource.destination, claimID: $0.claimID), $0)
            }
        })
    }

    private static func closure(
        _ roots: Set<ClaimRequirement>, claims: [ClaimRequirement: OwnedClaim], revisionOnly: Bool = false,
    ) throws -> Set<ClaimRequirement> {
        var visited = roots
        var pending = ordered(roots).reversed().map(\.self)
        while let key = pending.popLast() {
            guard let claim = claims[key] else { throw invalidClaim(key.destination) }
            let edges = revisionOnly ? Set(claim.requirements).subtracting(claim.stableRequirements) :
                Set(claim.requirements)
            let added = edges.subtracting(visited)
            visited.formUnion(added)
            pending += ordered(added).reversed()
        }
        return visited
    }

    private static func ordered(_ keys: Set<ClaimRequirement>) -> [ClaimRequirement] {
        keys.sorted {
            $0.destination == $1.destination ? utf8Less($0.claimID, $1.claimID) :
                $0.destination.platformBytes.lexicographicallyPrecedes($1.destination.platformBytes)
        }
    }

    private static func intact(
        _ snapshots: [ResourceRef: ResourceState], expected: Set<ClaimRequirement>,
    ) throws {
        let ids = Dictionary(grouping: expected, by: \.destination).mapValues { Set($0.map(\.claimID)) }
        for ref in destinationOrder(Array(snapshots.keys)) {
            guard let state = snapshots[ref], let receipt = state.receipt, let wanted = ids[ref.destination] else {
                continue
            }
            let unchanged: Bool
            do {
                unchanged = try NativeResourcePlanner.claimObservations(receipt, revision: state.revision)
                    .filter { wanted.contains($0.claimID) }.allSatisfy { $0.status == .current }
            } catch is FlyrailValueError {
                unchanged = false
            }
            guard unchanged else {
                throw nativeFailure(.modified, "Loadout activation requires intact owned content", ref.destination)
            }
        }
    }

    package static func retireable(
        _ index: Index, target: InstallationTarget, snapshots: [ResourceRef: ResourceState],
        retained: [GenerationMember], sourceMutation: Bool = false,
    ) throws -> Set<ClaimRequirement> {
        let active = try keys(index.current?.membership ?? [])
        let held = try keys(retained)
        let relevant = active.union(held)
        let byKey = try payloadClaims(snapshots)
        if let current = index.current {
            for member in current.membership {
                let resource = member.resource
                guard let receipt = snapshots[resource]?.receipt else {
                    throw LifecyclePlanning.missingReceipt(resource)
                }
                try requireAuthority(resource, store: target.store)
                for key in try keys([member]) {
                    guard let claim = byKey[key], inScope(claim, index: index), attributedTo(claim, generation: current)
                    else { throw invalidClaim(resource.destination) }
                }
                if !sourceMutation, try receipt.claims.contains(where: {
                    try $0.bundleID == index.bundleID &&
                        !relevant.contains(ClaimRequirement(destination: resource.destination, claimID: $0.claimID))
                }) {
                    throw invalidClaim(resource.destination)
                }
            }
        }
        if !sourceMutation {
            try intact(snapshots, expected: relevant)
        }
        let live = try closure(active, claims: byKey)
        if let unexpected = ordered(live.subtracting(active)).first {
            throw invalidClaim(unexpected.destination)
        }
        let dependencies = try closure(held, claims: byKey)
        if let unexpected = ordered(dependencies.subtracting(relevant)).first {
            throw invalidClaim(unexpected.destination)
        }
        return held.subtracting(live)
    }

    package static func source(
        target: InstallationTarget, record: IndexRecord?,
        observed: (snapshots: [ResourceRef: ResourceState], previouslyHeld: [GenerationMember]),
        group: NativeTransactionPlanning.Group, replaceModified: Bool,
    ) throws -> LoadoutSourceClaims {
        guard let record else { return LoadoutSourceClaims() }
        let (snapshots, previouslyHeld) = observed
        let index = record.index
        if record.activation != nil, !InstallationIndex.isPending(index) {
            _ = try retireable(
                index,
                target: target,
                snapshots: snapshots,
                retained: previouslyHeld,
                sourceMutation: true,
            )
        }
        let root = try runtimeRoot(target)
        let observedRefs = Dictionary(uniqueKeysWithValues: snapshots.keys.map { ($0.destination, $0) })
        let observedClaims = try payloadClaims(snapshots)
        let recorded = observedClaims.filter { key, claim in
            observedRefs[key.destination].map { matchesSource(claim, resource: $0, record: record) } == true
        }
        let recordedDestinations = Set(recorded.keys.map(\.destination))
        for ref in destinationOrder(Array(snapshots.keys)) where recordedDestinations.contains(ref.destination) {
            try requireAuthority(ref, store: target.store)
        }
        let desired = try Dictionary(uniqueKeysWithValues: group.artifacts.flatMap { ref, artifacts in
            try artifacts.map {
                try (ClaimRequirement(destination: ref.destination,
                                      claimID: NativeResourcePlanner.claim($0).identity(destination: ref.destination)),
                     $0)
            }
        })
        let retirementCandidates = Set(recorded.keys).subtracting(desired.keys)
        let preservedRequirements = observedClaims
            .filter { recorded[$0.key] == nil }.values.flatMap(\.requirements)
        if let blocked = ordered(retirementCandidates.intersection(preservedRequirements)).first {
            throw nativeFailure(.conflict, "cannot retire an asset with an active reference", blocked.destination)
        }
        let runtime = Set(recorded.filter { key, claim in
            isRuntime(root, path: key.destination, kind: claim.claim.kind)
        }.keys)
        var superseded: [ClaimRequirement: Set<ClaimRequirement>] = [:]
        for key in runtime.intersection(desired.keys) {
            guard let old = recorded[key], let artifact = desired[key] else { continue }
            let modes = Set(old.stableRequirements).symmetricDifference(group.stableRequirements[artifact.id] ?? [])
            superseded[key] = Set(old.requirements).subtracting(group.requirements[artifact.id] ?? [])
                .union(modes.intersection(old.requirements))
        }
        let roots = try keys(previouslyHeld).union(runtime.subtracting(desired.keys))
            .union(superseded.filter { !$0.value.isEmpty }.keys)
        let heldClosure = try closure(roots, claims: recorded)
        let held = heldClosure.intersection(runtime)
        let mutable = try heldClosure.union(closure(runtime.subtracting(held), claims: recorded, revisionOnly: true))
            .subtracting(runtime)
        for key in ordered(held.intersection(desired.keys)) {
            guard let old = recorded[key], let installed = old.installed, let artifact = desired[key],
                  let replacement = try? NativeResourcePlanner.desired(artifact.content),
                  NativeResourcePlanner.intact(replacement, installed)
            else { throw immutableRuntime(key.destination) }
            if replaceModified, let ref = observedRefs[key.destination], let snapshot = snapshots[ref],
               try !NativeResourcePlanner.intact(NativeResourcePlanner.selected(snapshot.revision, claim: old.claim),
                                                 installed)
            {
                throw immutableRuntime(key.destination)
            }
            if let changed = ordered((superseded[key] ?? []).intersection(mutable)).first {
                throw nativeFailure(.unsupported, mutableRequirement, changed.destination)
            }
        }
        try intact(snapshots, expected: held)
        if let removed = ordered(mutable.subtracting(desired.keys)).first {
            throw nativeFailure(.unsupported, mutableRequirement, removed.destination)
        }
        let resources = destinationOrder(Array(snapshots.keys))
        return try LoadoutSourceClaims(
            retained: membership(held, resources: resources),
            retirements: membership(retirementCandidates.subtracting(held), resources: resources),
            mutableRequirements: mutable,
        )
    }

    private static func membership(_ claims: Set<ClaimRequirement>,
                                   resources: [ResourceRef]) throws -> [GenerationMember]
    {
        let ids = Dictionary(grouping: claims, by: \.destination)
        return try resources.compactMap { ref in
            try ids[ref.destination].map {
                try GenerationMember(resource: ref, claimIDs: $0.map(\.claimID).sorted(by: utf8Less))
            }
        }
    }

    private static func immutableRuntime(_ path: ResourcePath) -> TargetError {
        nativeFailure(.conflict, "Loadout retained runtime assets are immutable", path)
    }

    package static func protectRequirements(_ retention: LoadoutSourceClaims, plans: [ResourcePlan]) throws {
        let requirements = Dictionary(grouping: retention.mutableRequirements, by: \.destination)
        for plan in plans {
            guard let previous = plan.previous, let required = requirements[plan.resource.destination] else {
                continue
            }
            let ids = Set(required.map(\.claimID))
            let before = previous.claims.filter { ids.contains($0.claimID) }
            let after = Dictionary(uniqueKeysWithValues: plan.receipt.claims.map { ($0.claimID, $0) })
            let intact = try NativeResourcePlanner.claimObservations(previous, revision: plan.before)
                .filter { ids.contains($0.claimID) }.allSatisfy { $0.status == .current }
            guard intact, before.allSatisfy({ sameRequiredPayload($0, after[$0.claimID]) }) else {
                throw nativeFailure(.unsupported, mutableRequirement, plan.resource.destination)
            }
        }
    }

    private static func sameRequiredPayload(_ claim: OwnedClaim, _ planned: OwnedClaim?) -> Bool {
        guard let planned else { return false }
        return claim.installed == planned.installed && claim.selection?.installed == planned.selection?.installed &&
            claim.requirements == planned.requirements && claim.stableRequirements == planned.stableRequirements &&
            claim.schemaRequirements == planned.schemaRequirements
    }
}
