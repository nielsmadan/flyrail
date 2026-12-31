import Darwin
@testable import Flyrail
import Foundation
import Testing

private enum TreeEntry: Decodable, Equatable {
    case emptyDirectory
    case file(String)
    case link(String)

    private enum CodingKeys: String, CodingKey {
        case link
    }

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() {
            self = .emptyDirectory
        } else if let text = try? value.decode(String.self) {
            self = .file(text)
        } else {
            self = try .link(decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .link))
        }
    }
}

private typealias Tree = [String: TreeEntry]

private protocol NamedVector: Decodable, Sendable, CustomTestStringConvertible {
    var name: String { get }
}

extension NamedVector {
    var testDescription: String {
        name
    }
}

private struct RecordVector: NamedVector {
    let name: String
    let valid: Bool
    let utf8: String
}

private struct LifecycleVector: NamedVector {
    struct Install: Decodable {
        let bundle: String
        let version: String
        let skills: [String: String]
    }

    struct Remove: Decodable {
        let bundle: String
    }

    struct Step: Decodable {
        let install: Install?
        let remove: Remove?
        let write: Tree?
        let delete: [String]?
        let unreadable: [String]?
        let inspect: String?
        let current: Bool?
        let status: String?
        let code: String?
        let tree: Tree?
    }

    let name: String
    let tree: Tree
    let kept: [String]
    let identity: [String]
    let unreadable: [String]?
    let steps: [Step]
}

private struct ExpectedRecovery: Decodable {
    let status: String
    let code: String?
    let tree: Tree?
}

private struct Interruption {
    let committed: Bool
    var replaced: Tree = [:]
    var removed: [String] = []
    var cleaning: String?
    var unknown: Tree = [:]
    var touched: [String] = []
    var modes: [String: String] = [:]
    let disturbance: Tree
    let expected: ExpectedRecovery
}

private struct RecoveryVector: NamedVector {
    struct Directory: Decodable {
        let path: String
        let state: String
    }

    struct Change: Decodable {
        let path: String
        let before: String?
        let after: String?
        let state: String
    }

    let name: String
    let neighbors: Tree
    let created: [Directory]
    let pruned: [String]
    let changes: [Change]
    let committed: Bool
    let replaced: Tree
    let removed: [String]
    let cleaning: String?
    let unknown: Tree
    let touched: [String]
    let modes: [String: String]
    let disturbance: Tree
    let expected: ExpectedRecovery

    var interruption: Interruption {
        Interruption(
            committed: committed, replaced: replaced, removed: removed, cleaning: cleaning, unknown: unknown,
            touched: touched, modes: modes, disturbance: disturbance, expected: expected,
        )
    }
}

private struct PreparationVector: NamedVector {
    let name: String
    let staging: Tree
    let backup: Tree
    let expected: ExpectedRecovery
}

private struct WholeRecoveryVector: NamedVector {
    let name: String
    let before: Tree
    let after: Tree
    let state: String
    let committed: Bool
    let disturbance: Tree
    let expected: ExpectedRecovery
}

private struct ContainerVectors: Decodable {
    let records: [RecordVector]
    let lifecycles: [LifecycleVector]
    let recoveries: [RecoveryVector]
    let preparations: [PreparationVector]
    let wholeRecoveries: [WholeRecoveryVector]
}

private func containerVectors() throws -> ContainerVectors {
    let url = try #require(Bundle.module.url(
        forResource: "containers", withExtension: "json", subdirectory: "Fixtures",
    ))
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(ContainerVectors.self, from: Data(contentsOf: url))
}

private func located(_ root: ResourcePath, _ name: String) throws -> ResourcePath {
    try name.isEmpty || name == "." ? root : appendPath(root, name)
}

private func plant(_ root: ResourcePath, _ entries: Tree) throws {
    let files = FileManager.default
    for (name, entry) in entries.sorted(by: { $0.key < $1.key }) {
        let path = try located(root, name).displayString
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        try files.createDirectory(atPath: parent, withIntermediateDirectories: true)
        switch entry {
        case .emptyDirectory: try files.createDirectory(atPath: path, withIntermediateDirectories: true)
        case let .file(text): try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        case let .link(target): try files.createSymbolicLink(atPath: path, withDestinationPath: target)
        }
    }
}

private func lock(_ root: ResourcePath, _ names: [String]?) throws {
    for name in names ?? [] {
        try #require(chmod(located(root, name).displayString, 0) == 0)
    }
}

private func status(_ path: ResourcePath) -> stat? {
    var metadata = stat()
    return lstat(path.displayString, &metadata) == 0 ? metadata : nil
}

private func tree(_ root: ResourcePath, name: String = ".") throws -> Tree {
    let path = try located(root, name)
    guard let metadata = status(path) else { return [:] }
    switch metadata.st_mode & S_IFMT {
    case S_IFLNK:
        return try [name: .link(FileManager.default.destinationOfSymbolicLink(atPath: path.displayString))]
    case S_IFREG:
        return try [name: .file(String(contentsOfFile: path.displayString, encoding: .utf8))]
    default:
        let children = try FileManager.default.contentsOfDirectory(atPath: path.displayString)
        guard !children.isEmpty else { return [name: .emptyDirectory] }
        return try children.reduce(into: [:]) { result, child in
            try result.merge(tree(root, name: name == "." ? child : "\(name)/\(child)")) { first, _ in first }
        }
    }
}

private struct Signature: Equatable {
    let device: dev_t
    let inode: ino_t
    let seconds: Int
    let nanoseconds: Int
}

private func signatures(_ root: ResourcePath, _ names: [String], times: Bool) throws -> [String: Signature] {
    try Dictionary(uniqueKeysWithValues: names.map { name in
        let metadata = try #require(try status(located(root, name)), "\(name) is missing")
        return (name, Signature(
            device: metadata.st_dev, inode: metadata.st_ino,
            seconds: times ? metadata.st_mtimespec.tv_sec : 0,
            nanoseconds: times ? metadata.st_mtimespec.tv_nsec : 0,
        ))
    })
}

@Test(arguments: try containerVectors().records)
private func containerJournalRecords(_ vector: RecordVector) throws {
    let data = Data(vector.utf8.utf8)
    guard vector.valid else {
        #expect(throws: FlyrailValueError.self) { try StateCodec.decode(data, as: SubtreeJournal.self) }
        return
    }
    #expect(try StateCodec.encode(StateCodec.decode(data, as: SubtreeJournal.self)) == data)
    #expect(try StateCodec.transcode(data) == data)
}

@Test(arguments: try containerVectors().lifecycles)
private func containerLifecycles(_ vector: LifecycleVector) throws {
    let root = try NativeTestRoot()
    defer { try? root.cleanup() }
    let skills = try root.child("skills")
    try plant(skills, vector.tree)
    try lock(skills, vector.unreadable)
    let kept = try signatures(skills, vector.kept, times: true)
    let identity = try signatures(skills, vector.identity, times: false)
    for step in vector.steps {
        if let write = step.write {
            try plant(skills, write)
            try lock(skills, step.unreadable)
            continue
        }
        if let names = step.delete {
            for name in names {
                try FileManager.default.removeItem(atPath: located(skills, name).displayString)
            }
            continue
        }
        if let bundleID = step.inspect {
            #expect(try inspectInstallation(bundleID: bundleID, target: root.target()).isCurrent == step.current)
            continue
        }
        let result: InstallationResult
        if let request = step.install {
            let rendered = try RenderedBundle(artifacts: request.skills.map { selector, text in
                try RenderedArtifact(
                    id: selector.replacingOccurrences(of: "/", with: "-").lowercased(), family: .skills,
                    destination: skills,
                    content: .tree(TreeContent(entries: [BundleEntry(path: "SKILL.md", data: Data(text.utf8))])),
                    subtree: selector,
                )
            })
            result = try sync(
                bundle: transactionBundle(request.version, owner: request.bundle), rendered: rendered,
                target: root.target(),
            )
        } else {
            result = try remove(bundleID: #require(step.remove).bundle, target: root.target())
        }
        #expect(result.status.rawValue == step.status, "\(String(describing: result.error))")
        #expect(result.error?.code.rawValue == step.code)
        if let expected = step.tree {
            #expect(try tree(skills) == expected)
        }
        #expect(try signatures(skills, vector.kept, times: true) == kept)
        #expect(try signatures(skills, vector.identity, times: false) == identity)
    }
}

private struct RecoveryWorkspace {
    let files: NativeTestRoot
    let root: ResourcePath
    let origin: ResourcePath
    let ref: ResourceRef
    let previous: Receipt
    let receipt: Receipt
    let directory: ResourcePath

    init() throws {
        files = try NativeTestRoot()
        root = try files.child("skills")
        origin = try files.child("origin")
        ref = try ResourceRef(destination: root, kind: .skillContainer)
        previous = try Receipt(resource: ref, transactionID: String(repeating: "1", count: 32))
        receipt = try Receipt(resource: ref, transactionID: String(repeating: "2", count: 32))
        directory = try transactionPath(destination: root, transactionID: receipt.transactionID)
        try #require(mkdir(origin.displayString, 0o755) == 0)
        for path in try TransactionLayout.directories(directory) {
            try #require(mkdir(path.displayString, 0o700) == 0)
        }
    }

    func content(_ name: String, _ entries: Tree) throws -> (path: ResourcePath, revision: Revision) {
        let path = try appendPath(origin, name)
        try plant(path, entries)
        return try (path, NativeObservation.snapshot(path).revision)
    }

    func skill(_ name: String, _ text: String?) throws -> (path: ResourcePath, revision: Revision) {
        try content(name, text.map { ["SKILL.md": .file($0)] } ?? [:])
    }

    func rename(_ source: ResourcePath, _ destination: ResourcePath) throws {
        try #require(Darwin.rename(source.displayString, destination.displayString) == 0)
    }

    func place(
        _ state: String, destination: ResourcePath, storage: (staged: ResourcePath, backup: ResourcePath),
        before: (path: ResourcePath, revision: Revision), after: (path: ResourcePath, revision: Revision),
    ) throws -> (before: Revision, after: Revision) {
        if try before.revision.contentDigest == after.revision.contentDigest {
            if !before.revision.nodes.isEmpty {
                try rename(before.path, destination)
            }
            return (before.revision, before.revision)
        }
        if !before.revision.nodes.isEmpty, state != "lost" {
            try rename(before.path, state == "prepared" ? destination : storage.backup)
        }
        if !after.revision.nodes.isEmpty, state != "cleaned" {
            try rename(after.path, ["published", "lost"].contains(state) ? destination : storage.staged)
        }
        return (before.revision, after.revision)
    }

    func recover(_ journal: JournalRecord, _ interruption: Interruption) throws {
        let store = files.store
        let stored = interruption.committed ? receipt : previous
        try prepare()
        try StateRecords.write(store, key: StateKey.resource(root, .receipt), value: stored, expected: nil)
        try StateRecords.write(store, key: StateKey.resource(root, .journal), value: journal, expected: nil)
        try #require(utimes(directory.displayString, nil) == 0)
        let outside = try files.child("elsewhere")
        try plant(outside, ["namespace": .emptyDirectory])
        try disturb(interruption)
        for (path, mode) in interruption.modes {
            try #require(chmod(located(root, path).displayString, #require(mode_t(mode, radix: 8))) == 0)
        }
        do {
            defer {
                for path in interruption.modes.keys {
                    _ = try? chmod(located(root, path).displayString, 0o700)
                }
            }
            try check(journal, interruption.expected)
        }
        #expect(try tree(root) == interruption.expected.tree)
        #expect(try tree(outside) == ["namespace": .emptyDirectory])
        #expect(try storedReceipt(root, store: store) == stored)
    }

    func prepare() throws {
        try StateRecords.write(files.store, key: StateKey.resource(root, .authority), value: ref, expected: nil)
        try StateRecords.write(
            files.store, key: StateKey.resource(root, .preparation),
            value: Preparation(resource: ref, transactionID: receipt.transactionID, directory: directory),
            expected: nil,
        )
    }

    private func disturb(_ interruption: Interruption) throws {
        for (index, (path, entry)) in interruption.replaced.sorted(by: { $0.key < $1.key }).enumerated() {
            try rename(located(root, path), appendPath(origin, "replaced-\(index)"))
            try plant(root, [path: entry])
        }
        for (index, path) in interruption.removed.enumerated() {
            try rename(located(root, path), appendPath(origin, "removed-\(index)"))
        }
        try plant(root, interruption.disturbance)
        for path in interruption.touched {
            var later = try #require(status(directory)).st_mtimespec
            later.tv_sec += 1
            var times = [later, later]
            try #require(utimensat(AT_FDCWD, located(root, path).displayString, &times, 0) == 0)
        }
        if interruption.cleaning != nil {
            try #require(rmdir(appendPath(directory, "backup").displayString) == 0)
        }
        if interruption.cleaning == "finished" {
            try #require(rmdir(appendPath(directory, "staging").displayString) == 0)
            try #require(rmdir(directory.displayString) == 0)
        }
        try plant(directory, interruption.unknown)
    }

    func check(_ journal: JournalRecord?, _ expected: ExpectedRecovery) throws {
        let store = files.store
        let moved = try tree(origin)
        let evidence = try tree(directory)
        if expected.status == "recovered" {
            try ResourceTransaction.recover(ref, store: store)
            try ResourceTransaction.recover(ref, store: store)
            #expect(status(directory) == nil)
            #expect(try transactionRecordKeys(store).isEmpty)
        } else {
            let records = try transactionRecordKeys(store).map { try store.read($0) }
            let error = #expect(throws: TargetError.self) {
                try ResourceTransaction.recover(ref, store: store)
            }
            #expect(error?.code.rawValue == expected.code)
            #expect(try transactionRecordKeys(store).map { try store.read($0) } == records)
            #expect(try store.read(StateKey.resource(root, .journal)) == journal.map { try StateCodec.encode($0) })
            #expect(try tree(directory) == evidence)
        }
        #expect(try tree(origin) == moved)
    }
}

@Test(arguments: try containerVectors().recoveries)
private func containerSubtreeRecoveries(_ vector: RecoveryVector) throws {
    let space = try RecoveryWorkspace()
    defer { try? space.files.cleanup() }
    var created: [Node] = []
    for (index, item) in vector.created.enumerated() {
        let origin = try appendPath(space.origin, "directory-\(index)")
        try #require(mkdir(origin.displayString, 0o755) == 0)
        try created.append(#require(NativeObservation.snapshot(origin).revision.nodes.first).moved(to: item.path))
        try space.rename(origin, item.state == "published" ? located(space.root, item.path) :
            appendPath(space.directory, "staging/directory-\(index)"))
    }
    if created.isEmpty {
        try plant(space.root, [".": .emptyDirectory])
    }
    for path in vector.pruned {
        try plant(space.root, [path: .emptyDirectory])
    }
    try plant(space.root, vector.neighbors)
    var changes: [SubtreeChange] = []
    for (index, item) in vector.changes.enumerated() {
        let (before, after) = try space.place(
            item.state, destination: appendPath(space.root, item.path),
            storage: (
                appendPath(space.directory, "staging/subtree-\(index)"),
                appendPath(space.directory, "backup/subtree-\(index)"),
            ),
            before: space.skill("before-\(index)", item.before), after: space.skill("after-\(index)", item.after),
        )
        try changes.append(SubtreeChange(
            path: item.path, before: before, staged: after, published: after, backup: before,
        ))
    }
    let createdPaths = try Set(created.map { try located(space.root, $0.path) })
    let ancestors = try ResourceTransaction.journalAncestors(
        destination: space.root, directory: space.directory,
        subtrees: changes.map { try appendPath(space.root, $0.path) },
    ).filter { !createdPaths.contains($0.path) }
    let pruned = try vector.pruned.map { path in
        try #require(NativeObservation.snapshot(located(space.root, path)).revision.nodes.first).moved(to: path)
    }
    let journal = try SubtreeJournal(
        resource: space.ref, previous: space.previous, receipt: space.receipt, changes: changes,
        created: created, pruned: pruned, ancestors: ancestors,
    )
    try space.recover(.container(journal), vector.interruption)
}

@Test(arguments: try containerVectors().wholeRecoveries)
private func containerWholeRecoveries(_ vector: WholeRecoveryVector) throws {
    let space = try RecoveryWorkspace()
    defer { try? space.files.cleanup() }
    let (before, after) = try space.place(
        vector.state, destination: space.root, storage: (
            appendPath(space.directory, "staging/resource"), appendPath(space.directory, "backup/resource"),
        ),
        before: space.content("before", vector.before), after: space.content("after", vector.after),
    )
    let journal = try Journal(
        resource: space.ref, previous: space.previous, receipt: space.receipt, before: before, staged: after,
        published: after, backup: before,
        ancestors: ResourceTransaction.journalAncestors(destination: space.root, directory: space.directory),
    )
    try space.recover(.resource(journal), Interruption(
        committed: vector.committed, disturbance: vector.disturbance, expected: vector.expected,
    ))
}

@Test(arguments: try containerVectors().preparations)
private func containerPreparations(_ vector: PreparationVector) throws {
    let space = try RecoveryWorkspace()
    defer { try? space.files.cleanup() }
    try plant(appendPath(space.directory, "staging"), vector.staging)
    try plant(appendPath(space.directory, "backup"), vector.backup)
    try space.prepare()
    try space.check(nil, vector.expected)
}
