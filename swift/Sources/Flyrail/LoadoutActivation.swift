import Foundation

public func inspectLoadoutActivation(
    bundleID: String, location: LoadoutLocation, store: any StateStore,
) throws -> LoadoutActivationObservation {
    try validateIdentifier(bundleID, label: "bundle id")
    let target = try location.installation(store: store)
    return LoadoutActivation.withObservationLocks(bundleID: bundleID, target: target, timeout: .zero) { record, refs in
        LoadoutActivation.observation(target: target, record: record, resources: refs)
    } onFailure: { record, error in
        LoadoutActivation.failure(record, error: error)
    }
}

public func previewLoadoutConfirmation(
    token: LoadoutActivationToken, location: LoadoutLocation, store: any StateStore,
) throws -> LoadoutConfirmationPreview {
    let target = try location.installation(store: store)
    let lifecycle = try LoadoutActivation.preview(token, target: target)
    return LoadoutConfirmationPreview(location: location, token: token, lifecycle: lifecycle)
}

public func applyLoadoutConfirmation(
    _ plan: LoadoutConfirmationPreview, lockTimeout: Duration = .zero,
) -> LoadoutConfirmationResult {
    do {
        return try LoadoutActivation.apply(plan, timeout: lockTimeout)
    } catch {
        return LoadoutActivation.rejected(plan, error: NativeTransactionExecution.detail(error))
    }
}

package enum LoadoutActivation {
    private static let wrongScope = TargetError(
        code: .conflict, message: "Loadout activation token belongs to another installation scope",
    )

    private static func references(_ record: IndexRecord?, target: InstallationTarget) throws -> [ResourceRef] {
        try LifecyclePlanning.references(.empty, index: record, target: target, bundle: nil,
                                         group: NativeTransactionPlanning.group(.empty))
    }

    package static func withObservationLocks<T>(
        bundleID: String, target: InstallationTarget, timeout: Duration,
        _ body: (IndexRecord?, [ResourceRef]) throws -> T, onFailure: (IndexRecord?, TargetError) -> T,
    ) -> T {
        var record: IndexRecord?
        do {
            let indexLock = try StateRecords.lock(target.store, name: InstallationIndex.key(bundleID: bundleID,
                                                                                            target: target),
                                                  timeout: timeout)
            defer { indexLock.release() }
            record = try InstallationIndex.readRecord(bundleID: bundleID, target: target)
            let refs = try references(record, target: target)
            return try withResourceLocks(refs, store: target.store, timeout: timeout) { try body(record, refs) }
        } catch {
            return onFailure(record, NativeTransactionExecution.detail(error))
        }
    }

    private static func withResourceLocks<T>(
        _ refs: [ResourceRef], store: any StateStore, timeout: Duration, _ body: () throws -> T,
    ) throws -> T {
        var locks: [StoreLock] = []
        defer { locks.reversed().forEach { $0.release() } }
        for resource in refs {
            try locks.append(StateRecords.lock(store, name: StateKey.resourceLock(resource.destination),
                                               timeout: timeout))
        }
        return try body()
    }

    private static func settledRetirement(
        _ record: IndexRecord, target: InstallationTarget, resources: [ResourceRef],
    ) throws -> LoadoutRetirementEvidence {
        guard !InstallationIndex.isPending(record.index),
              try !LoadoutRetention.hasRecovery(resources, store: target.store)
        else { throw LoadoutRetention.recovery }
        return try record.activation.map { try LoadoutRetention.retained($0, target: target) } ??
            LoadoutRetirementEvidence(retained: [], completed: [])
    }

    package static func observation(
        target: InstallationTarget, record: IndexRecord?, resources: [ResourceRef],
    ) -> LoadoutActivationObservation {
        guard let record else { return failure(nil, error: nil) }
        var retained = record.activation?.retained ?? []
        let token: LoadoutActivationToken?
        let error: TargetError?
        do {
            let evidence = try settledRetirement(record, target: target, resources: resources)
            retained = evidence.retained
            let states = try LifecyclePlanning.snapshots(resources, excluding: evidence.completed, store: target.store,
                                                         bundleID: record.index.bundleID)
            _ = try LoadoutRetention.retireable(record.index, target: target, snapshots: states, retained: retained)
            token = try record.activation?.token
            error = nil
        } catch let problem {
            token = nil
            error = NativeTransactionExecution.detail(problem)
        }
        return LoadoutActivationObservation(phase: record.activation?.phase ?? .untracked, token: token,
                                            retainedAssets: retained.map(\.resource.destination), error: error)
    }

    package static func failure(_ record: IndexRecord?, error: TargetError?) -> LoadoutActivationObservation {
        LoadoutActivationObservation(phase: record?.activation?.phase ?? .untracked, token: nil,
                                     retainedAssets: record?.activation?.retained.map(\.resource.destination) ?? [],
                                     error: error)
    }

    package static func rejected(
        _ plan: LoadoutConfirmationPreview, error: TargetError, record: IndexRecord? = nil,
    ) -> LoadoutConfirmationResult {
        LoadoutConfirmationResult(location: plan.location,
                                  lifecycle: InstallationInspection.rejected(plan.lifecycle, error: error),
                                  activation: failure(record, error: error))
    }

    package static func preview(_ token: LoadoutActivationToken,
                                target: InstallationTarget) throws -> LifecyclePreview
    {
        let bundleID = token.bundleID
        var record: IndexRecord?
        do {
            guard try token.contextDigest == target.contextDigest else { throw wrongScope }
            let indexLock = try StateRecords.lock(target.store, name: InstallationIndex.key(bundleID: bundleID,
                                                                                            target: target),
                                                  timeout: .zero)
            defer { indexLock.release() }
            record = try InstallationIndex.readRecord(bundleID: bundleID, target: target)
            guard let record, let envelope = record.activation else {
                throw TargetError(code: .conflict, message: "Loadout activation is untracked")
            }
            guard token.activationID == envelope.activationID else {
                throw TargetError(code: .concurrentChange, message: "Loadout activation token is stale")
            }
            let refs = try references(record, target: target)
            return try withResourceLocks(refs, store: target.store, timeout: .zero) {
                try confirmationPlan(token, record: record, target: target, refs: refs)
            }
        } catch {
            return try LifecyclePreview(bundleID: bundleID, bundle: nil, rendered: .empty, target: target,
                                        acquisition: .conflict, replaceModified: false, index: nil,
                                        generation: nil, resources: [], error: NativeTransactionExecution.detail(error),
                                        indexRecord: record, loadoutPolicy: .confirmation(token))
        }
    }

    private static func confirmationPlan(
        _ token: LoadoutActivationToken, record: IndexRecord, target: InstallationTarget, refs: [ResourceRef],
    ) throws -> LifecyclePreview {
        let evidence = try settledRetirement(record, target: target, resources: refs)
        let states = try LifecyclePlanning.snapshots(refs, excluding: evidence.completed, store: target.store,
                                                     bundleID: token.bundleID)
        let retiring = try LoadoutRetention.retireable(record.index, target: target, snapshots: states,
                                                       retained: evidence.retained)
        let ids = Dictionary(grouping: retiring, by: \.destination).mapValues { Set($0.map(\.claimID)) }
        let plans = try refs.compactMap { ref -> ResourcePlan? in
            guard let state = states[ref] else { return nil }
            return try NativeResourcePlanner.plan(
                ref, state: state, store: target.store, bundleID: token.bundleID, bundle: nil, rendered: .empty,
                artifacts: [], acquisition: .conflict, replaceModified: false,
                retireClaimIDs: ids[ref.destination] ?? [],
            )
        }
        return try LifecyclePreview(
            bundleID: token.bundleID, bundle: nil, rendered: .empty, target: target, acquisition: .conflict,
            replaceModified: false, index: nil, generation: record.index.current,
            resources: NativeTransactionPlanning.order(plans, rendered: .empty, byID: [:]),
            indexRecord: record, loadoutPolicy: .confirmation(token),
            scopeIndexes: LoadoutRetention.scopes(bundleID: token.bundleID, target: target, resources: refs),
            completedRetirements: evidence.completed,
        )
    }

    package static func apply(
        _ plan: LoadoutConfirmationPreview, timeout: Duration, seam: NativeTransactionSeam = .none,
    ) throws -> LoadoutConfirmationResult {
        try validateLockTimeout(timeout)
        let preview = plan.lifecycle
        let target = preview.target
        let token = plan.token
        let selected = try plan.location.installation(store: target.store)
        guard try token.contextDigest == selected.contextDigest else { return rejected(plan, error: wrongScope) }
        guard preview.loadoutPolicy == .confirmation(token), preview.bundleID == token.bundleID,
              target == selected
        else {
            return rejected(plan, error: LoadoutRetention.directMutation(target.store))
        }
        if let error = preview.error ?? preview.resources.compactMap(\.error).first {
            return observeFailed(plan, error: error, timeout: timeout)
        }
        guard let expected = preview.indexRecord?.activation, try expected.token == token else {
            return rejected(plan, error: LoadoutRetention.directMutation(target.store))
        }
        var observedRecord: IndexRecord?
        do {
            return try LifecycleExecution.withPreviewLocks(
                preview, timeout: timeout, onIndexMatch: { observedRecord = $0 },
                { try applyLocked(plan, locks: $0, seam: seam) },
            )
        } catch let crash as NativeSimulatedCrash {
            throw crash
        } catch {
            let detail = NativeTransactionExecution.detail(error)
            if detail.code == .busy {
                return rejected(plan, error: detail, record: observedRecord)
            }
            return observeFailed(plan, error: detail, timeout: timeout)
        }
    }

    private static func applyLocked(
        _ plan: LoadoutConfirmationPreview, locks: NativeTransactionLocks, seam: NativeTransactionSeam,
    ) throws -> LoadoutConfirmationResult {
        let preview = plan.lifecycle
        let target = preview.target
        let result: InstallationResult?
        let operationError: TargetError?
        do {
            result = try LifecycleExecution.run(preview, locks: locks, seam: seam)
            operationError = nil
        } catch let crash as NativeSimulatedCrash {
            throw crash
        } catch let problem {
            result = nil
            operationError = NativeTransactionExecution.detail(problem)
        }
        do {
            let record = try InstallationIndex.readRecord(bundleID: preview.bundleID, target: target)
            let observed = observation(target: target, record: record, resources: record?.resources ?? [])
            return try LoadoutConfirmationResult(
                location: plan.location,
                lifecycle: result ?? failedResult(preview, record: record, error: operationError),
                activation: observed,
            )
        } catch {
            let detail = NativeTransactionExecution.detail(error)
            return LoadoutConfirmationResult(
                location: plan.location,
                lifecycle: result ?? InstallationInspection.rejected(preview, error: detail,
                                                                     operationError: operationError),
                activation: failure(nil, error: detail),
            )
        }
    }

    private static func observeFailed(
        _ plan: LoadoutConfirmationPreview, error: TargetError, timeout: Duration,
    ) -> LoadoutConfirmationResult {
        let preview = plan.lifecycle
        let target = preview.target
        return withObservationLocks(bundleID: preview.bundleID, target: target, timeout: timeout) { record, refs in
            try LoadoutConfirmationResult(location: plan.location,
                                          lifecycle: failedResult(preview, record: record, error: error),
                                          activation: observation(target: target, record: record, resources: refs))
        } onFailure: { record, detail in
            LoadoutConfirmationResult(location: plan.location,
                                      lifecycle: InstallationInspection.rejected(preview, error: detail,
                                                                                 operationError: error),
                                      activation: failure(record, error: detail))
        }
    }

    private static func failedResult(
        _ preview: LifecyclePreview, record: IndexRecord?, error: TargetError?,
    ) throws -> InstallationResult {
        try InstallationResult(
            status: .failed,
            observation: InstallationInspection.observe(bundleID: preview.bundleID, target: preview.target,
                                                        record: record),
            error: error,
        )
    }
}
