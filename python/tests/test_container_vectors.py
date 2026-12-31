import json
import os
import shutil
from collections.abc import Iterator
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest

from flyrail import (
    Bundle,
    BundleEntry,
    BundleIdentity,
    DirectoryStore,
    Family,
    InstallationTarget,
    InstructionArtifact,
    RenderedArtifact,
    RenderedBundle,
    TreeContent,
    inspect_installation,
    remove,
    sync,
)
from flyrail._codec import decode, encode
from flyrail._observation import ObservationFailure
from flyrail._resource_io import observe
from flyrail._resource_models import (
    Node,
    Preparation,
    Receipt,
    ResourceKind,
    ResourceRef,
    Revision,
)
from flyrail._resource_transaction import (
    AnyJournal,
    Journal,
    SubtreeChange,
    SubtreeJournal,
    recover,
    transaction_ancestors,
)
from flyrail._state import read_record, resource_key, write_record
from flyrail.authority import ResourceAuthority, _UnsafeDestination, transaction_path

FIXTURES = Path(__file__).resolve().parents[1] / "spec/fixtures"
if not FIXTURES.is_dir():
    FIXTURES = Path(__file__).resolve().parents[2] / "spec/fixtures"
VECTORS = json.loads((FIXTURES / "containers.json").read_text(encoding="utf-8"))
assert all(VECTORS.values())

Tree = dict[str, Any]


def plant(root: Path, entries: Tree) -> None:
    for name, value in entries.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if value is None:
            path.mkdir(exist_ok=True)
        elif isinstance(value, dict):
            path.symlink_to(value["link"])
        else:
            path.write_text(value)


def tree(root: Path) -> Tree:
    def walk(path: Path) -> Iterator[tuple[str, Any]]:
        name = path.relative_to(root).as_posix()
        if path.is_symlink():
            yield name, {"link": os.readlink(path)}
        elif path.is_file():
            yield name, path.read_text()
        elif path.is_dir():
            children = sorted(path.iterdir())
            if not children:
                yield name, None
            for child in children:
                yield from walk(child)

    return dict(walk(root))


def lock(root: Path, entry: Tree) -> None:
    for name in entry.get("unreadable", ()):
        (root / name).chmod(0)


def signature(path: Path) -> tuple[int, int, int]:
    metadata = path.lstat()
    return metadata.st_dev, metadata.st_ino, metadata.st_mtime_ns


@pytest.mark.parametrize("case", VECTORS["records"], ids=lambda case: case["name"])
def test_subtree_journal_records(case: dict[str, Any]) -> None:
    data = case["utf8"].encode()
    if not case["valid"]:
        with pytest.raises(ValueError):
            decode(data)
        return
    value = decode(data)
    assert isinstance(value, SubtreeJournal)
    assert encode(value) == data


@pytest.mark.integration
@pytest.mark.parametrize("case", VECTORS["lifecycles"], ids=lambda case: case["name"])
def test_container_lifecycles(tmp_path: Path, case: dict[str, Any]) -> None:
    root = tmp_path / "skills"
    plant(root, case["tree"])
    lock(root, case)
    target = InstallationTarget(DirectoryStore(tmp_path / "state"))
    kept = {name: signature(root / name) for name in case["kept"]}
    identity = {name: signature(root / name)[:2] for name in case["identity"]}
    for step in case["steps"]:
        if "write" in step:
            plant(root, step["write"])
            lock(root, step)
            continue
        if "delete" in step:
            for name in step["delete"]:
                shutil.rmtree(root / name)
            continue
        if "inspect" in step:
            assert inspect_installation(step["inspect"], target).is_current is step["current"]
            continue
        if "install" in step:
            request = step["install"]
            artifacts = [
                RenderedArtifact(
                    selector.replace("/", "-").lower(),
                    Family.SKILLS,
                    root,
                    TreeContent([BundleEntry("SKILL.md", text.encode())]),
                    subtree=selector,
                )
                for selector, text in request["skills"].items()
            ]
            bundle = Bundle.from_artifacts(
                BundleIdentity(request["bundle"], request["version"]),
                [InstructionArtifact("guide", "text")],
            )
            result = sync(bundle, RenderedBundle(artifacts), target)
        else:
            result = remove(step["remove"]["bundle"], target)
        assert result.status == step["status"], result.error
        assert (result.error.code if result.error else None) == step.get("code")
        if "tree" in step:
            assert tree(root) == step["tree"]
        assert {name: signature(root / name) for name in kept} == kept
        assert {name: signature(root / name)[:2] for name in identity} == identity


class Workspace:
    def __init__(self, root: Path) -> None:
        self.root = ResourceAuthority(root / "skills").destination
        self.origin = root / "origin"
        self.origin.mkdir()
        self.store = DirectoryStore(root / "state")
        self.ref = ResourceRef(self.root, ResourceKind.SKILL_CONTAINER)
        self.previous, self.receipt = Receipt(self.ref, "1" * 32), Receipt(self.ref, "2" * 32)
        self.directory = transaction_path(self.root, self.receipt.transaction_id)
        for folder in ("staging", "backup"):
            (self.directory / folder).mkdir(mode=0o700, parents=True)
        self.directory.chmod(0o700)

    def skill(self, name: str, text: str | None) -> tuple[Path, Revision]:
        path = self.origin / name
        if text is not None:
            plant(path, {"SKILL.md": text})
        return path, observe(path)

    def place(
        self,
        state: str,
        locations: tuple[Path, Path, Path],
        before: tuple[Path, Revision],
        after: tuple[Path, Revision],
    ) -> tuple[Revision, Revision]:
        destination, stage, vault = locations
        old, new = before[1], after[1]
        if old.content_digest == new.content_digest:
            if old.nodes:
                before[0].rename(destination)
            return old, old
        if old.nodes and state != "lost":
            before[0].rename(destination if state == "prepared" else vault)
        if new.nodes and state != "cleaned":
            after[0].rename(destination if state in {"published", "lost"} else stage)
        return old, new

    def recover(self, journal: AnyJournal, case: dict[str, Any]) -> None:
        records = {
            "authority": self.ref,
            "preparation": Preparation(self.ref, self.receipt.transaction_id, self.directory),
            "receipt": self.receipt if case["committed"] else self.previous,
            "journal": journal,
        }
        for name, value in records.items():
            write_record(self.store, resource_key(self.root, name), value, expected=None)
        os.utime(self.directory)
        outside = self.root.parent / "elsewhere"
        plant(outside, {"namespace": None})
        for index, (path, value) in enumerate(sorted(case.get("replaced", {}).items())):
            (self.root / path).rename(self.origin / f"replaced-{index}")
            plant(self.root, {path: value})
        for index, path in enumerate(case.get("removed", ())):
            (self.root / path).rename(self.origin / f"removed-{index}")
        plant(self.root, case["disturbance"])
        for path in case.get("touched", ()):
            os.utime(self.root / path, ns=(0, self.directory.lstat().st_mtime_ns + 1_000_000_000))
        if case.get("cleaning"):
            (self.directory / "backup").rmdir()
        if case.get("cleaning") == "finished":
            (self.directory / "staging").rmdir()
            self.directory.rmdir()
        plant(self.directory, case.get("unknown", {}))
        modes = case.get("modes", {})
        for path, mode in modes.items():
            (self.root / path).chmod(int(mode, 8))
        try:
            self.check(journal, case["expected"])
        finally:
            for path in modes:
                (self.root / path).chmod(0o700)
        assert tree(self.root) == case["expected"]["tree"]
        assert tree(outside) == {"namespace": None}
        assert read_record(self.store, resource_key(self.root, "receipt"), Receipt) == (
            self.receipt if case["committed"] else self.previous
        )

    def check(self, journal: AnyJournal | None, expected: dict[str, Any]) -> None:
        moved, evidence = tree(self.origin), tree(self.directory)
        if expected["status"] == "recovered":
            recover(self.store, self.ref)
            recover(self.store, self.ref)
            assert not self.directory.exists()
            assert self.store.read(resource_key(self.root, "journal")) is None
            assert self.store.read(resource_key(self.root, "preparation")) is None
        else:
            with pytest.raises((ObservationFailure, _UnsafeDestination)) as caught:
                recover(self.store, self.ref)
            error = caught.value
            code = error.error.code if isinstance(error, ObservationFailure) else "unsafe_path"
            assert code == expected["code"]
            assert self.store.read(resource_key(self.root, "journal")) == (
                None if journal is None else encode(journal)
            )
            assert self.store.read(resource_key(self.root, "preparation")) is not None
            assert tree(self.directory) == evidence
        assert tree(self.origin) == moved


@pytest.mark.integration
@pytest.mark.parametrize("case", VECTORS["recoveries"], ids=lambda case: case["name"])
def test_subtree_recoveries(tmp_path: Path, case: dict[str, Any]) -> None:
    space = Workspace(tmp_path)
    created: list[Node] = []
    for index, item in enumerate(case["created"]):
        origin = space.origin / f"directory-{index}"
        origin.mkdir()
        [node] = observe(origin).nodes
        created.append(replace(node, path=item["path"]))
        origin.rename(
            space.root / item["path"]
            if item["state"] == "published"
            else space.directory / "staging" / f"directory-{index}"
        )
    if not created:
        space.root.mkdir()
    for path in case["pruned"]:
        (space.root / path).mkdir(exist_ok=True)
    plant(space.root, case["neighbors"])
    changes = []
    for index, item in enumerate(case["changes"]):
        old, new = space.place(
            item["state"],
            (
                space.root / item["path"],
                space.directory / "staging" / f"subtree-{index}",
                space.directory / "backup" / f"subtree-{index}",
            ),
            space.skill(f"before-{index}", item["before"]),
            space.skill(f"after-{index}", item["after"]),
        )
        changes.append(SubtreeChange(item["path"], old, new, new, old))
    created_paths = {space.root / node.path for node in created}
    ancestors = tuple(
        item
        for item in transaction_ancestors(
            space.root, space.directory, *(space.root / change.path for change in changes)
        )
        if item.path not in created_paths
    )
    pruned = tuple(
        replace(observe(space.root / path).nodes[0], path=path) for path in case["pruned"]
    )
    journal = SubtreeJournal(
        space.ref,
        space.previous,
        space.receipt,
        tuple(changes),
        tuple(created),
        pruned,
        ancestors,
    )
    space.recover(journal, case)


@pytest.mark.integration
@pytest.mark.parametrize("case", VECTORS["whole_recoveries"], ids=lambda case: case["name"])
def test_whole_container_recoveries(tmp_path: Path, case: dict[str, Any]) -> None:
    space = Workspace(tmp_path)
    contents = []
    for name in ("before", "after"):
        path = space.origin / name
        plant(path, case[name])
        contents.append((path, observe(path)))
    stage, vault = (space.directory / name / "resource" for name in ("staging", "backup"))
    old, new = space.place(case["state"], (space.root, stage, vault), contents[0], contents[1])
    journal = Journal(
        space.ref,
        space.previous,
        space.receipt,
        old,
        new,
        new,
        old,
        transaction_ancestors(space.root, space.directory),
    )
    space.recover(journal, case)


@pytest.mark.integration
@pytest.mark.parametrize("case", VECTORS["preparations"], ids=lambda case: case["name"])
def test_container_preparations(tmp_path: Path, case: dict[str, Any]) -> None:
    space = Workspace(tmp_path)
    plant(space.directory / "staging", case["staging"])
    plant(space.directory / "backup", case["backup"])
    for name, value in {
        "authority": space.ref,
        "preparation": Preparation(space.ref, space.receipt.transaction_id, space.directory),
    }.items():
        write_record(space.store, resource_key(space.root, name), value, expected=None)
    space.check(None, case["expected"])
