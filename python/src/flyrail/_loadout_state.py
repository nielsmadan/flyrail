from collections.abc import Collection
from dataclasses import dataclass, replace
from pathlib import Path
from typing import NoReturn

from flyrail._resource_io import failure
from flyrail._resource_models import (
    Generation,
    Index,
    IndexRecord,
    LoadoutActivationPhase,
    LoadoutIndex,
    Membership,
    OwnedClaim,
    Receipt,
    ResourceKind,
    ResourceRef,
    hexadecimal,
    resource_order,
    source_index,
)
from flyrail._resource_plan import (
    ResourceSnapshot,
    claim_observations,
    desired_revision,
    intact,
    selected,
    stored_receipt,
)
from flyrail._state import index_key, read_index, read_record, resource_key
from flyrail.authority import Claim, Ownership
from flyrail.configuration import InstallationTarget, ResourcePlan
from flyrail.content import FileContent, TreeContent
from flyrail.editors import EditStatus, _InvalidSelectionContent
from flyrail.observations import ErrorCode, TargetError
from flyrail.rendered import RenderedArtifact
from flyrail.stores import StateStore

RECOVER_ACTIVATION = "Recover the Loadout installation and observe activation again"
DIRECT_MUTATION = "Use the Loadout lifecycle to mutate this installation"
SCOPE_OWNERSHIP = "This bundle already owns the resource through another installation scope"
MUTABLE_REQUIREMENT = "A retained Loadout runtime depends on a mutable source claim"
IMMUTABLE_RUNTIME = "Loadout retained runtime assets are immutable"

ClaimKey = tuple[Path, str]
Snapshots = dict[ResourceRef, ResourceSnapshot]
ScopeIndexes = tuple[tuple[str, LoadoutIndex], ...]


def scope_prefix(context_digest: str) -> str:
    return context_digest[:32] + "-"


def members(membership: Membership) -> set[ClaimKey]:
    return {(ref.destination, claim_id) for ref, ids in membership for claim_id in ids}


def _generation_members(generation: Generation | None) -> set[ClaimKey]:
    return set() if generation is None else members(generation.membership)


def _in_scope(claim: OwnedClaim, index: Index) -> bool:
    return claim.bundle_id == index.bundle_id and claim.artifact_id.startswith(
        scope_prefix(index.context_digest)
    )


def _matches_generation(claim: OwnedClaim, generation: Generation) -> bool:
    return (claim.version, claim.bundle_digest, claim.render_digest) == (
        generation.version,
        generation.bundle_digest,
        generation.render_digest,
    )


def _member_ids(membership: Membership, ref: ResourceRef) -> tuple[str, ...]:
    return next((ids for member, ids in membership if member == ref), ())


def _recorded_claims(
    index: Index, receipt: Receipt, retained: Membership = ()
) -> tuple[OwnedClaim, ...]:
    ref = receipt.resource
    committed = {
        claim_id
        for generation in (index.current, index.previous)
        if generation is not None
        for claim_id in _member_ids(generation.membership, ref)
    }
    committed.update(_member_ids(retained, ref))
    pending = index.pending
    prospective = set() if pending is None else set(_member_ids(pending.membership, ref))
    return tuple(
        claim
        for claim in receipt.claims
        if _in_scope(claim, index)
        and (
            claim.claim_id in committed
            or (
                pending is not None
                and claim.claim_id in prospective
                and _matches_generation(claim, pending)
            )
        )
    )


def admission_previous(index: Index | None, plans: tuple[ResourcePlan, ...]) -> Generation | None:
    if index is None:
        return None
    descriptor = index.current or index.previous or index.pending
    if descriptor is None:
        return None
    current = index.current
    membership = {} if current is None else {ref: set(ids) for ref, ids in current.membership}
    carried = {
        plan.resource: added
        for plan in plans
        if plan.previous is not None
        and (
            added := {claim.claim_id for claim in _recorded_claims(index, plan.previous)}
            - membership.get(plan.resource, set())
        )
    }
    if not carried:
        return current
    for ref, ids in carried.items():
        membership.setdefault(ref, set()).update(ids)
    return replace(
        descriptor,
        membership=tuple(
            (ref, tuple(sorted(membership[ref]))) for ref in sorted(membership, key=resource_order)
        ),
    )


def scope_indexes(
    store: StateStore, bundle_id: str, context_digest: str, refs: tuple[ResourceRef, ...]
) -> ScopeIndexes:
    if not refs:
        return ()
    own_key = index_key(bundle_id, context_digest)
    prefix = f"index/{bundle_id}/"
    destinations = {ref.destination for ref in refs}
    records = []
    for key in store.keys(prefix):
        if key == own_key:
            continue
        try:
            hexadecimal(key.removeprefix(prefix))
        except ValueError:
            continue
        record = read_index(store, key)
        if isinstance(record, LoadoutIndex) and any(
            ref.destination in destinations for ref in record.resources
        ):
            records.append((key, record))
    return tuple(sorted(records))


def protect_scopes(
    store: StateStore,
    indexes: ScopeIndexes,
    receipts: tuple[Receipt, ...],
    *,
    planned: dict[ResourceRef, Receipt] | None = None,
) -> None:
    for _, record in indexes:
        for receipt in receipts:
            matched = _recorded_claims(record.index, receipt, record.retained)
            if matched:
                require_authority(store, receipt.resource)
                after = None if planned is None else planned.get(receipt.resource)
                if after is None or any(claim not in after.claims for claim in matched):
                    raise failure(ErrorCode.CONFLICT, SCOPE_OWNERSHIP, receipt.resource.destination)


def runtime_source(target: InstallationTarget) -> Path | None:
    context = dict(target.context)
    if context.get("destination") == "loadout" and "source-path" in context:
        return Path(context["source-path"]) / ".flyrail-assets"
    return None


def _is_runtime(root: Path | None, path: Path, claim: OwnedClaim) -> bool:
    return (
        root is not None
        and root in path.parents
        and claim.claim.kind in {Ownership.FILE, Ownership.TREE}
    )


def missing_receipt(ref: ResourceRef) -> TargetError:
    return TargetError(
        ErrorCode.INVALID_STATE,
        "recorded ownership receipt is missing; restore metadata before retrying",
        ref.destination,
    )


def _invalid_claim(path: Path) -> NoReturn:
    raise failure(
        ErrorCode.INVALID_STATE, "Loadout activation claim disagrees with recorded ownership", path
    )


def require_authority(store: StateStore, ref: ResourceRef) -> None:
    if read_record(store, resource_key(ref.destination, "authority"), ResourceRef) != ref:
        _invalid_claim(ref.destination)


def _receipt(store: StateStore, ref: ResourceRef, receipt: Receipt | None) -> Receipt:
    if receipt is None:
        error = missing_receipt(ref)
        raise failure(error.code, error.message, error.path)
    require_authority(store, ref)
    return receipt


def retained_state(
    record: LoadoutIndex, target: InstallationTarget, acquired: Collection[ResourceRef] = ()
) -> tuple[Membership, tuple[Receipt, ...]]:
    root = runtime_source(target)
    current = _generation_members(record.index.current)
    retained = []
    completed = []
    source_refs = set(record.index.resources)
    for ref, ids in record.retained:
        if (
            root is None
            or root not in ref.destination.parents
            or ref.kind
            not in {
                ResourceKind.DOCUMENT,
                ResourceKind.TREE,
            }
        ):
            _invalid_claim(ref.destination)
        kind = Ownership.FILE if ref.kind is ResourceKind.DOCUMENT else Ownership.TREE
        if ids != (Claim(kind)._identity(ref.destination),):
            _invalid_claim(ref.destination)
        receipt = _receipt(target.store, ref, stored_receipt(target.store, ref))
        claims = {claim.claim_id: claim for claim in receipt.claims}
        keep = []
        for claim_id in ids:
            claim = claims.get(claim_id)
            if (
                claim is None
                and record.phase is LoadoutActivationPhase.CLEANUP_PENDING
                and (ref.destination, claim_id) not in current
            ):
                if ref not in source_refs and ref not in acquired:
                    completed.append(receipt)
                continue
            if (
                claim is None
                or not _in_scope(claim, record.index)
                or not _is_runtime(root, ref.destination, claim)
            ):
                _invalid_claim(ref.destination)
            keep.append(claim_id)
        if keep:
            retained.append((ref, tuple(keep)))
    return tuple(retained), tuple(completed)


def _claims(snapshots: Snapshots) -> dict[ClaimKey, OwnedClaim]:
    return {
        (ref.destination, claim.claim_id): claim
        for ref, state in snapshots.items()
        if state.receipt is not None
        for claim in state.receipt.claims
    }


def _closure(
    roots: set[ClaimKey], claims: dict[ClaimKey, OwnedClaim], *, revision_only: bool = False
) -> set[ClaimKey]:
    reached = set(roots)
    pending = sorted(roots, reverse=True)
    while pending:
        key = pending.pop()
        claim = claims.get(key)
        if claim is None:
            _invalid_claim(key[0])
        added = set(claim.requirements) - reached
        if revision_only:
            added.difference_update(claim.stable_requirements)
        reached.update(added)
        pending.extend(sorted(added, reverse=True))
    return reached


def _intact_claims(snapshots: Snapshots, expected: set[ClaimKey]) -> None:
    destinations = {path for path, _ in expected}
    for ref, snapshot in snapshots.items():
        if ref.destination not in destinations or snapshot.receipt is None:
            continue
        try:
            modified = any(
                claim.status is not EditStatus.CURRENT
                for claim in claim_observations(snapshot.receipt, snapshot.revision)
                if (ref.destination, claim.claim_id) in expected
            )
        except _InvalidSelectionContent:
            modified = True
        if modified:
            raise failure(
                ErrorCode.MODIFIED,
                "Loadout activation requires intact owned content",
                ref.destination,
            )


def settled_claims(
    index: Index,
    target: InstallationTarget,
    snapshots: Snapshots,
    remaining: Membership,
    *,
    source_mutation: bool = False,
) -> set[ClaimKey]:
    current = index.current
    active = _generation_members(current)
    held = members(remaining)
    owned = active | held
    by_key = _claims(snapshots)
    for ref, ids in () if current is None else current.membership:
        receipt = _receipt(target.store, ref, snapshots[ref].receipt)
        for claim_id in ids:
            claim = by_key.get((ref.destination, claim_id))
            if (
                claim is None
                or not _in_scope(claim, index)
                or current is None
                or not _matches_generation(claim, current)
            ):
                _invalid_claim(ref.destination)
        if not source_mutation and any(
            claim.bundle_id == index.bundle_id and (ref.destination, claim.claim_id) not in owned
            for claim in receipt.claims
        ):
            _invalid_claim(ref.destination)
    if not source_mutation:
        _intact_claims(snapshots, owned)
    live = _closure(active, by_key)
    if live != active:
        _invalid_claim(min(live - active)[0])
    held_dependencies = _closure(held, by_key)
    if not held_dependencies <= owned:
        _invalid_claim(min(held_dependencies - owned)[0])
    return held - live


def _membership(keys: set[ClaimKey], snapshots: Snapshots) -> Membership:
    ids: dict[Path, list[str]] = {}
    for path, claim_id in keys:
        ids.setdefault(path, []).append(claim_id)
    return tuple(
        (ref, tuple(sorted(ids[ref.destination])))
        for ref in sorted(snapshots, key=resource_order)
        if ref.destination in ids
    )


@dataclass(frozen=True, slots=True)
class SourceClaims:
    retained: Membership = ()
    retirements: Membership = ()
    mutable_requirements: frozenset[ClaimKey] = frozenset()


def source_claims(
    identifier: str,
    target: InstallationTarget,
    record: IndexRecord | None,
    snapshots: Snapshots,
    desired: dict[ClaimKey, RenderedArtifact],
    requirements: dict[str, tuple[ClaimKey, ...]],
    stable_requirements: dict[str, tuple[ClaimKey, ...]],
    replace_modified: bool,
    previous: Membership,
) -> SourceClaims:
    index = source_index(record)
    retained = record.retained if isinstance(record, LoadoutIndex) else ()
    recorded: dict[ClaimKey, OwnedClaim] = {}
    for ref in () if record is None else record.resources:
        state = snapshots.get(ref)
        if index is None or state is None or state.receipt is None:
            continue
        owned = {
            (ref.destination, claim.claim_id): claim
            for claim in _recorded_claims(index, state.receipt, retained)
        }
        if owned:
            require_authority(target.store, ref)
            recorded.update(owned)
    unmatched = {key: claim for key, claim in _claims(snapshots).items() if key not in recorded}
    desired_paths = {path for path, _ in desired}
    for (path, _), claim in unmatched.items():
        if path in desired_paths and claim.bundle_id == identifier:
            raise failure(ErrorCode.CONFLICT, SCOPE_OWNERSHIP, path)
    retirement_candidates = recorded.keys() - desired.keys()
    blocked = retirement_candidates.intersection(
        required for claim in unmatched.values() for required in claim.requirements
    )
    if blocked:
        raise failure(
            ErrorCode.CONFLICT, "cannot retire an asset with an active reference", min(blocked)[0]
        )
    if index is None:
        return SourceClaims()
    if isinstance(record, LoadoutIndex) and not index.incomplete:
        settled_claims(index, target, snapshots, previous, source_mutation=True)
    root = runtime_source(target)
    runtime = {key for key, claim in recorded.items() if _is_runtime(root, key[0], claim)}
    superseded = {}
    for key in sorted(runtime & desired.keys()):
        old, artifact = recorded[key], desired[key]
        changed_modes = set(old.stable_requirements) ^ set(stable_requirements[artifact.id])
        superseded[key] = (set(old.requirements) - set(requirements[artifact.id])) | (
            set(old.requirements) & changed_modes
        )
    held = members(previous) | (runtime - desired.keys())
    held.update(key for key, edges in superseded.items() if edges)
    held_closure = _closure(held, recorded)
    held = held_closure & runtime
    mutable = (held_closure | _closure(runtime - held, recorded, revision_only=True)) - runtime
    observed = {ref.destination: state.revision for ref, state in snapshots.items()}
    for key in sorted(held & desired.keys()):
        old, artifact = recorded[key], desired[key]
        if (
            old.installed is None
            or not isinstance(artifact.content, FileContent | TreeContent)
            or not intact(desired_revision(artifact.content), old.installed)
            or (
                replace_modified
                and not intact(selected(observed[key[0]], old.claim), old.installed)
            )
        ):
            raise failure(ErrorCode.CONFLICT, IMMUTABLE_RUNTIME, key[0])
        changed = superseded[key] & mutable
        if changed:
            raise failure(ErrorCode.UNSUPPORTED, MUTABLE_REQUIREMENT, min(changed)[0])
    _intact_claims(snapshots, held)
    for path, claim_id in sorted(mutable):
        if (path, claim_id) not in desired:
            raise failure(ErrorCode.UNSUPPORTED, MUTABLE_REQUIREMENT, path)
    return SourceClaims(
        _membership(held, snapshots),
        _membership(retirement_candidates - held, snapshots),
        frozenset(mutable),
    )


def _required_payload(claim: OwnedClaim) -> object:
    return (
        claim.installed if claim.selection is None else claim.selection.installed,
        claim.requirements,
        claim.stable_requirements,
        claim.schema_requirements,
    )


def protect_requirements(retention: SourceClaims, plans: tuple[ResourcePlan, ...]) -> None:
    for plan in plans:
        if plan.previous is None:
            continue
        path = plan.resource.destination
        required = {
            claim.claim_id
            for claim in plan.previous.claims
            if (path, claim.claim_id) in retention.mutable_requirements
        }
        if not required:
            continue
        before = {
            claim.claim_id: _required_payload(claim)
            for claim in plan.previous.claims
            if claim.claim_id in required
        }
        after = {
            claim.claim_id: _required_payload(claim)
            for claim in plan.receipt.claims
            if claim.claim_id in required
        }
        if before != after or any(
            claim.status is not EditStatus.CURRENT
            for claim in claim_observations(plan.previous, plan.before)
            if claim.claim_id in required
        ):
            raise failure(ErrorCode.UNSUPPORTED, MUTABLE_REQUIREMENT, path)


def reconciled_cleanup(
    record: LoadoutIndex, target: InstallationTarget, snapshots: Snapshots, remaining: Membership
) -> LoadoutIndex:
    retireable = settled_claims(record.index, target, snapshots, remaining)
    if not retireable:
        return replace(record, phase=LoadoutActivationPhase.CONFIRMED, retained=())
    return replace(record, retained=remaining)
