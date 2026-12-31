import errno
import os
import stat
import sys
from collections.abc import Iterable
from dataclasses import dataclass, replace
from pathlib import Path

from flyrail._filesystem import rename_exclusive
from flyrail._observation import ObservationFailure, Observer
from flyrail._resource_models import (
    Ancestor,
    Node,
    ResourceKind,
    ResourceRef,
    Revision,
    outermost,
)
from flyrail._security import ensure_private, security, set_security, validate_windows_file
from flyrail._state import hierarchy_conflicts, read_record, resource_key, write_record
from flyrail._validation import portable_path_key
from flyrail.observations import ErrorCode
from flyrail.stores import StateStore


def failure(code: ErrorCode, message: str, path: Path | None) -> ObservationFailure:
    return ObservationFailure(code, message, path)


def ancestors(path: Path) -> tuple[Ancestor, ...]:
    result = []
    observer = Observer()
    for parent in reversed(path.parents):
        current = observer.ancestor(parent)
        if current is not None:
            result.append(current)
    observer.finish()
    return tuple(result)


def resource_ancestors(destination: Path, *paths: Path) -> tuple[Ancestor, ...]:
    observer = Observer()
    parents = dict.fromkeys(
        parent for path in (destination, *paths) for parent in reversed(path.parents)
    )
    result = tuple(
        current for parent in parents if (current := observer.ancestor(parent)) is not None
    )
    observer.finish()
    return result


def _node(observer: Observer, path: Path, relative: str) -> Node | None:
    metadata = observer.metadata(path)
    if metadata is None:
        return None
    if stat.S_IMODE(metadata.st_mode) & ~0o777:
        raise failure(ErrorCode.UNSAFE_PATH, "special permission bits are unsupported", path)
    if sys.platform == "win32":
        validate_windows_file(path)
    descriptor = security(path)
    return Node(
        relative,
        None if stat.S_ISDIR(metadata.st_mode) else observer.file(path),
        stat.S_IMODE(metadata.st_mode),
        metadata.st_uid,
        metadata.st_gid,
        metadata.st_dev,
        metadata.st_ino,
        descriptor,
    )


def _same_security(path: Path, node: Node) -> None:
    if security(path) != node.security:
        raise failure(ErrorCode.CONCURRENT_CHANGE, "security metadata changed", path)


def _walk(observer: Observer, path: Path, relative: str) -> list[Node]:
    node = _node(observer, path, relative)
    if node is None:
        return []
    nodes = [node]
    if node.data is None:
        for child in observer.directory(path):
            nodes.extend(_walk(observer, child, _join(relative, child.name)))
    _same_security(path, node)
    return nodes


def _join(relative: str, name: str) -> str:
    return f"{relative}/{name}" if relative else name


def _revision(nodes: Iterable[Node]) -> Revision:
    return Revision(tuple(sorted(nodes, key=lambda node: node.path)))


def observe(path: Path) -> Revision:
    observer = Observer()
    ancestors(path)
    nodes = _walk(observer, path, "")
    observer.finish()
    return _revision(nodes)


@dataclass(frozen=True, slots=True)
class ResourceView:
    revision: Revision
    occupied: frozenset[str] = frozenset()


def _require_one_spelling(root: Path, selectors: tuple[str, ...]) -> None:
    spellings: dict[str, str] = {}
    for selector in selectors:
        parts = selector.split("/")
        for index in range(1, len(parts) + 1):
            path = "/".join(parts[:index])
            if spellings.setdefault(portable_path_key(path), path) != path:
                raise failure(
                    ErrorCode.UNSAFE_PATH, "managed directory spelling mismatch", root / path
                )


def observe_container(root: Path, selectors: Iterable[str]) -> ResourceView:
    selectors = outermost(selectors)
    _require_one_spelling(root, selectors)
    observer = Observer()
    ancestors(root)
    nodes: list[Node] = []
    occupied = set()

    def visit(directory: Path, relative: str, selected: tuple[str, ...]) -> None:
        node = _node(observer, directory, relative)
        if node is None:
            return
        nodes.append(node)
        if node.data is not None:
            if relative:
                raise failure(ErrorCode.UNSAFE_PATH, "expected a directory", directory)
            return
        names = {selector.partition("/")[0] for selector in selected}
        listing = observer.selection(directory, names)
        for name in sorted(listing.present):
            child = directory / name
            if name in selected:
                nodes.extend(_walk(observer, child, _join(relative, name)))
            else:
                prefix = name + "/"
                below = tuple(
                    selector.removeprefix(prefix)
                    for selector in selected
                    if selector.startswith(prefix)
                )
                visit(child, _join(relative, name), below)
        if listing.others:
            occupied.add(relative)
        _same_security(directory, node)

    visit(root, "", selectors)
    observer.finish()
    return ResourceView(_revision(nodes), frozenset(occupied))


def observe_resource(ref: ResourceRef, selectors: Iterable[str]) -> ResourceView:
    if ref.kind is ResourceKind.SKILL_CONTAINER:
        return observe_container(ref.destination, selectors)
    return ResourceView(observe(ref.destination))


def _is_directory(path: Path) -> bool:
    try:
        return stat.S_ISDIR(path.lstat().st_mode)
    except (FileNotFoundError, NotADirectoryError):
        return False


def is_recorded_directory(root: Path, node: Node) -> bool:
    path = root / node.path
    below = (item for item in reversed((path, *path.parents)) if item.is_relative_to(root))
    if not all(map(_is_directory, below)):
        return False
    observer = Observer()
    try:
        current = _node(observer, path, node.path)
        observer.finish()
    except ObservationFailure as error:
        if error.error.code is not ErrorCode.UNSAFE_PATH:
            raise
        return False
    except OSError as error:
        if not unsupported(error):
            raise
        return False
    return current == node


def require(path: Path, revision: Revision) -> None:
    if observe(path) != revision:
        raise failure(ErrorCode.CONCURRENT_CHANGE, "complete resource revision changed", path)


def require_resource(ref: ResourceRef, selectors: Iterable[str], revision: Revision) -> None:
    if observe_resource(ref, selectors).revision != revision:
        raise failure(
            ErrorCode.CONCURRENT_CHANGE, "complete resource revision changed", ref.destination
        )


def _birth_ns(metadata: os.stat_result) -> int:
    if sys.platform != "darwin":
        return 0
    exact = getattr(metadata, "st_birthtime_ns", None)
    return int(exact) if exact is not None else int(metadata.st_birthtime * 1_000_000_000)


def require_unchanged_since(path: Path, revision: Revision, boundary_ns: int) -> None:
    for node in revision.nodes:
        selected = path / node.path if node.path else path
        try:
            metadata = selected.lstat()
        except FileNotFoundError as error:
            raise failure(
                ErrorCode.CONCURRENT_CHANGE, "path changed during inspection", selected
            ) from error
        if max(metadata.st_mtime_ns, _birth_ns(metadata)) > boundary_ns:
            raise failure(
                ErrorCode.RECOVERY_NEEDED,
                "destination revision changed after preparation",
                selected,
            )


def validate_kind(ref: ResourceRef) -> None:
    metadata = Observer().metadata(ref.destination)
    if metadata is not None and stat.S_ISREG(metadata.st_mode) != (ref.kind == "document"):
        raise failure(
            ErrorCode.UNSAFE_PATH,
            "resource kind disagrees with existing destination",
            ref.destination,
        )


def fences(store: StateStore, ref: ResourceRef, selectors: Iterable[str]) -> tuple[Path, ...]:
    return hierarchy_conflicts(
        store,
        ref.authority,
        whole_tree=ref.kind is not ResourceKind.DOCUMENT,
        subtrees=outermost(selectors) if ref.kind is ResourceKind.SKILL_CONTAINER else None,
    )


def admit(store: StateStore, ref: ResourceRef, selectors: Iterable[str] = ()) -> None:
    key = resource_key(ref.destination, "authority")
    current = read_record(store, key, ResourceRef)
    if current is None:
        write_record(store, key, ref, expected=None)
    elif current != ref:
        raise failure(ErrorCode.INVALID_STATE, "authority identity disagrees", ref.destination)
    validate_kind(ref)
    conflicts = fences(store, ref, selectors)
    if conflicts:
        raise failure(ErrorCode.CONFLICT, "ancestor or descendant resource conflicts", conflicts[0])


def write_revision(path: Path, revision: Revision) -> Revision:
    for node in revision.nodes:
        destination = path / node.path if node.path else path
        if node.data is None:
            destination.mkdir(mode=0o700)
        else:
            with destination.open("xb") as stream:
                if os.name == "nt":
                    ensure_private(destination)
                stream.write(node.data)
        if os.name == "nt":
            ensure_private(destination)
            set_security(destination, security(destination), protected=True)
        else:
            metadata = destination.stat()
            if sys.platform != "win32" and (metadata.st_uid, metadata.st_gid) != (
                node.uid,
                node.gid,
            ):
                os.chown(destination, node.uid, node.gid)
            destination.chmod(node.mode)
    result = observe(path)
    for original, staged in zip(revision.nodes, result.nodes, strict=True):
        if (
            original.path != staged.path
            or original.data != staged.data
            or (
                os.name != "nt"
                and (original.mode, original.uid, original.gid)
                != (staged.mode, staged.uid, staged.gid)
            )
        ):
            raise failure(
                ErrorCode.CONCURRENT_CHANGE, "staged resource differs from intended revision", path
            )
    if os.name != "nt":
        for original, staged in zip(revision.nodes, result.nodes, strict=True):
            if original.inode and original.security != staged.security:
                raise OSError(errno.ENOTSUP, "cannot preserve resource security metadata", path)
    return result


def private_revision(revision: Revision, template: bytes) -> Revision:
    if os.name != "nt":
        return revision
    return Revision(tuple(replace(node, security=template) for node in revision.nodes))


def protect(path: Path, revision: Revision, template: bytes) -> None:
    if os.name == "nt":
        for node in revision.nodes:
            set_security(path / node.path if node.path else path, template)


def cleanup_revision(current: Revision, expected: Revision) -> bool:
    return current.nodes == expected.nodes[: len(current.nodes)]


def destroy(path: Path, revision: Revision) -> None:
    actual = observe(path)
    if not actual.nodes:
        return
    if actual != revision:
        raise failure(ErrorCode.RECOVERY_NEEDED, "cleanup revision changed", path)
    for node in reversed(revision.nodes):
        selected = path / node.path if node.path else path
        if node.data is None:
            selected.rmdir()
        else:
            selected.unlink()


def remove_empty(directory: Path) -> None:
    try:
        directory.rmdir()
    except FileNotFoundError:
        return
    except OSError as error:
        if error.errno not in {errno.ENOTEMPTY, errno.EEXIST}:
            raise


def move(source: Path, destination: Path, revision: Revision) -> None:
    require(source, revision)
    rename_exclusive(source, destination)
    require(destination, revision)


def unsupported(error: OSError) -> bool:
    return error.errno in {errno.ENOTSUP, errno.ENOSYS, errno.EXDEV, errno.EINVAL}
