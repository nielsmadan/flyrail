import Foundation

package func outermost(_ selectors: [String]) -> [String] {
    let ordered = Set(selectors).sorted(by: utf8Less)
    return ordered.filter { selector in !ordered.contains { isBelow(selector, $0) } }
}

package func isBelow(_ path: String, _ ancestor: String) -> Bool {
    path.utf8.starts(with: (ancestor + "/").utf8)
}

package func isWithin(_ path: String, _ selectors: [String]) -> Bool {
    selectors.contains { exactTextEqual(path, $0) || isBelow(path, $0) }
}

package func leadsTo(_ path: String, _ selectors: [String]) -> Bool {
    selectors.contains { path.isEmpty || isBelow($0, path) }
}

package extension Node {
    func moved(to path: String) throws -> Node {
        try Node(path: path, data: data, mode: mode, uid: uid, gid: gid, device: device, inode: inode,
                 security: security)
    }
}

package extension Revision {
    func subtree(_ selector: String) throws -> Revision {
        let prefix = selector.utf8.count + 1
        return try Revision(nodes: nodes.filter { isWithin($0.path, [selector]) }.map {
            try $0.moved(to: String(decoding: $0.path.utf8.dropFirst(prefix), as: UTF8.self))
        })
    }
}

package struct SubtreeChange: Sendable, Hashable {
    package let path: String
    package let before: Revision
    package let staged: Revision
    package let published: Revision
    package let backup: Revision

    package init(path: String, before: Revision, staged: Revision, published: Revision, backup: Revision) throws {
        try validateRelativePath(path, label: "subtree change")
        try requireCompleteContent(before: before, staged: staged, published: published, backup: backup)
        self.path = path
        self.before = before
        self.staged = staged
        self.published = published
        self.backup = backup
    }
}

package struct SubtreeJournal: Sendable, Hashable {
    package let resource: ResourceRef
    package let previous: Receipt?
    package let receipt: Receipt
    package let changes: [SubtreeChange]
    package let created: [Node]
    package let pruned: [Node]
    package let ancestors: [Ancestor]
    package let schemaVersion: Int

    package init(
        resource: ResourceRef, previous: Receipt?, receipt: Receipt, changes: [SubtreeChange],
        created: [Node], pruned: [Node], ancestors: [Ancestor], schemaVersion: Int = 1,
    ) throws {
        try requireJournalReceipts(resource, previous: previous, receipt: receipt)
        guard resource.kind == .skillContainer else {
            throw FlyrailValueError("subtree journal requires a skill container")
        }
        guard schemaVersion == 1 else { throw FlyrailValueError("subtree journal schema must be 1") }
        let selected = changes.map(\.path)
        guard ascending(selected), outermost(selected.map(portablePathKey)).count == selected.count else {
            throw FlyrailValueError("subtree changes must be ordered and disjoint")
        }
        for directories in [created, pruned] {
            guard ascending(directories.map(\.path)),
                  directories.allSatisfy({ $0.data == nil && !isWithin($0.path, selected) })
            else {
                throw FlyrailValueError("journal directories must be ordered and outside subtree changes")
            }
        }
        guard Set(created.map(\.path)).isDisjoint(with: pruned.map(\.path)) else {
            throw FlyrailValueError("journal cannot create and prune the same directory")
        }
        self.resource = resource
        self.previous = previous
        self.receipt = receipt
        self.changes = changes
        self.created = created
        self.pruned = pruned
        self.ancestors = ancestors
        self.schemaVersion = schemaVersion
    }
}

private func ascending(_ paths: [String]) -> Bool {
    zip(paths, paths.dropFirst()).allSatisfy(utf8Less)
}

package enum JournalRecord: Sendable, Hashable {
    case resource(Journal)
    case container(SubtreeJournal)

    package var resource: ResourceRef {
        switch self {
        case let .resource(journal): journal.resource
        case let .container(journal): journal.resource
        }
    }

    package var previous: Receipt? {
        switch self {
        case let .resource(journal): journal.previous
        case let .container(journal): journal.previous
        }
    }

    package var receipt: Receipt {
        switch self {
        case let .resource(journal): journal.receipt
        case let .container(journal): journal.receipt
        }
    }

    package var ancestors: [Ancestor] {
        switch self {
        case let .resource(journal): journal.ancestors
        case let .container(journal): journal.ancestors
        }
    }

    package var container: SubtreeJournal? {
        if case let .container(journal) = self {
            return journal
        }
        return nil
    }
}

extension SubtreeChange: StateCodable {
    package func stateRecord() throws -> JSONValue {
        try StateCodec.record("SubtreeChange", [
            ("path", .string(path)), ("before", before.stateRecord()), ("staged", staged.stateRecord()),
            ("published", published.stateRecord()), ("backup", backup.stateRecord()),
        ])
    }

    package static func fromState(_ value: JSONValue) throws -> Self {
        let fields = try StateFields(value, tag: "SubtreeChange", names: [
            "path", "before", "staged", "published", "backup",
        ])
        return try Self(
            path: fields.text("path"), before: fields.decode("before"), staged: fields.decode("staged"),
            published: fields.decode("published"), backup: fields.decode("backup"),
        )
    }
}

extension SubtreeJournal: StateCodable {
    package func stateRecord() throws -> JSONValue {
        try StateCodec.record("SubtreeJournal", [
            ("resource", resource.stateRecord()), ("previous", StateCodec.optional(previous)),
            ("receipt", receipt.stateRecord()), ("changes", StateCodec.sequence(changes)),
            ("created", StateCodec.sequence(created)), ("pruned", StateCodec.sequence(pruned)),
            ("ancestors", StateCodec.sequence(ancestors)), ("schema_version", .number(String(schemaVersion))),
        ])
    }

    package static func fromState(_ value: JSONValue) throws -> Self {
        let fields = try StateFields(value, tag: "SubtreeJournal", names: [
            "resource", "previous", "receipt", "changes", "created", "pruned", "ancestors", "schema_version",
        ])
        guard try fields.raw("schema_version").signedInteger == 1 else {
            throw FlyrailValueError("subtree journal schema must be 1")
        }
        return try Self(
            resource: fields.decode("resource"), previous: fields.optional("previous"),
            receipt: fields.decode("receipt"), changes: fields.sequence("changes"),
            created: fields.sequence("created"), pruned: fields.sequence("pruned"),
            ancestors: fields.sequence("ancestors"),
        )
    }
}

extension JournalRecord: StateCodable {
    package func stateRecord() throws -> JSONValue {
        switch self {
        case let .resource(journal): try journal.stateRecord()
        case let .container(journal): try journal.stateRecord()
        }
    }

    package static func fromState(_ value: JSONValue) throws -> Self {
        stateRecordTag(value) == "SubtreeJournal"
            ? try .container(SubtreeJournal.fromState(value))
            : try .resource(Journal.fromState(value))
    }
}
