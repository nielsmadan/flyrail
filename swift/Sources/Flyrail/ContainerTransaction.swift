import Darwin
import Foundation

package struct ResourceMove {
    package let destination: ResourcePath
    package let stage: ResourcePath
    package let vault: ResourcePath
    package let before: Revision
    package let staged: Revision
    package let published: Revision
    package let backup: Revision

    package var changed: Bool {
        before != staged
    }
}

extension JournalRecord {
    func moves(_ directory: ResourcePath) throws -> [ResourceMove] {
        switch self {
        case let .resource(journal):
            let (stage, vault) = try TransactionLayout.resources(directory)
            return [ResourceMove(
                destination: journal.resource.destination, stage: stage, vault: vault, before: journal.before,
                staged: journal.staged, published: journal.published, backup: journal.backup,
            )]
        case let .container(journal):
            return try journal.changes.enumerated().map { index, change in
                let (stage, vault) = try TransactionLayout.subtrees(directory, index: index)
                return try ResourceMove(
                    destination: appendPath(journal.resource.destination, change.path), stage: stage, vault: vault,
                    before: change.before, staged: change.staged, published: change.published, backup: change.backup,
                )
            }
        }
    }
}

extension ResourcePlan {
    var createdDirectories: [Node] {
        directories(in: after, absentFrom: before)
    }

    private var prunedDirectories: [Node] {
        directories(in: before, absentFrom: after)
    }

    private func directories(in revision: Revision, absentFrom other: Revision) -> [Node] {
        let present = Set(other.nodes.map(\.path))
        return revision.nodes.filter { !present.contains($0.path) && !isWithin($0.path, selectors) }
    }

    func containerJournal(created: [Node], staged: [Revision], ancestors: [Ancestor]) throws -> SubtreeJournal {
        let identities = Dictionary(uniqueKeysWithValues: created.map { ($0.path, $0) })
        return try SubtreeJournal(
            resource: resource, previous: previous,
            receipt: Receipt(
                resource: resource, transactionID: receipt.transactionID, claims: receipt.claims,
                provenance: receipt.provenance,
                createdDirectories: receipt.createdDirectories.map { identities[$0.path] ?? $0 },
            ),
            changes: zip(selectors, staged).map { selector, staged in
                let original = try before.subtree(selector)
                return try SubtreeChange(
                    path: selector, before: original, staged: staged, published: staged, backup: original,
                )
            },
            created: created, pruned: prunedDirectories, ancestors: ancestors,
        )
    }
}

extension ResourceTransaction {
    static func prepareContainer(
        _ plan: ResourcePlan, ancestors: [Ancestor], written: inout [(path: ResourcePath, revision: Revision)],
        seam: NativeTransactionSeam,
    ) throws -> SubtreeJournal {
        let directory = plan.transactionDirectory
        var created: [Node] = []
        for (index, planned) in plan.createdDirectories.enumerated() {
            let stage = try TransactionLayout.createdDirectory(directory, index: index)
            let actual = try NativeTransactionIO.writeRevision(
                stage, revision: Revision(nodes: [planned.moved(to: "")]), seam: seam,
            )
            written.append((stage, actual))
            try created += actual.nodes.map { try $0.moved(to: planned.path) }
        }
        var staged: [Revision] = []
        for (index, selector) in plan.selectors.enumerated() {
            let before = try plan.before.subtree(selector)
            let after = try plan.after.subtree(selector)
            guard before != after else {
                staged.append(before)
                continue
            }
            let stage = try TransactionLayout.subtrees(directory, index: index).staged
            let actual = try NativeTransactionIO.writeRevision(stage, revision: after, seam: seam)
            written.append((stage, actual))
            staged.append(actual)
        }
        if !written.isEmpty {
            try seam("staged")
        }
        return try plan.containerJournal(created: created, staged: staged, ancestors: ancestors)
    }

    static func publishCreated(
        _ journal: SubtreeJournal, directory: ResourcePath, seam: NativeTransactionSeam,
    ) throws {
        for (index, node) in journal.created.enumerated() {
            let stage = try TransactionLayout.createdDirectory(directory, index: index)
            try seam("rename")
            try requireAncestors(.container(journal), directory: directory)
            try NativeObservation.requireRevision(stage, Revision(nodes: [node.moved(to: "")]))
            try NativeTransactionIO.rename(stage, to: containerPath(journal.resource, node.path))
        }
    }

    static func createdAncestors(_ journal: SubtreeJournal, directory: ResourcePath) throws -> Set<ResourcePath> {
        let root = journal.resource.destination
        return try Set(journal.created.enumerated().compactMap { index, node in
            let path = try containerPath(journal.resource, node.path)
            if try pathExists(TransactionLayout.createdDirectory(directory, index: index)) {
                return path
            }
            guard try pathExists(path) else { return nil }
            guard try NativeTransactionIO.recordedDirectory(root, node: node) != nil else {
                throw nativeFailure(.concurrentChange, "resource ancestor changed", path)
            }
            return path
        })
    }

    static func isRolledBack(_ journal: SubtreeJournal, directory: ResourcePath) throws -> Bool {
        guard try !pathExists(TransactionLayout.backupDirectory(directory)) else { return false }
        var foreign: [ResourcePath] = []
        for node in journal.created {
            let path = try containerPath(journal.resource, node.path)
            if !foreign.contains(where: { contains($0, path) }), try isReplaced(path, node: node) {
                foreign.append(path)
            }
        }
        return try journal.changes.allSatisfy { change in
            let path = try appendPath(journal.resource.destination, change.path)
            return try foreign.contains { contains($0, path) }
                ? change.before.nodes.isEmpty
                : NativeObservation.snapshot(path).revision == change.before
        }
    }

    private static func isReplaced(_ path: ResourcePath, node: Node) throws -> Bool {
        guard let current = try metadata(path) else { return false }
        return current.st_mode & S_IFMT != S_IFDIR || node.inode != Count(current.st_ino) ||
            node.device != Count(UInt64(UInt32(bitPattern: current.st_dev)))
    }

    private static func publishedDirectories(
        _ journal: SubtreeJournal, directory: ResourcePath,
    ) throws -> [Node] {
        try journal.created.enumerated().filter { index, _ in
            try !pathExists(TransactionLayout.createdDirectory(directory, index: index))
        }.map(\.element)
    }

    static func cleanDirectories(
        _ journal: SubtreeJournal, directory: ResourcePath, committed: Bool?,
        seam: NativeTransactionSeam,
    ) throws {
        if let committed {
            let removed = try committed ? journal.pruned : publishedDirectories(journal, directory: directory)
            for node in removed.reversed() {
                try? NativeTransactionIO.removeRecordedDirectory(journal.resource.destination, node: node)
            }
        }
        for (index, node) in journal.created.enumerated() {
            try clean(
                TransactionLayout.createdDirectory(directory, index: index),
                expected: [Revision(nodes: [node.moved(to: "")])], seam: seam,
            )
        }
    }

    package static func finishCommitted(_ resource: ResourceRef, store: any StateStore) throws {
        guard resource.kind == .skillContainer,
              case let .container(journal) = try records(resource, store: store).journal,
              journal.receipt != journal.previous,
              try StateRecords.receipt(store, resource.destination) == journal.receipt
        else { return }
        try cleanup(.container(journal), store: store)
    }

    private static func containerPath(_ resource: ResourceRef, _ path: String) throws -> ResourcePath {
        try path.isEmpty ? resource.destination : appendPath(resource.destination, path)
    }
}
