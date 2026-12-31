import Darwin
import Foundation

package struct ResourceState: Sendable, Equatable {
    package let revision: Revision
    package let receipt: Receipt?
    package let recoveryPaths: [ResourcePath]
    package let selectors: [String]
    package let occupied: Set<String>

    package init(
        revision: Revision, receipt: Receipt?, recoveryPaths: [ResourcePath], selectors: [String] = [],
        occupied: Set<String> = [],
    ) {
        self.revision = revision
        self.receipt = receipt
        self.recoveryPaths = recoveryPaths
        self.selectors = selectors
        self.occupied = occupied
    }
}

package enum ResourceAdmission {
    package static func admit(_ resource: ResourceRef, store: any StateStore, selectors: [String] = []) throws {
        let destination = resource.destination
        _ = try checkedAuthority(resource)
        if let current = try StateRecords.authority(store, destination) {
            guard current == resource else {
                throw nativeFailure(.invalidState, "authority identity disagrees", destination)
            }
        } else {
            try StateRecords.write(
                store, key: StateKey.resource(destination, .authority), value: resource, expected: nil,
            )
        }
        try validateKind(resource)
        let conflicts = try fences(resource, store: store, selectors: selectors)
        if let first = conflicts.first {
            throw nativeFailure(.conflict, "ancestor or descendant resource conflicts", first)
        }
    }

    package static func checkedAuthority(_ resource: ResourceRef) throws -> ResourceAuthority {
        do {
            guard try NativeAuthority.canonicalDestination(resource.destination) == resource.destination else {
                throw FlyrailValueError("resource canonical destination changed")
            }
            return try resource.recordedAuthority
        } catch let error as FlyrailValueError {
            throw TargetError(code: .invalidState, message: error.message)
        }
    }

    package static func validateKind(_ resource: ResourceRef) throws {
        guard let metadata = try NativeFilesystem.metadata(resource.destination) else { return }
        try NativeFilesystem.ordinary(metadata, path: resource.destination)
        guard (metadata.st_mode & S_IFMT == S_IFREG) == (resource.kind == .document) else {
            throw nativeFailure(.unsafePath, "resource kind disagrees with existing destination", resource.destination)
        }
    }

    package static func fences(
        _ resource: ResourceRef, store: any StateStore, selectors: [String],
    ) throws -> [ResourcePath] {
        try hierarchyConflicts(
            checkedAuthority(resource), store: store, wholeTree: resource.kind != .document,
            subtrees: resource.kind == .skillContainer ? outermost(selectors) : nil,
        )
    }

    package static func hierarchyConflicts(
        _ authority: ResourceAuthority, store: any StateStore, wholeTree: Bool, subtrees: [String]? = nil,
    ) throws -> [ResourcePath] {
        let destination = authority.destination
        let parts = try NativeFilesystem.components(destination)
        let ancestors = try (1 ..< max(parts.count, 1)).map {
            try ResourcePath(platformBytes: [47] + parts.prefix($0).joined(separator: [47]))
        }
        guard wholeTree else {
            return try ancestors.filter { try StateRecords.raw(store, key: StateKey.resource($0, .authority)) != nil }
        }
        let listed = try StateRecords.keys(store, prefix: "resource/").filter { $0.hasSuffix("/authority") }
        let keys = Set(listed)
        var conflicts = try ancestors.filter { try keys.contains(StateKey.resource($0, .authority)) }
        let recorded = try listed.compactMap {
            try StateRecords.read(store, key: $0, as: ResourceRef.self, tag: "ResourceRef")
        }
        conflicts += try recorded.map(\.destination).filter {
            let inner = try NativeFilesystem.components($0)
            return inner.count > parts.count && Array(inner.prefix(parts.count)) == parts
        }
        var metadata = stat()
        if try NativeFilesystem.withName(destination.platformBytes, { fstatat(AT_FDCWD, $0, &metadata, 0) }) == 0 {
            conflicts += try subtrees.map {
                try NativeTransactionDirectory.entries(inside: destination, subtrees: $0)
            } ?? NativeTransactionDirectory.entries(inside: destination)
        }
        return Array(Set(conflicts)).sorted { $0.platformBytes.lexicographicallyPrecedes($1.platformBytes) }
    }

    package static func storedReceipt(_ resource: ResourceRef, store: any StateStore) throws -> Receipt? {
        let receipt = try StateRecords.receipt(store, resource.destination)
        if let receipt, receipt.resource != resource {
            throw nativeFailure(.invalidState, "receipt resource disagrees", resource.destination)
        }
        return receipt
    }

    package static func ownedSelectors(_ receipt: Receipt?, bundleID: String) -> [String] {
        (receipt?.claims ?? []).filter { $0.bundleID == bundleID }.compactMap(\.claim.subtree)
    }

    package static func observe(
        _ resource: ResourceRef, store: any StateStore, bundleID: String = "", desired: [String] = [],
    ) throws -> ResourceState {
        let recoveryPaths = try ResourceTransaction.pendingRecovery(resource, store: store)
        let receipt = try storedReceipt(resource, store: store)
        let selectors = outermost(ownedSelectors(receipt, bundleID: bundleID) + desired)
        let observed = try NativeObservation.resource(resource, selectors: selectors)
        return ResourceState(
            revision: observed.revision, receipt: receipt, recoveryPaths: recoveryPaths,
            selectors: selectors, occupied: observed.occupied,
        )
    }

    package static func summary(
        _ resource: ResourceRef, store: any StateStore, bundleID: String,
    ) throws -> ResourceState {
        let recoveryPaths = try ResourceTransaction.pendingRecovery(resource, store: store)
        let receipt = try storedReceipt(resource, store: store)
        let owned = ownedSelectors(receipt, bundleID: bundleID)
        let foreign = (receipt?.claims ?? []).filter { $0.bundleID != bundleID }.compactMap(\.claim.subtree)
        let observed = try NativeObservation.resource(resource, selectors: owned).revision
        let others = try foreign.compactMap { try readable($0, in: resource) }
        return try ResourceState(
            revision: merged([observed] + others, at: resource.destination),
            receipt: receipt, recoveryPaths: recoveryPaths,
        )
    }

    package static func merged(_ revisions: [Revision], at root: ResourcePath) throws -> Revision {
        let nodes = try Dictionary(revisions.flatMap(\.nodes).map { ($0.path, $0) }) { first, second in
            guard first == second else {
                let path = try second.path.isEmpty ? root : appendPath(root, second.path)
                throw nativeFailure(.concurrentChange, "path changed during inspection", path)
            }
            return first
        }
        return try Revision(nodes: nodes.values.sorted { utf8Less($0.path, $1.path) })
    }

    private static func readable(_ selector: String, in resource: ResourceRef) throws -> Revision? {
        do {
            return try NativeObservation.container(resource.destination, selectors: [selector]).revision
        } catch let error as TargetError where error.code != .concurrentChange {
            return nil
        }
    }
}

package extension Claim {
    var subtree: String? {
        if case let .subtree(path) = selector {
            return path
        }
        return nil
    }
}
