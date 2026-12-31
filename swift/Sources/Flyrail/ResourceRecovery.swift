import Darwin
import Foundation

extension ResourceTransaction {
    private struct ObservedMove {
        let item: ResourceMove
        let actual: Revision
        let staged: Revision
        let backup: Revision

        init(_ item: ResourceMove) throws {
            self.item = item
            actual = try NativeObservation.snapshot(item.destination).revision
            staged = try NativeObservation.snapshot(item.stage).revision
            backup = try NativeObservation.snapshot(item.vault).revision
        }

        var restored: Bool {
            actual == item.before && backup.nodes.isEmpty
        }
    }

    package static func rollback(_ journal: JournalRecord, store: any StateStore,
                                 seam: NativeTransactionSeam = .none) throws
    {
        let directory = try transactionDirectory(journal, store: store)
        try layout(directory, journal: journal)
        if let container = journal.container, try isRolledBack(container, directory: directory) {
            try seam("rollback")
            try cleanup(journal, store: store, seam: seam)
            return
        }
        try validateAncestors(journal, store: store, directory: directory)
        let observed = try journal.moves(directory).map(ObservedMove.init)
        if try pathExists(directory) {
            let boundary = try modified(directory)
            for move in observed where !move.actual.nodes.isEmpty &&
                [move.item.before, move.item.staged, move.item.published].contains(move.actual)
            {
                try requireUnchanged(move.item.destination, move.actual, since: boundary)
            }
        }
        if !observed.allSatisfy(\.restored) {
            try observed.forEach(requireRestorable)
            for move in observed where move.item.changed && !move.restored {
                try requireAncestors(journal, directory: directory)
                try restore(move, seam: seam)
            }
        }
        try seam("rollback")
        try cleanup(journal, store: store, seam: seam)
    }

    package static func recover(
        _ resource: ResourceRef, store: any StateStore, seam: NativeTransactionSeam = .none,
    ) throws {
        let (preparation, journal) = try records(resource, store: store)
        guard let preparation else { return }
        guard preparation.resource == resource else {
            throw nativeFailure(.recoveryNeeded, "transaction record disagrees", preparation.directory)
        }
        guard let journal else {
            try abandon(preparation, store: store)
            return
        }
        guard journal.previous != journal.receipt else {
            throw nativeFailure(
                .recoveryNeeded, "transaction record repeats the previous receipt", preparation.directory,
            )
        }
        let current = try StateRecords.receipt(store, resource.destination)
        if current == journal.receipt {
            try cleanup(journal, store: store, seam: seam)
        } else if current == journal.previous {
            try rollback(journal, store: store, seam: seam)
        } else {
            throw nativeFailure(.recoveryNeeded, "receipt disagrees with transaction", resource.destination)
        }
    }

    package static func pendingRecovery(_ resource: ResourceRef, store: any StateStore) throws -> [ResourcePath] {
        try records(resource, store: store).preparation.map { [$0.directory] } ?? []
    }

    package static func changedAfter(boundary: timespec, modified: timespec, born: timespec) -> Bool {
        let later = { (value: timespec) in (value.tv_sec, value.tv_nsec) > (boundary.tv_sec, boundary.tv_nsec) }
        return later(modified) || later(born)
    }

    private static func requireRestorable(_ move: ObservedMove) throws {
        let item = move.item
        guard move.staged.nodes.isEmpty || [item.staged, item.published].contains(move.staged) else {
            throw nativeFailure(.recoveryNeeded, "unexpected staged revision", item.stage)
        }
        guard move.backup.nodes.isEmpty || [item.before, item.backup].contains(move.backup) else {
            throw nativeFailure(.recoveryNeeded, "unexpected backup revision", item.vault)
        }
        if !item.changed {
            try NativeObservation.requireRevision(item.destination, item.before)
        } else if !move.backup.nodes.isEmpty {
            guard move.actual.nodes.isEmpty ||
                ([item.published, item.staged].contains(move.actual) && move.staged.nodes.isEmpty)
            else {
                throw nativeFailure(.recoveryNeeded, "unrecognized published revision", item.destination)
            }
        } else {
            guard move.actual == item.before ||
                (item.before.nodes.isEmpty && move.actual == item.published && move.staged.nodes.isEmpty)
            else {
                throw nativeFailure(.recoveryNeeded, "cannot restore complete previous revision", item.destination)
            }
        }
    }

    private static func restore(_ move: ObservedMove, seam: NativeTransactionSeam) throws {
        let item = move.item
        if !move.actual.nodes.isEmpty {
            try NativeTransactionIO.move(item.destination, to: item.stage, revision: move.actual)
            try seam("rollback-stage")
        }
        if !move.backup.nodes.isEmpty {
            try NativeTransactionIO.move(item.vault, to: item.destination, revision: move.backup)
            try seam("rollback-backup")
            try NativeObservation.requireRevision(item.destination, item.before)
        }
    }

    private static func abandon(_ preparation: Preparation, store: any StateStore) throws {
        let directory = preparation.directory
        if try pathExists(directory) {
            guard known(preparation, store: store) else { throw unrecognizedDirectory(store) }
            let unrecognized = nativeFailure(.recoveryNeeded, "unrecognized transaction data retained", directory)
            let staging = try TransactionLayout.stagingDirectory(directory)
            let retained: Bool
            let staged: [(ResourcePath, Revision)]
            do {
                try layout(directory)
                try ensurePrivateStorage(directory)
                retained = try !children(TransactionLayout.backupDirectory(directory)).isEmpty
                staged = try children(staging).map { try ($0.path, NativeObservation.snapshot($0.path).revision) }
            } catch let error as TargetError where error.errno == nil || error.errno == ENOTSUP {
                throw unrecognized
            }
            guard !retained else { throw unrecognized }
            for (path, revision) in staged {
                try NativeTransactionIO.destroy(path, revision: revision)
            }
            try removeDirectories(directory, ignoringFailures: false)
        }
        try StateRecords.delete(
            store, key: StateKey.resource(preparation.resource.destination, .preparation), expected: preparation,
        )
    }

    private static func modified(_ directory: ResourcePath) throws -> timespec {
        guard let metadata = try metadata(directory) else { throw nativeIO(ENOENT, path: directory) }
        return metadata.st_mtimespec
    }

    private static func requireUnchanged(_ path: ResourcePath, _ revision: Revision, since boundary: timespec) throws {
        for node in revision.nodes {
            let selected = try node.path.isEmpty ? path : appendPath(path, node.path)
            var metadata = stat()
            guard try NativeFilesystem.withName(selected.platformBytes, { lstat($0, &metadata) }) == 0 else {
                let code = errno
                if code == ENOENT {
                    throw nativeFailure(.concurrentChange, "path changed during inspection", selected)
                }
                throw nativeIO(code, path: selected)
            }
            if changedAfter(boundary: boundary, modified: metadata.st_mtimespec, born: metadata.st_birthtimespec) {
                throw nativeFailure(.recoveryNeeded, "destination revision changed after preparation", selected)
            }
        }
    }
}
