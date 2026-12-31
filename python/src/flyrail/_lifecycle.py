import math
import uuid
from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack, contextmanager, suppress
from dataclasses import replace
from pathlib import Path

from flyrail._codec import encode
from flyrail._filesystem import require_private_directories
from flyrail._loadout_state import (
    DIRECT_MUTATION,
    RECOVER_ACTIVATION,
    admission_previous,
    members,
    missing_receipt,
    protect_requirements,
    protect_scopes,
    reconciled_cleanup,
    require_authority,
    retained_state,
    scope_indexes,
    scope_prefix,
    source_claims,
)
from flyrail._observation import ObservationFailure
from flyrail._resource_io import (
    admit,
    ancestors,
    failure,
    require,
    require_resource,
    unsupported,
    validate_kind,
)
from flyrail._resource_models import (
    Ancestor,
    Generation,
    Index,
    IndexRecord,
    LoadoutActivationPhase,
    LoadoutIndex,
    Preparation,
    Receipt,
    ResourceRef,
    Revision,
    resource_order,
    source_index,
)
from flyrail._resource_plan import (
    artifact_claim,
    plan_resource,
    recorded_selectors,
    resource,
    snapshot_resource,
    stored_receipt,
    summary,
)
from flyrail._resource_transaction import (
    Journal,
    cleanup,
    finish_committed,
    pending_recovery,
    plan_ancestors,
    prepare,
    publish,
    recover,
)
from flyrail._state import (
    destination_key,
    index_key,
    physical_location,
    read_index,
    read_record,
    resource_key,
    store_lock,
    write_record,
)
from flyrail._validation import portable_path_key, validate_identifier
from flyrail.authority import (
    Claim,
    _management_name,
    _UnsafeDestination,
)
from flyrail.bundle import Bundle
from flyrail.configuration import (
    InstallationObservation,
    InstallationResult,
    InstallationTarget,
    LifecyclePreview,
    ResourceObservation,
    ResourcePlan,
    ResourceResult,
    _LoadoutConfirmation,
    _LoadoutSource,
)
from flyrail.editors import Acquisition, EditStatus
from flyrail.models import OperationStatus
from flyrail.observations import ErrorCode, TargetError
from flyrail.rendered import DependencyMode, NoticeKind, RenderedArtifact, RenderedBundle
from flyrail.stores import StateStore, StoreBusy


class StoreOverlap(ValueError):
    pass


def error_detail(error: OSError | ObservationFailure | ValueError | StoreBusy) -> TargetError:
    if isinstance(error, ObservationFailure):
        return error.error
    if isinstance(error, StoreBusy):
        return TargetError(ErrorCode.BUSY, str(error))
    if isinstance(error, _UnsafeDestination):
        return TargetError(ErrorCode.UNSAFE_PATH, str(error), error.path)
    if isinstance(error, OSError):
        return TargetError(
            ErrorCode.UNSUPPORTED if unsupported(error) else ErrorCode.IO_ERROR,
            str(error),
            Path(error.filename) if error.filename else None,
            error.errno,
        )
    return TargetError(ErrorCode.INVALID_STATE, str(error))


def _index(identifier: str, target: InstallationTarget) -> IndexRecord | None:
    return read_index(
        target.store,
        index_key(identifier, target.context_digest),
        loadout=("destination", "loadout") in target.context,
    )


def _expects_receipt(record: IndexRecord | None, ref: ResourceRef) -> bool:
    if isinstance(record, LoadoutIndex) and any(member == ref for member, _ in record.retained):
        return True
    index = source_index(record)
    generations = () if index is None else (index.current, index.previous)
    return any(
        ref == member
        for generation in generations
        if generation is not None
        for member, _ in generation.membership
    )


def _check_receipt(store: StateStore, index: IndexRecord | None, ref: ResourceRef) -> None:
    if (
        _expects_receipt(index, ref)
        and read_record(store, resource_key(ref.destination, "receipt"), Receipt) is None
    ):
        error = missing_receipt(ref)
        raise failure(error.code, error.message, error.path)


def has_resource_recovery(store: StateStore, refs: tuple[ResourceRef, ...]) -> bool:
    return any(
        store.read(resource_key(ref.destination, entry)) is not None
        for ref in refs
        for entry in ("preparation", "journal")
    )


def _overlap(left: Path, right: Path) -> bool:
    first = tuple(portable_path_key(part) for part in left.parts)
    second = tuple(portable_path_key(part) for part in right.parts)
    return first[: min(len(first), len(second))] == second[: min(len(first), len(second))]


def _overlaps_transaction(path: Path, destination: Path) -> bool:
    parent = tuple(portable_path_key(part) for part in destination.parent.parts)
    selected = tuple(portable_path_key(part) for part in path.parts)
    if len(selected) <= len(parent):
        return selected == parent[: len(selected)]
    return selected[: len(parent)] == parent and _management_name(path.parts[len(parent)])


def _references(
    rendered: RenderedBundle,
    index: IndexRecord | None,
    target: InstallationTarget,
    bundle: Bundle | None,
    resolved: dict[str, ResourceRef] | None = None,
) -> tuple[ResourceRef, ...]:
    stores = tuple(
        physical_location(path)
        for path in (target.store.location, target.store.staging_directory)
        if path is not None
    )
    for source in () if bundle is None else bundle.source_roots:
        if any(_overlap(source, store) for store in stores):
            raise ValueError("state store overlaps bundle source")
    if resolved is None:
        resolved = {artifact.id: resource(artifact) for artifact in rendered.artifacts}
    outputs: dict[ResourceRef, list[Path]] = {}
    for artifact in rendered.artifacts:
        ref = resolved[artifact.id]
        outputs.setdefault(ref, []).append(
            ref.destination / artifact.subtree if artifact.subtree else ref.destination
        )
    refs = set(resolved.values())
    if index is not None:
        refs.update(index.resources)
    result = tuple(sorted(refs, key=lambda ref: str(ref.destination)))
    if len({ref.destination for ref in result}) != len(result):
        raise ValueError("resource kinds disagree at the same destination")
    for ref in result:
        if any(
            _overlap(ref.destination, store) or _overlaps_transaction(store, ref.destination)
            for store in stores
        ):
            raise StoreOverlap("state store overlaps a resource or authority")
        for source in () if bundle is None else bundle.source_roots:
            if _overlaps_transaction(source, ref.destination):
                raise ValueError("resource authority overlaps bundle source")
            if any(_overlap(source, output) for output in outputs.get(ref, ())):
                raise ValueError("resource output overlaps bundle source")
    return result


def _selectors(
    rendered: RenderedBundle, resolved: dict[str, ResourceRef]
) -> dict[ResourceRef, tuple[str, ...]]:
    selectors: dict[ResourceRef, tuple[str, ...]] = {}
    for artifact in rendered.artifacts:
        if artifact.subtree is not None:
            ref = resolved[artifact.id]
            selectors[ref] = (*selectors.get(ref, ()), artifact.subtree)
    return selectors


def _order(
    plans: tuple[ResourcePlan, ...], rendered: RenderedBundle, by_id: dict[str, ResourceRef]
) -> tuple[ResourcePlan, ...]:
    refs = {plan.resource.destination: plan.resource for plan in plans}
    edges: set[tuple[ResourceRef, ResourceRef]] = set()
    for edge in rendered.dependencies:
        dependent, dependency = by_id[edge.dependent], by_id[edge.required]
        if dependent != dependency:
            edges.add((dependent, dependency))
    for plan in plans:
        for old in () if plan.previous is None else plan.previous.claims:
            new = next(
                (item for item in plan.receipt.claims if item.claim_id == old.claim_id), None
            )
            for path, claim_id in old.requirements:
                required = refs.get(path)
                if required is None or required == plan.resource:
                    continue
                required_plan = next(item for item in plans if item.resource == required)
                old_asset = next(
                    (
                        item
                        for item in (
                            () if required_plan.previous is None else required_plan.previous.claims
                        )
                        if item.claim_id == claim_id
                    ),
                    None,
                )
                new_asset = next(
                    (item for item in required_plan.receipt.claims if item.claim_id == claim_id),
                    None,
                )
                if (
                    old_asset is not None
                    and new_asset is not None
                    and old_asset.installed != new_asset.installed
                    and (path, claim_id) not in old.stable_requirements
                ):
                    raise ValueError(
                        "referenced asset changes require a distinct revision destination"
                    )
                if old_asset is not None and new_asset is None:
                    if new is not None and (path, claim_id) in new.requirements:
                        raise ValueError("cannot retire an asset with an active reference")
                    edges.add((required, plan.resource))
    pending = {plan.resource: plan for plan in plans}
    ordered = []
    while pending:
        ready = sorted(
            (ref for ref in pending if not any(a == ref and b in pending for a, b in edges)),
            key=lambda ref: str(ref.destination),
        )
        if not ready:
            raise ValueError("cyclic resource dependencies")
        for ref in ready:
            ordered.append(pending.pop(ref))
    return tuple(ordered)


def _preview(
    identifier: str,
    bundle: Bundle | None,
    rendered: RenderedBundle,
    target: InstallationTarget,
    acquisition: Acquisition,
    replace_modified: bool,
    *,
    loadout: bool = False,
) -> LifecyclePreview:
    index = _index(identifier, target)
    if isinstance(index, LoadoutIndex) and not loadout:
        raise failure(ErrorCode.CONFLICT, DIRECT_MUTATION, target.store.location)
    resolved = {artifact.id: resource(artifact) for artifact in rendered.artifacts}
    refs = _references(rendered, index, target, bundle, resolved)
    by_id = {artifact.id: artifact for artifact in rendered.artifacts}
    requirements: dict[str, set[tuple[Path, str]]] = {
        artifact.id: set() for artifact in rendered.artifacts
    }
    stable_contracts: dict[str, set[tuple[Path, str]]] = {
        artifact.id: set() for artifact in rendered.artifacts
    }
    for edge in rendered.dependencies:
        required = resolved[edge.required]
        pair = (
            required.destination,
            artifact_claim(by_id[edge.required]).identity(required.authority),
        )
        requirements[edge.dependent].add(pair)
        if edge.mode is DependencyMode.STABLE_REFERENCE:
            stable_contracts[edge.dependent].add(pair)
    grouped: dict[tuple[ResourceRef, Claim], RenderedArtifact] = {}
    for artifact in rendered.artifacts:
        ref = resolved[artifact.id]
        key = (ref, artifact_claim(artifact))
        previous_artifact = grouped.get(key)
        if previous_artifact is not None:
            if (
                previous_artifact.content != artifact.content
                or previous_artifact.family != artifact.family
                or previous_artifact.schema_requirements != artifact.schema_requirements
            ):
                raise ValueError("physical aliases have incompatible desired content")
            if stable_contracts[previous_artifact.id] != stable_contracts[artifact.id]:
                raise ValueError("physical aliases have incompatible stable-reference requirements")
            grouped[key] = replace(
                previous_artifact,
                require_existing=previous_artifact.require_existing or artifact.require_existing,
            )
            requirements[previous_artifact.id].update(requirements[artifact.id])
        else:
            grouped[key] = artifact
    selected_artifacts: dict[ResourceRef, list[RenderedArtifact]] = {}
    for (ref, _), artifact in grouped.items():
        selected_artifacts.setdefault(ref, []).append(artifact)
    normalized_requirements = {key: tuple(sorted(value)) for key, value in requirements.items()}
    stable_requirements = {key: tuple(sorted(value)) for key, value in stable_contracts.items()}
    provenance = scope_indexes(target.store, identifier, target.context_digest, refs)
    cleanup = (
        isinstance(index, LoadoutIndex) and index.phase is LoadoutActivationPhase.CLEANUP_PENDING
    )
    if cleanup and has_resource_recovery(target.store, refs):
        raise failure(ErrorCode.RECOVERY_NEEDED, RECOVER_ACTIVATION, None)
    remaining, completed = (
        retained_state(index, target, selected_artifacts)
        if isinstance(index, LoadoutIndex) and cleanup
        else ((), ())
    )
    completed_refs = {receipt.resource for receipt in completed}
    desired_selectors = _selectors(rendered, resolved)
    snapshots = {
        ref: snapshot_resource(target.store, ref, identifier, desired_selectors.get(ref, ()))
        for ref in refs
        if ref not in completed_refs
    }
    if not loadout:
        protect_scopes(
            target.store,
            provenance,
            tuple(state.receipt for state in snapshots.values() if state.receipt),
        )
    recovery = loadout and any(state.recovery for state in snapshots.values())
    if isinstance(index, LoadoutIndex) and not cleanup and not recovery:
        remaining, _ = retained_state(index, target)
    source = (
        source_claims(
            identifier,
            target,
            index,
            snapshots,
            {
                (ref.destination, claim.identity(ref.authority)): artifact
                for (ref, claim), artifact in grouped.items()
            },
            normalized_requirements,
            stable_requirements,
            replace_modified,
            remaining,
        )
        if loadout and not recovery
        else None
    )
    retirements = {} if source is None else dict(source.retirements)
    plans = tuple(
        plan_resource(
            target.store,
            ref,
            identifier,
            bundle,
            rendered,
            tuple(selected_artifacts.get(ref, ())),
            acquisition,
            replace_modified,
            normalized_requirements,
            stable_requirements,
            snapshot=snapshots[ref],
            retire_claims=frozenset(retirements.get(ref, ())) if loadout else None,
        )
        for ref in snapshots
    )
    plans = tuple(
        replace(plan, after=plan.before, error=missing_receipt(plan.resource))
        if plan.previous is None and _expects_receipt(index, plan.resource)
        else plan
        for plan in plans
    )
    if loadout and provenance:
        protect_scopes(
            target.store,
            provenance,
            tuple(plan.previous for plan in plans if plan.previous is not None),
            planned={plan.resource: plan.receipt for plan in plans},
        )
    if source is not None:
        protect_requirements(source, plans)
    generation = (
        None
        if bundle is None
        else Generation(
            bundle.version,
            bundle.content_digest,
            rendered.content_digest,
            tuple(
                (
                    ref,
                    tuple(
                        sorted(
                            artifact_claim(artifact).identity(ref.authority)
                            for artifact in selected_artifacts[ref]
                        )
                    ),
                )
                for ref in refs
                if ref in selected_artifacts
            ),
        )
    )
    error = (
        TargetError(ErrorCode.UNSUPPORTED, "rendered target has unsupported requirements")
        if any(notice.kind is NoticeKind.UNSUPPORTED for notice in rendered.notices)
        else None
    )
    if recovery:
        error = TargetError(ErrorCode.RECOVERY_NEEDED, RECOVER_ACTIVATION)
    return LifecyclePreview(
        identifier,
        bundle,
        rendered,
        target,
        acquisition,
        replace_modified,
        source_index(index),
        generation,
        plans
        if error is not None or any(plan.error is not None for plan in plans)
        else _order(plans, rendered, resolved),
        error,
        _loadout=_LoadoutSource(() if source is None else source.retained) if loadout else None,
        _scope_indexes=provenance,
        _completed_retirements=completed,
        _loadout_index=index if isinstance(index, LoadoutIndex) else None,
    )


def _public_preview(
    identifier: str,
    bundle: Bundle | None,
    rendered: RenderedBundle,
    target: InstallationTarget,
    acquisition: Acquisition,
    replace_modified: bool,
    *,
    loadout: bool = False,
) -> LifecyclePreview:
    try:
        return _preview(
            identifier, bundle, rendered, target, acquisition, replace_modified, loadout=loadout
        )
    except (OSError, ObservationFailure, _UnsafeDestination, StoreBusy) as error:
        return _failed_preview(
            identifier,
            bundle,
            rendered,
            target,
            acquisition,
            replace_modified,
            error_detail(error),
            loadout=loadout,
        )


def _failed_preview(
    identifier: str,
    bundle: Bundle | None,
    rendered: RenderedBundle,
    target: InstallationTarget,
    acquisition: Acquisition,
    replace_modified: bool,
    error: TargetError,
    *,
    loadout: bool,
) -> LifecyclePreview:
    return LifecyclePreview(
        identifier,
        bundle,
        rendered,
        target,
        acquisition,
        replace_modified,
        None,
        None,
        (),
        error,
        _loadout=_LoadoutSource(()) if loadout else None,
    )


def preview_loadout_source(
    bundle_id: str,
    bundle: Bundle | None,
    rendered: RenderedBundle,
    target: InstallationTarget,
    replace_modified: bool,
    *,
    error: TargetError | None = None,
) -> LifecyclePreview:
    validate_identifier(bundle_id, "bundle id")
    if not isinstance(replace_modified, bool):
        raise TypeError("invalid replacement policy")
    if error is not None:
        return _failed_preview(
            bundle_id,
            bundle,
            rendered,
            target,
            Acquisition.CONFLICT,
            replace_modified,
            error,
            loadout=True,
        )
    return _public_preview(
        bundle_id, bundle, rendered, target, Acquisition.CONFLICT, replace_modified, loadout=True
    )


def preview(
    bundle: Bundle,
    rendered: RenderedBundle,
    target: InstallationTarget,
    *,
    acquisition: Acquisition = Acquisition.CONFLICT,
    replace_modified: bool = False,
) -> LifecyclePreview:
    if (
        not isinstance(bundle, Bundle)
        or type(rendered) is not RenderedBundle
        or type(target) is not InstallationTarget
    ):
        raise TypeError(
            "preview requires a bundle snapshot, rendered bundle and installation target"
        )
    if not isinstance(acquisition, Acquisition) or not isinstance(replace_modified, bool):
        raise TypeError("invalid acquisition or replacement policy")
    return _public_preview(bundle.id, bundle, rendered, target, acquisition, replace_modified)


def preview_removal(
    bundle_id: str, target: InstallationTarget, *, replace_modified: bool = False
) -> LifecyclePreview:
    validate_identifier(bundle_id, "bundle id")
    if type(target) is not InstallationTarget or not isinstance(replace_modified, bool):
        raise TypeError("invalid installation target or replacement policy")
    return _public_preview(
        bundle_id, None, RenderedBundle(()), target, Acquisition.CONFLICT, replace_modified
    )


def inspect_installation(bundle_id: str, target: InstallationTarget) -> InstallationObservation:
    validate_identifier(bundle_id, "bundle id")
    if type(target) is not InstallationTarget:
        raise TypeError("target must be an InstallationTarget")
    try:
        record = _index(bundle_id, target)
    except (OSError, ObservationFailure, ValueError, StoreBusy) as error:
        return InstallationObservation(
            bundle_id, target, (), False, False, error=error_detail(error)
        )
    return _installation_state(bundle_id, target, record)


def _installation_state(
    bundle_id: str, target: InstallationTarget, record: IndexRecord | None
) -> InstallationObservation:
    resources: list[ResourceObservation] = []
    try:
        index = source_index(record)
        current = index.current if index else None
        expected = set() if current is None else members(current.membership)
        active_refs = (
            {ref for ref, _ in current.membership}
            if isinstance(record, LoadoutIndex) and current is not None
            else set()
        )
        retained_only = (
            members(record.retained) - expected if isinstance(record, LoadoutIndex) else set()
        )
        for ref in () if index is None else index.resources:
            try:
                _check_receipt(target.store, index, ref)
                if ref in active_refs:
                    require_authority(target.store, ref)
                observed = summary(target.store, ref, bundle_id)
                if retained_only:
                    observed = replace(
                        observed,
                        claims=tuple(
                            claim
                            for claim in observed.claims
                            if claim.bundle_id != bundle_id
                            or (ref.destination, claim.claim_id) not in retained_only
                        ),
                    )
                resources.append(observed)
            except (OSError, ObservationFailure, ValueError) as error:
                resources.append(ResourceObservation(ref.destination, error=error_detail(error)))
        pending = index is not None and index.incomplete
        actual = {
            (item.destination, claim.claim_id)
            for item in resources
            for claim in item.claims
            if claim.bundle_id == bundle_id
        }
        prefix = scope_prefix(target.context_digest) if isinstance(record, LoadoutIndex) else None
        intact = all(
            not item.error
            and not item.recovery_paths
            and all(
                current is not None
                and claim.version == current.version
                and claim.bundle_digest == current.bundle_digest
                and claim.render_digest == current.render_digest
                and (prefix is None or claim.artifact_id.startswith(prefix))
                and claim.status is EditStatus.CURRENT
                for claim in item.claims
                if claim.bundle_id == bundle_id
            )
            for item in resources
        )
        return InstallationObservation(
            bundle_id,
            target,
            tuple(resources),
            current is not None and not pending and intact and actual == expected,
            pending,
            current.version if current else None,
            current.bundle_digest if current else None,
            current.render_digest if current else None,
        )
    except (OSError, ObservationFailure, ValueError, StoreBusy) as error:
        return InstallationObservation(
            bundle_id, target, tuple(resources), False, False, error=error_detail(error)
        )


def _timeout(timeout: float) -> None:
    if isinstance(timeout, bool) or not isinstance(timeout, int | float):
        raise TypeError("lock timeout must be a number")
    if timeout < 0 or not math.isfinite(timeout):
        raise ValueError("lock timeout must be finite and nonnegative")


@contextmanager
def resource_locks(
    store: StateStore, refs: tuple[ResourceRef, ...], timeout: float
) -> Iterator[None]:
    with ExitStack() as stack:
        for ref in sorted(refs, key=resource_order):
            stack.enter_context(
                store_lock(store, f"resource/{destination_key(ref.destination)}", timeout)
            )
        yield


@contextmanager
def locks(
    identifier: str,
    target: InstallationTarget,
    refs: tuple[ResourceRef, ...],
    timeout: float,
    *,
    selectors: Mapping[ResourceRef, tuple[str, ...]] | None = None,
    check: Callable[[], None] | None = None,
    metadata_only: tuple[ResourceRef, ...] = (),
    on_resource_busy: Callable[[], None] | None = None,
) -> Iterator[tuple[Ancestor, ...]]:
    created: list[Ancestor] = []

    def create_parents(path: Path) -> None:
        for parent in reversed(path.parents):
            if not parent.exists():
                try:
                    parent.mkdir(mode=0o700)
                except FileExistsError:
                    continue
                created.append(ancestors(parent / "child")[-1])

    ordered = sorted((ref for ref in refs if ref not in metadata_only), key=resource_order)
    for ref in ordered:
        require_private_directories(ref.destination.parent)
    location, staging = target.store.location, target.store.staging_directory
    if location is not None:
        create_parents(physical_location(location))
    if staging is not None:
        create_parents(physical_location(staging) / "transaction")
    with (
        store_lock(target.store, index_key(identifier, target.context_digest), timeout),
        ExitStack() as stack,
    ):
        try:
            stack.enter_context(resource_locks(target.store, refs, timeout))
        except ObservationFailure as error:
            if on_resource_busy is not None and error.error.code is ErrorCode.BUSY:
                on_resource_busy()
            raise
        if check is not None:
            check()
        for ref in ordered:
            try:
                validate_kind(ref)
                create_parents(ref.destination)
                admit(
                    target.store,
                    ref,
                    (
                        *recorded_selectors(target.store, ref, identifier),
                        *(selectors or {}).get(ref, ()),
                    ),
                )
            except (ObservationFailure, _UnsafeDestination):
                with suppress(OSError, ObservationFailure, ValueError):
                    finish_committed(target.store, ref)
                raise
        yield tuple(created)


def _fresh(preview: LifecyclePreview, *, created: tuple[Ancestor, ...] = ()) -> LifecyclePreview:
    for condition in preview._read_preconditions:
        condition.require()
    _require_preconditions(preview)
    store = preview.target.store

    def checked(plan: ResourcePlan) -> tuple[Ancestor, ...]:
        destination, staging = plan.resource.destination, plan.transaction_directory / "staging"
        current = plan_ancestors(plan)
        added = {
            item
            for item in created
            if item.path in (*destination.parents, *staging.parents) and item not in plan.ancestors
        }
        if set(current) != {*plan.ancestors, *added}:
            raise failure(ErrorCode.CONCURRENT_CHANGE, "preview ancestor changed", staging)
        return current

    resources = []
    for plan in preview.resources:
        destination = plan.resource.destination
        require_resource(plan.resource, plan._selectors, plan.before)
        if store.read(resource_key(destination, "receipt")) != (
            None if plan.previous is None else encode(plan.previous)
        ):
            raise failure(ErrorCode.CONCURRENT_CHANGE, "preview receipt changed", destination)
        recorded = any(
            store.read(resource_key(destination, record)) is not None
            for record in ("preparation", "journal")
        )
        if recorded != bool(plan.recovery_paths):
            raise failure(ErrorCode.CONCURRENT_CHANGE, "preview recovery changed", destination)
        approved = checked(plan)
        resources.append(replace(plan, ancestors=approved))
    return replace(preview, resources=tuple(resources))


def _require_preconditions(preview: LifecyclePreview) -> None:
    record = preview._index_record
    _require_index(preview, record)
    target = preview.target
    completed = preview._completed_retirements
    refs = tuple(plan.resource for plan in preview.resources) + tuple(
        receipt.resource for receipt in completed
    )
    provenance = scope_indexes(target.store, preview.bundle_id, target.context_digest, refs)
    if provenance != preview._scope_indexes:
        raise failure(
            ErrorCode.CONCURRENT_CHANGE, "preview Loadout ownership changed", target.store.location
        )
    if provenance and not isinstance(preview._loadout, _LoadoutConfirmation):
        protect_scopes(
            target.store,
            provenance,
            tuple(plan.previous for plan in preview.resources if plan.previous),
            planned={plan.resource: plan.receipt for plan in preview.resources}
            if isinstance(preview._loadout, _LoadoutSource)
            else None,
        )
    if preview._loadout is not None and record is not None:
        recorded = set(record.resources)
        for plan in preview.resources:
            if plan.resource in recorded and plan.previous is not None:
                require_authority(target.store, plan.resource)
    for receipt in completed:
        ref = receipt.resource
        if target.store.read(resource_key(ref.destination, "receipt")) != encode(
            receipt
        ) or has_resource_recovery(target.store, (ref,)):
            raise failure(
                ErrorCode.CONCURRENT_CHANGE, "preview retirement evidence changed", ref.destination
            )
        require_authority(target.store, ref)


def _require_index(preview: LifecyclePreview, expected: IndexRecord | None) -> None:
    target = preview.target
    if target.store.read(index_key(preview.bundle_id, target.context_digest)) != (
        None if expected is None else encode(expected)
    ):
        raise failure(
            ErrorCode.CONCURRENT_CHANGE, "installation index changed", target.store.location
        )


def recovery_paths(
    store: StateStore, ref: ResourceRef, directory: Path | None = None
) -> tuple[Path, ...]:
    try:
        return pending_recovery(store, ref)
    except (OSError, ObservationFailure):
        if directory is None:
            return ()
    try:
        preparation = read_record(store, resource_key(ref.destination, "preparation"), Preparation)
    except (OSError, ObservationFailure):
        return ()
    return (directory,) if preparation is not None and preparation.directory == directory else ()


def _transition(preview: LifecyclePreview) -> tuple[IndexRecord, IndexRecord] | None:
    identifier, target = preview.bundle_id, preview.target
    record, policy = preview._index_record, preview._loadout
    index = source_index(record)
    unchanged = all(
        plan.before == plan.after and plan.previous == plan.receipt for plan in preview.resources
    )
    if isinstance(policy, _LoadoutConfirmation):
        if not isinstance(record, LoadoutIndex) or policy != _LoadoutConfirmation(
            record.index.bundle_id, record.index.context_digest, record.activation_id
        ):
            raise failure(ErrorCode.CONFLICT, DIRECT_MUTATION, target.store.location)
        if record.phase is LoadoutActivationPhase.CONFIRMED:
            return None
        return (
            replace(record, phase=LoadoutActivationPhase.CLEANUP_PENDING),
            replace(record, phase=LoadoutActivationPhase.CONFIRMED, retained=()),
        )
    if isinstance(record, LoadoutIndex) and not isinstance(policy, _LoadoutSource):
        raise failure(ErrorCode.CONFLICT, DIRECT_MUTATION, target.store.location)
    migrating = isinstance(policy, _LoadoutSource) and isinstance(record, Index)
    if unchanged and (
        (index is None and preview.bundle is None)
        or (
            index is not None
            and index.current == preview.generation
            and not index.incomplete
            and not migrating
        )
    ):
        return None
    refs = tuple(plan.resource for plan in preview.resources)
    if isinstance(record, LoadoutIndex):
        source_refs = set(record.index.resources)
        if preview.generation is not None:
            source_refs.update(ref for ref, _ in preview.generation.membership)
        refs = tuple(
            plan.resource
            for plan in preview.resources
            if plan.resource in source_refs
            or plan.previous != plan.receipt
            or plan.before != plan.after
        )
    current = None if index is None else index.current
    previous = (
        admission_previous(index, preview.resources)
        if isinstance(policy, _LoadoutSource)
        else current
    )
    pending = Index(identifier, target.context_digest, current, preview.generation, previous, refs)
    final = Index(identifier, target.context_digest, preview.generation)
    if isinstance(policy, _LoadoutSource):
        admitted = LoadoutIndex(
            pending, uuid.uuid4().hex, LoadoutActivationPhase.PENDING, policy.retained
        )
        return admitted, replace(admitted, index=final)
    return pending, final


def _run(preview: LifecyclePreview) -> InstallationResult:
    target, identifier = preview.target, preview.bundle_id
    results: list[ResourceResult] = []
    initial_error = preview.error or next(
        (plan.error for plan in preview.resources if plan.error), None
    )
    if initial_error or any(plan.recovery_paths for plan in preview.resources):
        detail = initial_error or TargetError(
            ErrorCode.RECOVERY_NEEDED, "preview requires recovery and re-observation"
        )
        return InstallationResult(
            OperationStatus.FAILED, inspect_installation(identifier, target), error=detail
        )
    preview = _fresh(preview)
    transition = _transition(preview)
    if transition is None:
        return InstallationResult(
            OperationStatus.UNCHANGED,
            inspect_installation(identifier, target),
            notices=preview.rendered.notices,
        )
    pending, final = transition
    key = index_key(identifier, target.context_digest)
    record = preview._index_record
    if pending != record:
        write_record(target.store, key, pending, expected=record)
    failed: TargetError | None = None
    changed: dict[Path, Revision] = {}
    for plan in preview.resources:
        if plan.previous == plan.receipt and plan.before == plan.after:
            results.append(ResourceResult(plan.resource, OperationStatus.UNCHANGED))
            continue
        committed = False
        journal = None
        try:
            _require_index(preview, pending)
            journal = prepare(target.store, plan)
            _require_index(preview, pending)
            for condition in preview._read_preconditions:
                revision = changed.get(condition.resolved)
                if revision is None:
                    condition.require()
                else:
                    condition.require_binding()
                    require(condition.resolved, revision)
            publish(target.store, journal)
            committed = True
            if isinstance(journal, Journal) and any(
                condition.resolved == plan.resource.destination
                for condition in preview._read_preconditions
            ):
                changed[plan.resource.destination] = journal.published
            cleanup(target.store, journal)
            results.append(ResourceResult(plan.resource, OperationStatus.APPLIED))
        except (OSError, ObservationFailure, ValueError, StoreBusy) as error:
            failed = error_detail(error)
            try:
                committed = committed or (
                    journal is not None
                    and read_record(
                        target.store, resource_key(plan.resource.destination, "receipt"), Receipt
                    )
                    == journal.receipt
                )
                recover(target.store, plan.resource)
            except (OSError, ObservationFailure, ValueError) as recovery_error:
                failed = replace(
                    failed,
                    message=failed.message + "; recovery: " + error_detail(recovery_error).message,
                )
            paths = recovery_paths(target.store, plan.resource, plan.transaction_directory)
            status = (
                OperationStatus.APPLIED
                if committed
                else (OperationStatus.INCOMPLETE if paths else OperationStatus.FAILED)
            )
            results.append(ResourceResult(plan.resource, status, failed, paths))
            break
    if failed is None:
        try:
            write_record(target.store, key, final, expected=pending)
        except (OSError, ObservationFailure, ValueError, StoreBusy) as error:
            failed = error_detail(error)
    applied = any(item.status is OperationStatus.APPLIED for item in results)
    status = (
        OperationStatus.APPLIED
        if failed is None
        else (
            OperationStatus.PARTIAL
            if applied
            else (
                OperationStatus.INCOMPLETE
                if any(item.status is OperationStatus.INCOMPLETE for item in results)
                else OperationStatus.FAILED
            )
        )
    )
    return InstallationResult(
        status,
        inspect_installation(identifier, target),
        tuple(results),
        failed,
        preview.rendered.notices,
    )


def rejected_loadout_preview(
    preview: LifecyclePreview, error: TargetError | None = None
) -> InstallationResult:
    error = error or TargetError(ErrorCode.CONFLICT, DIRECT_MUTATION, preview.target.store.location)
    return InstallationResult(
        OperationStatus.FAILED,
        InstallationObservation(preview.bundle_id, preview.target, (), False, False, error=error),
        error=error,
    )


@contextmanager
def locked_preview(
    preview: LifecyclePreview,
    lock_timeout: float,
    *,
    on_resource_busy: Callable[[], None] | None = None,
) -> Iterator[LifecyclePreview]:
    _timeout(lock_timeout)
    _fresh(preview)
    completed = tuple(receipt.resource for receipt in preview._completed_retirements)
    with locks(
        preview.bundle_id,
        preview.target,
        tuple(plan.resource for plan in preview.resources) + completed,
        lock_timeout,
        selectors={plan.resource: plan._selectors for plan in preview.resources},
        check=lambda: _require_preconditions(preview),
        metadata_only=completed,
        on_resource_busy=on_resource_busy,
    ) as created:
        yield _fresh(preview, created=created)


def _apply(preview: LifecyclePreview, lock_timeout: float) -> InstallationResult:
    _timeout(lock_timeout)
    if preview.error is not None:
        return InstallationResult(
            OperationStatus.FAILED,
            inspect_installation(preview.bundle_id, preview.target),
            error=preview.error,
            notices=preview.rendered.notices,
        )
    if not preview.rendered.supported:
        return _unsupported_result(preview.bundle_id, preview.rendered, preview.target)
    try:
        with locked_preview(preview, lock_timeout) as fresh:
            return _run(fresh)
    except (OSError, ObservationFailure, ValueError, StoreBusy) as error:
        return InstallationResult(
            OperationStatus.FAILED,
            inspect_installation(preview.bundle_id, preview.target),
            error=error_detail(error),
        )


def apply_preview(preview: LifecyclePreview, *, lock_timeout: float = 0) -> InstallationResult:
    if type(preview) is not LifecyclePreview:
        raise TypeError("apply requires a LifecyclePreview")
    _timeout(lock_timeout)
    if preview._loadout is not None or isinstance(preview._index_record, LoadoutIndex):
        return rejected_loadout_preview(preview)
    return _apply(preview, lock_timeout)


def apply_loadout_source(preview: LifecyclePreview, lock_timeout: float) -> InstallationResult:
    if not isinstance(preview._loadout, _LoadoutSource):
        return rejected_loadout_preview(preview)
    return _apply(preview, lock_timeout)


def _unsupported_result(
    identifier: str, rendered: RenderedBundle, target: InstallationTarget
) -> InstallationResult:
    return InstallationResult(
        OperationStatus.FAILED,
        inspect_installation(identifier, target),
        error=TargetError(ErrorCode.UNSUPPORTED, "rendered target has unsupported requirements"),
        notices=rendered.notices,
    )


def _recover_locked(
    identifier: str,
    target: InstallationTarget,
    index: IndexRecord | None,
    refs: tuple[ResourceRef, ...],
) -> InstallationResult:
    if _index(identifier, target) != index:
        raise failure(
            ErrorCode.CONCURRENT_CHANGE,
            "index changed while acquiring locks",
            target.store.location,
        )
    for ref in refs:
        _check_receipt(target.store, index, ref)
    results: list[ResourceResult] = []
    for ref in refs:
        try:
            pending = bool(pending_recovery(target.store, ref))
            recover(target.store, ref)
            results.append(
                ResourceResult(
                    ref, OperationStatus.APPLIED if pending else OperationStatus.UNCHANGED
                )
            )
        except (OSError, ObservationFailure, ValueError) as error:
            result = ResourceResult(
                ref,
                OperationStatus.INCOMPLETE,
                error_detail(error),
                recovery_paths(target.store, ref),
            )
            return InstallationResult(
                OperationStatus.INCOMPLETE,
                inspect_installation(identifier, target),
                (*results, result),
                result.error,
            )
    changed = any(result.status is OperationStatus.APPLIED for result in results)
    if isinstance(index, LoadoutIndex) and index.phase is LoadoutActivationPhase.CLEANUP_PENDING:
        try:
            remaining, completed = retained_state(index, target)
            completed_refs = {receipt.resource for receipt in completed}
            relevant = tuple(ref for ref in refs if ref not in completed_refs)
            for ref in relevant:
                validate_kind(ref)
            snapshots = {ref: snapshot_resource(target.store, ref, identifier) for ref in relevant}
            reconciled = reconciled_cleanup(index, target, snapshots, remaining)
            if reconciled != index:
                write_record(
                    target.store,
                    index_key(identifier, target.context_digest),
                    reconciled,
                    expected=index,
                )
                changed = True
        except (OSError, ObservationFailure, ValueError, StoreBusy) as error:
            return InstallationResult(
                OperationStatus.PARTIAL if changed else OperationStatus.FAILED,
                inspect_installation(identifier, target),
                tuple(results),
                error_detail(error),
            )
    return InstallationResult(
        OperationStatus.APPLIED if changed else OperationStatus.UNCHANGED,
        inspect_installation(identifier, target),
        tuple(results),
    )


def recover_installation(
    bundle_id: str, target: InstallationTarget, *, lock_timeout: float = 0
) -> InstallationResult:
    validate_identifier(bundle_id, "bundle id")
    if type(target) is not InstallationTarget:
        raise TypeError("target must be an InstallationTarget")
    _timeout(lock_timeout)
    try:
        index = _index(bundle_id, target)
        if index is None:
            return InstallationResult(
                OperationStatus.UNCHANGED, inspect_installation(bundle_id, target)
            )
        refs = _references(RenderedBundle(()), index, target, None)

        def check() -> None:
            if _index(bundle_id, target) != index:
                raise failure(
                    ErrorCode.CONCURRENT_CHANGE,
                    "index changed while acquiring locks",
                    target.store.location,
                )
            if isinstance(index, LoadoutIndex):
                if index.phase is not LoadoutActivationPhase.CLEANUP_PENDING:
                    retained_state(index, target)
                for ref in refs:
                    _check_receipt(target.store, index, ref)
                    if stored_receipt(target.store, ref) is not None:
                        require_authority(target.store, ref)

        if (
            isinstance(index, LoadoutIndex)
            and index.phase is LoadoutActivationPhase.CLEANUP_PENDING
        ):
            with (
                store_lock(target.store, index_key(bundle_id, target.context_digest), lock_timeout),
                resource_locks(target.store, refs, lock_timeout),
            ):
                check()
                return _recover_locked(bundle_id, target, index, refs)
        with locks(bundle_id, target, refs, lock_timeout, check=check):
            return _recover_locked(bundle_id, target, index, refs)
    except (OSError, ObservationFailure, ValueError, StoreBusy) as error:
        return InstallationResult(
            OperationStatus.FAILED,
            inspect_installation(bundle_id, target),
            error=error_detail(error),
        )


def _sync(
    identifier: str,
    bundle: Bundle | None,
    rendered: RenderedBundle,
    target: InstallationTarget,
    acquisition: Acquisition,
    replace_modified: bool,
    lock_timeout: float,
) -> InstallationResult:
    _timeout(lock_timeout)
    if not rendered.supported:
        return _unsupported_result(identifier, rendered, target)
    try:
        index = _index(identifier, target)
        if isinstance(index, LoadoutIndex):
            raise failure(ErrorCode.CONFLICT, DIRECT_MUTATION, target.store.location)
        resolved = {artifact.id: resource(artifact) for artifact in rendered.artifacts}
        refs = _references(rendered, index, target, bundle, resolved)
        provenance = scope_indexes(target.store, identifier, target.context_digest, refs)

        def check() -> None:
            if _index(identifier, target) != index:
                raise failure(
                    ErrorCode.CONCURRENT_CHANGE,
                    "index changed while acquiring locks",
                    target.store.location,
                )
            if scope_indexes(target.store, identifier, target.context_digest, refs) != provenance:
                raise failure(
                    ErrorCode.CONCURRENT_CHANGE,
                    "preview Loadout ownership changed",
                    target.store.location,
                )
            if provenance:
                protect_scopes(
                    target.store,
                    provenance,
                    tuple(
                        receipt
                        for ref in refs
                        if (receipt := stored_receipt(target.store, ref)) is not None
                    ),
                )

        selectors = _selectors(rendered, resolved)
        with locks(identifier, target, refs, lock_timeout, selectors=selectors, check=check):
            recovered = _recover_locked(identifier, target, index, refs)
            if recovered.error is not None:
                return recovered
            return _run(
                _preview(identifier, bundle, rendered, target, acquisition, replace_modified)
            )
    except (OSError, ObservationFailure, ValueError, StoreBusy) as error:
        return InstallationResult(
            OperationStatus.FAILED,
            inspect_installation(identifier, target),
            error=error_detail(error),
        )


def sync(
    bundle: Bundle,
    rendered: RenderedBundle,
    target: InstallationTarget,
    *,
    acquisition: Acquisition = Acquisition.CONFLICT,
    replace_modified: bool = False,
    lock_timeout: float = 0,
) -> InstallationResult:
    if (
        not isinstance(bundle, Bundle)
        or type(rendered) is not RenderedBundle
        or type(target) is not InstallationTarget
    ):
        raise TypeError("sync requires a bundle snapshot, rendered bundle and installation target")
    if not isinstance(acquisition, Acquisition) or not isinstance(replace_modified, bool):
        raise TypeError("invalid acquisition or replacement policy")
    _timeout(lock_timeout)
    try:
        _references(rendered, None, target, bundle)
    except (OSError, ObservationFailure, _UnsafeDestination) as error:
        return InstallationResult(
            OperationStatus.FAILED,
            inspect_installation(bundle.id, target),
            error=error_detail(error),
            notices=rendered.notices,
        )
    return _sync(bundle.id, bundle, rendered, target, acquisition, replace_modified, lock_timeout)


def remove(
    bundle_id: str,
    target: InstallationTarget,
    *,
    replace_modified: bool = False,
    lock_timeout: float = 0,
) -> InstallationResult:
    validate_identifier(bundle_id, "bundle id")
    if type(target) is not InstallationTarget or not isinstance(replace_modified, bool):
        raise TypeError("invalid installation target or replacement policy")
    return _sync(
        bundle_id,
        None,
        RenderedBundle(()),
        target,
        Acquisition.CONFLICT,
        replace_modified,
        lock_timeout,
    )
