import Foundation

package enum LifecycleExecution {
    package static func requireApplicable(_ preview: LifecyclePreview) throws {
        if let error = preview.error ?? preview.resources.compactMap(\.error).first {
            throw error
        }
        guard preview.resources.allSatisfy(\.recoveryPaths.isEmpty) else {
            throw TargetError(code: .recoveryNeeded, message: "preview requires recovery and re-observation")
        }
    }

    package static func locks(bundleID: String, target: InstallationTarget, expected: IndexRecord?,
                              resources: [ResourceRef], timeout: Duration,
                              metadataOnly: Set<ResourceRef> = [],
                              selectors: [ResourceRef: [String]] = [:],
                              onIndexMatch: (IndexRecord?) -> Void = { _ in },
                              validateResources: () throws -> Void = {}) throws -> NativeTransactionLocks
    {
        try NativeTransactionLocks(target: target, bundleID: bundleID, resources: resources, timeout: timeout,
                                   metadataOnly: metadataOnly, selectors: selectors,
                                   validateResources: validateResources)
        {
            try StateRecords.requireIndex(target.store, key: InstallationIndex.key(bundleID: bundleID, target: target),
                                          expected: expected,
                                          message: "index changed while acquiring locks")
            onIndexMatch(expected)
        }
    }

    package static func withPreviewLocks<T>(
        _ preview: LifecyclePreview, timeout: Duration, onIndexMatch: (IndexRecord?) -> Void = { _ in },
        _ body: (NativeTransactionLocks) throws -> T,
    ) throws -> T {
        if preview.loadoutPolicy != nil {
            try requireApplicable(preview)
        }
        _ = try LifecyclePlanning.fresh(preview, created: [])
        let locks = try locks(
            bundleID: preview.bundleID, target: preview.target, expected: preview.indexRecord,
            resources: preview.lockResources, timeout: timeout,
            metadataOnly: Set(preview.completedRetirements.map(\.resource)),
            selectors: Dictionary(uniqueKeysWithValues: preview.resources.map { ($0.resource, $0.selectors) }),
            onIndexMatch: onIndexMatch,
            validateResources: { try LifecyclePlanning.requireRecordPreconditions(preview) },
        )
        defer { locks.release() }
        return try body(locks)
    }

    package static func run(_ preview: LifecyclePreview, locks: NativeTransactionLocks,
                            seam: NativeTransactionSeam = .none) throws -> InstallationResult
    {
        try requireApplicable(preview)
        let fresh = try LifecyclePlanning.fresh(preview, created: locks.created)
        guard let transition = try transition(fresh) else {
            return try InstallationResult(status: .unchanged,
                                          observation: InstallationInspection.observe(
                                              bundleID: fresh.bundleID,
                                              target: fresh.target,
                                          ),
                                          notices: fresh.rendered.notices)
        }
        let outcome = try NativeTransactionExecution.execute(locks, preview: fresh, transition: transition, seam: seam)
        return try InstallationResult(status: outcome.status,
                                      observation: InstallationInspection.observe(
                                          bundleID: fresh.bundleID,
                                          target: fresh.target,
                                      ),
                                      resources: outcome.resources, error: outcome.error,
                                      notices: fresh.rendered.notices)
    }

    private static func transition(_ preview: LifecyclePreview) throws -> NativeIndexTransition? {
        let record = preview.indexRecord
        let index = preview.index
        let store = preview.target.store
        if case let .confirmation(token) = preview.loadoutPolicy {
            guard let existing = record?.activation, try existing.token == token else {
                throw LoadoutRetention.directMutation(store)
            }
            if existing.phase == .confirmed {
                return nil
            }
            return try NativeIndexTransition(
                pending: .loadout(LoadoutIndex(index: existing.index, activationID: existing.activationID,
                                               phase: .cleanupPending, retained: existing.retained)),
                completed: .loadout(LoadoutIndex(index: existing.index, activationID: existing.activationID,
                                                 phase: .confirmed, retained: [])),
            )
        }
        if record?.activation != nil, preview.loadoutPolicy == nil {
            throw LoadoutRetention.directMutation(store)
        }
        let migrating = index != nil && record?.activation == nil && preview.loadoutPolicy != nil
        let unchanged = preview.resources.allSatisfy { $0.before == $0.after && $0.previous == $0.receipt }
        if unchanged, (index == nil && preview.bundle == nil) ||
            (index != nil && index?.current == preview.generation && !InstallationIndex.isPending(index) && !migrating)
        {
            return nil
        }
        let priorResources = Set((index?.resources ?? []) + (preview.generation?.membership.map(\.resource) ?? []))
        let residual = preview.resources.filter {
            record?.activation == nil || priorResources.contains($0.resource) ||
                $0.before != $0.after || $0.previous != $0.receipt
        }.map(\.resource)
        let previous = if case .source = preview.loadoutPolicy {
            try LoadoutRetention.sourcePrevious(index, receipts: preview.resources.compactMap(\.previous))
        } else {
            index?.current
        }
        let pending = try Index(bundleID: preview.bundleID, contextDigest: preview.target.contextDigest,
                                current: index?.current, pending: preview.generation, previous: previous,
                                residual: residual)
        let completed = try Index(bundleID: preview.bundleID, contextDigest: preview.target.contextDigest,
                                  current: preview.generation)
        if case let .source(retained) = preview.loadoutPolicy {
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            return try NativeIndexTransition(
                pending: .loadout(LoadoutIndex(
                    index: pending,
                    activationID: nonce,
                    phase: .pending,
                    retained: retained,
                )),
                completed: .loadout(LoadoutIndex(index: completed, activationID: nonce,
                                                 phase: .pending, retained: retained)),
            )
        }
        return NativeIndexTransition(pending: .installation(pending), completed: .installation(completed))
    }

    package static func requireReceipts(_ index: IndexRecord?, resources: [ResourceRef], store: any StateStore) throws {
        for resource in resources {
            if InstallationIndex.expectsReceipt(index, resource: resource),
               try StateRecords.receipt(store, resource.destination) == nil
            {
                throw LifecyclePlanning.missingReceipt(resource)
            }
        }
    }

    package static func recover(bundleID: String, target: InstallationTarget,
                                locks: NativeTransactionLocks,
                                seam: NativeTransactionSeam = .none) throws -> InstallationResult
    {
        let record = try InstallationIndex.readRecord(bundleID: bundleID, target: target)
        let recovered = try recoverResources(record: record, target: target, locks: locks, seam: seam)
        guard recovered.error == nil, let activation = record?.activation, activation.phase == .cleanupPending else {
            if recovered.error == nil {
                try requireContainers(locks.resources)
            }
            return try recoveryResult(recovered, bundleID: bundleID, target: target)
        }
        let changed = recovered.resources.contains { $0.status == .applied }
        do {
            let evidence = try LoadoutRetention.retained(activation, target: target)
            let completed = Set(evidence.completed.map(\.resource))
            try requireContainers(locks.resources.filter { !completed.contains($0) })
            let states = try LifecyclePlanning.snapshots(locks.resources, excluding: evidence.completed,
                                                         store: target.store, bundleID: bundleID)
            let retiring = try LoadoutRetention.retireable(activation.index, target: target, snapshots: states,
                                                           retained: evidence.retained)
            let reconciled = try LoadoutIndex(index: activation.index, activationID: activation.activationID,
                                              phase: retiring.isEmpty ? .confirmed : .cleanupPending,
                                              retained: retiring.isEmpty ? [] : evidence.retained)
            if reconciled != activation {
                try StateRecords.write(target.store, key: InstallationIndex.key(bundleID: bundleID, target: target),
                                       value: IndexRecord.loadout(reconciled), expected: record)
            }
            return try InstallationResult(
                status: changed || reconciled != activation ? .applied : .unchanged,
                observation: InstallationInspection.observe(bundleID: bundleID, target: target),
                resources: recovered.resources,
            )
        } catch {
            return try InstallationResult(status: changed ? .partial : .failed,
                                          observation: InstallationInspection.observe(
                                              bundleID: bundleID,
                                              target: target,
                                          ),
                                          resources: recovered.resources,
                                          error: NativeTransactionExecution.detail(error))
        }
    }

    private static func requireContainers(_ resources: [ResourceRef]) throws {
        for resource in resources where resource.kind == .skillContainer {
            try ResourceAdmission.validateKind(resource)
        }
    }

    private static func recoverResources(
        record: IndexRecord?, target: InstallationTarget, locks: NativeTransactionLocks, seam: NativeTransactionSeam,
    ) throws -> (resources: [ResourceResult], error: TargetError?) {
        let store = target.store
        try requireReceipts(record, resources: locks.resources, store: store)
        if let activation = record?.activation {
            if activation.phase == .pending {
                _ = try LoadoutRetention.retained(activation, target: target)
            }
            for resource in locks.resources {
                if try ResourceAdmission.storedReceipt(resource, store: store) != nil ||
                    LoadoutRetention.hasRecovery([resource], store: store)
                {
                    try LoadoutRetention.requireAuthority(resource, store: store)
                }
            }
        }
        var results: [ResourceResult] = []
        for resource in locks.resources {
            let pending: Bool
            do {
                pending = try !ResourceTransaction.pendingRecovery(resource, store: store).isEmpty
                try ResourceTransaction.recover(resource, store: store, seam: seam)
            } catch let crash as NativeSimulatedCrash {
                throw crash
            } catch {
                let detail = NativeTransactionExecution.detail(error)
                try results.append(ResourceResult(
                    resource: resource, status: .incomplete, error: detail,
                    recoveryPaths: NativeTransactionExecution.recoveryPaths(store, resource, directory: nil),
                ))
                return (results, detail)
            }
            try results.append(ResourceResult(resource: resource, status: pending ? .applied : .unchanged))
        }
        return (results, nil)
    }

    private static func recoveryResult(
        _ recovered: (resources: [ResourceResult], error: TargetError?), bundleID: String, target: InstallationTarget,
    ) throws -> InstallationResult {
        let changed = recovered.resources.contains { $0.status == .applied }
        return try InstallationResult(status: recovered.error != nil ? .incomplete : (changed ? .applied : .unchanged),
                                      observation: InstallationInspection.observe(bundleID: bundleID, target: target),
                                      resources: recovered.resources, error: recovered.error)
    }

    // swiftlint:disable:next function_parameter_count
    package static func synchronize(bundleID: String, bundle: FlyrailBundle?, rendered: RenderedBundle,
                                    target: InstallationTarget, acquisition: Acquisition,
                                    replaceModified: Bool, lockTimeout: Duration,
                                    seam: NativeTransactionSeam = .none) throws -> InstallationResult
    {
        do {
            guard rendered.supported else {
                return InstallationInspection.failed(bundleID, target: target,
                                                     error: LifecyclePlanning.unsupportedRequirements,
                                                     notices: rendered.notices)
            }
            let index = try InstallationIndex.readRecord(bundleID: bundleID, target: target)
            guard index?.activation == nil else { throw LoadoutRetention.directMutation(target.store) }
            let group = try NativeTransactionPlanning.group(rendered)
            let references = try LifecyclePlanning.references(
                rendered,
                index: index,
                target: target,
                bundle: bundle,
                group: group,
            )
            let locks = try locks(
                bundleID: bundleID, target: target, expected: index, resources: references, timeout: lockTimeout,
                selectors: group.selectors,
                validateResources: {
                    let scopes = try LoadoutRetention.scopes(bundleID: bundleID, target: target, resources: references)
                    let receipts = try references
                        .compactMap { try ResourceAdmission.storedReceipt($0, store: target.store) }
                    try LoadoutRetention.protectScopes(scopes, receipts: receipts, store: target.store)
                },
            )
            defer { locks.release() }
            let recovered = try recoverResources(record: index, target: target, locks: locks, seam: seam)
            if recovered.error != nil {
                return try recoveryResult(recovered, bundleID: bundleID, target: target)
            }
            let preview = try LifecyclePlanning.build(
                bundleID: bundleID,
                bundle: bundle,
                rendered: rendered,
                target: target,
                acquisition: acquisition,
                replaceModified: replaceModified,
            )
            return try run(preview, locks: locks, seam: seam)
        } catch let crash as NativeSimulatedCrash {
            throw crash
        } catch {
            return InstallationInspection.failed(bundleID, target: target, error: error)
        }
    }
}
