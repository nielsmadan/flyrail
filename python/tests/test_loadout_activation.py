import json
import os
import subprocess
import sys
from collections.abc import Callable, Iterator
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import replace
from pathlib import Path
from threading import Event
from typing import Any

import pytest
from conformance import FIXTURES
from state_helpers import index_record, put, put_index
from test_loadout import SOURCE, choose, setup_files

from flyrail import (
    Acquisition,
    Agent,
    AssetRef,
    Bundle,
    BundleEntry,
    BundleIdentity,
    Command,
    Dependency,
    DependencyMode,
    DirectoryStore,
    ErrorCode,
    Family,
    FileContent,
    InstallationTarget,
    InstructionArtifact,
    LoadoutActivationPhase,
    LoadoutActivationToken,
    LoadoutPreview,
    McpArtifact,
    MemoryStore,
    OperationStatus,
    Platform,
    RenderedArtifact,
    RenderedBundle,
    ResourcePlan,
    StateStore,
    SupportAsset,
    TreeContent,
    apply_loadout,
    apply_loadout_confirmation,
    apply_preview,
    inspect_installation,
    inspect_loadout,
    inspect_loadout_activation,
    preview,
    preview_loadout,
    preview_loadout_confirmation,
    preview_loadout_removal,
    preview_removal,
    recover_installation,
    recover_loadout,
    remove,
    sync,
)
from flyrail import _lifecycle as lifecycle
from flyrail._codec import decode, encode
from flyrail._observation import ObservationFailure
from flyrail._resource_models import Index, LoadoutIndex, Preparation, Receipt
from flyrail._resource_transaction import AnyJournal, Journal, prepare, publish
from flyrail._state import destination_key, index_key, read_index, read_record, resource_key
from flyrail.authority import transaction_path

_VECTORS = json.loads((FIXTURES / "loadout-activation.json").read_bytes())["records"]
_FOREIGN_MCP = b'[user]\ntransport = "stdio"\ncommand = "foreign"\n'


@pytest.mark.skipif(os.name == "nt", reason="absolute POSIX paths in exact wire fixture")
@pytest.mark.parametrize("vector", _VECTORS, ids=[vector["name"] for vector in _VECTORS])
def test_activation_record_vectors_use_the_production_index_reader(vector: dict[str, Any]) -> None:
    key, raw = vector["key"], vector["utf8"].encode()
    store = MemoryStore()
    put(store, key, raw)
    if vector["decode"] is not None:
        assert type(decode(raw)).__name__ == vector["decode"]
    else:
        with pytest.raises(ValueError):
            decode(raw)
    if vector["error"] is None:
        assert encode(read_index(store, key, loadout=True)) == raw
    else:
        with pytest.raises(
            ObservationFailure, match="Loadout activation index is invalid"
        ) as raised:
            read_index(store, key, loadout=True)
        assert raised.value.error.code is ErrorCode.INVALID_STATE


def test_generic_inspection_reports_a_wrapper_without_its_final_lf() -> None:
    store = MemoryStore()
    target = InstallationTarget(store, (("fixture", "ordinary"),))
    vector = next(item for item in _VECTORS if item["name"] == "missing-final-lf")
    raw = json.loads(vector["utf8"])
    index = raw["fields"]["index"]["fields"]
    index["context_digest"] = target.context_digest
    data = json.dumps(raw, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
    key = index_key(index["bundle_id"], target.context_digest)
    put(store, key, data)

    error = inspect_installation(index["bundle_id"], target).error
    assert error is not None
    assert (error.code, error.message) == (
        ErrorCode.INVALID_STATE,
        "Loadout activation index is invalid",
    )
    assert store.read(key) == data


@pytest.mark.integration
def test_activation_driver_imports_its_checkout_source_with_a_shadow_package(
    tmp_path: Path,
) -> None:
    shadow = tmp_path / "other-installation" / "flyrail"
    shadow.mkdir(parents=True)
    (shadow / "__init__.py").write_text("raise RuntimeError('unexpected Flyrail installation')\n")
    root = tmp_path.resolve() / "source"
    result = subprocess.run(  # noqa: S603
        [sys.executable, "-B", str(Path(__file__).with_name("loadout_activation_driver.py"))],
        input=json.dumps(
            {
                "action": "inspect",
                "bundle_id": "activation",
                "location": {
                    "root": str(root),
                    "profile": "default",
                    "source_name": "local",
                    "source_path": str(root),
                },
                "store": str(tmp_path / "state"),
                "home": str(tmp_path / "home"),
                "bundle": None,
                "token": None,
                "fault": None,
            }
        ),
        env={**os.environ, "PYTHONPATH": str(shadow.parent)},
        text=True,
        capture_output=True,
        timeout=10,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)["activation"] == {
        "phase": "untracked",
        "token": None,
        "retained_assets": [],
        "error": None,
    }


def _bundle(
    version: str,
    *,
    runtime: str | None = None,
    mutable_edge: bool | None = None,
    mutable_mode: DependencyMode = DependencyMode.REVISION,
    settings: str = "original",
) -> Bundle:
    server = McpArtifact(
        "review", "fixture-review", Command(("fixture", AssetRef("server", "server.txt")))
    )
    config = InstructionArtifact("settings", settings)
    artifacts = (server,) if mutable_edge is None else (server, config)
    assets = (
        SupportAsset(
            "server",
            Family.MCP,
            TreeContent((BundleEntry("server.txt", (runtime or version).encode()),)),
        ),
        SupportAsset("common", Family.MCP, TreeContent((BundleEntry("common.txt", b"common"),))),
    )
    dependencies = [Dependency("review", "server"), Dependency("server", "common")]
    if mutable_edge:
        dependencies.append(Dependency("common", "settings", mutable_mode))
    return Bundle.from_artifacts(
        BundleIdentity("activation", version), artifacts, assets=assets, dependencies=dependencies
    )


def _plan(
    home: Path, store: StateStore, bundle: Bundle, *, replace_modified: bool = False
) -> LoadoutPreview:
    return preview_loadout(
        bundle,
        choose(home, Agent.CLAUDE),
        store,
        platform=Platform.LINUX,
        replace_modified=replace_modified,
    )


def _publish(plan: LoadoutPreview) -> LoadoutActivationToken:
    result = apply_loadout(plan).lifecycle
    assert (result.status, result.error) == (OperationStatus.APPLIED, None)
    observed = inspect_loadout_activation(
        plan.lifecycle.bundle_id, plan.location, plan.lifecycle.target.store
    )
    assert observed.phase is LoadoutActivationPhase.PENDING and observed.token is not None
    return observed.token


def _asset(plan: LoadoutPreview, name: str) -> Path:
    [asset] = (
        item.destination
        for item in plan.lifecycle.rendered.artifacts
        if item.destination.parent.name == name
    )
    return asset


def _store_bytes(store: StateStore) -> dict[str, bytes | None]:
    return {key: store.read(key) for key in store.keys("")}


class ReadCountingStore(DirectoryStore):
    reads = 0

    def read(self, key: str) -> bytes | None:
        self.reads += 1
        return super().read(key)


class AccessCountingStore(ReadCountingStore):
    locks = 0
    listings = 0

    def keys(self, prefix: str) -> Iterator[str]:
        self.listings += 1
        return super().keys(prefix)

    @contextmanager
    def lock(self, name: str, timeout: float) -> Iterator[None]:
        self.locks += 1
        with super().lock(name, timeout):
            yield

    @property
    def access(self) -> tuple[int, int, int]:
        return self.reads, self.listings, self.locks


def test_failed_source_render_rejects_generic_apply_before_reading_state(tmp_path: Path) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\ninstructions = false\n")
    store = ReadCountingStore(tmp_path / "state")
    bundle = Bundle.from_artifacts(
        BundleIdentity("activation", "A"), [InstructionArtifact("settings", "original")]
    )
    plan = _plan(home, store, bundle)
    assert plan.diagnostic is not None and plan.diagnostic.code == "disabled-slice"
    start = store.reads
    generic = apply_preview(plan.lifecycle)
    assert generic.error is not None
    assert generic.error.message == "Use the Loadout lifecycle to mutate this installation"
    assert store.reads == start
    assert apply_loadout(plan).lifecycle.error == plan.lifecycle.error


@pytest.mark.integration
@pytest.mark.parametrize("retirement", [False, True])
def test_confirmation_rejects_replaced_token_context_before_accessing_state(
    tmp_path: Path, retirement: bool
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = AccessCountingStore(tmp_path / "state")
    initial = _plan(home, store, _bundle("A"))
    token = _publish(initial)
    if retirement:
        token = _publish(_plan(home, store, _bundle("B")))
    plan = preview_loadout_confirmation(token, initial.location, store)
    assert plan.applicable
    other = replace(initial.location, profile="other").installation(store).context_digest
    wrong = replace(token, context_digest=other)
    start = store.access
    expected = preview_loadout_confirmation(wrong, initial.location, store).lifecycle.error
    result = apply_loadout_confirmation(replace(plan, token=wrong))
    assert (result.lifecycle.status, result.lifecycle.error) == (OperationStatus.FAILED, expected)
    assert expected is not None and expected.code is ErrorCode.CONFLICT
    assert expected.message == "Loadout activation token belongs to another installation scope"
    assert result.activation.error == expected and result.activation.token is None
    assert store.access == start
    observed = inspect_loadout_activation("activation", initial.location, store)
    assert (observed.phase, observed.token) == (LoadoutActivationPhase.PENDING, token)
    assert (_asset(initial, "server") / "server.txt").read_bytes() == b"A"


@pytest.mark.integration
@pytest.mark.parametrize("field", ["resources", "operation", "preimage", "index", "target"])
def test_replacing_confirmation_lifecycle_fields_cannot_clear_retention(
    tmp_path: Path, field: str
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = AccessCountingStore(tmp_path / "state")
    old = _plan(home, store, _bundle("A"))
    _publish(old)
    token = _publish(_plan(home, store, _bundle("B")))
    plan = preview_loadout_confirmation(token, old.location, store)
    assert plan.applicable
    lifecycle = plan.lifecycle
    held = _asset(old, "server")
    if field == "resources":
        changed = replace(lifecycle, resources=())
    elif field in {"operation", "preimage"}:
        changed = replace(
            lifecycle,
            resources=tuple(
                (
                    replace(
                        resource,
                        receipt=resource.previous or resource.receipt,
                        after=resource.before,
                    )
                    if field == "operation"
                    else replace(resource, before=resource.after)
                )
                if resource.resource.destination == held
                else resource
                for resource in lifecycle.resources
            ),
        )
    elif field == "index":
        changed = replace(lifecycle, index=None)
    else:
        changed = replace(
            lifecycle,
            target=old.location.installation(AccessCountingStore(tmp_path / "other-state")),
        )
    before = _store_bytes(store)
    access = store.access
    result = apply_loadout_confirmation(replace(plan, lifecycle=changed))
    assert result.lifecycle.status is OperationStatus.FAILED
    assert result.lifecycle.error is not None and result.lifecycle.error.code is ErrorCode.CONFLICT
    assert result.activation.error == result.lifecycle.error
    assert store.access == access
    if isinstance(changed.target.store, AccessCountingStore) and changed.target.store is not store:
        assert changed.target.store.access == (0, 0, 0)
    assert _store_bytes(store) == before
    assert (held / "server.txt").read_bytes() == b"A"
    assert inspect_loadout_activation("activation", old.location, store).token == token
    assert apply_loadout_confirmation(plan).lifecycle.status is OperationStatus.APPLIED
    assert not held.exists()


@pytest.mark.integration
def test_loadout_preview_indexes_expose_the_source_generation(tmp_path: Path) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    initial = _plan(home, store, _bundle("A"))
    assert initial.lifecycle.index is None
    token = _publish(initial)
    update = _plan(home, store, _bundle("B"))
    removal = preview_loadout_removal("activation", initial.location, store)
    confirmation = preview_loadout_confirmation(token, initial.location, store)
    for plan in (update, removal, confirmation):
        index = plan.lifecycle.index
        assert isinstance(index, Index)
        assert index.current is not None and index.current.version == "A"


@pytest.mark.integration
def test_source_repair_preserves_modified_held_revision(tmp_path: Path) -> None:
    home, source, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    bundle = _bundle("A")
    first = _plan(home, store, bundle)
    _publish(first)
    _publish(_plan(home, store, _bundle("B")))
    held = _asset(first, "server")
    edited = held / "server.txt"
    edited.write_bytes(b"local edit")
    before = _store_bytes(store)
    registration = (source / "mcp.toml").read_bytes()

    result = apply_loadout(_plan(home, store, bundle, replace_modified=True)).lifecycle

    assert result.status is OperationStatus.FAILED and result.error is not None
    assert (result.error.code, result.error.path, result.error.message) == (
        ErrorCode.CONFLICT,
        held,
        "Loadout retained runtime assets are immutable",
    )
    assert result.observation.version == "B"
    assert _store_bytes(store) == before
    assert edited.read_bytes() == b"local edit"
    assert (source / "mcp.toml").read_bytes() == registration


@pytest.mark.integration
def test_repair_fences_old_tokens_and_reinstall_creates_a_new_store_lifetime(
    tmp_path: Path,
) -> None:
    home, source, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    bundle = _bundle("A")
    start = _plan(home, store, bundle)
    token = _publish(start)
    location = start.location
    path = _asset(start, "server") / "server.txt"
    path.write_bytes(b"local edit")
    observed = inspect_loadout_activation(bundle.id, location, store)
    assert observed.error is not None and observed.error.code is ErrorCode.MODIFIED
    assert observed.token is None
    repaired = _publish(_plan(home, store, bundle, replace_modified=True))
    assert repaired != token and path.read_bytes() == b"A"
    stale = preview_loadout_confirmation(token, location, store).lifecycle.error
    assert stale is not None and stale.code is ErrorCode.CONCURRENT_CHANGE
    wrong_scope = preview_loadout_confirmation(
        repaired, replace(location, profile="other"), store
    ).lifecycle.error
    assert wrong_scope is not None and wrong_scope.code is ErrorCode.CONFLICT
    assert wrong_scope.message == "Loadout activation token belongs to another installation scope"
    with pytest.raises(ValueError, match="invalid hexadecimal identity"):
        replace(repaired, activation_id="F" * 32)
    with pytest.raises(ValueError, match="invalid hexadecimal identity"):
        replace(repaired, context_digest="1" * 63)
    with pytest.raises(ValueError, match="bundle id"):
        replace(repaired, bundle_id="bad/id")
    removed = _publish(preview_loadout_removal(bundle.id, location, store))
    assert (
        apply_loadout_confirmation(
            preview_loadout_confirmation(removed, location, store)
        ).lifecycle.status
        is OperationStatus.APPLIED
    )
    assert tuple(source.glob(".flyrail-assets/**/*txt")) == ()
    new_store = DirectoryStore(tmp_path / "another-store")
    reinstalled = _publish(_plan(home, new_store, bundle))
    assert reinstalled.context_digest == token.context_digest
    assert len({item.activation_id for item in (token, repaired, removed, reinstalled)}) == 4
    stale = preview_loadout_confirmation(repaired, location, new_store).lifecycle.error
    assert stale is not None and stale.code is ErrorCode.CONCURRENT_CHANGE


@pytest.mark.integration
def test_loadout_lifecycle_values_and_wrapped_targets_reject_direct_mutation(
    tmp_path: Path,
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    initial_bundle = _bundle("A")
    first = _plan(home, store, initial_bundle)
    target = first.lifecycle.target
    assert not store.location.exists()
    refused = apply_preview(first.lifecycle)
    assert refused.error is not None and refused.error.code is ErrorCode.CONFLICT
    assert not store.location.exists()
    token = _publish(first)
    snapshot = _store_bytes(store)
    rendered = first.lifecycle.rendered
    confirmation = preview_loadout_confirmation(token, first.location, store)
    for result in (
        apply_preview(confirmation.lifecycle),
        apply_preview(preview(initial_bundle, rendered, target)),
        apply_preview(preview_removal(initial_bundle.id, target)),
        sync(initial_bundle, rendered, target),
        remove(initial_bundle.id, target),
    ):
        assert result.status is OperationStatus.FAILED and result.error is not None
        assert result.error.message == "Use the Loadout lifecycle to mutate this installation"
    assert _store_bytes(store) == snapshot
    assert recover_installation(initial_bundle.id, target).status is OperationStatus.UNCHANGED
    assert inspect_loadout_activation(initial_bundle.id, first.location, store).token == token


@pytest.mark.integration
def test_alternate_direct_scope_cannot_replace_or_implicitly_retire_wrapped_ownership(
    tmp_path: Path,
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")

    class ScopeSwitchingStore(DirectoryStore):
        switch_key = ""
        migrate: Callable[[], LoadoutActivationToken] | None = None

        @contextmanager
        def lock(self, name: str, timeout: float) -> Iterator[None]:
            with super().lock(name, timeout):
                if name == self.switch_key and self.migrate is not None:
                    migrate, self.migrate = self.migrate, None
                    migrate()
                yield

    store = ScopeSwitchingStore(tmp_path / "state")
    bundle = _bundle("A")
    first = _plan(home, store, bundle)
    loadout_target = first.lifecycle.target
    direct = InstallationTarget(store, (("fixture", "direct"),))
    rendering = first.lifecycle.rendered
    assert sync(bundle, rendering, loadout_target).status is OperationStatus.APPLIED
    assert sync(bundle, rendering, direct).status is OperationStatus.APPLIED
    stale = preview_removal(bundle.id, direct)
    assert stale.applicable
    migrated = _plan(home, store, bundle)
    store.switch_key = index_key(bundle.id, direct.context_digest)
    store.migrate = lambda: _publish(migrated)
    missed = apply_preview(stale)
    assert missed.error is not None and missed.error.code is ErrorCode.CONCURRENT_CHANGE
    assert missed.error.message == "preview Loadout ownership changed"
    assert inspect_loadout_activation(bundle.id, migrated.location, store).token is not None
    protected = _store_bytes(store)
    for result in (sync(bundle, rendering, direct), remove(bundle.id, direct)):
        assert result.error is not None and result.error.code is ErrorCode.CONFLICT
        assert (
            result.error.message
            == "This bundle already owns the resource through another installation scope"
        )
    assert _store_bytes(store) == protected
    ordinary = InstallationTarget(store, (("fixture", "ordinary"),))
    artifact_id = f"{loadout_target.context_digest[:32]}-ordinary"
    target_file = tmp_path / "ordinary.txt"
    direct_render = RenderedBundle(
        (RenderedArtifact(artifact_id, Family.MCP, target_file, FileContent(b"one")),)
    )
    assert sync(bundle, direct_render, ordinary).status is OperationStatus.APPLIED
    assert (target_file.read_bytes(), remove(bundle.id, ordinary).status) == (
        b"one",
        OperationStatus.APPLIED,
    )


@pytest.mark.integration
def test_retained_runtime_cannot_lose_its_mutable_requirement_on_same_path_promotion(
    tmp_path: Path,
) -> None:
    home, source, _ = setup_files(tmp_path, SOURCE + "[claude]\ninstructions=[]\n")
    store = DirectoryStore(tmp_path / "state")
    _publish(_plan(home, store, _bundle("A", mutable_edge=True)))
    same_path = _plan(
        home, store, _bundle("A", mutable_edge=True, settings="changed without new runtime bytes")
    )
    assert (
        same_path.diagnostic is not None
        and same_path.diagnostic.code == "mutable-runtime-dependency"
    )
    promoted = _plan(home, store, _bundle("B", mutable_edge=True))
    token = _publish(promoted)
    common = _asset(promoted, "common")
    [settings] = (
        item.destination
        for item in promoted.lifecycle.rendered.artifacts
        if item.destination.parent == source / "instructions"
    )
    assert (
        common in inspect_loadout_activation("activation", promoted.location, store).retained_assets
    )
    snapshot = _store_bytes(store)
    for bundle in (
        _bundle("C", mutable_edge=False),
        _bundle("D", mutable_edge=True, settings="would change"),
        _bundle("E", mutable_edge=True, mutable_mode=DependencyMode.STABLE_REFERENCE),
    ):
        refused = _plan(home, store, bundle)
        assert (
            refused.diagnostic is not None
            and refused.diagnostic.code == "mutable-runtime-dependency"
        )
        assert refused.diagnostic.path == settings
        result = apply_loadout(refused).lifecycle
        assert result.error is not None and result.error.code is ErrorCode.UNSUPPORTED
        assert _store_bytes(store) == snapshot
        assert inspect_loadout_activation(bundle.id, promoted.location, store).token == token


@pytest.mark.integration
def test_stable_route_can_change_in_place_until_the_dependent_runtime_is_held(
    tmp_path: Path,
) -> None:
    home, source, _ = setup_files(tmp_path, SOURCE + "[claude]\ninstructions=[]\n")
    store = DirectoryStore(tmp_path / "state")

    def configured(version: str, runtime: str, settings: str) -> Bundle:
        return _bundle(
            version,
            runtime=runtime,
            mutable_edge=True,
            settings=settings,
            mutable_mode=DependencyMode.STABLE_REFERENCE,
        )

    first = _plan(home, store, configured("A", "A", "original"))
    _publish(first)
    updated = _plan(home, store, configured("B", "A", "current routing"))
    _publish(updated)
    [settings] = list((source / "instructions").glob("*.md"))
    assert settings.read_text() == "current routing"
    observation = inspect_loadout_activation("activation", first.location, store)
    assert observation.retained_assets == ()
    _publish(_plan(home, store, configured("C", "C", "current routing")))
    refused = _plan(home, store, configured("D", "C", "unsafe routing change"))
    assert (
        refused.diagnostic is not None and refused.diagnostic.code == "mutable-runtime-dependency"
    )
    assert refused.diagnostic.path == settings and settings.read_text() == "current routing"


@pytest.mark.integration
def test_active_revision_bound_runtime_protects_a_structured_source_claim(tmp_path: Path) -> None:
    home, source, _ = setup_files(tmp_path, SOURCE + "[claude]\ninstructions=[]\n")
    store = DirectoryStore(tmp_path / "state")

    def configured(argument: str) -> Bundle:
        return Bundle.from_artifacts(
            BundleIdentity("activation", "A"),
            (
                InstructionArtifact("guide", "Use the fixture runtime."),
                McpArtifact("settings", "fixture-settings", Command(("fixture", argument))),
            ),
            assets=(
                SupportAsset(
                    "runtime",
                    Family.MCP,
                    TreeContent((BundleEntry("runtime.txt", b"same runtime"),)),
                ),
            ),
            dependencies=(Dependency("guide", "runtime"), Dependency("runtime", "settings")),
        )

    first = _plan(home, store, configured("original"))
    token = _publish(first)
    before = (source / "mcp.toml").read_bytes()
    proposed = _plan(home, store, configured("changed structured content"))
    assert (
        proposed.diagnostic is not None and proposed.diagnostic.code == "mutable-runtime-dependency"
    )
    assert proposed.diagnostic.path == source / "mcp.toml"
    result = apply_loadout(proposed).lifecycle
    assert result.error is not None and result.error.code is ErrorCode.UNSUPPORTED
    assert (source / "mcp.toml").read_bytes() == before
    assert inspect_loadout_activation("activation", first.location, store).token == token


@pytest.mark.integration
def test_cleanup_restores_the_first_acquisition_baseline_after_receipt_only_holding(
    tmp_path: Path,
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    bundle = _bundle("A")
    first = _plan(home, store, bundle)
    asset = _asset(first, "server")
    asset.mkdir(parents=True)
    (asset / "baseline.txt").write_bytes(b"before Flyrail")
    assert (
        sync(
            bundle,
            first.lifecycle.rendered,
            first.lifecycle.target,
            acquisition=Acquisition.TAKEOVER,
        ).status
        is OperationStatus.APPLIED
    )
    _publish(_plan(home, store, bundle))
    update = _plan(home, store, _bundle("B"))
    token = _publish(update)
    assert (asset / "server.txt").read_bytes() == b"A"
    cleaned = apply_loadout_confirmation(preview_loadout_confirmation(token, first.location, store))
    assert cleaned.lifecycle.status is OperationStatus.APPLIED
    assert {path.name: path.read_bytes() for path in asset.iterdir()} == {
        "baseline.txt": b"before Flyrail"
    }


@pytest.mark.integration
def test_foreign_document_edit_and_phase_only_cas_stale_confirmation_previews(
    tmp_path: Path,
) -> None:
    home, source, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    admitted, release = Event(), Event()

    class PausingStore(DirectoryStore):
        def write(self, key: str, value: bytes, *, expected: bytes | None) -> bool:
            written = super().write(key, value, expected=expected)
            record = decode(value) if written and key.startswith("index/") else None
            if (
                isinstance(record, LoadoutIndex)
                and record.phase is LoadoutActivationPhase.CLEANUP_PENDING
            ):
                admitted.set()
                assert release.wait(10)
            return written

    store = PausingStore(tmp_path / "state")
    started = _plan(home, store, _bundle("A"))
    _publish(started)
    updated = _plan(home, store, _bundle("B"))
    token = _publish(updated)
    location = started.location
    stale = preview_loadout_confirmation(token, location, store)
    with (source / "mcp.toml").open("a") as stream:
        stream.write("\n# foreign edit\n")
    rejected = apply_loadout_confirmation(stale).lifecycle.error
    assert rejected is not None and rejected.code is ErrorCode.CONCURRENT_CHANGE
    fresh = preview_loadout_confirmation(token, location, store)
    source_update = _plan(home, store, _bundle("C"))
    with ThreadPoolExecutor(max_workers=1) as executor:
        first = executor.submit(apply_loadout_confirmation, fresh)
        try:
            assert admitted.wait(10)
            second = apply_loadout_confirmation(fresh)
            assert (
                second.lifecycle.error is not None
                and second.lifecycle.error.code is ErrorCode.CONCURRENT_CHANGE
            )
            assert second.lifecycle.observation.error is not None
            assert second.lifecycle.observation.error.code is ErrorCode.BUSY
            assert second.activation.error == second.lifecycle.observation.error
            assert second.activation.token is None
            competing = apply_loadout(source_update).lifecycle.error
            assert competing is not None and competing.code is ErrorCode.CONCURRENT_CHANGE
            busy = inspect_loadout_activation("activation", location, store)
            assert (
                busy.error is not None and busy.error.code is ErrorCode.BUSY and busy.token is None
            )
        finally:
            release.set()
        confirmed = first.result(timeout=10)
    assert confirmed.lifecycle.status is OperationStatus.APPLIED
    assert (confirmed.activation.phase, confirmed.activation.token) == (
        LoadoutActivationPhase.CONFIRMED,
        token,
    )


@pytest.mark.integration
def test_stale_confirmation_reports_source_and_token_from_the_same_generation(
    tmp_path: Path,
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")

    class SwitchingStore(DirectoryStore):
        switch: Callable[[], None] | None = None

        @contextmanager
        def lock(self, name: str, timeout: float) -> Iterator[None]:
            if self.switch is not None and name.startswith("index/"):
                switch, self.switch = self.switch, None
                switch()
            with super().lock(name, timeout):
                yield

    store = SwitchingStore(tmp_path / "state")
    initial = _plan(home, store, _bundle("A"))
    token = _publish(initial)
    stale = preview_loadout_confirmation(token, initial.location, store)
    _publish(_plan(home, store, _bundle("B")))
    next_plan = _plan(home, store, _bundle("C"))

    def publish_next() -> None:
        _publish(next_plan)

    store.switch = publish_next
    result = apply_loadout_confirmation(stale)
    assert result.lifecycle.error is not None
    assert result.lifecycle.error.code is ErrorCode.CONCURRENT_CHANGE
    assert result.lifecycle.observation.version == "C"
    assert result.activation == inspect_loadout_activation("activation", initial.location, store)
    assert result.activation.phase is LoadoutActivationPhase.PENDING
    assert result.activation.token is not None


@pytest.mark.integration
def test_stale_confirmation_keeps_a_coherent_snapshot_when_a_writer_runs_at_unlock(
    tmp_path: Path,
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")

    class AtUnlockStore(DirectoryStore):
        publish_after_unlock: Callable[[], None] | None = None

        @contextmanager
        def lock(self, name: str, timeout: float) -> Iterator[None]:
            with super().lock(name, timeout):
                yield
            if name.startswith("index/") and self.publish_after_unlock is not None:
                publish, self.publish_after_unlock = self.publish_after_unlock, None
                publish()

    store = AtUnlockStore(tmp_path / "state")
    first = _plan(home, store, _bundle("A"))
    stale = preview_loadout_confirmation(_publish(first), first.location, store)
    second = _publish(_plan(home, store, _bundle("B")))
    third = _plan(home, store, _bundle("C"))

    def publish_next() -> None:
        _publish(third)

    store.publish_after_unlock = publish_next
    result = apply_loadout_confirmation(stale)
    assert result.lifecycle.error is not None
    assert result.lifecycle.error.code is ErrorCode.CONCURRENT_CHANGE
    assert result.lifecycle.observation.version == "B"
    assert result.activation.token == second
    assert inspect_loadout("activation", first.location, store).version == "C"
    current = inspect_loadout_activation("activation", first.location, store)
    assert current.token is not None and current.token != second


@pytest.mark.integration
def test_pending_confirmation_reports_resource_contention_from_the_locked_index(
    tmp_path: Path,
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    first = _plan(home, store, _bundle("A"))
    _publish(first)
    token = _publish(_plan(home, store, _bundle("B")))
    plan = preview_loadout_confirmation(token, first.location, store)
    path = _asset(first, "server")
    before = _store_bytes(store)
    with store.lock(f"resource/{destination_key(path)}", 0):
        blocked = apply_loadout_confirmation(plan)
    error = blocked.lifecycle.error
    assert error is not None and error.code is ErrorCode.BUSY
    assert blocked.activation.error == error and blocked.activation.token is None
    assert blocked.activation.phase is LoadoutActivationPhase.PENDING
    assert path in blocked.activation.retained_assets
    assert _store_bytes(store) == before


class BoundaryStore(DirectoryStore):
    boundary: str | None = None
    crash = False

    def write(self, key: str, value: bytes, *, expected: bytes | None) -> bool:
        if self.boundary is not None and key.startswith("index/"):
            record = decode(value)
            assert isinstance(record, LoadoutIndex)
            phase = record.phase.value
            boundary = "source-admission" if record.index.incomplete else "source-final"
            if phase != "pending":
                boundary = phase
            if boundary == self.boundary:
                if self.crash:
                    assert super().write(key, value, expected=expected)
                    raise SystemExit(boundary)
                return False
        return super().write(key, value, expected=expected)


def _mcp_bundle(version: str) -> Bundle:
    return Bundle.from_artifacts(
        BundleIdentity("activation", version),
        (McpArtifact("server", f"server-{version}", Command(("fixture",))),),
    )


def _elsewhere() -> Bundle:
    return Bundle.from_artifacts(
        BundleIdentity("activation", "elsewhere"), (InstructionArtifact("note", "A note."),)
    )


def _interrupt_before_preparation(plan: LoadoutPreview, monkeypatch: pytest.MonkeyPatch) -> None:
    def stop_before_preparing(*args: object) -> None:
        raise OSError("interrupted after source admission")

    with monkeypatch.context() as faults:
        faults.setattr(lifecycle, "prepare", stop_before_preparing)
        interrupted = apply_loadout(plan).lifecycle
    assert interrupted.status is OperationStatus.FAILED
    assert interrupted.error is not None
    assert interrupted.error.message == "interrupted after source admission"


@pytest.mark.integration
@pytest.mark.parametrize("settlement", ["retry", "remove"])
def test_repeated_interrupted_admissions_protect_the_published_source_claim(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, settlement: str
) -> None:
    home, source, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    path = source / "mcp.toml"
    path.write_bytes(_FOREIGN_MCP)
    store = BoundaryStore(tmp_path / "state")
    a, b, c, d = map(_mcp_bundle, ("a", "b", "c", "d"))
    first = _plan(home, store, a)
    _publish(first)
    target = first.lifecycle.target
    second = _plan(home, store, b)
    store.boundary = "source-final"
    assert apply_loadout(second).lifecycle.status is OperationStatus.PARTIAL
    store.boundary = None
    published = index_record(target, a.id)
    assert isinstance(published, LoadoutIndex)
    current, pending = published.index.current, published.index.pending
    assert current is not None and pending is not None
    ((ref, current_ids),), ((_, published_ids),) = current.membership, pending.membership

    third = _plan(home, store, c)
    _interrupt_before_preparation(third, monkeypatch)
    fourth = _plan(home, store, d)
    _interrupt_before_preparation(fourth, monkeypatch)
    interrupted = index_record(target, a.id)
    assert isinstance(interrupted, LoadoutIndex)
    previous = interrupted.index.previous
    assert previous == replace(
        current, membership=((ref, tuple(sorted(set(current_ids + published_ids)))),)
    )
    assert interrupted.index.current == current
    assert interrupted.index.pending is not None and interrupted.index.pending.version == d.version
    payload = path.read_bytes()
    assert b"[server-b]" in payload
    assert inspect_loadout(a.id, first.location, store).pending
    before = _store_bytes(store)
    assert (
        recover_loadout(a.id, first.location, store).lifecycle.status is OperationStatus.UNCHANGED
    )
    assert _store_bytes(store) == before
    direct = InstallationTarget(store, (("fixture", "direct"),))
    for candidate in (second, third):
        rendered = candidate.lifecycle.rendered
        for attempt in (apply_preview(preview(c, rendered, direct)), sync(c, rendered, direct)):
            assert attempt.status is OperationStatus.FAILED and attempt.error is not None
            assert (attempt.error.code, attempt.error.path, attempt.error.message) == (
                ErrorCode.CONFLICT,
                path,
                "This bundle already owns the resource through another installation scope",
            )
    assert (path.read_bytes(), _store_bytes(store)) == (payload, before)
    if settlement == "retry":
        _publish(_plan(home, store, d))
        assert inspect_loadout(a.id, first.location, store).version == d.version
        assert b"[server-d]" in path.read_bytes()
    _publish(preview_loadout_removal(a.id, first.location, store))
    assert path.read_bytes() == _FOREIGN_MCP


@pytest.mark.integration
def test_first_install_carries_a_published_claim_with_no_completed_generation(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    first = _plan(home, store, _bundle("A"))
    common = _asset(first, "common")

    def stop_after_the_first_claim(store: StateStore, plan: ResourcePlan) -> AnyJournal:
        if plan.resource.destination != common:
            raise OSError("interrupted after the first receipt")
        return prepare(store, plan)

    with monkeypatch.context() as faults:
        faults.setattr(lifecycle, "prepare", stop_after_the_first_claim)
        assert apply_loadout(first).lifecycle.status is OperationStatus.PARTIAL
    target = first.lifecycle.target
    admitted = index_record(target, "activation")
    assert isinstance(admitted, LoadoutIndex)
    pending = admitted.index.pending
    assert pending is not None and admitted.index.current is None
    published = tuple(pair for pair in pending.membership if pair[0].destination == common)
    assert published and (common / "common.txt").read_bytes() == b"common"
    uncommitted = tuple(ref for ref, _ in pending.membership if ref.destination != common)
    assert uncommitted
    assert tuple(store.read(resource_key(ref.destination, "receipt")) for ref in uncommitted) == (
        None,
    ) * len(uncommitted)

    second = _plan(home, store, _bundle("B"))
    authority_key = resource_key(common, "authority")
    authority = store.read(authority_key)
    assert authority is not None and store.delete(authority_key, expected=authority)
    before = _store_bytes(store)
    error = apply_loadout(second).lifecycle.error
    assert error is not None
    assert (error.code, error.path) == (ErrorCode.INVALID_STATE, common)
    assert _store_bytes(store) == before
    put(store, authority_key, authority)

    _interrupt_before_preparation(_plan(home, store, _bundle("B")), monkeypatch)
    _interrupt_before_preparation(_plan(home, store, _bundle("C")), monkeypatch)
    superseded = index_record(target, "activation")
    assert isinstance(superseded, LoadoutIndex)
    assert superseded.index.previous == replace(pending, membership=published)
    assert superseded.index.current is None
    assert set(uncommitted).issubset(superseded.index.residual)
    location = first.location
    recovered = recover_loadout("activation", location, store).lifecycle
    assert (recovered.status, recovered.error) == (OperationStatus.UNCHANGED, None)
    token = _publish(preview_loadout_removal("activation", location, store))
    assert inspect_loadout_activation("activation", location, store).retained_assets == (common,)
    assert (
        apply_loadout_confirmation(
            preview_loadout_confirmation(token, location, store)
        ).lifecycle.status
        is OperationStatus.APPLIED
    )
    assert not common.exists()


@pytest.mark.integration
@pytest.mark.parametrize("shared_selector", [False, True], ids=["disjoint", "pending-attribution"])
@pytest.mark.parametrize(
    ("superseded", "settlement"),
    [
        (False, "direct"),
        (True, "direct"),
        (False, "remove"),
        (False, "update"),
        (True, "remove"),
        (True, "update"),
    ],
    ids=[
        "pending-direct",
        "residual-direct",
        "pending-remove",
        "pending-update",
        "residual-remove",
        "residual-update",
    ],
)
def test_loadout_source_preserves_unmatched_direct_mcp_claims(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    shared_selector: bool,
    superseded: bool,
    settlement: str,
) -> None:
    home, source, _ = setup_files(tmp_path, SOURCE + "[claude]\ninstructions=[]\n")
    path = source / "mcp.toml"
    path.write_bytes(_FOREIGN_MCP)
    store = DirectoryStore(tmp_path / "state")
    wanted = _mcp_bundle("pending")
    plan = _plan(home, store, wanted)
    target = plan.lifecycle.target
    direct = InstallationTarget(store, (("fixture", "direct"),))
    if shared_selector:
        [artifact] = plan.lifecycle.rendered.artifacts
        rendering = RenderedBundle((replace(artifact, id=f"{target.context_digest[:32]}-direct"),))
        direct_bundle = wanted
    else:
        direct_bundle = _mcp_bundle("direct")
        [artifact] = _plan(home, store, direct_bundle).lifecycle.rendered.artifacts
        rendering = RenderedBundle((replace(artifact, id="direct"),))
    _interrupt_before_preparation(plan, monkeypatch)
    assert sync(direct_bundle, rendering, direct).status is OperationStatus.APPLIED

    before = _store_bytes(store)
    payload = path.read_bytes()
    conflicting = _plan(home, store, wanted, replace_modified=True)
    assert conflicting.diagnostic is not None
    assert (conflicting.diagnostic.code, conflicting.diagnostic.path) == (
        "source-ownership",
        path,
    )
    rejected = apply_loadout(conflicting).lifecycle
    assert rejected.status is OperationStatus.FAILED and rejected.error is not None
    assert (rejected.error.code, rejected.error.path) == (ErrorCode.CONFLICT, path)
    assert (_store_bytes(store), path.read_bytes()) == (before, payload)

    if superseded:
        _interrupt_before_preparation(_plan(home, store, _elsewhere()), monkeypatch)
        admitted = index_record(target, wanted.id)
        assert isinstance(admitted, LoadoutIndex)
        assert admitted.index.previous is None and admitted.index.pending is not None
        assert path in {ref.destination for ref in admitted.index.residual}
        assert path not in {ref.destination for ref, _ in admitted.index.pending.membership}

    if settlement != "direct":
        direct_key = index_key(wanted.id, direct.context_digest)
        receipt_key = resource_key(path, "receipt")
        direct_evidence = (store.read(direct_key), store.read(receipt_key), path.read_bytes())
        settlement_plan = (
            preview_loadout_removal(wanted.id, plan.location, store)
            if settlement == "remove"
            else _plan(home, store, _elsewhere())
        )
        _publish(settlement_plan)
        observed = inspect_loadout(wanted.id, plan.location, store)
        assert not observed.pending and observed.is_current == (settlement == "update")
        assert (store.read(direct_key), store.read(receipt_key), path.read_bytes()) == (
            direct_evidence
        )
        assert inspect_installation(wanted.id, direct).matches(direct_bundle, rendering)

    wrapper = store.read(index_key(wanted.id, target.context_digest))
    assert wrapper is not None
    removed = remove(wanted.id, direct)
    assert (removed.status, removed.error) == (OperationStatus.APPLIED, None)
    assert path.read_bytes() == _FOREIGN_MCP
    assert store.read(index_key(wanted.id, target.context_digest)) == wrapper


@pytest.mark.integration
def test_loadout_removal_leaves_pending_runtime_with_a_different_render_digest(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    wanted = _bundle("wanted")
    initial = _plan(home, store, wanted)
    common = _asset(initial, "common")
    [artifact] = (
        item for item in initial.lifecycle.rendered.artifacts if item.destination == common
    )
    direct_render = RenderedBundle((artifact,))
    _interrupt_before_preparation(initial, monkeypatch)
    direct = InstallationTarget(store, (("fixture", "direct"),))
    assert sync(wanted, direct_render, direct).status is OperationStatus.APPLIED
    admitted = index_record(initial.lifecycle.target, wanted.id)
    direct_index = index_record(direct, wanted.id)
    assert isinstance(admitted, LoadoutIndex) and admitted.index.pending is not None
    pending = admitted.index.pending
    assert isinstance(direct_index, Index) and direct_index.current is not None
    current = direct_index.current
    assert (current.version, current.bundle_digest) == (pending.version, pending.bundle_digest)
    assert current.render_digest != pending.render_digest
    assert set(current.membership).issubset(pending.membership)

    key = resource_key(common, "receipt")
    before = store.read(key)
    assert before is not None
    token = _publish(preview_loadout_removal(wanted.id, initial.location, store))
    observed = inspect_loadout_activation(wanted.id, initial.location, store)
    assert observed.retained_assets == ()
    confirmed = apply_loadout_confirmation(
        preview_loadout_confirmation(token, initial.location, store)
    )
    assert confirmed.lifecycle.status is OperationStatus.APPLIED
    assert (store.read(key), (common / "common.txt").read_bytes()) == (before, b"common")
    assert inspect_installation(wanted.id, direct).matches(wanted, direct_render)
    assert remove(wanted.id, direct).status is OperationStatus.APPLIED
    assert not common.exists()


@pytest.mark.integration
@pytest.mark.parametrize("runtime", [False, True], ids=["shared-resource", "retained-runtime"])
def test_legacy_source_removal_cannot_strand_an_unmatched_claim(
    tmp_path: Path, runtime: bool
) -> None:
    home, source, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    bundle = (
        _bundle("legacy")
        if runtime
        else Bundle.from_artifacts(
            BundleIdentity("activation", "legacy"),
            (
                McpArtifact("dependent", "dependent-server", Command(("fixture",))),
                McpArtifact("required", "required-server", Command(("fixture",))),
            ),
            dependencies=(Dependency("dependent", "required"),),
        )
    )
    initial = _plan(home, store, bundle)
    rendered = initial.lifecycle.rendered
    direct = InstallationTarget(store, (("fixture", "direct"),))
    assert sync(bundle, rendered, direct).status is OperationStatus.APPLIED
    existing = index_record(direct, bundle.id)
    assert isinstance(existing, Index) and existing.current is not None
    path = _asset(initial, "common") if runtime else source / "mcp.toml"
    [(ref, ids)] = (item for item in existing.current.membership if item[0].destination == path)
    receipt = read_record(store, resource_key(path, "receipt"), Receipt)
    assert receipt is not None
    required = tuple(claim.claim_id for claim in receipt.claims if not claim.requirements)
    assert len(required) == 1 and set(required).issubset(ids)
    target = initial.lifecycle.target
    put_index(
        target,
        bundle.id,
        replace(
            existing,
            context_digest=target.context_digest,
            current=replace(existing.current, membership=((ref, required),)),
            residual=existing.resources,
        ),
    )
    before = _store_bytes(store)
    rejected = apply_loadout(preview_loadout_removal(bundle.id, initial.location, store)).lifecycle
    assert rejected.status is OperationStatus.FAILED and rejected.error is not None
    assert (rejected.error.code, rejected.error.path, rejected.error.message) == (
        ErrorCode.CONFLICT,
        path,
        "cannot retire an asset with an active reference",
    )
    assert _store_bytes(store) == before
    assert inspect_installation(bundle.id, direct).matches(bundle, rendered)


@pytest.mark.integration
def test_scope_enumeration_only_reads_fixed_index_keys(tmp_path: Path) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    keys = ("index/activation/host-metadata", "index/activation/" + "a" * 64 + "/host")
    for key in keys:
        put(store, key, b"host metadata")
    _publish(_plan(home, store, _bundle("A")))
    assert tuple(store.read(key) for key in keys) == (b"host metadata", b"host metadata")

    real_key = index_key("activation", "a" * 64)
    put(store, real_key, b"corrupt index")
    attempt = _plan(home, store, _bundle("B"))
    assert attempt.lifecycle.error is not None
    assert attempt.lifecycle.error.code is ErrorCode.INVALID_STATE
    assert real_key in attempt.lifecycle.error.message


@pytest.mark.integration
@pytest.mark.parametrize(
    "boundary", ["source-admission", "source-final", "cleanup-pending", "confirmed"]
)
def test_activation_index_cas_failures_preserve_the_admitted_authority(
    tmp_path: Path, boundary: str
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = BoundaryStore(tmp_path / "state")
    old = _plan(home, store, _bundle("A"))
    original = _publish(old)
    next_plan = _plan(home, store, _bundle("B"))
    if boundary.startswith("source-"):
        store.boundary = boundary
        result = apply_loadout(next_plan).lifecycle
        assert result.error is not None and result.error.code is ErrorCode.CONCURRENT_CHANGE
        observed = inspect_loadout_activation("activation", old.location, store)
        if boundary == "source-admission":
            assert (result.status, observed.token) == (OperationStatus.FAILED, original)
            assert (_asset(old, "server") / "server.txt").read_bytes() == b"A"
        else:
            assert (result.status, observed.token) == (OperationStatus.PARTIAL, None)
            assert observed.error is not None and observed.error.code is ErrorCode.RECOVERY_NEEDED
        return
    new = _publish(next_plan)
    cleanup = preview_loadout_confirmation(new, old.location, store)
    store.boundary = boundary
    confirmed = apply_loadout_confirmation(cleanup)
    assert (
        confirmed.lifecycle.error is not None
        and confirmed.lifecycle.error.code is ErrorCode.CONCURRENT_CHANGE
    )
    if boundary == "cleanup-pending":
        assert (confirmed.lifecycle.status, confirmed.activation.phase) == (
            OperationStatus.FAILED,
            LoadoutActivationPhase.PENDING,
        )
        assert (_asset(old, "server") / "server.txt").read_bytes() == b"A"
    else:
        assert (confirmed.lifecycle.status, confirmed.activation.phase) == (
            OperationStatus.PARTIAL,
            LoadoutActivationPhase.CLEANUP_PENDING,
        )
        assert confirmed.activation.retained_assets == (_asset(next_plan, "common"),)
    assert confirmed.activation.token == new


def _interrupted_cleanup(
    tmp_path: Path,
) -> tuple[Path, BoundaryStore, LoadoutPreview, LoadoutActivationToken, Path]:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = BoundaryStore(tmp_path / "state")
    initial = _plan(home, store, _bundle("A"))
    _publish(initial)
    token = _publish(_plan(home, store, _bundle("B")))
    plan = preview_loadout_confirmation(token, initial.location, store)
    store.boundary = "confirmed"
    result = apply_loadout_confirmation(plan)
    assert result.lifecycle.status is OperationStatus.PARTIAL
    store.boundary = None
    asset = _asset(initial, "server")
    assert not asset.exists()
    return home, store, initial, token, asset


@pytest.mark.integration
def test_activation_error_preserves_receipt_proven_retirement_progress(tmp_path: Path) -> None:
    _, store, initial, _, retired = _interrupted_cleanup(tmp_path)
    path = initial.location.source_path / "mcp.toml"
    put(store, resource_key(path, "receipt"), b"invalid receipt")
    before = _store_bytes(store)
    observed = inspect_loadout_activation("activation", initial.location, store)
    assert (observed.phase, observed.token, observed.retained_assets) == (
        LoadoutActivationPhase.CLEANUP_PENDING,
        None,
        (_asset(initial, "common"),),
    )
    assert observed.error is not None and observed.error.code is ErrorCode.INVALID_STATE
    assert (_store_bytes(store), retired.exists()) == (before, False)


@pytest.mark.integration
@pytest.mark.parametrize("operation", ["confirm", "recover", "update"])
@pytest.mark.parametrize("link", [False, True], ids=["file", "symlink"])
def test_completed_retirement_leaves_replacement_payload_alone(
    tmp_path: Path, operation: str, link: bool
) -> None:
    home, store, initial, token, asset = _interrupted_cleanup(tmp_path)
    location = initial.location
    foreign = tmp_path / "foreign" if link else asset
    foreign.write_bytes(b"foreign replacement")
    if link:
        asset.symlink_to(foreign)
    observed = inspect_loadout_activation("activation", location, store)
    assert observed.phase is LoadoutActivationPhase.CLEANUP_PENDING and observed.token == token
    assert observed.retained_assets == (_asset(initial, "common"),)
    if not link:
        reacquire = apply_loadout(_plan(home, store, _bundle("A"))).lifecycle
        assert reacquire.error is not None
        assert (reacquire.error.code, reacquire.error.path) == (ErrorCode.UNSAFE_PATH, asset)
    receipt_key = resource_key(asset, "receipt")
    receipt = store.read(receipt_key)
    assert receipt is not None
    if operation == "confirm":
        confirm = preview_loadout_confirmation(token, location, store)
        with store.lock(f"resource/{destination_key(asset)}", 0):
            blocked = apply_loadout_confirmation(confirm)
            assert blocked.lifecycle.error is not None
            assert (
                blocked.lifecycle.error.code is ErrorCode.BUSY and blocked.activation.token is None
            )
            assert blocked.activation.phase is LoadoutActivationPhase.CLEANUP_PENDING
            assert blocked.activation.error == blocked.lifecycle.error
        result = apply_loadout_confirmation(confirm).lifecycle
    elif operation == "recover":
        result = recover_loadout("activation", location, store).lifecycle
    else:
        result = apply_loadout(_plan(home, store, _bundle("C"))).lifecycle
    assert (result.status, result.error) == (OperationStatus.APPLIED, None)
    assert store.read(receipt_key) == receipt
    assert asset.read_bytes() == b"foreign replacement" and asset.is_symlink() == link
    observed = inspect_loadout_activation("activation", location, store)
    if operation == "update":
        assert result.observation.version == "C"
        assert observed.phase is LoadoutActivationPhase.PENDING
        assert observed.token is not None and observed.token != token
    else:
        assert (observed.phase, observed.token, observed.retained_assets) == (
            LoadoutActivationPhase.CONFIRMED,
            token,
            (),
        )


@pytest.mark.integration
@pytest.mark.parametrize("evidence", ["receipt", "preparation", "authority"])
def test_completed_retirement_evidence_changes_stale_confirmation(
    tmp_path: Path, evidence: str
) -> None:
    _, store, initial, token, asset = _interrupted_cleanup(tmp_path)
    plan = preview_loadout_confirmation(token, initial.location, store)
    key = resource_key(asset, "receipt")
    receipt = read_record(store, key, Receipt)
    assert receipt is not None and receipt.claims == ()
    transaction = "f" * 32
    expected = ErrorCode.CONCURRENT_CHANGE
    if evidence == "receipt":
        put(store, key, encode(replace(receipt, transaction_id=transaction)))
    elif evidence == "preparation":
        preparation = Preparation(
            receipt.resource, transaction, transaction_path(asset, transaction)
        )
        put(store, resource_key(asset, "preparation"), encode(preparation))
    else:
        authority_key = resource_key(asset, "authority")
        authority = store.read(authority_key)
        assert authority is not None and store.delete(authority_key, expected=authority)
        expected = ErrorCode.INVALID_STATE
    result = apply_loadout_confirmation(plan)
    assert result.lifecycle.status is OperationStatus.FAILED
    assert result.lifecycle.error is not None
    assert (result.lifecycle.error.code, result.lifecycle.error.path) == (
        expected,
        asset,
    )
    assert result.activation.phase is LoadoutActivationPhase.CLEANUP_PENDING


@pytest.mark.integration
@pytest.mark.parametrize("held", [False, True])
def test_wrapped_source_current_requires_scope_attribution(tmp_path: Path, held: bool) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    initial = _plan(home, store, _bundle("A"))
    _publish(initial)
    if held:
        _publish(_plan(home, store, _bundle("B")))
    common = _asset(initial, "common")
    key = resource_key(common, "receipt")
    receipt = read_record(store, key, Receipt)
    assert receipt is not None
    [claim] = receipt.claims
    put(store, key, encode(replace(receipt, claims=(replace(claim, artifact_id="other"),))))
    source = inspect_loadout("activation", initial.location, store)
    assert (source.is_current, source.version) == (False, "B" if held else "A")
    activation = inspect_loadout_activation("activation", initial.location, store)
    assert activation.error is not None
    assert (activation.error.code, activation.error.path) == (ErrorCode.INVALID_STATE, common)


@pytest.mark.integration
def test_wrapped_source_current_requires_active_resource_authority(tmp_path: Path) -> None:
    home, source, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    initial = _plan(home, store, _bundle("A"))
    _publish(initial)
    path = source / "mcp.toml"
    key = resource_key(path, "authority")
    authority = store.read(key)
    assert authority is not None and store.delete(key, expected=authority)
    before = _store_bytes(store)

    observed = inspect_loadout("activation", initial.location, store)
    [resource] = (item for item in observed.resources if item.destination == path)
    assert (observed.is_current, observed.version) == (False, "A")
    assert resource.error is not None
    assert (resource.error.code, resource.error.path) == (ErrorCode.INVALID_STATE, path)
    activation = inspect_loadout_activation("activation", initial.location, store)
    assert (activation.token, activation.error) == (None, resource.error)
    assert _store_bytes(store) == before


@pytest.mark.integration
def test_unparseable_owned_source_reports_modified_at_destination(tmp_path: Path) -> None:
    home, source, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    initial = _plan(home, store, _bundle("A"))
    token = _publish(initial)
    path = source / "mcp.toml"
    path.write_bytes(b"[not-valid")
    activation = inspect_loadout_activation("activation", initial.location, store)
    confirmation = preview_loadout_confirmation(token, initial.location, store)
    assert (activation.phase, activation.token) == (LoadoutActivationPhase.PENDING, None)
    assert activation.error == confirmation.lifecycle.error
    assert activation.error is not None
    assert (activation.error.code, activation.error.message, activation.error.path) == (
        ErrorCode.MODIFIED,
        "Loadout activation requires intact owned content",
        path,
    )


@pytest.mark.integration
@pytest.mark.parametrize("after_commit", [0, 1, 2, 3])
def test_recovery_preserves_old_and_prospective_runtime_claims_after_source_crash(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    after_commit: int,
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = BoundaryStore(tmp_path / "state")
    initial = _plan(home, store, _bundle("A"))
    old_token = _publish(initial)
    next_plan = _plan(home, store, _bundle("B"))
    commits = 0

    def crash(store: StateStore, journal: Journal) -> None:
        nonlocal commits
        publish(store, journal)
        commits += 1
        if commits == after_commit:
            raise SystemExit("after source receipt")

    with monkeypatch.context() as patch:
        if after_commit:
            patch.setattr(lifecycle, "publish", crash)
        else:
            store.boundary, store.crash = "source-admission", True
        with pytest.raises(SystemExit):
            apply_loadout(next_plan)
    reopened = DirectoryStore(store.location)
    location = initial.location
    old_asset, new_asset = _asset(initial, "server"), _asset(next_plan, "server")
    common = _asset(initial, "common")
    committed_paths = {old_asset, common}
    if new_asset.is_dir():
        committed_paths.add(new_asset)
    assert (old_asset / "server.txt").read_bytes() == b"A"
    assert inspect_loadout_activation("activation", location, reopened).token is None
    assert recover_loadout("activation", location, reopened).lifecycle.status is (
        OperationStatus.APPLIED if after_commit else OperationStatus.UNCHANGED
    )
    recovered = inspect_loadout_activation("activation", location, reopened)
    assert recovered.phase is LoadoutActivationPhase.PENDING and recovered.token is None
    assert recovered.error is not None and recovered.error.code is ErrorCode.RECOVERY_NEEDED
    removal = _publish(preview_loadout_removal("activation", location, reopened))
    assert removal.activation_id != old_token.activation_id
    assert (
        set(inspect_loadout_activation("activation", location, reopened).retained_assets)
        == committed_paths
    )
    cleaned = apply_loadout_confirmation(preview_loadout_confirmation(removal, location, reopened))
    assert cleaned.lifecycle.status is OperationStatus.APPLIED
    assert {path for path in committed_paths if path.exists()} == set()


@pytest.mark.integration
@pytest.mark.parametrize("after_commit", [0, 1, 2])
def test_recovery_reconciles_existing_cleanup_journals_without_starting_new_retirements(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    after_commit: int,
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = BoundaryStore(tmp_path / "state")
    initial = _plan(home, store, _bundle("A"))
    _publish(initial)
    location = initial.location
    removed = _publish(preview_loadout_removal("activation", location, store))
    plan = preview_loadout_confirmation(removed, location, store)
    commits: list[Path] = []

    def crash(store: StateStore, journal: Journal) -> None:
        publish(store, journal)
        commits.append(journal.resource.destination)
        if len(commits) == after_commit:
            raise SystemExit("after cleanup receipt")

    with monkeypatch.context() as patch:
        if after_commit:
            patch.setattr(lifecycle, "publish", crash)
        else:
            store.boundary, store.crash = "cleanup-pending", True
        with pytest.raises(SystemExit):
            apply_loadout_confirmation(plan)
    reopened = DirectoryStore(store.location)
    old_asset, common = _asset(initial, "server"), _asset(initial, "common")
    assert commits == [old_asset, common][:after_commit]
    record = index_record(location.installation(reopened), "activation")
    assert isinstance(record, LoadoutIndex)
    assert {ref.destination for ref, _ in record.retained} == {old_asset, common}
    if after_commit == 2:
        old_asset.write_bytes(b"foreign after transaction cleanup")
    assert recover_loadout("activation", location, reopened).lifecycle.status is (
        OperationStatus.APPLIED if after_commit else OperationStatus.UNCHANGED
    )
    observed = inspect_loadout_activation("activation", location, reopened)
    remaining = {old_asset, common} - set(commits)
    assert observed.token == removed and set(observed.retained_assets) == remaining
    foreign = {old_asset} if after_commit == 2 else set()
    assert {path for path in (old_asset, common) if path.exists()} == remaining | foreign
    replay = apply_loadout_confirmation(preview_loadout_confirmation(removed, location, reopened))
    assert replay.lifecycle.status is (
        OperationStatus.APPLIED if remaining else OperationStatus.UNCHANGED
    )
    assert replay.activation.phase is LoadoutActivationPhase.CONFIRMED
    if after_commit == 2:
        assert old_asset.read_bytes() == b"foreign after transaction cleanup"


@pytest.mark.integration
def test_legacy_recovery_remains_legacy_until_explicit_migration(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    bundle = _bundle("A")
    plan = _plan(home, store, bundle)

    def crash(store: StateStore, journal: Journal) -> None:
        publish(store, journal)
        raise SystemExit("legacy source receipt committed")

    with monkeypatch.context() as patch:
        patch.setattr(lifecycle, "publish", crash)
        with pytest.raises(SystemExit):
            apply_loadout(plan)
    target = plan.lifecycle.target
    record = index_record(target, bundle.id)
    assert isinstance(record, LoadoutIndex)
    put_index(target, bundle.id, record.index)
    before = _store_bytes(store)
    interrupted = inspect_loadout_activation(bundle.id, plan.location, store)
    assert interrupted.phase is LoadoutActivationPhase.UNTRACKED
    assert interrupted.error is not None and interrupted.error.code is ErrorCode.RECOVERY_NEEDED
    assert _store_bytes(store) == before
    assert (
        recover_loadout(bundle.id, plan.location, store).lifecycle.status is OperationStatus.APPLIED
    )
    assert index_record(target, bundle.id) == record.index
    activation = _publish(_plan(home, store, bundle))
    assert activation.activation_id != record.activation_id


@pytest.mark.integration
def test_retained_receipt_requires_matching_resource_authority(tmp_path: Path) -> None:
    home, _, _ = setup_files(tmp_path, SOURCE + "[claude]\n")
    store = DirectoryStore(tmp_path / "state")
    first = _plan(home, store, _bundle("A"))
    _publish(first)
    token = _publish(_plan(home, store, _bundle("B")))
    asset = _asset(first, "server")
    key = resource_key(asset, "authority")
    authority = store.read(key)
    assert authority is not None and store.delete(key, expected=authority)
    before = _store_bytes(store)
    rejected = apply_loadout_confirmation(
        preview_loadout_confirmation(token, first.location, store)
    )
    assert (
        rejected.lifecycle.error is not None
        and rejected.lifecycle.error.code is ErrorCode.INVALID_STATE
    )
    assert rejected.lifecycle.error.path == asset and rejected.activation.token is None
    assert inspect_loadout("activation", first.location, store).is_current
    assert _store_bytes(store) == before and (asset / "server.txt").read_bytes() == b"A"
