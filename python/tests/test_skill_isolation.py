import errno
import os
from collections.abc import Iterable
from pathlib import Path

import pytest
from test_loadout import MANIFEST, choose, setup_files

from flyrail import (
    Agent,
    Bundle,
    BundleEntry,
    BundleIdentity,
    DirectoryStore,
    ErrorCode,
    Family,
    InstallationTarget,
    LoadoutPreview,
    LoadoutResult,
    OperationStatus,
    Platform,
    RenderedArtifact,
    RenderedBundle,
    SkillArtifact,
    StateStore,
    TreeContent,
    _lifecycle,
    _resource_plan,
    _resource_transaction,
    apply_loadout,
    inspect_installation,
    inspect_loadout,
    preview_loadout,
    preview_loadout_removal,
    recover_loadout,
    sync,
)
from flyrail._codec import decode
from flyrail._filesystem import rename_exclusive
from flyrail._observation import ObservationFailure, Observer
from flyrail._resource_io import ResourceView, destroy, failure, observe_container
from flyrail._resource_models import Revision
from flyrail._resource_transaction import SubtreeJournal
from flyrail._state import resource_key, write_record

pytestmark = pytest.mark.integration


def document(name: str, version: str) -> bytes:
    return f"---\nname: {name}\ndescription: Version {version}\n---\n".encode()


def skills(version: str, *names: str, bundle: str = "toolbox") -> Bundle:
    return Bundle.from_artifacts(
        BundleIdentity(bundle, version),
        [
            SkillArtifact(
                name, name, TreeContent([BundleEntry("SKILL.md", document(name, version))])
            )
            for name in names
        ],
    )


def plan(tmp_path: Path, bundle: Bundle, state: str = "state") -> LoadoutPreview:
    return preview_loadout(
        bundle,
        choose(tmp_path.resolve() / "home", Agent.CLAUDE),
        DirectoryStore(tmp_path / state),
        platform=Platform.LINUX,
    )


def withdraw(tmp_path: Path, preview: LoadoutPreview, state: str = "state") -> LoadoutResult:
    return apply_loadout(
        preview_loadout_removal(
            preview.lifecycle.bundle_id, preview.location, DirectoryStore(tmp_path / state)
        )
    )


def evidence(root: Path) -> dict[str, tuple[int, int, int, bytes | str | None]]:
    result = {}
    for path in sorted(root.rglob("*")):
        metadata = path.lstat()
        content: bytes | str | None = None
        if path.is_symlink():
            content = os.readlink(path)
        elif path.is_file():
            content = path.read_bytes()
        name = path.relative_to(root).as_posix()
        result[name] = (metadata.st_ino, metadata.st_mtime_ns, metadata.st_mode, content)
    return result


@pytest.fixture
def neighborhood(tmp_path: Path) -> Path:
    _, source, _ = setup_files(tmp_path, MANIFEST)
    root = source / "skills"
    (root / "neighbor").mkdir(parents=True)
    (root / "neighbor/SKILL.md").write_bytes(document("neighbor", "1"))
    (root / "neighbor/dangling").symlink_to("missing")
    (root / "dangling").symlink_to("missing")
    return root


def test_loadout_lifecycle_leaves_neighboring_skills_and_links_alone(
    tmp_path: Path, neighborhood: Path
) -> None:
    before, container = evidence(neighborhood), neighborhood.stat().st_ino
    for version in ("1", "2"):
        proposal = plan(tmp_path, skills(version, "probe"))
        assert proposal.applicable, proposal.lifecycle.error
        assert apply_loadout(proposal).lifecycle.status is OperationStatus.APPLIED
        assert (neighborhood / "probe/SKILL.md").read_bytes() == document("probe", version)
        assert {
            name: item for name, item in evidence(neighborhood).items() if "probe" not in name
        } == before
    assert withdraw(tmp_path, proposal).lifecycle.status is OperationStatus.APPLIED
    assert evidence(neighborhood) == before
    assert neighborhood.stat().st_ino == container


def test_loadout_refuses_a_link_at_the_selected_skill_without_following_it(
    tmp_path: Path, neighborhood: Path
) -> None:
    (neighborhood / "probe").symlink_to("neighbor")
    before = evidence(neighborhood)
    proposal = plan(tmp_path, skills("1", "probe"))
    assert not proposal.applicable
    result = apply_loadout(proposal).lifecycle
    assert result.error is not None
    assert (result.error.code, result.error.path) == (ErrorCode.UNSAFE_PATH, neighborhood / "probe")
    assert evidence(neighborhood) == before


@pytest.mark.parametrize("second_state", ["state", "another-state"])
def test_installations_in_one_source_leave_each_other_alone(
    tmp_path: Path, neighborhood: Path, second_state: str
) -> None:
    first = plan(tmp_path, skills("1", "alpha", bundle="first"))
    assert apply_loadout(first).lifecycle.status is OperationStatus.APPLIED
    second = plan(tmp_path, skills("1", "beta", bundle="second"), second_state)
    before = evidence(neighborhood)
    assert apply_loadout(second).lifecycle.status is OperationStatus.APPLIED
    second = plan(tmp_path, skills("2", "beta", bundle="second"), second_state)
    assert apply_loadout(second).lifecycle.status is OperationStatus.APPLIED
    observed = inspect_loadout("first", first.location, DirectoryStore(tmp_path / "state"))
    assert observed.is_current
    assert withdraw(tmp_path, second, second_state).lifecycle.status is OperationStatus.APPLIED
    assert evidence(neighborhood) == before
    assert withdraw(tmp_path, first).lifecycle.status is OperationStatus.APPLIED


def test_interruption_between_two_skills_restores_both_under_one_receipt(
    tmp_path: Path, neighborhood: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    first = plan(tmp_path, skills("1", "alpha", "beta"))
    assert apply_loadout(first).lifecycle.status is OperationStatus.APPLIED
    store = DirectoryStore(tmp_path / "state")
    before, receipt = evidence(neighborhood), store.read(resource_key(neighborhood, "receipt"))

    def interrupt(source: Path, destination: Path) -> None:
        if destination == neighborhood / "beta":
            raise SystemExit
        rename_exclusive(source, destination)

    with monkeypatch.context() as patch:
        patch.setattr(_resource_transaction, "rename_exclusive", interrupt)
        with pytest.raises(SystemExit):
            apply_loadout(plan(tmp_path, skills("2", "alpha", "beta")))
    assert (neighborhood / "alpha/SKILL.md").read_bytes() == document("alpha", "2")
    assert not (neighborhood / "beta").exists()
    journal = store.read(resource_key(neighborhood, "journal"))
    assert journal is not None
    assert isinstance(decode(journal), SubtreeJournal)
    (neighborhood / "late").symlink_to("missing")
    recovered = recover_loadout("toolbox", first.location, store).lifecycle
    assert recovered.status is OperationStatus.APPLIED, recovered.error
    (neighborhood / "late").unlink()
    assert evidence(neighborhood) == before
    assert store.read(resource_key(neighborhood, "receipt")) == receipt
    assert apply_loadout(plan(tmp_path, skills("2", "alpha", "beta"))).sync_required
    assert (neighborhood / "beta/SKILL.md").read_bytes() == document("beta", "2")


def test_recovery_after_the_commit_leaves_a_replaced_container_alone(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _, source, _ = setup_files(tmp_path, MANIFEST)
    first = plan(tmp_path, skills("1", "probe"))
    assert apply_loadout(first).lifecycle.status is OperationStatus.APPLIED
    store = DirectoryStore(tmp_path / "state")
    root, outside = source / "skills", source / "elsewhere"

    def interrupt(state: StateStore, journal: _resource_transaction.AnyJournal) -> None:
        if journal.resource.destination == root:
            raise SystemExit
        _resource_transaction.cleanup(state, journal)

    with monkeypatch.context() as patch:
        patch.setattr(_lifecycle, "cleanup", interrupt)
        with pytest.raises(SystemExit):
            withdraw(tmp_path, first)
    root.rmdir()
    outside.mkdir()
    root.symlink_to(outside)
    result = recover_loadout("toolbox", first.location, store).lifecycle
    assert result.error is not None
    assert result.error.code is ErrorCode.UNSAFE_PATH
    assert root.is_symlink()
    assert outside.is_dir()
    assert store.read(resource_key(root, "journal")) is None
    assert store.read(resource_key(root, "preparation")) is None
    root.unlink()
    assert recover_loadout("toolbox", first.location, store).lifecycle.error is None


def test_publication_stops_when_the_container_becomes_a_link(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _, source, _ = setup_files(tmp_path, MANIFEST)
    root, outside = source / "skills", tmp_path / "outside"
    root.mkdir()
    outside.mkdir()

    publish = _resource_transaction._publish_move

    def replace_container(
        store: StateStore,
        journal: _resource_transaction.AnyJournal,
        directory: Path,
        item: _resource_transaction._Move,
    ) -> None:
        publish(store, journal, directory, item)
        if item.destination == root / "alpha":
            root.rename(tmp_path / "moved")
            root.symlink_to(outside)

    monkeypatch.setattr(_resource_transaction, "_publish_move", replace_container)
    result = apply_loadout(plan(tmp_path, skills("1", "alpha", "beta"))).lifecycle
    [skill] = [item for item in result.resources if item.resource.destination == root]
    assert skill.status is OperationStatus.INCOMPLETE
    assert sorted(path.name for path in (tmp_path / "moved").iterdir()) == ["alpha"]
    assert list(outside.iterdir()) == []


def test_failed_preparation_leaves_no_transaction_data(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _, source, _ = setup_files(tmp_path, MANIFEST)
    store = DirectoryStore(tmp_path / "state")

    def fail(state: StateStore, key: str, value: object, *, expected: object) -> None:
        if isinstance(value, SubtreeJournal):
            raise OSError(errno.ENOSPC, "no space")
        write_record(state, key, value, expected=expected)

    monkeypatch.setattr(_resource_transaction, "write_record", fail)
    (tmp_path / "state").mkdir(mode=0o700)
    (tmp_path / "state/staging").mkdir(mode=0o700)
    preview = plan(tmp_path, skills("1", "alpha", "beta")).lifecycle
    [container] = [
        item for item in preview.resources if item.resource.destination == source / "skills"
    ]
    with pytest.raises(OSError, match="no space"):
        _resource_transaction.prepare(store, container)
    assert not (source / "skills").exists()
    assert list((tmp_path / "state/staging").iterdir()) == []
    assert store.read(resource_key(source / "skills", "preparation")) is None


def test_interrupted_rollback_resumes_beside_a_new_container(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _, source, _ = setup_files(tmp_path, MANIFEST)
    root, store = source / "skills", DirectoryStore(tmp_path / "state")
    first = plan(tmp_path, skills("1", "probe"))

    def interrupt_publication(origin: Path, destination: Path) -> None:
        if destination == root / "probe":
            raise SystemExit
        rename_exclusive(origin, destination)

    def interrupt_cleanup(path: Path, revision: Revision) -> None:
        if path.name == "subtree-0":
            raise SystemExit
        destroy(path, revision)

    with monkeypatch.context() as patch:
        patch.setattr(_resource_transaction, "rename_exclusive", interrupt_publication)
        with pytest.raises(SystemExit):
            apply_loadout(first)
    with monkeypatch.context() as patch:
        patch.setattr(_resource_transaction, "destroy", interrupt_cleanup)
        with pytest.raises(SystemExit):
            recover_loadout("toolbox", first.location, store)
    assert not root.exists()
    root.mkdir()
    recovered = recover_loadout("toolbox", first.location, store).lifecycle
    assert recovered.status is OperationStatus.APPLIED, recovered.error
    assert store.read(resource_key(root, "journal")) is None
    assert list(root.iterdir()) == []


@pytest.mark.parametrize("replaced", ["parent", "staged"])
def test_publication_rechecks_each_created_directory(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, replaced: str
) -> None:
    root, outside = tmp_path.resolve() / "skills", tmp_path / "outside"
    outside.mkdir()
    artifact = RenderedArtifact(
        "probe",
        Family.SKILLS,
        root,
        TreeContent([BundleEntry("SKILL.md", b"text")]),
        subtree="first/second/probe",
    )
    target = InstallationTarget(DirectoryStore(tmp_path / "state"))

    def replace_directory(origin: Path, destination: Path) -> None:
        rename_exclusive(origin, destination)
        if destination != root / "first":
            return
        if replaced == "parent":
            destination.rename(tmp_path / "moved")
            destination.symlink_to(outside)
        else:
            staged = origin.with_name("directory-2")
            staged.rename(tmp_path / "moved")
            staged.mkdir()

    monkeypatch.setattr(_resource_transaction, "rename_exclusive", replace_directory)
    result = sync(skills("1", "probe"), RenderedBundle([artifact]), target)
    assert result.status is OperationStatus.INCOMPLETE
    assert list(outside.iterdir()) == []
    assert not (root / "first/second").exists()


def test_inspection_ends_when_another_skill_changes_meanwhile(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    root = tmp_path.resolve() / "skills"
    target = InstallationTarget(DirectoryStore(tmp_path / "state"))
    for name in ("alpha", "beta"):
        content = TreeContent([BundleEntry("SKILL.md", b"text")])
        artifact = RenderedArtifact(name, Family.SKILLS, root, content, subtree=name)
        result = sync(skills("1", name, bundle=name), RenderedBundle([artifact]), target)
        assert result.status is OperationStatus.APPLIED

    def change(path: Path, selectors: Iterable[str]) -> ResourceView:
        selected = tuple(selectors)
        if selected == ("alpha",):
            raise failure(ErrorCode.CONCURRENT_CHANGE, "changed", path)
        return observe_container(path, selected)

    monkeypatch.setattr(_resource_plan, "observe_container", change)
    [resource] = inspect_installation("beta", target).resources
    assert resource.error is not None
    assert resource.error.code is ErrorCode.CONCURRENT_CHANGE


def test_observation_notices_a_selected_name_that_appears_meanwhile(tmp_path: Path) -> None:
    observer = Observer()
    assert observer.selection(tmp_path, ["probe"]).present == frozenset()
    (tmp_path / "probe").mkdir()
    with pytest.raises(ObservationFailure, match="changed during inspection"):
        observer.finish()


def test_merged_observations_must_agree_on_their_common_directories(tmp_path: Path) -> None:
    for name in ("alpha", "beta"):
        (tmp_path / name).mkdir()
    alpha = observe_container(tmp_path, ["alpha"]).revision.nodes
    beta = observe_container(tmp_path, ["beta"]).revision.nodes
    combined = _resource_plan.merged(tmp_path, (alpha, beta))
    assert [node.path for node in combined.nodes] == ["", "alpha", "beta"]
    tmp_path.chmod(0o711)
    changed = observe_container(tmp_path, ["beta"]).revision.nodes
    with pytest.raises(ObservationFailure, match="changed during inspection") as caught:
        _resource_plan.merged(tmp_path, (alpha, changed))
    assert caught.value.error.code is ErrorCode.CONCURRENT_CHANGE
