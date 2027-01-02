from collections.abc import Iterable, Mapping
from contextlib import suppress
from dataclasses import dataclass, field, replace
from enum import StrEnum
from pathlib import Path

from flyrail._lifecycle import (
    _index,
    _installation_state,
    _order,
    _references,
    _run,
    _timeout,
    apply_loadout_source,
    error_detail,
    has_resource_recovery,
    locked_preview,
    preview_loadout_source,
    rejected_loadout_preview,
    resource_locks,
)
from flyrail._loadout_manifest import (
    HARNESS_NAMES,
    Inputs,
    LoadoutDiagnostic,
    LoadoutFailure,
    LoadoutHarness,
    LoadoutSelector,
    LoadoutSource,
    Manifest,
    absolute,
    load_manifest,
    profile_file,
    source_path,
    strings,
)
from flyrail._loadout_render import (
    LoadoutImpact,
    SourceRender,
    _id,
    hooks_supported,
    required_slices,
)
from flyrail._loadout_state import (
    MUTABLE_REQUIREMENT,
    RECOVER_ACTIVATION,
    SCOPE_OWNERSHIP,
    Snapshots,
    _recorded_claims,
    retained_state,
    scope_indexes,
    scope_prefix,
    settled_claims,
)
from flyrail._observation import ObservationFailure
from flyrail._read_preconditions import ReadPrecondition, _has_dangling_prefix
from flyrail._resource_io import failure
from flyrail._resource_models import (
    IndexRecord,
    LoadoutActivationPhase,
    LoadoutIndex,
    Membership,
    Receipt,
    ResourceKind,
    ResourceRef,
    hexadecimal,
    source_index,
)
from flyrail._resource_plan import plan_resource, snapshot_resource
from flyrail._state import index_key, read_record, resource_key, store_lock
from flyrail._validation import validate_identifier
from flyrail.authority import Ownership, _canonical_input
from flyrail.bundle import Bundle
from flyrail.configuration import (
    InstallationObservation,
    InstallationResult,
    InstallationTarget,
    LifecyclePreview,
    _LoadoutConfirmation,
)
from flyrail.content import Key, Selector
from flyrail.editors import Acquisition
from flyrail.hooks import HookRuntime
from flyrail.lifecycle import (
    inspect_installation,
    recover_installation,
)
from flyrail.models import OperationStatus
from flyrail.observations import ErrorCode, TargetError
from flyrail.rendered import Notice, NoticeKind, RenderedBundle
from flyrail.stores import StateStore, StoreBusy
from flyrail.targets import Agent, Platform

__all__ = [
    "LoadoutActivationObservation",
    "LoadoutActivationPhase",
    "LoadoutActivationToken",
    "LoadoutConfirmationPreview",
    "LoadoutConfirmationResult",
    "LoadoutDestination",
    "LoadoutDiagnostic",
    "LoadoutDiscovery",
    "LoadoutHarness",
    "LoadoutImpact",
    "LoadoutLocation",
    "LoadoutPreview",
    "LoadoutRemovalInspection",
    "LoadoutResult",
    "LoadoutRetainedSkillPolicy",
    "LoadoutSelector",
    "LoadoutSetup",
    "LoadoutSource",
    "LoadoutStatus",
    "apply_loadout",
    "apply_loadout_confirmation",
    "discover_loadout",
    "inspect_loadout",
    "inspect_loadout_activation",
    "inspect_loadout_removal",
    "preview_loadout",
    "preview_loadout_confirmation",
    "preview_loadout_guarded_removal",
    "preview_loadout_removal",
    "recover_loadout",
]


class LoadoutStatus(StrEnum):
    ABSENT = "absent"
    AVAILABLE = "available"
    INVALID = "invalid"


@dataclass(frozen=True, slots=True)
class LoadoutLocation:
    root: Path
    profile: str
    source_name: str
    source_path: Path

    def __post_init__(self) -> None:
        for path in (self.root, self.source_path):
            absolute(path, "recorded Loadout location")
        try:
            profile_file(self.root, self.profile)
        except LoadoutFailure as error:
            raise ValueError(str(error)) from error
        if not self.source_name or any(char in self.source_name for char in "/\\\0"):
            raise ValueError("source_name must be one Loadout source name")

    def installation(self, store: StateStore) -> InstallationTarget:
        return InstallationTarget(
            store,
            (
                ("destination", "loadout"),
                ("root", str(self.root)),
                ("profile", self.profile),
                ("source-name", self.source_name),
                ("source-path", str(self.source_path)),
            ),
        )


@dataclass(frozen=True, slots=True)
class LoadoutSetup:
    registry: Path
    home: Path
    _manifest: Manifest = field(repr=False)
    _preconditions: tuple[ReadPrecondition, ...] = field(repr=False)

    @property
    def root(self) -> Path:
        return self._manifest.root

    @property
    def profile(self) -> str:
        return self._manifest.profile

    @property
    def profile_chain(self) -> tuple[Path, ...]:
        return self._manifest.chain

    @property
    def sources(self) -> tuple[LoadoutSource, ...]:
        return self._manifest.sources

    @property
    def harnesses(self) -> tuple[LoadoutHarness, ...]:
        return self._manifest.harnesses

    @property
    def selectors(self) -> tuple[LoadoutSelector, ...]:
        return self._manifest.selectors

    def eligible_sources(
        self, bundle: Bundle, harnesses: Iterable[Agent]
    ) -> tuple[LoadoutSource, ...]:
        requested = _harnesses(harnesses)
        if not hooks_supported(bundle, requested):
            return ()
        required = {
            item for artifact in bundle.artifacts for item in required_slices(artifact, requested)
        }
        enabled = {item.agent: item.slices for item in self.harnesses}
        if any(
            agent not in requested
            or category not in enabled.get(agent, ())
            or (str(agent), category) in self._manifest.custom_routes
            for agent, category in required
        ):
            return ()
        return tuple(
            source
            for source in self.sources
            if all(category in source.use for _, category in required)
        )

    def select(
        self,
        source_name: str,
        harnesses: Iterable[Agent],
        *,
        accept_shared_scope: bool = False,
    ) -> "LoadoutDestination":
        source = next((item for item in self.sources if item.name == source_name), None)
        if source is None:
            raise ValueError(
                f"Select a declared Loadout source; there is no source named {source_name!r}"
            )
        return LoadoutDestination(self, source, _harnesses(harnesses), accept_shared_scope)


def _harnesses(values: Iterable[Agent]) -> tuple[Agent, ...]:
    selected = tuple(values)
    if (
        not selected
        or any(not isinstance(value, Agent) for value in selected)
        or len(set(selected)) != len(selected)
    ):
        raise ValueError("Select one or more distinct harnesses as Agent values")
    return tuple(sorted(selected))


@dataclass(frozen=True, slots=True)
class LoadoutDiscovery:
    status: LoadoutStatus
    registry: Path
    setup: LoadoutSetup | None = None
    diagnostic: LoadoutDiagnostic | None = None


@dataclass(frozen=True, slots=True)
class LoadoutDestination:
    setup: LoadoutSetup
    source: LoadoutSource
    harnesses: tuple[Agent, ...]
    accept_shared_scope: bool = False

    def __post_init__(self) -> None:
        if self.source not in self.setup.sources or type(self.accept_shared_scope) is not bool:
            raise ValueError(
                "A Loadout destination requires a declared source and explicit scope policy"
            )
        object.__setattr__(self, "harnesses", _harnesses(self.harnesses))

    @property
    def location(self) -> LoadoutLocation:
        return LoadoutLocation(
            self.setup.root, self.setup.profile, self.source.name, self.source.path
        )


@dataclass(frozen=True, slots=True)
class LoadoutPreview:
    location: LoadoutLocation
    lifecycle: LifecyclePreview
    impact: tuple[LoadoutImpact, ...] = ()
    diagnostic: LoadoutDiagnostic | None = None

    @property
    def applicable(self) -> bool:
        return self.lifecycle.applicable

    @property
    def scope_notice(self) -> str:
        return "Other profiles and projects using this source may also receive its content."


@dataclass(frozen=True, slots=True)
class LoadoutResult:
    location: LoadoutLocation
    lifecycle: InstallationResult

    @property
    def sync_required(self) -> bool:
        return self.lifecycle.status in {
            OperationStatus.APPLIED,
            OperationStatus.UNCHANGED,
            OperationStatus.PARTIAL,
            OperationStatus.INCOMPLETE,
        }


@dataclass(frozen=True, slots=True)
class LoadoutRetainedSkillPolicy:
    skill: str
    manifest: Path
    profile: str
    profile_manifest: Path
    source_name: str
    skill_path: Path


@dataclass(frozen=True, slots=True)
class LoadoutRemovalInspection:
    location: LoadoutLocation
    retained_policies: tuple[LoadoutRetainedSkillPolicy, ...] = ()
    diagnostic: LoadoutDiagnostic | None = None

    def __post_init__(self) -> None:
        object.__setattr__(self, "retained_policies", tuple(self.retained_policies))


@dataclass(frozen=True, slots=True)
class LoadoutActivationToken:
    bundle_id: str
    context_digest: str
    activation_id: str

    def __post_init__(self) -> None:
        validate_identifier(self.bundle_id, "bundle id")
        hexadecimal(self.context_digest)
        hexadecimal(self.activation_id, 32)


@dataclass(frozen=True, slots=True)
class LoadoutActivationObservation:
    phase: LoadoutActivationPhase
    token: LoadoutActivationToken | None
    retained_assets: tuple[Path, ...]
    error: TargetError | None = None

    def __post_init__(self) -> None:
        object.__setattr__(self, "retained_assets", tuple(self.retained_assets))


@dataclass(frozen=True, slots=True)
class LoadoutConfirmationPreview:
    location: LoadoutLocation
    token: LoadoutActivationToken
    lifecycle: LifecyclePreview
    _bound_lifecycle: LifecyclePreview | None = field(
        default=None, init=False, repr=False, compare=False
    )

    @property
    def applicable(self) -> bool:
        return self.lifecycle.applicable


@dataclass(frozen=True, slots=True)
class LoadoutConfirmationResult:
    location: LoadoutLocation
    lifecycle: InstallationResult
    activation: LoadoutActivationObservation


def discover_loadout(
    home: Path,
    *,
    config_home: Path | None = None,
    env: Mapping[str, str] | None = None,
) -> LoadoutDiscovery:
    home = absolute(home, "home")
    xdg = None if env is None else env.get("XDG_CONFIG_HOME")
    base = config_home if config_home is not None else Path(xdg) if xdg else home / ".config"
    registry = absolute(base, "Loadout configuration directory") / "loadout" / "config.toml"
    inputs = Inputs()
    try:
        table = inputs.table(registry, "invalid-registry", optional=True)
        if table is None:
            return LoadoutDiscovery(LoadoutStatus.ABSENT, registry)
        if set(table) - {"source", "profile", "harnesses"}:
            raise LoadoutFailure(
                "invalid-registry", "Loadout registration has unknown keys", registry
            )
        source, profile = table.get("source"), table.get("profile", "default")
        if not isinstance(source, str) or not source or not isinstance(profile, str) or not profile:
            raise LoadoutFailure(
                "invalid-registry",
                "Registration source and profile must be nonempty strings",
                registry,
            )
        if "harnesses" in table:
            names = strings(table["harnesses"], registry, "harnesses", "invalid-registry")
            if not names or len(names) != len(set(names)) or set(names) - HARNESS_NAMES:
                raise LoadoutFailure(
                    "invalid-registry",
                    "Registration harnesses must be unique, known harness names",
                    registry,
                )
        try:
            source_root = source_path(source, home)
        except ValueError as error:
            raise LoadoutFailure("invalid-registry", str(error), registry) from error
        root = inputs.directory(source_root)
        manifest = load_manifest(root, profile, home, inputs)
        for condition in inputs.preconditions:
            condition.require()
    except LoadoutFailure as error:
        return LoadoutDiscovery(LoadoutStatus.INVALID, registry, diagnostic=error.diagnostic)
    except ObservationFailure as error:
        diagnostic = LoadoutDiagnostic(
            "concurrent-change", str(error), error.error.path or registry
        )
        return LoadoutDiscovery(LoadoutStatus.INVALID, registry, diagnostic=diagnostic)
    setup = LoadoutSetup(registry, home, manifest, inputs.preconditions)
    return LoadoutDiscovery(LoadoutStatus.AVAILABLE, registry, setup)


def _sync_notice(bundle_id: str) -> Notice:
    return Notice(
        bundle_id,
        NoticeKind.ACTIVATION,
        "Run Loadout sync to reflect these source changes. Confirm activation once all "
        "affected consumers have stopped using superseded runtime assets.",
        "loadout-sync-required",
    )


def _source_diagnostic(plan: LifecyclePreview) -> LoadoutDiagnostic | None:
    if plan.error is not None and plan.error.path is not None:
        if plan.error.message == SCOPE_OWNERSHIP:
            return LoadoutDiagnostic("source-ownership", SCOPE_OWNERSHIP, plan.error.path)
        if plan.error.message == MUTABLE_REQUIREMENT:
            return LoadoutDiagnostic(
                "mutable-runtime-dependency", MUTABLE_REQUIREMENT, plan.error.path
            )
    return None


def preview_loadout(
    bundle: Bundle,
    destination: LoadoutDestination,
    store: StateStore,
    *,
    platform: Platform,
    hook_runtime: HookRuntime | None = None,
    execution_root: Path | None = None,
    replace_modified: bool = False,
) -> LoadoutPreview:
    target = destination.location.installation(store)
    inputs = Inputs()
    rendering = SourceRender(
        bundle,
        destination.setup._manifest,
        destination.source,
        destination.harnesses,
        destination.accept_shared_scope,
        destination.setup.home,
        platform,
        inputs,
        hook_runtime,
        execution_root,
    )
    diagnostic = None
    try:
        conditions = destination.setup._preconditions
        for condition in conditions:
            condition.require()
        source = rendering.render()
        prefix = scope_prefix(target.context_digest)
        ids = {item.id: prefix + _id("loadout", item.id)[:31] for item in source.artifacts}
        rendered = RenderedBundle(
            (replace(item, id=ids[item.id]) for item in source.artifacts),
            (
                replace(edge, dependent=ids[edge.dependent], required=ids[edge.required])
                for edge in source.dependencies
            ),
            (*source.notices, _sync_notice(bundle.id)),
        )
        lifecycle = preview_loadout_source(bundle.id, bundle, rendered, target, replace_modified)
        conditions += inputs.preconditions
        for condition in conditions:
            condition.require()
        lifecycle = replace(lifecycle, _read_preconditions=conditions)
        diagnostic = _source_diagnostic(lifecycle)
    except (LoadoutFailure, ObservationFailure, OSError, ValueError, RuntimeError) as error:
        if isinstance(error, LoadoutFailure):
            diagnostic = error.diagnostic
            detail = TargetError(ErrorCode.UNSUPPORTED, diagnostic.message, diagnostic.path)
        elif isinstance(error, ObservationFailure):
            detail = error.error
            diagnostic = LoadoutDiagnostic(
                "concurrent-change", str(error), detail.path or destination.setup.registry
            )
        else:
            diagnostic = LoadoutDiagnostic("source-plan", str(error), destination.source.path)
            detail = TargetError(ErrorCode.INVALID_STATE, diagnostic.message, diagnostic.path)
        lifecycle = preview_loadout_source(
            bundle.id,
            bundle,
            RenderedBundle(()),
            target,
            replace_modified,
            error=detail,
        )
    return LoadoutPreview(
        destination.location, lifecycle, tuple(dict.fromkeys(rendering.impacts)), diagnostic
    )


def preview_loadout_removal(
    bundle_id: str,
    location: LoadoutLocation,
    store: StateStore,
    *,
    replace_modified: bool = False,
) -> LoadoutPreview:
    lifecycle = preview_loadout_source(
        bundle_id,
        None,
        RenderedBundle((), notices=(_sync_notice(bundle_id),)),
        location.installation(store),
        replace_modified,
    )
    return LoadoutPreview(location, lifecycle, diagnostic=_source_diagnostic(lifecycle))


_NON_PROFILE_TOML = frozenset({"mcp.toml", "permissions.toml", "mcp-permissions.toml"})
_BLOCKING_LIFECYCLE_CODES = frozenset(
    {
        ErrorCode.RECOVERY_NEEDED,
        ErrorCode.INVALID_STATE,
        ErrorCode.IO_ERROR,
        ErrorCode.BUSY,
    }
)


def _canonical_safe(path: Path) -> Path:
    try:
        return _canonical_input(path)
    except (OSError, RuntimeError, ValueError):
        return path


def _has_lifecycle_block(lifecycle: LifecyclePreview) -> bool:
    if lifecycle.error is not None and lifecycle.error.code in _BLOCKING_LIFECYCLE_CODES:
        return True
    return any(
        bool(item.recovery_paths)
        or (item.error is not None and item.error.code in _BLOCKING_LIFECYCLE_CODES)
        for item in lifecycle.resources
    )


def _removal_guard_state(
    bundle_id: str,
    location: LoadoutLocation,
    store: StateStore,
    home: Path,
) -> tuple[LoadoutRemovalInspection, tuple[ReadPrecondition, ...], TargetError | None]:
    validate_identifier(bundle_id, "bundle id")
    if type(location) is not LoadoutLocation:
        raise TypeError("inspection requires a LoadoutLocation")
    home = absolute(home, "home")
    target = location.installation(store)
    retiring_policies: set[tuple[Path, str]] = set()
    owned_dirs: set[Path] = set()
    try:
        canonical_root = _canonical_safe(location.root)
        with store_lock(store, index_key(bundle_id, target.context_digest), 0):
            record = _index(bundle_id, target)
            if record is None:
                return LoadoutRemovalInspection(location), (), None
            refs = _references(RenderedBundle(()), record, target, None)
            with resource_locks(store, refs, 0):
                index = source_index(record)
                if index is None:
                    raise failure(
                        ErrorCode.INVALID_STATE, "Loadout installation index is invalid", None
                    )
                retained = record.retained if isinstance(record, LoadoutIndex) else ()
                for ref in refs:
                    receipt = read_record(store, resource_key(ref.destination, "receipt"), Receipt)
                    if receipt is None:
                        continue
                    if receipt.resource != ref:
                        raise failure(
                            ErrorCode.INVALID_STATE,
                            "Receipt does not match recorded resource authority",
                            ref.destination,
                        )
                    owned = _recorded_claims(index, receipt, retained)
                    if not owned:
                        continue
                    if ref.kind is ResourceKind.DOCUMENT:
                        canonical_parent = _canonical_safe(ref.destination.parent)
                        if (
                            canonical_parent != canonical_root
                            or not ref.destination.name.lower().endswith(".toml")
                        ):
                            continue
                        canonical_dest = _canonical_safe(ref.destination)
                        if canonical_dest.parent != canonical_root:
                            raise LoadoutFailure(
                                "escaped-path",
                                "Policy manifest escapes global Loadout root",
                                ref.destination,
                            )
                        for item in owned:
                            selector = item.claim.selector
                            if (
                                item.claim.kind is Ownership.STRUCTURED
                                and isinstance(selector, Selector)
                                and len(selector.parts) == 2
                                and isinstance(selector.parts[0], Key)
                                and selector.parts[0].name == "skills"
                                and isinstance(selector.parts[1], Key)
                            ):
                                retiring_policies.add((canonical_dest, selector.parts[1].name))
                    elif ref.kind is ResourceKind.SKILL_CONTAINER:
                        for item in owned:
                            if item.claim.kind is Ownership.SUBTREE and isinstance(
                                item.claim.selector, str
                            ):
                                owned_dirs.add(
                                    _canonical_safe(ref.destination / item.claim.selector)
                                )
                    elif ref.kind is ResourceKind.TREE:
                        owned_dirs.add(_canonical_safe(ref.destination))
    except LoadoutFailure as error:
        return LoadoutRemovalInspection(location, (), error.diagnostic), (), None
    except (OSError, ObservationFailure, ValueError, StoreBusy) as problem:
        detail = error_detail(problem)
        diagnostic = LoadoutDiagnostic(
            "invalid-state", detail.message, detail.path or location.root
        )
        return LoadoutRemovalInspection(location, (), diagnostic), (), detail
    if not retiring_policies:
        return LoadoutRemovalInspection(location), (), None
    inputs = Inputs()
    retained_found: set[LoadoutRetainedSkillPolicy] = set()
    try:
        root = inputs.directory(location.root)
        policy_manifests = {manifest for manifest, _ in retiring_policies}
        policy_names = {manifest.name for manifest in policy_manifests}
        ignore = frozenset(name for name in _NON_PROFILE_TOML if name not in policy_names)
        names = inputs.listing(root, ignore=ignore)
        missing_manifests = sorted(
            manifest for manifest in policy_manifests if manifest.name not in names
        )
        if missing_manifests:
            missing = missing_manifests[0]
            raise LoadoutFailure("invalid-manifest", f"Missing policy manifest {missing}", missing)
        default_file = _canonical_safe(root / "loadout.toml")
        non_profile_files = {_canonical_safe(root / name) for name in ignore}
        for child in sorted(root.iterdir(), key=lambda item: item.name):
            if (
                not child.name.startswith(".")
                and child.name.lower().endswith(".toml")
                and not child.is_symlink()
                and child.is_dir()
            ):
                inputs.read(child, "invalid-profile", within=root)
        for name in names:
            entry = root / name
            is_default = name == "loadout.toml"
            code = "invalid-manifest" if is_default else "invalid-profile"
            table = inputs.table(entry, code, optional=True, within=root)
            if table is None:
                raise LoadoutFailure("concurrent-change", f"{entry} disappeared during scan", entry)
            physical_entry = inputs.physical(entry)
            if physical_entry.parent != root:
                raise LoadoutFailure(
                    "escaped-path", "Profile manifest must be a sibling of loadout.toml", entry
                )
            is_default = physical_entry == default_file
            if physical_entry in non_profile_files and physical_entry not in policy_manifests:
                continue
            if not is_default and "extends" not in table and physical_entry not in policy_manifests:
                continue
            profile_name = "default" if is_default else entry.stem
            if (
                not is_default
                and _canonical_safe(profile_file(root, profile_name)) != physical_entry
            ):
                continue
            manifest = load_manifest(root, profile_name, home, inputs)
            if not any("skills" in harness.slices for harness in manifest.harnesses):
                continue
            participating = [source for source in manifest.sources if "skills" in source.use]
            for policy_manifest, skill in sorted(retiring_policies):
                if policy_manifest not in manifest.chain:
                    continue
                policy = next((item for item in manifest.policies if item.name == skill), None)
                if policy is None or policy_manifest not in policy.declarations:
                    continue
                for source in participating:
                    for relative in (
                        f"skills/{skill}/SKILL.md",
                        f"skills/{skill}.local/SKILL.md",
                    ):
                        candidate = source.path / relative
                        try:
                            if _has_dangling_prefix(candidate):
                                raise LoadoutFailure(
                                    "invalid-source",
                                    f"Dangling Loadout input at {candidate}",
                                    candidate,
                                )
                            physical_candidate = _canonical_input(candidate)
                        except LoadoutFailure:
                            raise
                        except (OSError, RuntimeError, ValueError) as error:
                            raise LoadoutFailure(
                                "invalid-source", f"Cannot read {candidate}: {error}", candidate
                            ) from error
                        if any(
                            physical_candidate.is_relative_to(owned_dir) for owned_dir in owned_dirs
                        ):
                            continue
                        seen, data = inputs.read(candidate, "invalid-source")
                        if seen.identity is None:
                            continue
                        if data is None:
                            raise LoadoutFailure(
                                "invalid-source",
                                f"Expected a source file at {candidate}",
                                candidate,
                            )
                        retained_found.add(
                            LoadoutRetainedSkillPolicy(
                                skill,
                                policy_manifest,
                                profile_name,
                                manifest.chain[0],
                                source.name,
                                seen.resolved,
                            )
                        )
        for condition in inputs.preconditions:
            condition.require()
    except LoadoutFailure as error:
        return LoadoutRemovalInspection(location, (), error.diagnostic), (), None
    except ObservationFailure as error:
        diagnostic = LoadoutDiagnostic(
            "concurrent-change", str(error), error.error.path or location.root
        )
        return LoadoutRemovalInspection(location, (), diagnostic), (), None
    ordered = tuple(
        sorted(
            retained_found,
            key=lambda item: (
                str(item.manifest),
                item.skill,
                item.profile,
                str(item.profile_manifest),
                item.source_name,
                str(item.skill_path),
            ),
        )
    )
    preconditions = tuple(
        condition
        for condition in inputs.preconditions
        if not any(condition.resolved.is_relative_to(owned_dir) for owned_dir in owned_dirs)
    )
    return LoadoutRemovalInspection(location, ordered), preconditions, None


def inspect_loadout_removal(
    bundle_id: str,
    location: LoadoutLocation,
    store: StateStore,
    *,
    home: Path,
) -> LoadoutRemovalInspection:
    inspection, _, _ = _removal_guard_state(bundle_id, location, store, home)
    return inspection


def preview_loadout_guarded_removal(
    bundle_id: str,
    location: LoadoutLocation,
    store: StateStore,
    *,
    home: Path,
    replace_modified: bool = False,
) -> LoadoutPreview:
    validate_identifier(bundle_id, "bundle id")
    if type(location) is not LoadoutLocation:
        raise TypeError("preview requires a LoadoutLocation")
    home = absolute(home, "home")
    target = location.installation(store)
    lifecycle = preview_loadout_source(
        bundle_id,
        None,
        RenderedBundle((), notices=(_sync_notice(bundle_id),)),
        target,
        replace_modified,
    )
    if _has_lifecycle_block(lifecycle):
        return LoadoutPreview(location, lifecycle, diagnostic=_source_diagnostic(lifecycle))
    inspection, preconditions, store_err = _removal_guard_state(bundle_id, location, store, home)
    if store_err is not None:
        blocked = preview_loadout_source(
            bundle_id, None, RenderedBundle(()), target, replace_modified, error=store_err
        )
        diagnostic = LoadoutDiagnostic(
            "invalid-state", store_err.message, store_err.path or location.root
        )
        return LoadoutPreview(location, blocked, diagnostic=diagnostic)
    if inspection.retained_policies:
        first = inspection.retained_policies[0]
        message = (
            f"Skill policy for '{first.skill}' is still used by source "
            f"'{first.source_name}' in profile '{first.profile}'"
        )
        diagnostic = LoadoutDiagnostic("skill-policy-retained", message, first.skill_path)
        detail = TargetError(ErrorCode.CONFLICT, message, first.skill_path)
        blocked = preview_loadout_source(
            bundle_id, None, RenderedBundle(()), target, replace_modified, error=detail
        )
        return LoadoutPreview(location, blocked, diagnostic=diagnostic)
    if inspection.diagnostic is not None:
        diagnostic = inspection.diagnostic
        code = (
            ErrorCode.CONCURRENT_CHANGE
            if diagnostic.code == "concurrent-change"
            else ErrorCode.UNSUPPORTED
        )
        detail = TargetError(code, diagnostic.message, diagnostic.path)
        blocked = preview_loadout_source(
            bundle_id, None, RenderedBundle(()), target, replace_modified, error=detail
        )
        return LoadoutPreview(location, blocked, diagnostic=diagnostic)
    lifecycle = replace(lifecycle, _read_preconditions=preconditions)
    return LoadoutPreview(location, lifecycle, diagnostic=_source_diagnostic(lifecycle))


def apply_loadout(plan: LoadoutPreview, *, lock_timeout: float = 0) -> LoadoutResult:
    if type(plan) is not LoadoutPreview:
        raise TypeError("apply requires a LoadoutPreview")
    lifecycle = plan.lifecycle
    _timeout(lock_timeout)
    if lifecycle.target != plan.location.installation(lifecycle.target.store):
        return LoadoutResult(plan.location, rejected_loadout_preview(lifecycle))
    if not lifecycle.applicable:
        error = lifecycle.error or next(
            (item.error for item in lifecycle.resources if item.error), None
        )
        error = error or TargetError(
            ErrorCode.RECOVERY_NEEDED, "Recover the Loadout source installation and preview again"
        )
        return LoadoutResult(
            plan.location,
            InstallationResult(
                OperationStatus.FAILED,
                inspect_installation(lifecycle.bundle_id, lifecycle.target),
                error=error,
            ),
        )
    return LoadoutResult(plan.location, apply_loadout_source(lifecycle, lock_timeout))


def inspect_loadout(
    bundle_id: str, location: LoadoutLocation, store: StateStore
) -> InstallationObservation:
    return inspect_installation(bundle_id, location.installation(store))


def _settled_membership(
    record: IndexRecord, target: InstallationTarget, refs: tuple[ResourceRef, ...]
) -> tuple[Membership, tuple[Receipt, ...]]:
    index = record.index if isinstance(record, LoadoutIndex) else record
    if index.incomplete or has_resource_recovery(target.store, refs):
        raise failure(ErrorCode.RECOVERY_NEEDED, RECOVER_ACTIVATION, None)
    return retained_state(record, target) if isinstance(record, LoadoutIndex) else ((), ())


def _activation_snapshots(
    store: StateStore,
    bundle_id: str,
    refs: tuple[ResourceRef, ...],
    completed: tuple[Receipt, ...],
) -> Snapshots:
    completed_refs = {receipt.resource for receipt in completed}
    return {
        ref: snapshot_resource(store, ref, bundle_id) for ref in refs if ref not in completed_refs
    }


def _activation_state(
    bundle_id: str,
    target: InstallationTarget,
    record: IndexRecord | None,
    refs: tuple[ResourceRef, ...],
) -> LoadoutActivationObservation:
    phase = LoadoutActivationPhase.UNTRACKED
    retained: Membership = ()
    token = None
    error = None
    if isinstance(record, LoadoutIndex):
        phase, retained = record.phase, record.retained
    if record is not None:
        index = record.index if isinstance(record, LoadoutIndex) else record
        try:
            retained, completed = _settled_membership(record, target, refs)
            snapshots = _activation_snapshots(target.store, bundle_id, refs, completed)
            settled_claims(index, target, snapshots, retained)
            if isinstance(record, LoadoutIndex):
                token = LoadoutActivationToken(
                    bundle_id, target.context_digest, record.activation_id
                )
        except (OSError, ObservationFailure, ValueError, StoreBusy) as problem:
            error = error_detail(problem)
    return LoadoutActivationObservation(
        phase, token, tuple(ref.destination for ref, _ in retained), error
    )


def _activation_error(
    record: IndexRecord | None, error: TargetError | None
) -> LoadoutActivationObservation:
    if isinstance(record, LoadoutIndex):
        return LoadoutActivationObservation(
            record.phase, None, tuple(ref.destination for ref, _ in record.retained), error
        )
    return LoadoutActivationObservation(LoadoutActivationPhase.UNTRACKED, None, (), error)


def inspect_loadout_activation(
    bundle_id: str, location: LoadoutLocation, store: StateStore
) -> LoadoutActivationObservation:
    validate_identifier(bundle_id, "bundle id")
    if type(location) is not LoadoutLocation:
        raise TypeError("inspection requires a LoadoutLocation")
    target = location.installation(store)
    record: IndexRecord | None = None
    try:
        with store_lock(store, index_key(bundle_id, target.context_digest), 0):
            record = _index(bundle_id, target)
            refs = _references(RenderedBundle(()), record, target, None)
            with resource_locks(store, refs, 0):
                return _activation_state(bundle_id, target, record, refs)
    except (OSError, ObservationFailure, ValueError, StoreBusy) as problem:
        return _activation_error(record, error_detail(problem))


_TOKEN_SCOPE_ERROR = TargetError(
    ErrorCode.CONFLICT, "Loadout activation token belongs to another installation scope"
)


def _confirmation_plan(
    token: LoadoutActivationToken, target: InstallationTarget
) -> LifecyclePreview:
    store, bundle_id = target.store, token.bundle_id
    rendered = RenderedBundle(())
    policy = _LoadoutConfirmation(bundle_id, token.context_digest, token.activation_id)
    record: IndexRecord | None = None
    try:
        if token.context_digest != target.context_digest:
            raise failure(_TOKEN_SCOPE_ERROR.code, _TOKEN_SCOPE_ERROR.message, None)
        with store_lock(store, index_key(bundle_id, target.context_digest), 0):
            record = _index(bundle_id, target)
            if not isinstance(record, LoadoutIndex):
                raise failure(ErrorCode.CONFLICT, "Loadout activation is untracked", None)
            if token.activation_id != record.activation_id:
                raise failure(
                    ErrorCode.CONCURRENT_CHANGE, "Loadout activation token is stale", None
                )
            refs = _references(rendered, record, target, None)
            with resource_locks(store, refs, 0):
                remaining, completed = _settled_membership(record, target, refs)
                snapshots = _activation_snapshots(store, bundle_id, refs, completed)
                retirements: dict[Path, set[str]] = {}
                for path, claim_id in settled_claims(record.index, target, snapshots, remaining):
                    retirements.setdefault(path, set()).add(claim_id)
                plans = tuple(
                    plan_resource(
                        store,
                        ref,
                        bundle_id,
                        None,
                        rendered,
                        (),
                        Acquisition.CONFLICT,
                        False,
                        {},
                        {},
                        snapshot=snapshots[ref],
                        retire_claims=frozenset(retirements.get(ref.destination, ())),
                    )
                    for ref in snapshots
                )
                return LifecyclePreview(
                    bundle_id,
                    None,
                    rendered,
                    target,
                    Acquisition.CONFLICT,
                    False,
                    record.index,
                    record.index.current,
                    _order(plans, rendered, {}),
                    _loadout=policy,
                    _scope_indexes=scope_indexes(store, bundle_id, target.context_digest, refs),
                    _completed_retirements=completed,
                    _loadout_index=record,
                )
    except (OSError, ObservationFailure, ValueError, StoreBusy) as problem:
        return LifecyclePreview(
            bundle_id,
            None,
            rendered,
            target,
            Acquisition.CONFLICT,
            False,
            source_index(record),
            None,
            (),
            error_detail(problem),
            _loadout=policy,
            _loadout_index=record if isinstance(record, LoadoutIndex) else None,
        )


def preview_loadout_confirmation(
    token: LoadoutActivationToken, location: LoadoutLocation, store: StateStore
) -> LoadoutConfirmationPreview:
    if type(token) is not LoadoutActivationToken or type(location) is not LoadoutLocation:
        raise TypeError("confirmation requires a LoadoutActivationToken and LoadoutLocation")
    lifecycle = _confirmation_plan(token, location.installation(store))
    preview = LoadoutConfirmationPreview(location, token, lifecycle)
    object.__setattr__(preview, "_bound_lifecycle", lifecycle)
    return preview


def apply_loadout_confirmation(
    plan: LoadoutConfirmationPreview, *, lock_timeout: float = 0
) -> LoadoutConfirmationResult:
    if type(plan) is not LoadoutConfirmationPreview:
        raise TypeError("apply requires a LoadoutConfirmationPreview")
    if type(plan.token) is not LoadoutActivationToken or type(plan.location) is not LoadoutLocation:
        raise TypeError("confirmation requires a LoadoutActivationToken and LoadoutLocation")
    _timeout(lock_timeout)
    lifecycle = plan.lifecycle
    target, token = lifecycle.target, plan.token
    bundle_id, location = token.bundle_id, plan.location
    selected = location.installation(target.store)
    if token.context_digest != selected.context_digest:
        return LoadoutConfirmationResult(
            location,
            rejected_loadout_preview(lifecycle, _TOKEN_SCOPE_ERROR),
            _activation_error(None, _TOKEN_SCOPE_ERROR),
        )
    policy = _LoadoutConfirmation(bundle_id, token.context_digest, token.activation_id)
    if (
        lifecycle is not plan._bound_lifecycle
        or lifecycle._loadout != policy
        or lifecycle.bundle_id != bundle_id
        or target != selected
    ):
        rejected = rejected_loadout_preview(lifecycle)
        return LoadoutConfirmationResult(
            location, rejected, _activation_error(None, rejected.error)
        )
    error = lifecycle.error or next(
        (resource.error for resource in lifecycle.resources if resource.error), None
    )
    if error is None:
        record = lifecycle._index_record
        if not isinstance(record, LoadoutIndex) or policy != _LoadoutConfirmation(
            record.index.bundle_id, record.index.context_digest, record.activation_id
        ):
            rejected = rejected_loadout_preview(lifecycle)
            return LoadoutConfirmationResult(
                location, rejected, _activation_error(None, rejected.error)
            )
        observed: IndexRecord | None = None

        def observe_index() -> None:
            nonlocal observed
            with suppress(OSError, ObservationFailure, ValueError, StoreBusy):
                observed = _index(bundle_id, target)

        try:
            with locked_preview(lifecycle, lock_timeout, on_resource_busy=observe_index) as fresh:
                result = None
                try:
                    result = _run(fresh)
                except (OSError, ObservationFailure, ValueError, StoreBusy) as problem:
                    error = error_detail(problem)
                record = None
                try:
                    record = _index(bundle_id, target)
                    refs = () if record is None else record.resources
                    if result is None:
                        result = InstallationResult(
                            OperationStatus.FAILED,
                            _installation_state(bundle_id, target, record),
                            error=error,
                        )
                    activation = _activation_state(bundle_id, target, record, refs)
                except (OSError, ObservationFailure, ValueError, StoreBusy) as problem:
                    detail = error_detail(problem)
                    activation = _activation_error(record, detail)
                    if result is None:
                        result = replace(rejected_loadout_preview(lifecycle, detail), error=error)
                return LoadoutConfirmationResult(location, result, activation)
        except (OSError, ObservationFailure, ValueError, StoreBusy) as problem:
            error = error_detail(problem)
            if error.code is ErrorCode.BUSY:
                return LoadoutConfirmationResult(
                    location,
                    rejected_loadout_preview(lifecycle, error),
                    _activation_error(observed, error),
                )
    record = None
    try:
        with store_lock(target.store, index_key(bundle_id, target.context_digest), lock_timeout):
            record = _index(bundle_id, target)
            refs = _references(RenderedBundle(()), record, target, None)
            with resource_locks(target.store, refs, lock_timeout):
                result = InstallationResult(
                    OperationStatus.FAILED,
                    _installation_state(bundle_id, target, record),
                    error=error,
                )
                return LoadoutConfirmationResult(
                    location, result, _activation_state(bundle_id, target, record, refs)
                )
    except (OSError, ObservationFailure, ValueError, StoreBusy) as problem:
        detail = error_detail(problem)
        result = replace(rejected_loadout_preview(lifecycle, detail), error=error)
        return LoadoutConfirmationResult(location, result, _activation_error(record, detail))


def recover_loadout(
    bundle_id: str,
    location: LoadoutLocation,
    store: StateStore,
    *,
    lock_timeout: float = 0,
) -> LoadoutResult:
    return LoadoutResult(
        location,
        recover_installation(bundle_id, location.installation(store), lock_timeout=lock_timeout),
    )
