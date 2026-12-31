import Darwin
import Foundation

package enum NativeTransactionBudget {
    package static func validate(_ plan: ResourcePlan) throws {
        let destination = plan.resource.destination
        guard plan.before != plan.after || plan.previous != plan.receipt else { return }
        guard plan.previous?.transactionID != plan.receipt.transactionID else {
            throw nativeFailure(.invalidState, "transaction requires a fresh receipt identity", destination)
        }
        try validateRevision(plan.before, destination: destination)
        try validateRevision(plan.after, destination: destination)
        let journal = try boundedJournal(plan)
        let receiptBytes = try StateCodec.encode(journal.receipt).count
        let journalBytes = try StateCodec.encode(journal).count
        let storage = try (journal.container?.created ?? []) + journal.moves(plan.transactionDirectory)
            .filter(\.changed).flatMap { $0.staged.nodes + $0.before.nodes }
        let nodes = storage.count + 3
        let total = storage.reduce(0) { $0 + ($1.data?.count ?? 0) } + receiptBytes + journalBytes
        guard nodes <= NativeLimits.default.maximumNodes,
              storage.allSatisfy({ depth($0.path) + 2 <= NativeLimits.default.maximumDepth })
        else {
            throw nativeIO(ENOTSUP, message: "transaction storage exceeds the node limit", path: destination)
        }
        guard total <= NativeLimits.default.maximumTotalBytes else {
            throw nativeIO(ENOTSUP, message: "transaction storage exceeds the byte limit", path: destination)
        }
    }

    package static func validateRevision(_ revision: Revision, destination: ResourcePath) throws {
        let limits = NativeLimits.default
        guard revision.nodes.count <= limits.maximumNodes,
              revision.nodes.allSatisfy({ depth($0.path) <= limits.maximumDepth })
        else { throw nativeIO(ENOTSUP, message: "resource exceeds the node limit", path: destination) }
        guard revision.nodes.allSatisfy({ ($0.data?.count ?? 0) <= limits.maximumFileBytes }),
              revision.nodes.reduce(0, { $0 + ($1.data?.count ?? 0) }) <= limits.maximumTotalBytes
        else { throw nativeIO(ENOTSUP, message: "resource exceeds the byte limit", path: destination) }
        for node in revision.nodes {
            let selected = try node.path.isEmpty ? destination : appendPath(destination, node.path)
            guard node.uid.uint32 != nil, node.gid.uint32 != nil, let mode = node.mode.uint32 else {
                throw nativeIO(ENOTSUP, message: "resource metadata cannot be preserved", path: selected)
            }
            if node.data == nil, mode & 0o700 != 0o700 {
                throw nativeIO(ENOTSUP, message: "directory mode cannot support transaction storage and cleanup",
                               path: selected)
            }
        }
    }

    private static func depth(_ path: String) -> Int {
        path.isEmpty ? 0 : path.split(separator: "/").count
    }

    private static func boundedJournal(_ plan: ResourcePlan) throws -> JournalRecord {
        let ancestors = try boundedAncestors(plan)
        guard plan.resource.kind == .skillContainer else {
            let staged = try plan.before == plan.after ? plan.before : boundedRevision(plan.after)
            return try .resource(Journal(
                resource: plan.resource, previous: plan.previous, receipt: plan.receipt,
                before: plan.before, staged: staged, published: staged, backup: plan.before, ancestors: ancestors,
            ))
        }
        return try .container(plan.containerJournal(
            created: plan.createdDirectories.map(boundedNode),
            staged: plan.selectors.map { selector in
                let before = try plan.before.subtree(selector)
                let after = try plan.after.subtree(selector)
                return try before == after ? before : boundedRevision(after)
            },
            ancestors: ancestors,
        ))
    }

    private static func boundedNode(_ node: Node) throws -> Node {
        try Node(path: node.path, data: node.data, mode: node.mode, uid: node.uid, gid: node.gid,
                 device: Count(UInt64(UInt32.max)), inode: Count(UInt64.max), security: node.security)
    }

    private static func boundedRevision(_ revision: Revision) throws -> Revision {
        try Revision(nodes: revision.nodes.map(boundedNode))
    }

    private static func boundedAncestors(_ plan: ResourcePlan) throws -> [Ancestor] {
        let directory = plan.transactionDirectory
        let synthetic = try TransactionLayout.directories(directory)
            .filter { selected in !plan.ancestors.contains { $0.path == selected } }
            .map { selected in
                try Ancestor(
                    path: selected, device: Count(UInt64(UInt32.max)), inode: Count(UInt64.max), mode: 0o700,
                    uid: Count(UInt64(geteuid())), gid: Count(UInt64(getegid())),
                    security: JSONWriter.canonicalData(.object([
                        ("acl", .string("")), ("flags", .number("0")),
                        ("schema_version", .number("1")), ("xattrs", .array([])),
                    ])),
                )
            }
        return plan.ancestors + synthetic
    }
}
