import Foundation

package struct NativeTransactionOutcome {
    package let resources: [ResourceResult]
    package let error: TargetError?

    package var status: OperationStatus {
        if error == nil {
            return .applied
        }
        if resources.contains(where: { $0.status == .applied }) {
            return .partial
        }
        return resources.contains(where: { $0.status == .incomplete }) ? .incomplete : .failed
    }
}

package struct NativeIndexTransition {
    package let pending: IndexRecord
    package let completed: IndexRecord
}

package enum NativeTransactionExecution {
    package static func detail(_ error: Error) -> TargetError {
        if let error = error as? TargetError {
            return error
        }
        if let error = error as? StoreError {
            return error.targetError
        }
        if let error = error as? FlyrailValueError {
            return TargetError(code: .invalidState, message: error.message)
        }
        return TargetError(code: .ioError, message: String(describing: error))
    }

    package static func recoveryPaths(
        _ store: any StateStore, _ resource: ResourceRef, directory: ResourcePath?,
    ) -> [ResourcePath] {
        if let paths = try? ResourceTransaction.pendingRecovery(resource, store: store) {
            return paths
        }
        guard let directory else { return [] }
        let preparation = try? StateRecords.preparation(store, resource.destination)
        return preparation?.directory == directory ? [directory] : []
    }

    package static func execute(
        _ locks: NativeTransactionLocks, preview: LifecyclePreview, transition: NativeIndexTransition,
        seam: NativeTransactionSeam = .none,
    ) throws -> NativeTransactionOutcome {
        let store = locks.target.store
        let key = try InstallationIndex.key(bundleID: locks.bundleID, target: locks.target)
        let plans = preview.resources
        let pending = transition.pending
        let completed = transition.completed
        try validateTransition(transition, preview: preview, locks: locks)
        try validateMembership(preview, completed: completed, store: store)
        _ = try StateCodec.encode(pending)
        _ = try StateCodec.encode(completed)
        for plan in plans {
            try NativeTransactionBudget.validate(plan)
        }
        if pending != preview.indexRecord {
            try seam("index-admission")
            try StateRecords.write(store, key: key, value: pending, expected: preview.indexRecord)
            try seam("index-admitted")
        }
        var results: [ResourceResult] = []
        var changed: [ResourcePath: Revision] = [:]
        for plan in plans {
            if plan.previous == plan.receipt, plan.before == plan.after {
                try results.append(ResourceResult(resource: plan.resource, status: .unchanged))
                continue
            }
            var journal: JournalRecord?
            var guarded = false
            var committed = false
            do {
                try seam("resource-precondition")
                try seam("index-require")
                try StateRecords.requireIndex(store, key: key, expected: pending)
                try seam("guard-lookup")
                guard locks.resources.contains(plan.resource) else {
                    throw nativeFailure(.concurrentChange, "resource lock disagrees", plan.resource.destination)
                }
                guarded = true
                let prepared = try ResourceTransaction.prepare(plan, store: store, seam: seam)
                journal = prepared
                try StateRecords.requireIndex(store, key: key, expected: pending)
                for input in preview.loadoutReads {
                    if let revision = changed[input.physical] {
                        try input.requireBinding()
                        try NativeObservation.requireRevision(input.physical, revision)
                    } else {
                        try input.require()
                    }
                }
                try ResourceTransaction.publish(prepared, store: store, seam: seam) { committed = true }
                try ResourceTransaction.cleanup(prepared, store: store, seam: seam)
                if case let .resource(whole) = prepared, !preview.loadoutReads.isEmpty {
                    changed[plan.resource.destination] = whole.published
                }
            } catch let crash as NativeSimulatedCrash {
                throw crash
            } catch {
                if !committed, let journal {
                    committed = (try? StateRecords.receipt(store, plan.resource.destination)) == journal.receipt
                }
                let failure = try guarded ? recovered(detail(error), plan.resource, store: store, seam: seam) :
                    detail(error)
                let paths = recoveryPaths(store, plan.resource, directory: plan.transactionDirectory)
                try results.append(ResourceResult(
                    resource: plan.resource, status: committed ? .applied : (paths.isEmpty ? .failed : .incomplete),
                    error: failure, recoveryPaths: paths,
                ))
                return NativeTransactionOutcome(resources: results, error: failure)
            }
            try results.append(ResourceResult(resource: plan.resource, status: .applied))
        }
        do {
            try seam("index-completion")
            try StateRecords.write(store, key: key, value: completed, expected: pending)
        } catch let crash as NativeSimulatedCrash {
            throw crash
        } catch { return NativeTransactionOutcome(resources: results, error: detail(error)) }
        return NativeTransactionOutcome(resources: results, error: nil)
    }

    private static func validateTransition(
        _ transition: NativeIndexTransition, preview: LifecyclePreview, locks: NativeTransactionLocks,
    ) throws {
        let store = locks.target.store
        let pending = transition.pending.index
        let completed = transition.completed.index
        let locked = Set(locks.resources)
        guard preview.lockResources.count == locked.count, Set(preview.lockResources) == locked,
              pending.bundleID == locks.bundleID, try pending.contextDigest == locks.target.contextDigest,
              Set(transition.pending.resources).isSubset(of: locked)
        else {
            throw StateRecords.failure(store, .invalidState, "installation index completion disagrees with preparation")
        }
        if case .confirmation = preview.loadoutPolicy {
            guard pending == completed, pending == preview.index,
                  transition.pending.activation?.phase == .cleanupPending,
                  transition.completed.activation?.phase == .confirmed
            else { throw StateRecords.failure(store, .invalidState, "installation index preparation disagrees") }
        } else {
            let previous = if case .source = preview.loadoutPolicy {
                try LoadoutRetention.sourcePrevious(
                    preview.index,
                    receipts: preview.resources.compactMap(\.previous),
                )
            } else {
                pending.current
            }
            guard try Index(bundleID: pending.bundleID, contextDigest: pending.contextDigest,
                            current: pending.pending) == completed,
                preview.index?.current == pending.current, pending.previous == previous,
                preview.loadoutPolicy != nil || Set(pending.residual) == locked
            else { throw StateRecords.failure(store, .invalidState, "installation index preparation disagrees") }
        }
    }

    private static func recovered(
        _ failure: TargetError, _ resource: ResourceRef, store: any StateStore, seam: NativeTransactionSeam,
    ) throws -> TargetError {
        do {
            try ResourceTransaction.recover(resource, store: store, seam: seam)
            return failure
        } catch let crash as NativeSimulatedCrash {
            throw crash
        } catch {
            return TargetError(
                code: failure.code, message: failure.message + "; recovery: " + detail(error).message,
                path: failure.path, errno: failure.errno,
            )
        }
    }

    private static func validateMembership(
        _ preview: LifecyclePreview, completed: IndexRecord, store: any StateStore,
    ) throws {
        let index = completed.index
        let held = completed.activation?.retained ?? []
        let members = Dictionary(uniqueKeysWithValues: (index.current?.membership ?? []).map {
            ($0.resource, Set($0.claimIDs))
        })
        let retained = Dictionary(uniqueKeysWithValues: held.map {
            ($0.resource, Set($0.claimIDs))
        })
        for plan in preview.resources {
            let owned = plan.receipt.claims.filter { $0.bundleID == index.bundleID }
            let active = members[plan.resource] ?? []
            let expected = active.union(retained[plan.resource] ?? [])
            let preserved: [OwnedClaim] = if case .source = preview.loadoutPolicy, let prior = plan.previous {
                prior.claims.filter { claim in
                    claim.bundleID == index.bundleID &&
                        !LoadoutRetention.matchesSource(claim, resource: plan.resource, record: preview.indexRecord)
                }
            } else {
                []
            }
            let actualPreserved = owned.filter { !expected.contains($0.claimID) }
            guard members[plan.resource] == nil || preserved.isEmpty,
                  Set(actualPreserved) == Set(preserved),
                  Set(owned.map(\.claimID)) == expected.union(preserved.map(\.claimID)),
                  owned.filter({ active.contains($0.claimID) }).allSatisfy({
                      exactTextEqual($0.version, index.current?.version ?? "") &&
                          $0.bundleDigest == index.current?.bundleDigest &&
                          $0.renderDigest == index.current?.renderDigest
                  })
            else { throw StateRecords.failure(store, .invalidState, "planned receipt disagrees with membership") }
        }
        guard Set(members.keys).isSubset(of: Set(preview.resources.map(\.resource))) else {
            throw StateRecords.failure(store, .invalidState, "membership has an unplanned resource")
        }
    }
}
