import hashlib
import os
import stat
from dataclasses import dataclass
from pathlib import Path

from flyrail._observation import ObservationFailure, Observer
from flyrail._resource_io import ancestors, failure
from flyrail.authority import _canonical_input
from flyrail.observations import ErrorCode

_MAX_INPUT_BYTES = 8 * 1024 * 1024


@dataclass(frozen=True, slots=True)
class ReadPrecondition:
    path: Path
    resolved: Path
    identity: tuple[int, ...] | None
    digest: bytes | None
    listing: tuple[str, ...] | None = None
    ignore: frozenset[str] = frozenset()

    def require(self) -> None:
        try:
            current = (
                read_input(self.path, expected=self.resolved)[0]
                if self.listing is None
                else read_listing(self.path, expected=self.resolved, ignore=self.ignore)
            )
        except (OSError, ObservationFailure, RuntimeError, ValueError) as error:
            raise self.changed() from error
        if current != self:
            raise self.changed()

    def changed(self) -> ObservationFailure:
        return failure(ErrorCode.CONCURRENT_CHANGE, "Loadout routing input changed", self.path)

    def require_binding(self) -> None:
        try:
            physical = _canonical_input(self.path)
        except (OSError, RuntimeError) as error:
            raise self.changed() from error
        if physical != self.resolved:
            raise self.changed()


def _has_dangling_prefix(path: Path) -> bool:
    current = path
    while True:
        try:
            info = current.lstat()
        except FileNotFoundError:
            if current == current.parent:
                return False
            current = current.parent
            continue
        if not stat.S_ISLNK(info.st_mode):
            return False
        try:
            current.stat()
        except FileNotFoundError:
            return True
        return False


def read_input(
    path: Path, *, expected: Path | None = None
) -> tuple[ReadPrecondition, bytes | None]:
    physical = _canonical_input(path)
    if expected is not None and physical != expected:
        raise failure(ErrorCode.CONCURRENT_CHANGE, "Loadout input path changed", path)
    parents = ancestors(physical)
    reader = Observer()
    info = reader.metadata(physical)
    identity: tuple[int, ...] | None = None
    data = None
    if info is None:
        if _has_dangling_prefix(path):
            raise failure(ErrorCode.UNSAFE_PATH, "dangling Loadout input", path)
    else:
        identity = (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid)
        if stat.S_ISREG(info.st_mode):
            if info.st_size > _MAX_INPUT_BYTES:
                raise failure(ErrorCode.INVALID_STATE, "Loadout input is too large", path)
            data = reader.file(physical, limit=_MAX_INPUT_BYTES)
            identity += (info.st_size, info.st_mtime_ns)
    reader.finish()
    if _canonical_input(path) != physical or ancestors(physical) != parents:
        raise failure(ErrorCode.CONCURRENT_CHANGE, "Loadout input path changed", path)
    return ReadPrecondition(
        path, physical, identity, None if data is None else hashlib.sha256(data).digest()
    ), data


def read_listing(
    path: Path, *, expected: Path | None = None, ignore: frozenset[str] = frozenset()
) -> ReadPrecondition:
    physical = _canonical_input(path)
    if expected is not None and physical != expected:
        raise failure(ErrorCode.CONCURRENT_CHANGE, "Loadout input path changed", path)
    parents = ancestors(physical)
    reader = Observer()
    info = reader.metadata(physical)
    if info is None or not stat.S_ISDIR(info.st_mode):
        raise failure(ErrorCode.CONCURRENT_CHANGE, "Loadout directory changed", path)
    identity = (info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid)
    names = tuple(
        sorted(
            entry.name
            for entry in os.scandir(physical)
            if not entry.name.startswith(".")
            and entry.name.lower().endswith(".toml")
            and entry.name not in ignore
            and not entry.is_dir(follow_symlinks=False)
        )
    )
    reader.finish()
    if _canonical_input(path) != physical or ancestors(physical) != parents:
        raise failure(ErrorCode.CONCURRENT_CHANGE, "Loadout input path changed", path)
    return ReadPrecondition(path, physical, identity, None, names, ignore)
