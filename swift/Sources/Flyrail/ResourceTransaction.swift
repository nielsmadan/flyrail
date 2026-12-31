import Darwin
import Foundation

package struct NativeSimulatedCrash: Error, Sendable, Equatable {
    package let boundary: String

    package init(_ boundary: String) {
        self.boundary = boundary
    }
}

package enum ResourceTransaction {
    package static let boundaries = [
        "resource-precondition", "index-require", "guard-lookup", "preparation", "directory", "stage-node", "staged",
        "journal", "prepare", "backup-move", "backup", "rename", "staging", "publish", "publish-receipt", "receipt",
        "receipt-reread", "receipt-committed", "cleanup-node", "cleanup", "rollback-stage", "rollback-backup",
        "rollback", "index-completion",
    ]
    package static let recoveryBoundaries = ["rollback-stage", "rollback-backup", "rollback"]

    package static func planAncestors(
        destination: ResourcePath, directory: ResourcePath, subtrees: [ResourcePath] = [],
    ) throws -> [Ancestor] {
        try union([destination] + subtrees + [TransactionLayout.stagingDirectory(directory)])
    }

    package static func planAncestors(
        _ resource: ResourceRef, selectors: [String], before: Revision, directory: ResourcePath,
    ) throws -> [Ancestor] {
        try planAncestors(
            destination: resource.destination, directory: directory,
            subtrees: subtreePaths(resource, selectors: selectors, before: before),
        )
    }

    package static func planAncestors(_ plan: ResourcePlan) throws -> [Ancestor] {
        try planAncestors(
            plan.resource, selectors: plan.selectors, before: plan.before, directory: plan.transactionDirectory,
        )
    }

    package static func journalAncestors(
        destination: ResourcePath, directory: ResourcePath, subtrees: [ResourcePath] = [],
    ) throws -> [Ancestor] {
        let resources = try TransactionLayout.resources(directory)
        return try union([destination] + subtrees + [resources.staged, resources.backup])
    }

    private static func subtreePaths(
        _ resource: ResourceRef, selectors: [String], before: Revision,
    ) throws -> [ResourcePath] {
        guard resource.kind == .skillContainer, before.data == nil else { return [] }
        return try selectors.map { try appendPath(resource.destination, $0) }
    }

    package static func prepare(
        _ plan: ResourcePlan, store: any StateStore, seam: NativeTransactionSeam = .none,
    ) throws -> JournalRecord {
        let resource = plan.resource
        let destination = resource.destination
        let directory = plan.transactionDirectory
        guard NativeTransactionDirectory.recognized(
            store: store, destination: destination, transactionID: plan.receipt.transactionID, directory: directory,
        ) else {
            throw TargetError(code: .invalidState, message: "planned transaction directory is not recognized")
        }
        guard try planAncestors(plan) == plan.ancestors else {
            throw nativeFailure(.concurrentChange, "resource ancestor changed", destination)
        }
        try NativeObservation.requireResource(resource, selectors: plan.selectors, revision: plan.before)
        if plan.requireExisting, plan.before.nodes.isEmpty {
            throw nativeFailure(.concurrentChange, "required existing resource disappeared", destination)
        }
        guard try StateRecords.receipt(store, destination) == plan.previous else {
            throw nativeFailure(.concurrentChange, "receipt changed during preparation", destination)
        }
        if let retained = try records(resource, store: store).preparation {
            throw nativeFailure(.recoveryNeeded, "transaction record retained", retained.directory)
        }
        let preparation: Preparation
        do {
            preparation = try Preparation(
                resource: resource, transactionID: plan.receipt.transactionID, directory: directory,
            )
        } catch let error as FlyrailValueError {
            throw nativeFailure(.invalidState, error.message, destination)
        }
        try StateRecords.write(
            store, key: StateKey.resource(destination, .preparation), value: preparation, expected: nil,
        )
        try seam("preparation")
        if try NativeFilesystem.withName(directory.platformBytes, { Darwin.mkdir($0, 0o700) }) != 0 {
            let code = errno
            release(preparation, store: store)
            if code == EEXIST {
                throw nativeFailure(.recoveryNeeded, "unrecognized transaction data retained", directory)
            }
            throw nativeIO(code, path: directory)
        }
        var staged: [(path: ResourcePath, revision: Revision)] = []
        let journal: JournalRecord
        do {
            let ancestors = try storage(plan)
            try seam("directory")
            let prepared = try stagedJournal(plan, ancestors: ancestors, written: &staged, seam: seam)
            try validateAncestors(prepared, store: store, directory: directory)
            try NativeObservation.requireResource(resource, selectors: plan.selectors, revision: plan.before)
            try record(prepared, directory: directory, store: store, seam: seam)
            journal = prepared
        } catch let crash as NativeSimulatedCrash {
            throw crash
        } catch {
            discard(directory, staged: staged)
            if absent(directory) {
                release(preparation, store: store)
            }
            throw error
        }
        try seam("prepare")
        return journal
    }

    package static func publish(
        _ journal: JournalRecord, store: any StateStore, seam: NativeTransactionSeam = .none,
        committed: () -> Void = {},
    ) throws {
        let directory = try transactionDirectory(journal, store: store)
        let moves = try journal.moves(directory)
        try requireJournal(journal, store: store, directory: directory)
        try validateAncestors(journal, store: store, directory: directory)
        for item in moves {
            try NativeObservation.requireRevision(item.destination, item.before)
        }
        if let container = journal.container {
            try publishCreated(container, directory: directory, seam: seam)
        }
        for item in moves where item.changed {
            try publish(item, seam: seam) { try requireAncestors(journal, directory: directory) }
        }
        try seam("publish")
        try validateAncestors(journal, store: store, directory: directory)
        for item in moves {
            try NativeObservation.requireRevision(item.destination, item.published)
        }
        try publishReceipt(journal, store: store, seam: seam, committed: committed)
    }

    private static func publish(
        _ item: ResourceMove, seam: NativeTransactionSeam, recheck: () throws -> Void,
    ) throws {
        try NativeObservation.requireRevision(item.stage, item.staged)
        if !item.before.nodes.isEmpty {
            try seam("backup-move")
            try recheck()
            try NativeTransactionIO.move(item.destination, to: item.vault, revision: item.backup)
            try seam("backup")
            try seam("rename")
            try NativeObservation.requireRevision(item.vault, item.backup)
        }
        if !item.staged.nodes.isEmpty {
            try seam("staging")
            try seam("rename")
            try recheck()
            try NativeTransactionIO.move(item.stage, to: item.destination, revision: item.staged)
        }
        try NativeObservation.requireRevision(item.destination, item.published)
    }

    package static func publishReceipt(
        _ journal: JournalRecord, store: any StateStore, seam: NativeTransactionSeam = .none,
        committed: () -> Void = {},
    ) throws {
        try seam("publish-receipt")
        let directory = try transactionDirectory(journal, store: store)
        try requireJournal(journal, store: store, directory: directory)
        try layout(directory, journal: journal)
        try validateAncestors(journal, store: store, directory: directory)
        let empty = try Revision()
        for item in try journal.moves(directory) {
            try NativeObservation.requireRevision(item.stage, empty)
            try NativeObservation.requireRevision(item.destination, item.published)
            try NativeObservation.requireRevision(item.vault, item.changed ? item.backup : empty)
        }
        guard try StateRecords.receipt(store, journal.resource.destination) == journal.previous else {
            throw nativeFailure(.concurrentChange, "receipt changed before commit", journal.resource.destination)
        }
        try seam("receipt")
        try StateRecords.write(
            store, key: StateKey.resource(journal.resource.destination, .receipt), value: journal.receipt,
            expected: journal.previous,
        )
        committed()
        try seam("receipt-reread")
        try seam("receipt-committed")
    }

    package static func cleanup(
        _ journal: JournalRecord, store: any StateStore, seam: NativeTransactionSeam = .none,
    ) throws {
        let preparation = try preparation(for: journal, store: store)
        let directory = preparation.directory
        try requireJournal(journal, store: store, directory: directory)
        try layout(directory, journal: journal)
        try validateAncestors(journal, store: store, directory: directory, settled: true)
        let moves = try journal.moves(directory)
        for item in moves {
            try clean(item.vault, expected: [item.backup, item.before], seam: seam)
        }
        if let container = journal.container {
            let removedBackup = try removeDirectory(
                TransactionLayout.backupDirectory(directory), ignoringFailures: false,
            )
            let committed: Bool? = try removedBackup
                ? StateRecords.receipt(store, journal.resource.destination) == journal.receipt
                : nil
            try cleanDirectories(container, directory: directory, committed: committed, seam: seam)
        }
        for item in moves {
            try clean(item.stage, expected: [item.staged, item.published], seam: seam)
        }
        try removeDirectories(directory, ignoringFailures: false)
        try seam("cleanup")
        try StateRecords.delete(
            store,
            key: StateKey.resource(journal.resource.destination, .journal),
            expected: journal,
        )
        try StateRecords.delete(
            store, key: StateKey.resource(journal.resource.destination, .preparation), expected: preparation,
        )
    }

    static func clean(_ path: ResourcePath, expected: [Revision], seam: NativeTransactionSeam) throws {
        let current = try NativeObservation.snapshot(path).revision
        guard !current.nodes.isEmpty else { return }
        guard expected.contains(where: { current.nodes == Array($0.nodes.prefix(current.nodes.count)) }) else {
            throw nativeFailure(.recoveryNeeded, "unexpected cleanup revision", path)
        }
        try NativeTransactionIO.destroy(path, revision: current, seam: seam)
    }

    package static func transactionDirectory(_ journal: JournalRecord, store: any StateStore) throws -> ResourcePath {
        try preparation(for: journal, store: store).directory
    }

    private static func union(_ paths: [ResourcePath]) throws -> [Ancestor] {
        var result: [Ancestor] = []
        var visited: Set<ResourcePath?> = []
        for path in paths where visited.insert(parentPath(path)).inserted {
            for item in try NativeObservation.ancestors(path) where !result.contains(item) {
                result.append(item)
            }
        }
        return result
    }

    private static func record(
        _ journal: JournalRecord, directory: ResourcePath, store: any StateStore, seam: NativeTransactionSeam,
    ) throws {
        var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_NOW)), timespec(tv_sec: 0, tv_nsec: Int(UTIME_NOW))]
        guard try NativeFilesystem.withName(directory.platformBytes, { utimensat(AT_FDCWD, $0, &times, 0) }) == 0 else {
            throw nativeIO(errno, path: directory)
        }
        try seam("journal")
        try StateRecords.write(
            store, key: StateKey.resource(journal.resource.destination, .journal), value: journal, expected: nil,
        )
    }

    private static func storage(_ plan: ResourcePlan) throws -> [Ancestor] {
        let destination = plan.resource.destination
        let directory = plan.transactionDirectory
        try ensurePrivate(directory)
        let created = try TransactionLayout.directories(directory)
        var storage: [(ResourcePath, Revision)] = []
        for path in created.dropFirst() {
            guard try NativeFilesystem.withName(path.platformBytes, { Darwin.mkdir($0, 0o700) }) == 0 else {
                throw nativeIO(errno, path: path)
            }
            let expected = try NativeObservation.snapshot(path).revision
            try ensurePrivate(path)
            storage.append((path, expected))
        }
        let ancestors = try journalAncestors(
            destination: destination, directory: directory,
            subtrees: subtreePaths(plan.resource, selectors: plan.selectors, before: plan.before),
        )
        for (path, expected) in storage {
            try NativeObservation.requireRevision(path, expected)
        }
        guard ancestors.filter({ !created.contains($0.path) }) == plan.ancestors else {
            throw nativeFailure(.concurrentChange, "resource ancestor changed", destination)
        }
        return ancestors
    }

    private static func stagedJournal(
        _ plan: ResourcePlan, ancestors: [Ancestor], written: inout [(path: ResourcePath, revision: Revision)],
        seam: NativeTransactionSeam,
    ) throws -> JournalRecord {
        do {
            guard plan.resource.kind != .skillContainer else {
                return try .container(prepareContainer(plan, ancestors: ancestors, written: &written, seam: seam))
            }
            var staged = plan.before
            if plan.after != plan.before {
                let path = try TransactionLayout.resources(plan.transactionDirectory).staged
                staged = try NativeTransactionIO.writeRevision(path, revision: plan.after, seam: seam)
                written.append((path, staged))
                try seam("staged")
            }
            return try .resource(Journal(
                resource: plan.resource, previous: plan.previous, receipt: plan.receipt, before: plan.before,
                staged: staged, published: staged, backup: plan.before, ancestors: ancestors,
            ))
        } catch let error as FlyrailValueError {
            throw nativeFailure(.invalidState, error.message, plan.resource.destination)
        }
    }

    private static func discard(_ directory: ResourcePath, staged: [(path: ResourcePath, revision: Revision)]) {
        do {
            for (path, revision) in staged {
                let current = try NativeObservation.snapshot(path).revision
                if !current.nodes.isEmpty, current == revision {
                    try NativeTransactionIO.destroy(path, revision: current)
                }
            }
            try removeDirectories(directory, ignoringFailures: true)
        } catch {
            return
        }
    }

    private static func release(_ preparation: Preparation, store: any StateStore) {
        let destination = preparation.resource.destination
        do {
            guard try StateRecords.raw(store, key: StateKey.resource(destination, .journal)) == nil else { return }
            try StateRecords.delete(store, key: StateKey.resource(destination, .preparation), expected: preparation)
        } catch {
            return
        }
    }

    private static func requireJournal(
        _ journal: JournalRecord, store: any StateStore, directory: ResourcePath,
    ) throws {
        guard try StateRecords.journal(store, journal.resource) == journal else {
            throw nativeFailure(.recoveryNeeded, "transaction record changed", directory)
        }
    }
}

extension ResourceTransaction {
    static func records(
        _ resource: ResourceRef, store: any StateStore,
    ) throws -> (preparation: Preparation?, journal: JournalRecord?) {
        let preparation = try StateRecords.preparation(store, resource.destination)
        if let preparation, !known(preparation, store: store), !absent(preparation.directory) {
            throw unrecognizedDirectory(store)
        }
        let journal = try StateRecords.journal(store, resource)
        if let journal {
            _ = try matching(recognized(preparation, store: store), journal: journal, store: store)
        }
        return (preparation, journal)
    }

    static func preparation(for journal: JournalRecord, store: any StateStore) throws -> Preparation {
        let preparation = try StateRecords.preparation(store, journal.resource.destination)
        return try matching(recognized(preparation, store: store), journal: journal, store: store)
    }

    static func known(_ preparation: Preparation, store: any StateStore) -> Bool {
        NativeTransactionDirectory.recognized(
            store: store, destination: preparation.resource.destination, transactionID: preparation.transactionID,
            directory: preparation.directory,
        )
    }

    static func unrecognizedDirectory(_ store: any StateStore) -> TargetError {
        StateRecords.failure(store, .recoveryNeeded, "transaction record names an unrecognized directory")
    }

    static func layout(_ directory: ResourcePath, journal: JournalRecord? = nil) throws {
        let known = try journal.map { try entryPaths($0, directory: directory) }
        try NativeAuthority.managedSpelling(directory)
        for child in try children(directory) {
            guard [TransactionLayout.staging, TransactionLayout.backup]
                .contains(String(decoding: child.name, as: UTF8.self))
            else {
                throw nativeFailure(.recoveryNeeded, "unknown transaction data", child.path)
            }
            guard let metadata = try metadata(child.path) else { throw nativeIO(ENOENT, path: child.path) }
            try NativeFilesystem.ordinary(metadata, path: child.path)
            guard metadata.st_mode & S_IFMT == S_IFDIR else {
                throw nativeFailure(.unsafePath, "expected a directory", child.path)
            }
            guard try children(child.path).allSatisfy({
                known?.contains($0.path) ?? TransactionLayout.recognizes($0.name)
            }) else {
                throw nativeFailure(.recoveryNeeded, "unknown transaction data", child.path)
            }
        }
    }

    private static func entryPaths(_ journal: JournalRecord, directory: ResourcePath) throws -> Set<ResourcePath> {
        let created = try (journal.container?.created ?? []).indices.map {
            try TransactionLayout.createdDirectory(directory, index: $0)
        }
        return try Set(journal.moves(directory).flatMap { [$0.stage, $0.vault] } + created)
    }

    static func requireAncestors(
        _ journal: JournalRecord, directory: ResourcePath, settled: Bool = false,
    ) throws {
        let destination = journal.resource.destination
        var subtrees: [ResourcePath] = []
        var created: Set<ResourcePath> = []
        if !settled, let container = journal.container {
            subtrees = try container.changes.map { try appendPath(destination, $0.path) }
            created = try createdAncestors(container, directory: directory)
        }
        let current = try Set(journalAncestors(destination: destination, directory: directory, subtrees: subtrees)
            .filter { !created.contains($0.path) })
        let retained = Set(journal.ancestors.filter {
            current.contains($0) ||
                !(contains(directory, $0.path) || (settled && contains(destination, $0.path)))
        })
        guard current == retained else {
            throw nativeFailure(.concurrentChange, "resource ancestor changed", destination)
        }
    }

    static func validateAncestors(
        _ journal: JournalRecord, store: any StateStore, directory: ResourcePath, settled: Bool = false,
    ) throws {
        try requireAncestors(journal, directory: directory, settled: settled)
        try ensurePrivateStorage(directory)
        guard !settled || journal.resource.kind != .skillContainer else { return }
        let conflicts: [ResourcePath] = switch journal {
        case let .resource(journal):
            try ResourceAdmission.hierarchyConflicts(
                ResourceAdmission.checkedAuthority(journal.resource), store: store,
                wholeTree: journal.resource.kind != .document,
            )
        case let .container(journal):
            try ResourceAdmission.fences(
                journal.resource, store: store, selectors: journal.changes.map(\.path),
            )
        }
        if let first = conflicts.first {
            throw nativeFailure(.conflict, "resource hierarchy reservation changed", first)
        }
    }

    static func removeDirectories(_ directory: ResourcePath, ignoringFailures: Bool) throws {
        for path in try TransactionLayout.directories(directory).dropFirst() + [directory] {
            try removeDirectory(path, ignoringFailures: ignoringFailures)
        }
    }

    @discardableResult
    private static func removeDirectory(_ path: ResourcePath, ignoringFailures: Bool) throws -> Bool {
        guard try NativeFilesystem.withName(path.platformBytes, { Darwin.rmdir($0) }) != 0 else { return true }
        let code = errno
        if code != ENOENT, !ignoringFailures {
            throw nativeIO(code, path: path)
        }
        return false
    }

    static func ensurePrivateStorage(_ directory: ResourcePath) throws {
        for path in try TransactionLayout.directories(directory).filter(pathExists) {
            try ensurePrivate(path)
        }
    }

    static func ensurePrivate(_ path: ResourcePath) throws {
        guard let parent = try NativeFilesystem.parent(path) else { throw nativeIO(ENOENT, path: path) }
        let descriptor = try NativeFilesystem.open(
            parent.descriptor.raw,
            name: parent.name,
            directory: true,
            path: path,
        )
        try NativeSecurity.ensurePrivate(descriptor, path: path)
    }

    static func metadata(_ path: ResourcePath) throws -> stat? {
        var result = stat()
        guard try NativeFilesystem.withName(path.platformBytes, { lstat($0, &result) }) == 0 else {
            let code = errno
            guard code == ENOENT || code == ENOTDIR else { throw nativeIO(code, path: path) }
            return nil
        }
        return result
    }

    static func pathExists(_ path: ResourcePath) throws -> Bool {
        try metadata(path) != nil
    }

    private static func absent(_ path: ResourcePath) -> Bool {
        var result = stat()
        return (try? NativeFilesystem.withName(path.platformBytes) { lstat($0, &result) == 0 ? 0 : errno }) == ENOENT
    }

    private static func recognized(_ preparation: Preparation?, store: any StateStore) throws -> Preparation? {
        if let preparation, !known(preparation, store: store) {
            throw unrecognizedDirectory(store)
        }
        return preparation
    }

    private static func matching(
        _ preparation: Preparation?, journal: JournalRecord, store: any StateStore,
    ) throws -> Preparation {
        guard let preparation, preparation.resource == journal.resource,
              preparation.transactionID == journal.receipt.transactionID
        else {
            throw StateRecords.failure(store, .invalidState, "transaction record has no matching preparation")
        }
        return preparation
    }

    static func contains(_ directory: ResourcePath, _ path: ResourcePath) -> Bool {
        path == directory || path.platformBytes.starts(with: directory.platformBytes + [47])
    }

    static func children(_ directory: ResourcePath) throws -> [(name: [UInt8], path: ResourcePath)] {
        let raw = try NativeFilesystem.withName(directory.platformBytes) {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard raw >= 0 else {
            let code = errno
            guard code == ENOENT else { throw nativeIO(code, path: directory) }
            return []
        }
        let descriptor = NativeDescriptor(raw)
        return try NativeFilesystem.names(descriptor, path: directory).map {
            try ($0, NativeFilesystem.child(directory, $0))
        }
    }
}

package enum TransactionLayout {
    package static let staging = "staging"
    package static let backup = "backup"
    package static let resource = "resource"

    package static func stagingDirectory(_ directory: ResourcePath) throws -> ResourcePath {
        try appendPath(directory, staging)
    }

    package static func backupDirectory(_ directory: ResourcePath) throws -> ResourcePath {
        try appendPath(directory, backup)
    }

    package static func directories(_ directory: ResourcePath) throws -> [ResourcePath] {
        try [directory, stagingDirectory(directory), backupDirectory(directory)]
    }

    package static func resources(_ directory: ResourcePath) throws -> (staged: ResourcePath, backup: ResourcePath) {
        try (appendPath(directory, "\(staging)/\(resource)"), appendPath(directory, "\(backup)/\(resource)"))
    }

    package static func subtrees(
        _ directory: ResourcePath, index: Int,
    ) throws -> (staged: ResourcePath, backup: ResourcePath) {
        try (appendPath(directory, "\(staging)/subtree-\(index)"), appendPath(directory, "\(backup)/subtree-\(index)"))
    }

    package static func createdDirectory(_ directory: ResourcePath, index: Int) throws -> ResourcePath {
        try appendPath(directory, "\(staging)/directory-\(index)")
    }

    package static func recognizes(_ name: [UInt8]) -> Bool {
        if name == Array(resource.utf8) {
            return true
        }
        return ["subtree-", "directory-"].contains { prefix in
            let digits = name.dropFirst(prefix.utf8.count)
            return name.starts(with: prefix.utf8) && !digits.isEmpty && digits
                .allSatisfy { (48 ... 57).contains($0) } &&
                (digits.count == 1 || digits.first != 48)
        }
    }
}
