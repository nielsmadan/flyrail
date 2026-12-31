import Foundation

package enum InstallationInspection {
    private struct Membership: Hashable {
        let destination: ResourcePath
        let claimID: String
    }

    package static func observe(bundleID: String, target: InstallationTarget) throws -> InstallationObservation {
        do {
            return try observe(bundleID: bundleID, target: target,
                               record: InstallationIndex.readRecord(bundleID: bundleID, target: target))
        } catch {
            return InstallationObservation(failedBundleID: bundleID, target: target,
                                           error: NativeTransactionExecution.detail(error))
        }
    }

    package static func observe(
        bundleID: String, target: InstallationTarget, record: IndexRecord?,
    ) throws -> InstallationObservation {
        var resources: [ResourceObservation] = []
        do {
            let index = record?.index
            let generation = index?.current
            let expected = membership(generation?.membership ?? [])
            let retainedOnly = membership(record?.activation?.retained ?? []).subtracting(expected)
            let prefix = record?.activation.map { LoadoutRetention.scopePrefix($0.index.contextDigest) }
            let wrappedActive = Set(record?.activation?.index.current?.membership.map(\.resource) ?? [])
            for resource in index?.resources ?? [] {
                do {
                    try LifecycleExecution.requireReceipts(index.map(IndexRecord.installation), resources: [resource],
                                                           store: target.store)
                    if wrappedActive.contains(resource) {
                        try LoadoutRetention.requireAuthority(resource, store: target.store)
                    }
                    let current = try ResourceAdmission.summary(resource, store: target.store,
                                                                bundleID: bundleID)
                    let claims = try current.receipt.map {
                        try NativeResourcePlanner.claimObservations($0, revision: current.revision)
                    } ?? []
                    try resources.append(ResourceObservation(
                        destination: resource.destination,
                        claims: claims.filter {
                            $0.bundleID != bundleID ||
                                !retainedOnly.contains(Membership(
                                    destination: resource.destination,
                                    claimID: $0.claimID,
                                ))
                        },
                        revisionDigest: current.revision.contentDigest, recoveryPaths: current.recoveryPaths,
                    ))
                } catch {
                    try resources.append(ResourceObservation(
                        destination: resource.destination,
                        error: NativeTransactionExecution.detail(error),
                    ))
                }
            }
            let pending = InstallationIndex.isPending(index)
            let actual = Set(resources.flatMap { resource in
                resource.claims.filter { $0.bundleID == bundleID }.map {
                    Membership(destination: resource.destination, claimID: $0.claimID)
                }
            })
            let intact = resources.allSatisfy { resource in
                resource.error == nil && resource.recoveryPaths.isEmpty &&
                    resource.claims.filter { $0.bundleID == bundleID }.allSatisfy { claim in
                        claim.status == .current && exactTextEqual(claim.version, generation?.version ?? "") &&
                            claim.bundleDigest == generation?.bundleDigest &&
                            claim.renderDigest == generation?.renderDigest &&
                            (prefix.map { claim.artifactID.hasPrefix($0) } ?? true)
                    }
            }
            return try InstallationObservation(bundleID: bundleID, target: target, resources: resources,
                                               isCurrent: generation != nil && !pending && intact && actual == expected,
                                               pending: pending, version: generation?.version,
                                               bundleDigest: generation?.bundleDigest,
                                               renderDigest: generation?.renderDigest)
        } catch {
            return InstallationObservation(failedBundleID: bundleID, target: target, resources: resources,
                                           error: NativeTransactionExecution.detail(error))
        }
    }

    private static func membership(_ members: [GenerationMember]) -> Set<Membership> {
        Set(members.flatMap { member in
            member.claimIDs.map { Membership(destination: member.resource.destination, claimID: $0) }
        })
    }

    package static func rejected(
        _ preview: LifecyclePreview, error: TargetError, operationError: TargetError? = nil,
    ) -> InstallationResult {
        InstallationResult(status: .failed,
                           observation: InstallationObservation(
                               failedBundleID: preview.bundleID,
                               target: preview.target,
                               error: error,
                           ),
                           error: operationError ?? error, notices: preview.rendered.notices)
    }

    package static func failed(_ bundleID: String, target: InstallationTarget, error: Error,
                               notices: [Notice] = []) -> InstallationResult
    {
        let detail = NativeTransactionExecution.detail(error)
        let observation = (try? observe(bundleID: bundleID, target: target)) ??
            InstallationObservation(failedBundleID: bundleID, target: target, error: detail)
        return InstallationResult(status: .failed, observation: observation, error: detail, notices: notices)
    }
}

public func inspectInstallation(bundleID: String, target: InstallationTarget) throws -> InstallationObservation {
    try validateIdentifier(bundleID, label: "bundle id")
    return try InstallationInspection.observe(bundleID: bundleID, target: target)
}
