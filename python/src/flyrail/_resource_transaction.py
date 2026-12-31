import errno
import os
import re
import stat
from collections.abc import Iterable
from contextlib import suppress
from dataclasses import dataclass, replace
from pathlib import Path

from flyrail._codec import register
from flyrail._filesystem import rename_exclusive
from flyrail._observation import ObservationFailure, Observer
from flyrail._resource_io import (
    cleanup_revision,
    destroy,
    failure,
    fences,
    is_recorded_directory,
    move,
    observe,
    private_revision,
    protect,
    remove_empty,
    require,
    require_resource,
    require_unchanged_since,
    resource_ancestors,
    write_revision,
)
from flyrail._resource_models import (
    Ancestor,
    Node,
    Preparation,
    Receipt,
    ResourceKind,
    ResourceRef,
    Revision,
    outermost,
    sequence,
    within,
)
from flyrail._security import ensure_private, principals, replace_file, set_security
from flyrail._state import (
    delete_record,
    hierarchy_conflicts,
    read_record,
    read_tagged,
    recognized_transaction_directory,
    resource_key,
    write_record,
)
from flyrail._validation import portable_path_key, validate_relative_path
from flyrail.configuration import ResourcePlan
from flyrail.observations import ErrorCode
from flyrail.stores import StateStore


@dataclass(frozen=True, slots=True)
class Journal:
    resource: ResourceRef
    previous: Receipt | None
    receipt: Receipt
    before: Revision
    staged: Revision
    published: Revision
    backup: Revision
    ancestors: tuple[Ancestor, ...]
    schema_version: int = 2

    def __post_init__(self) -> None:
        _validate_receipts(self.resource, self.previous, self.receipt)
        sequence((self.before, self.staged, self.published, self.backup), Revision)
        object.__setattr__(
            self,
            "ancestors",
            sequence(self.ancestors, Ancestor),
        )
        if type(self.schema_version) is not int or self.schema_version != 2:
            raise ValueError("journal schema must be 2")
        _validate_revisions(self)


@dataclass(frozen=True, slots=True)
class SubtreeChange:
    path: str
    before: Revision
    staged: Revision
    published: Revision
    backup: Revision

    def __post_init__(self) -> None:
        validate_relative_path(self.path, "subtree change")
        sequence((self.before, self.staged, self.published, self.backup), Revision)
        _validate_revisions(self)


@dataclass(frozen=True, slots=True)
class SubtreeJournal:
    resource: ResourceRef
    previous: Receipt | None
    receipt: Receipt
    changes: tuple[SubtreeChange, ...]
    created: tuple[Node, ...]
    pruned: tuple[Node, ...]
    ancestors: tuple[Ancestor, ...]
    schema_version: int = 1

    def __post_init__(self) -> None:
        _validate_receipts(self.resource, self.previous, self.receipt)
        if self.resource.kind is not ResourceKind.SKILL_CONTAINER:
            raise ValueError("subtree journal requires a skill container")
        if type(self.schema_version) is not int or self.schema_version != 1:
            raise ValueError("subtree journal schema must be 1")
        object.__setattr__(self, "changes", sequence(self.changes, SubtreeChange))
        object.__setattr__(self, "ancestors", sequence(self.ancestors, Ancestor))
        selected = tuple(change.path for change in self.changes)
        keys = tuple(portable_path_key(path) for path in selected)
        if selected != tuple(sorted(selected)) or len(outermost(keys)) != len(keys):
            raise ValueError("subtree changes must be ordered and disjoint")
        for name in ("created", "pruned"):
            directories = sequence(getattr(self, name), Node)
            object.__setattr__(self, name, directories)
            recorded = tuple(node.path for node in directories)
            if recorded != tuple(sorted(set(recorded))) or any(
                node.data is not None or within(node.path, selected) for node in directories
            ):
                raise ValueError("journal directories must be ordered and outside subtree changes")
        if {node.path for node in self.created} & {node.path for node in self.pruned}:
            raise ValueError("journal cannot create and prune the same directory")


AnyJournal = Journal | SubtreeJournal
_TRANSACTION_ENTRY = re.compile(r"resource|(?:subtree|directory)-(?:0|[1-9][0-9]*)")


@dataclass(frozen=True, slots=True)
class _Move:
    destination: Path
    stage: Path
    vault: Path
    before: Revision
    staged: Revision
    published: Revision
    backup: Revision

    @property
    def changed(self) -> bool:
        return self.before != self.staged


def _validate_receipts(resource: ResourceRef, previous: Receipt | None, receipt: Receipt) -> None:
    if type(resource) is not ResourceRef or type(receipt) is not Receipt:
        raise TypeError("journal requires resource and receipt")
    if previous is not None and type(previous) is not Receipt:
        raise TypeError("journal previous receipt is invalid")
    if receipt.resource != resource or (previous is not None and previous.resource != resource):
        raise ValueError("journal receipt resources disagree")


def _validate_revisions(change: Journal | SubtreeChange) -> None:
    if (
        change.before.content_digest != change.backup.content_digest
        or change.staged.content_digest != change.published.content_digest
    ):
        raise ValueError("journal private revisions must retain complete content")


register(Journal)
register(SubtreeChange)
register(SubtreeJournal)


def paths(directory: Path) -> tuple[Path, Path]:
    return directory / "staging" / "resource", directory / "backup" / "resource"


def _subtree_paths(directory: Path, index: int) -> tuple[Path, Path]:
    name = f"subtree-{index}"
    return directory / "staging" / name, directory / "backup" / name


def _created_path(directory: Path, index: int) -> Path:
    return directory / "staging" / f"directory-{index}"


def resource_paths(
    ref: ResourceRef, selectors: Iterable[str], before: Revision
) -> tuple[Path, ...]:
    if ref.kind is not ResourceKind.SKILL_CONTAINER or before.data is not None:
        return (ref.destination,)
    return (ref.destination, *(ref.destination / selector for selector in selectors))


def _moves(journal: AnyJournal, directory: Path) -> tuple[_Move, ...]:
    if isinstance(journal, Journal):
        return (
            _Move(
                journal.resource.destination,
                *paths(directory),
                journal.before,
                journal.staged,
                journal.published,
                journal.backup,
            ),
        )
    return tuple(
        _Move(
            journal.resource.destination / change.path,
            *_subtree_paths(directory, index),
            change.before,
            change.staged,
            change.published,
            change.backup,
        )
        for index, change in enumerate(journal.changes)
    )


def _journal_key(ref: ResourceRef) -> str:
    return resource_key(ref.destination, "journal")


def _receipt_key(ref: ResourceRef) -> str:
    return resource_key(ref.destination, "receipt")


def _preparation_key(ref: ResourceRef) -> str:
    return resource_key(ref.destination, "preparation")


def _matching(
    store: StateStore, preparation: Preparation | None, journal: AnyJournal
) -> Preparation:
    if (
        preparation is None
        or preparation.resource != journal.resource
        or preparation.transaction_id != journal.receipt.transaction_id
    ):
        raise failure(
            ErrorCode.INVALID_STATE,
            "transaction record has no matching preparation",
            store.location,
        )
    return preparation


def _known(store: StateStore, preparation: Preparation) -> bool:
    return recognized_transaction_directory(
        store,
        preparation.resource.destination,
        preparation.transaction_id,
        preparation.directory,
    )


def _unrecognized(store: StateStore) -> ObservationFailure:
    return failure(
        ErrorCode.RECOVERY_NEEDED,
        "transaction record names an unrecognized directory",
        store.location,
    )


def _recognized(store: StateStore, preparation: Preparation | None) -> Preparation | None:
    if preparation is not None and not _known(store, preparation):
        raise _unrecognized(store)
    return preparation


def _absent(directory: Path) -> bool:
    try:
        directory.lstat()
    except FileNotFoundError:
        return True
    except OSError:
        return False
    return False


def _read_journal(store: StateStore, ref: ResourceRef) -> AnyJournal | None:
    if ref.kind is not ResourceKind.SKILL_CONTAINER:
        return read_record(store, _journal_key(ref), Journal)
    value = read_tagged(store, _journal_key(ref), (Journal, SubtreeJournal))
    return value if isinstance(value, Journal | SubtreeJournal) else None


def _records(store: StateStore, ref: ResourceRef) -> tuple[Preparation | None, AnyJournal | None]:
    preparation = read_record(store, _preparation_key(ref), Preparation)
    if preparation is not None and not (
        _known(store, preparation) or _absent(preparation.directory)
    ):
        raise _unrecognized(store)
    journal = _read_journal(store, ref)
    if journal is not None:
        _matching(store, _recognized(store, preparation), journal)
    return preparation, journal


def _preparation(store: StateStore, journal: AnyJournal) -> Preparation:
    preparation = read_record(store, _preparation_key(journal.resource), Preparation)
    return _matching(store, _recognized(store, preparation), journal)


def transaction_directory(store: StateStore, journal: AnyJournal) -> Path:
    return _preparation(store, journal).directory


def _entry_names(journal: AnyJournal, directory: Path) -> frozenset[Path]:
    moves = _moves(journal, directory)
    created = journal.created if isinstance(journal, SubtreeJournal) else ()
    return frozenset(
        (
            *(item.stage for item in moves),
            *(item.vault for item in moves),
            *(_created_path(directory, index) for index in range(len(created))),
        )
    )


def _layout(directory: Path, journal: AnyJournal | None = None) -> None:
    known = None if journal is None else _entry_names(journal, directory)
    observer = Observer()
    observer.managed_directory(directory)
    for child in observer.directory(directory):
        if child.name not in {"staging", "backup"}:
            raise failure(ErrorCode.RECOVERY_NEEDED, "unknown transaction data", child)
        if any(
            _TRANSACTION_ENTRY.fullmatch(path.name) is None if known is None else path not in known
            for path in observer.directory(child)
        ):
            raise failure(ErrorCode.RECOVERY_NEEDED, "unknown transaction data", child)
    observer.finish()


def transaction_ancestors(
    destination: Path, directory: Path, *subtrees: Path
) -> tuple[Ancestor, ...]:
    return resource_ancestors(destination, *subtrees, *paths(directory))


def _as_root(node: Node) -> Revision:
    return Revision((replace(node, path=""),))


def subtree(revision: Revision, selector: str) -> Revision:
    prefix = selector + "/"
    return Revision(
        tuple(
            replace(node, path=node.path.removeprefix(prefix) if node.path != selector else "")
            for node in revision.nodes
            if within(node.path, (selector,))
        )
    )


def _transient(path: Path, directory: Path) -> bool:
    return path.is_relative_to(directory)


def _created_ancestors(journal: SubtreeJournal, directory: Path) -> set[Path]:
    accepted = set()
    for index, node in enumerate(journal.created):
        path = journal.resource.destination / node.path
        if os.path.lexists(_created_path(directory, index)):
            accepted.add(path)
        elif os.path.lexists(path):
            if not is_recorded_directory(journal.resource.destination, node):
                raise failure(ErrorCode.CONCURRENT_CHANGE, "resource ancestor changed", path)
            accepted.add(path)
    return accepted


def _require_ancestors(journal: AnyJournal, directory: Path, *, settled: bool = False) -> None:
    destination = journal.resource.destination
    subtrees: tuple[Path, ...] = ()
    created: set[Path] = set()
    if isinstance(journal, SubtreeJournal) and not settled:
        subtrees = tuple(destination / change.path for change in journal.changes)
        created = _created_ancestors(journal, directory)
    current = {
        item
        for item in transaction_ancestors(destination, directory, *subtrees)
        if item.path not in created
    }
    retained = {
        item
        for item in journal.ancestors
        if item in current
        or not (
            _transient(item.path, directory) or (settled and item.path.is_relative_to(destination))
        )
    }
    if current != retained:
        raise failure(ErrorCode.CONCURRENT_CHANGE, "resource ancestor changed", destination)


def _ancestors(
    store: StateStore, journal: AnyJournal, directory: Path, *, settled: bool = False
) -> None:
    _require_ancestors(journal, directory, settled=settled)
    for path in (directory, directory / "staging", directory / "backup"):
        if path.exists():
            ensure_private(path)
    ref = journal.resource
    if settled and ref.kind is ResourceKind.SKILL_CONTAINER:
        return
    if isinstance(journal, Journal):
        conflicts = hierarchy_conflicts(store, ref.authority, whole_tree=ref.kind != "document")
    else:
        conflicts = fences(store, ref, (change.path for change in journal.changes))
    if conflicts:
        raise failure(ErrorCode.CONFLICT, "resource hierarchy reservation changed", conflicts[0])


def _receipt(store: StateStore, journal: AnyJournal) -> Receipt | None:
    return read_record(store, _receipt_key(journal.resource), Receipt)


def _journal(store: StateStore, journal: AnyJournal, directory: Path) -> None:
    if _read_journal(store, journal.resource) != journal:
        raise failure(ErrorCode.RECOVERY_NEEDED, "transaction record changed", directory)


def _remove_directories(
    directory: Path, *, ignored: tuple[type[OSError], ...] = (FileNotFoundError,)
) -> None:
    for path in (directory / "staging", directory / "backup", directory):
        try:
            path.rmdir()
        except ignored:
            continue


def _release(store: StateStore, preparation: Preparation) -> None:
    try:
        if store.read(_journal_key(preparation.resource)) is None:
            delete_record(store, _preparation_key(preparation.resource), expected=preparation)
    except (OSError, ObservationFailure, ValueError):
        return


def _discard(directory: Path, staged: dict[Path, tuple[Revision, ...]]) -> None:
    try:
        for path, revisions in staged.items():
            current = observe(path)
            if current.nodes and current in revisions:
                destroy(path, current)
    except (OSError, ObservationFailure, ValueError):
        return
    _remove_directories(directory, ignored=(OSError,))


def pending_recovery(store: StateStore, ref: ResourceRef) -> tuple[Path, ...]:
    preparation, _ = _records(store, ref)
    return () if preparation is None else (preparation.directory,)


def prepare(store: StateStore, plan: ResourcePlan) -> AnyJournal:
    ref = plan.resource
    directory = plan.transaction_directory
    if not recognized_transaction_directory(
        store, ref.destination, plan.receipt.transaction_id, directory
    ):
        raise ValueError("planned transaction directory is not recognized")
    if plan_ancestors(plan) != plan.ancestors:
        raise failure(ErrorCode.CONCURRENT_CHANGE, "resource ancestor changed", ref.destination)
    require_resource(ref, plan._selectors, plan.before)
    if plan.require_existing and not plan.before.nodes:
        raise failure(
            ErrorCode.CONCURRENT_CHANGE, "required existing resource disappeared", ref.destination
        )
    if read_record(store, _receipt_key(ref), Receipt) != plan.previous:
        raise failure(
            ErrorCode.CONCURRENT_CHANGE, "receipt changed during preparation", ref.destination
        )
    retained, _ = _records(store, ref)
    if retained is not None:
        raise failure(ErrorCode.RECOVERY_NEEDED, "transaction record retained", retained.directory)
    preparation = Preparation(ref, plan.receipt.transaction_id, directory)
    write_record(store, _preparation_key(ref), preparation, expected=None)
    try:
        directory.mkdir(mode=0o700)
    except FileExistsError as error:
        _release(store, preparation)
        raise failure(
            ErrorCode.RECOVERY_NEEDED, "unrecognized transaction data retained", directory
        ) from error
    except Exception:
        _release(store, preparation)
        raise
    staged: dict[Path, tuple[Revision, ...]] = {}
    try:
        storage_ancestors = _storage(plan, directory)
        journal = (
            _subtree_journal(plan, directory, storage_ancestors, staged)
            if ref.kind is ResourceKind.SKILL_CONTAINER
            else _whole_journal(plan, directory, storage_ancestors, staged)
        )
        _ancestors(store, journal, directory)
        require_resource(ref, plan._selectors, plan.before)
        os.utime(directory)
        write_record(store, _journal_key(ref), journal, expected=None)
    except Exception:
        _discard(directory, staged)
        if not os.path.lexists(directory):
            _release(store, preparation)
        raise
    return journal


def plan_ancestors(plan: ResourcePlan) -> tuple[Ancestor, ...]:
    return planned_ancestors(
        plan.resource, plan._selectors, plan.before, plan.transaction_directory
    )


def planned_ancestors(
    ref: ResourceRef, selectors: Iterable[str], before: Revision, directory: Path
) -> tuple[Ancestor, ...]:
    return resource_ancestors(*resource_paths(ref, selectors, before), directory / "staging")


def _storage(plan: ResourcePlan, directory: Path) -> tuple[Ancestor, ...]:
    staged_path, backup_path = paths(directory)
    ensure_private(directory)
    storage = []
    for path in (staged_path.parent, backup_path.parent):
        path.mkdir(mode=0o700)
        expected = observe(path)
        ensure_private(path)
        storage.append((path, expected))
    destination, *subtrees = resource_paths(plan.resource, plan._selectors, plan.before)
    storage_ancestors = transaction_ancestors(destination, directory, *subtrees)
    for path, expected in storage:
        require(path, expected)
    created = (directory, staged_path.parent, backup_path.parent)
    if tuple(item for item in storage_ancestors if item.path not in created) != plan.ancestors:
        raise failure(
            ErrorCode.CONCURRENT_CHANGE, "resource ancestor changed", plan.resource.destination
        )
    return storage_ancestors


def _stage(
    move: _Move, kind: ResourceKind, directory: Path, written: dict[Path, tuple[Revision, ...]]
) -> _Move:
    if not move.changed:
        return move
    staged = write_revision(move.stage, move.staged)
    written[move.stage] = (staged,)
    published = staged
    backup = move.before
    if os.name == "nt" and move.before.nodes:
        template = (
            staged.nodes[0].security if staged.nodes else observe(directory).nodes[0].security
        )
        if any(principals(node.security) != principals(template) for node in move.before.nodes):
            raise OSError(
                errno.ENOTSUP, "resource ownership metadata cannot be preserved", move.destination
            )
        if kind is not ResourceKind.DOCUMENT:
            for node in move.before.nodes:
                original = move.destination / node.path if node.path else move.destination
                ensure_private(original)
                counterpart = next((item for item in staged.nodes if item.path == node.path), None)
                if counterpart is not None:
                    selected = move.stage / node.path if node.path else move.stage
                    set_security(selected, node.security)
            staged = observe(move.stage)
            published = staged
        else:
            backup = private_revision(move.before, template)
            if move.before.data is not None and staged.data is not None:
                published = Revision(
                    (replace(staged.nodes[0], security=move.before.nodes[0].security),)
                )
    written[move.stage] = (staged, published)
    return replace(move, staged=staged, published=published, backup=backup)


def _whole_journal(
    plan: ResourcePlan,
    directory: Path,
    storage_ancestors: tuple[Ancestor, ...],
    written: dict[Path, tuple[Revision, ...]],
) -> Journal:
    ref = plan.resource
    planned = _Move(
        ref.destination, *paths(directory), plan.before, plan.after, plan.after, plan.before
    )
    move = _stage(planned, ref.kind, directory, written)
    return Journal(
        ref,
        plan.previous,
        plan.receipt,
        move.before,
        move.staged,
        move.published,
        move.backup,
        storage_ancestors,
    )


def _subtree_journal(
    plan: ResourcePlan,
    directory: Path,
    storage_ancestors: tuple[Ancestor, ...],
    written: dict[Path, tuple[Revision, ...]],
) -> SubtreeJournal:
    ref, selectors = plan.resource, plan._selectors
    before = {node.path: node for node in plan.before.nodes}
    after = {node.path: node for node in plan.after.nodes}
    created: list[Node] = []
    for path, planned in after.items():
        if path in before or within(path, selectors):
            continue
        stage = _created_path(directory, len(created))
        actual = write_revision(stage, _as_root(planned))
        written[stage] = (actual,)
        created.append(replace(actual.nodes[0], path=path))
    changes = []
    for index, selector in enumerate(selectors):
        old, new = subtree(plan.before, selector), subtree(plan.after, selector)
        move = _stage(
            _Move(
                ref.destination / selector, *_subtree_paths(directory, index), old, new, new, old
            ),
            ref.kind,
            directory,
            written,
        )
        changes.append(
            SubtreeChange(selector, move.before, move.staged, move.published, move.backup)
        )
    identities = {node.path: node for node in created}
    return SubtreeJournal(
        ref,
        plan.previous,
        replace(
            plan.receipt,
            created_directories=tuple(
                identities.get(marker.path, marker) for marker in plan.receipt.created_directories
            ),
        ),
        tuple(changes),
        tuple(created),
        tuple(
            node
            for path, node in before.items()
            if path not in after and not within(path, selectors)
        ),
        storage_ancestors,
    )


def publish_receipt(store: StateStore, journal: AnyJournal) -> None:
    directory = transaction_directory(store, journal)
    _journal(store, journal, directory)
    _layout(directory, journal)
    _ancestors(store, journal, directory)
    for item in _moves(journal, directory):
        require(item.stage, Revision())
        require(item.destination, item.published)
        require(item.vault, item.backup if item.changed else Revision())
    if _receipt(store, journal) != journal.previous:
        raise failure(
            ErrorCode.CONCURRENT_CHANGE,
            "receipt changed before commit",
            journal.resource.destination,
        )
    write_record(store, _receipt_key(journal.resource), journal.receipt, expected=journal.previous)


def publish(store: StateStore, journal: AnyJournal) -> None:
    directory = transaction_directory(store, journal)
    moves = _moves(journal, directory)
    _journal(store, journal, directory)
    _ancestors(store, journal, directory)
    for item in moves:
        require(item.destination, item.before)
    if isinstance(journal, SubtreeJournal):
        for index, node in enumerate(journal.created):
            _require_ancestors(journal, directory)
            require(_created_path(directory, index), _as_root(node))
            rename_exclusive(
                _created_path(directory, index), journal.resource.destination / node.path
            )
    for item in moves:
        if item.changed:
            _require_ancestors(journal, directory)
            _publish_move(store, journal, directory, item)
    _ancestors(store, journal, directory)
    for item in moves:
        require(item.destination, item.published)
    publish_receipt(store, journal)


def _publish_move(store: StateStore, journal: AnyJournal, directory: Path, item: _Move) -> None:
    require(item.stage, item.staged)
    if item.backup != item.before:
        protect(item.destination, item.before, item.backup.nodes[0].security)
        require(item.destination, item.backup)
        _ancestors(store, journal, directory)
        require(item.destination, item.backup)
    if os.name == "nt" and item.before.data is not None and item.staged.data is not None:
        replace_file(item.destination, item.stage, item.vault)
        require(item.vault, item.backup)
        actual = observe(item.destination)
        if actual not in (item.staged, item.published):
            raise failure(
                ErrorCode.CONCURRENT_CHANGE,
                "published resource revision changed",
                item.destination,
            )
        set_security(item.destination, item.published.nodes[0].security)
    else:
        if item.before.nodes:
            move(item.destination, item.vault, item.backup)
            require(item.vault, item.backup)
        if item.staged.nodes:
            require(item.stage, item.staged)
            rename_exclusive(item.stage, item.destination)
    require(item.destination, item.published)


def cleanup(store: StateStore, journal: AnyJournal) -> None:
    preparation = _preparation(store, journal)
    directory = preparation.directory
    _journal(store, journal, directory)
    _layout(directory, journal)
    _ancestors(store, journal, directory, settled=True)
    moves = _moves(journal, directory)
    for item in moves:
        _clean(item.vault, (item.backup, item.before))
    if isinstance(journal, SubtreeJournal):
        try:
            (directory / "backup").rmdir()
            removed_backup = True
        except FileNotFoundError:
            removed_backup = False
        if removed_backup:
            committed = _receipt(store, journal) == journal.receipt
            _remove_created(
                journal.resource, journal.pruned if committed else _published(journal, directory)
            )
        for index, node in enumerate(journal.created):
            _clean(_created_path(directory, index), (_as_root(node),))
    for item in moves:
        _clean(item.stage, (item.staged, item.published))
    _remove_directories(directory)
    delete_record(store, _journal_key(journal.resource), expected=journal)
    delete_record(store, _preparation_key(journal.resource), expected=preparation)


def _clean(path: Path, revisions: tuple[Revision, ...]) -> None:
    current = observe(path)
    if not current.nodes:
        return
    if not any(cleanup_revision(current, revision) for revision in revisions):
        raise failure(ErrorCode.RECOVERY_NEEDED, "unexpected cleanup revision", path)
    destroy(path, current)


def _remove_created(ref: ResourceRef, directories: tuple[Node, ...]) -> None:
    for node in reversed(directories):
        with suppress(OSError, ObservationFailure):
            if is_recorded_directory(ref.destination, node):
                remove_empty(ref.destination / node.path)


def _replaced(path: Path, node: Node) -> bool:
    try:
        current = path.lstat()
    except (FileNotFoundError, NotADirectoryError):
        return False
    return not stat.S_ISDIR(current.st_mode) or (current.st_dev, current.st_ino) != (
        node.device,
        node.inode,
    )


def _rolled_back(journal: SubtreeJournal, directory: Path) -> bool:
    if os.path.lexists(directory / "backup"):
        return False
    root = journal.resource.destination
    foreign: list[Path] = []
    for node in journal.created:
        path = root / node.path
        if not any(path.is_relative_to(item) for item in foreign) and _replaced(path, node):
            foreign.append(path)
    return all(
        not change.before.nodes
        if any((root / change.path).is_relative_to(path) for path in foreign)
        else observe(root / change.path) == change.before
        for change in journal.changes
    )


def rollback(store: StateStore, journal: AnyJournal) -> None:
    directory = transaction_directory(store, journal)
    _layout(directory, journal)
    if isinstance(journal, SubtreeJournal) and _rolled_back(journal, directory):
        cleanup(store, journal)
        return
    _ancestors(store, journal, directory)
    observed = tuple(
        (item, observe(item.destination), observe(item.stage), observe(item.vault))
        for item in _moves(journal, directory)
    )
    # Only cleanup, after this check passed, removes the directory or moves its time.
    if os.path.lexists(directory):
        for item, actual, _, _ in observed:
            if actual.nodes and actual in (item.before, item.staged, item.published):
                require_unchanged_since(item.destination, actual, directory.lstat().st_mtime_ns)
    if any(actual != item.before or backup.nodes for item, actual, _, backup in observed):
        for item, actual, staged, backup in observed:
            _require_restorable(item, actual, staged, backup)
        for item, actual, _, backup in observed:
            _require_ancestors(journal, directory)
            _restore(item, actual, backup)
    cleanup(store, journal)


def _published(journal: SubtreeJournal, directory: Path) -> tuple[Node, ...]:
    return tuple(
        node
        for index, node in enumerate(journal.created)
        if not os.path.lexists(_created_path(directory, index))
    )


def _require_restorable(item: _Move, actual: Revision, staged: Revision, backup: Revision) -> None:
    if staged.nodes and staged not in (item.staged, item.published):
        raise failure(ErrorCode.RECOVERY_NEEDED, "unexpected staged revision", item.stage)
    if backup.nodes and backup not in (item.before, item.backup):
        raise failure(ErrorCode.RECOVERY_NEEDED, "unexpected backup revision", item.vault)
    if not item.changed:
        require(item.destination, item.before)
    elif backup.nodes:
        if actual.nodes and (actual not in (item.published, item.staged) or staged.nodes):
            raise failure(
                ErrorCode.RECOVERY_NEEDED, "unrecognized published revision", item.destination
            )
    elif actual not in (item.before, item.backup) and (
        item.before.nodes or actual != item.published or staged.nodes
    ):
        raise failure(
            ErrorCode.RECOVERY_NEEDED, "cannot restore complete previous revision", item.destination
        )


def _restore(item: _Move, actual: Revision, backup: Revision) -> None:
    if not item.changed or (actual == item.before and not backup.nodes):
        return
    if backup.nodes:
        if actual.nodes:
            if actual != item.staged:
                protect(item.destination, actual, item.staged.nodes[0].security)
                require(item.destination, item.staged)
                actual = item.staged
            move(item.destination, item.stage, actual)
        move(item.vault, item.destination, backup)
        if backup != item.before:
            _restore_security(item)
    elif actual == item.backup:
        _restore_security(item)
    else:
        move(item.destination, item.stage, actual)


def _restore_security(item: _Move) -> None:
    for node in item.before.nodes:
        set_security(item.destination / node.path if node.path else item.destination, node.security)
    require(item.destination, item.before)


def _entries(directory: Path) -> tuple[Path, ...]:
    return Observer().directory(directory)


def _abandon(store: StateStore, preparation: Preparation) -> None:
    directory = preparation.directory
    staged, backup = paths(directory)
    if os.path.lexists(directory):
        if not _known(store, preparation):
            raise _unrecognized(store)
        unrecognized = failure(
            ErrorCode.RECOVERY_NEEDED, "unrecognized transaction data retained", directory
        )
        try:
            _layout(directory)
            for path in (directory, staged.parent, backup.parent):
                if os.path.lexists(path):
                    ensure_private(path)
            retained = observe(backup.parent)
            current = {path: observe(path) for path in _entries(staged.parent)}
        except ObservationFailure as error:
            raise unrecognized from error
        except OSError as error:
            if error.errno != errno.ENOTSUP:
                raise
            raise unrecognized from error
        if len(retained.nodes) > 1:
            raise unrecognized
        for path, revision in current.items():
            destroy(path, revision)
        _remove_directories(directory)
    delete_record(store, _preparation_key(preparation.resource), expected=preparation)


def finish_committed(store: StateStore, ref: ResourceRef) -> None:
    if ref.kind is not ResourceKind.SKILL_CONTAINER:
        return
    _, journal = _records(store, ref)
    if (
        isinstance(journal, SubtreeJournal)
        and journal.receipt != journal.previous
        and _receipt(store, journal) == journal.receipt
    ):
        cleanup(store, journal)


def recover(store: StateStore, ref: ResourceRef) -> None:
    preparation, journal = _records(store, ref)
    if preparation is None:
        return
    if preparation.resource != ref:
        raise failure(
            ErrorCode.RECOVERY_NEEDED, "transaction record disagrees", preparation.directory
        )
    if journal is None:
        _abandon(store, preparation)
        return
    if journal.receipt == journal.previous:
        raise failure(
            ErrorCode.RECOVERY_NEEDED,
            "transaction record repeats the previous receipt",
            preparation.directory,
        )
    current = _receipt(store, journal)
    if current == journal.receipt:
        cleanup(store, journal)
    elif current == journal.previous:
        rollback(store, journal)
    else:
        raise failure(
            ErrorCode.RECOVERY_NEEDED, "receipt disagrees with transaction", ref.destination
        )
