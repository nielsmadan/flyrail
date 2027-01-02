# Public Python API

[Bundles and rendered content](#bundles-and-rendered-content) · [State stores](#state-stores) · [Configuration lifecycle](#configuration-lifecycle) · [Agent discovery](#agent-discovery) · [Global Loadout](#global-loadout) · [Plan summaries](#plan-summaries) · [Skill convenience API](#skill-convenience-api) · [Errors and host handling](#errors-and-host-handling)

Import supported names from `flyrail`. Bundles, previews, observations and results
are immutable snapshots. The library is synchronous; the application chooses
destinations, presents results and decides when to request replacement.

## Bundles and rendered content

`Bundle.from_directory`, `from_package`, `from_zip`, `from_memory` and
`from_artifacts` detach content from its source. Package loading follows normal
Python import semantics. Bundle labels are opaque and independent of application
and library versions. Content digests detect changes under the same label.

[Configuration](configuration.md) describes skills, instructions, MCP, hooks,
support assets and native payloads. The general lifecycle consumes explicit
`RenderedBundle` values containing absolute destinations and file, tree, section
or structured content. [Agent-specific translation](translation.md) is a pure layer: `render` accepts an
explicit `RenderContext`; `render_many` combines several contexts for one logical
installation. `capabilities` distinguishes portable semantics and native routing.
Unsupported notices block lifecycle mutation before lock/recovery admission.

`InstallationTarget(store, context=())` names one installation: within `store`,
the pair of bundle ID and `context` is its identity. Reuse the same store and
context for future inspection, updates and removal. `InstallationTarget(store)`
with an empty context names a single installation per bundle in that store — two
such targets sharing a store collide. It records resource membership; each
physical resource has its own shared ownership authority, held in the same store.

`RenderContext.installation(store, context=None)` builds a target from a render
context. Without an explicit `context` it uses the stable entries of that render
context's `routing_context` — `agent`, `scope`, `surface` and `root` — so
per-agent or per-scope installations sharing one store stay separate, while a
changed hook runtime, asset root, platform or environment keeps the same
installation. Pass an explicit `context` instead when an identity must survive
a change to those entries, such as a harness relocating a project root or user
home.

The optional keyword-only `routing_context` on `InstallationTarget` itself
captures additional routing pairs in an immutable preview. It does not change
the persistent installation identity. Use `context` for installation identity
and `routing_context` for the route selected for a particular call.

## State stores

Flyrail keeps no persistent state of its own. Every index, receipt, journal and
lock lives in a `StateStore` the application constructs and passes explicitly —
there is no default store and no default location. `StateStore` exposes `read`,
`write`, `delete`, `keys` and `lock`; `write` and `delete` are compare-and-set
against an `expected` value, and `lock` is a context manager that waits up to a
timeout before raising `StoreBusy(name)`. See the shared
[state store contract](../../spec/state-store.md) for every operation's exact
guarantees.

Three built-ins cover the common cases:

| Store | Use when |
| --- | --- |
| `DirectoryStore(path)` | Most applications; one file per record under `path`. |
| `SQLiteStore(path)` | The application already keeps its own state in SQLite. `path` names a separate database file of flyrail's own — it never shares the application's connection. |
| `MemoryStore()` | Tests and dry runs; nothing survives the process. |

A store decides what flyrail deletes and restores, so keep it private to the
user running flyrail. `DirectoryStore` and `SQLiteStore` raise `PermissionError`
for an existing location, staging directory included, that is not private to its
owner; lifecycle calls report it as `IO_ERROR`.

`store.location` names a store's filesystem footprint (a `Path`, or `None` for
`MemoryStore`). `store.staging_directory` names where flyrail stages its writes:
`<path>/staging` for `DirectoryStore`, `<path>.staging` for `SQLiteStore`, and
`None` for `MemoryStore` and by default for a custom store. A write stages there
when the staging directory is on the same mount as the destination (on Linux,
a bind mount of the same filesystem counts as a different mount), so the
common setup — store and agent configuration both under the user's home —
creates nothing beside the user's files. Otherwise it stages in a hidden
`.flyrail-<hash>-<transaction-id>.txn` directory beside the destination for the
duration of the write. A destination, transaction directory or bundle source
that overlaps the location or the staging directory is refused. A custom store implements `StateStore` directly and must
pass `flyrail.testing.check_store`. The kit checks single-process semantics
through two handles of one store: compare-and-set writes and deletes, value
round-trips, key listing and validation, and lock exclusion with bounded waits.
It does not verify cross-process lock exclusion or durability, which a store's
own tests must cover. It needs a store with nothing under the `conformance/` key
prefix and leaves the keys it writes there.

## Configuration lifecycle

| API | Purpose |
| --- | --- |
| `preview` | Observe a bundle/rendering/target and return an immutable proposed change. |
| `preview_removal` | Propose removal using only bundle ID and index. |
| `apply_preview` | Apply exactly those preconditions; reject stale input. |
| `recover_installation` | Recover recognized interrupted work using only bundle ID and index, then re-observe before planning. |
| `sync` | Recover recognized interrupted work, plan afresh under locks and synchronize. |
| `inspect_installation` | Read recorded membership and actual owned content without source bytes or mutation. |
| `remove` | Recover and remove recorded ownership without the bundle source. |

Full signatures and public result types are in
[configuration.py](../src/flyrail/configuration.py) and
[lifecycle.py](../src/flyrail/lifecycle.py). A generated instruction example:

```python
from pathlib import Path

from flyrail import (
    Bundle,
    BundleIdentity,
    DirectoryStore,
    Family,
    InstallationTarget,
    InstructionArtifact,
    RenderedArtifact,
    RenderedBundle,
    SectionContent,
    inspect_installation,
    preview,
    apply_preview,
    remove,
)

root = Path("project").resolve()
bundle = Bundle.from_artifacts(
    BundleIdentity("project-guide", "autumn"),
    [InstructionArtifact("guide", "Run the project checks.\n")],
)
rendered = RenderedBundle(
    [
        RenderedArtifact(
            "guide",
            Family.INSTRUCTIONS,
            root / "AGENTS.md",
            SectionContent("project-guide", "Run the project checks.\n"),
        ),
    ]
)
store = DirectoryStore(root / ".cache" / "project-guide" / "flyrail")
target = InstallationTarget(store)
proposal = preview(bundle, rendered, target)
result = apply_preview(proposal)
observation = inspect_installation(bundle.id, target)
configured_current = observation.matches(bundle, rendered)
removed = remove(bundle.id, target)
```

The example can create AGENTS.md. Set `require_existing=True` on its rendered
artifact when an application must only modify an existing document.

`recover_installation(bundle_id, target, *, lock_timeout=0)` returns an
`InstallationResult`. It recovers resource transactions and recognized index
preparations under the same locks as `sync`, without applying a desired bundle or
removing healthy ownership. `APPLIED` reports completed recovery work and
`UNCHANGED` reports that no recovery was needed; an absent index is a no-op.
`INCOMPLETE` with `ErrorCode.RECOVERY_NEEDED` leaves the transaction evidence
intact when no recognized original revision or backup can be restored (see
[missing destinations and interrupted recovery](lifecycle.md#missing-destinations-and-interrupted-recovery)).
Pending/residual logical membership can remain after successful recovery and is
reconciled by the next update or removal. Check errors and recovery paths, re-read
application selection conditions, and build a fresh `preview` or `preview_removal`
before `apply_preview`. A preview captured before recovery remains stale.

`inspect_installation(...).is_current` compares the installed generation with
its recorded claims and actual content. `observation.matches(bundle, rendered)`
also checks bundle identity, version, content digest and render digest, and requires
supported rendering. This pure comparison uses the captured observation without
reading files, resolving environment variables or checking host readiness.
A preview checks proposed acquisitions and retirements
as well. [Lifecycle](lifecycle.md) explains these distinctions and replacement.

## Agent discovery

`detect_agents(*, path=None, applications=None)` returns a tuple of
`AgentPresence`, one per `Agent` with at least one piece of evidence on the host.
Called with no arguments it searches the process `PATH` and, on macOS only,
`/Applications` and `~/Applications`; the keyword arguments exist so callers can
substitute an explicit search list, including in tests. `AgentPresence.executable`
is the resolved absolute path of a matching binary; `AgentPresence.application` is
a matching `.app` bundle. Results follow `Agent` declaration order.

Evidence is not proof of usability. `pi` is a common binary name and can resolve
to unrelated tooling on `PATH`. A present `Visual Studio Code.app` shows the
editor is installed, not that its Copilot extension is. A Cursor or VS Code
install on Linux with no CLI shim on `PATH` produces no evidence at all, because
application-bundle detection only runs on macOS. `detect_agents` reports
evidence; it never selects, prints or prompts, so the caller decides which
agents to offer. [The developer integration walkthrough](integration.md) builds
on its result.

A reported agent is not necessarily one Flyrail can render for. `droid` is detected
but has no translation: `capabilities` reports every family unsupported, and `render`
returns no artifacts and an `agent-unsupported` notice for every artifact the render
context selects. An artifact the context does not select — a `NativeArtifact` whose
`Audience` names another agent, scope, surface or platform — is skipped before the
refusal and carries no notice. A host offering detected agents should check
`capabilities` before presenting one as installable.
`Target.project(Agent.DROID, ...)` and `Target.user(Agent.DROID, ...)`
construct successfully so that rendering can report why droid is unsupported. No
artifact is ever routed to or written at the resulting `root` — every translation
refuses first — but it is not a verified Factory destination, and it does appear in
`RenderedBundle.routing_context`, which `render_many` uses to tell routes apart.

The skill lifecycle refuses an untranslatable agent target before it resolves or
locks anything: `install`, `update` and `uninstall` return `OperationStatus.FAILED`
with an `ErrorCode.UNSUPPORTED` error, `inspect` returns
`ObservationState.UNKNOWN` with the same error, and no entry is created below the
target root in either scope. `Target.directory(...)` targets, which carry no agent,
are unaffected.

`render_many` blocks as one logical installation: if any selected context refuses an
artifact, the combined result carries the notices and no artifacts at all, including
for the routes that would otherwise have rendered. Passing a `droid` context
alongside a Claude one therefore yields zero artifacts. A host seeding its context
list from `detect_agents` should filter out agents `capabilities` reports as
unsupported before calling `render_many`.

## Global Loadout

Call `discover_loadout` with an absolute home and an optional environment snapshot
or absolute `config_home` override. It reads `loadout/config.toml` under the
override, a nonempty `XDG_CONFIG_HOME` from the supplied snapshot, or
`<home>/.config`, in that order. It returns a `LoadoutDiscovery` with status
`ABSENT` for a missing registration, `INVALID` with a diagnostic for an unusable
setup, or `AVAILABLE` with a `LoadoutSetup`. The setup reports the active
profile chain, declared sources, active harnesses and slices, and where each
effective selector was declared. The registration's harness list supplies
defaults for new projects.

`setup.eligible_sources(bundle, harnesses)` filters declared sources by required
categories and enabled harness slices. `setup.select` takes the named source
and requested `Agent` values. `preview_loadout` checks the actual mappings and
returns a `LoadoutPreview` with a target location, a standard lifecycle preview,
scope impacts and any Loadout diagnostic. Diagnostics carry a code, message and
path. Use `summarize(plan.lifecycle)` for the planned resource edits.

`apply_loadout` and `recover_loadout` return a `LoadoutResult` with the recorded
location, lifecycle result, and `sync_required` flag. `inspect_loadout`,
`recover_loadout` and `preview_loadout_removal` use the recorded location.

| API | Result |
| --- | --- |
| `inspect_loadout_activation(bundle_id, location, store)` | `LoadoutActivationObservation(phase, token, retained_assets, error)` |
| `preview_loadout_confirmation(token, location, store)` | `LoadoutConfirmationPreview(location, token, lifecycle)` |
| `apply_loadout_confirmation(plan, *, lock_timeout=0)` | `LoadoutConfirmationResult(location, lifecycle, activation)` |
| `inspect_loadout_removal(bundle_id, location, store, *, home)` | `LoadoutRemovalInspection(location, retained_policies, diagnostic)` |
| `preview_loadout_guarded_removal(bundle_id, location, store, *, home, replace_modified=False)` | `LoadoutPreview` |

`inspect_loadout_removal` and `preview_loadout_guarded_removal` check whether
retiring any owned `[skills.<name>]` policy would leave a surviving skill copy
in another or moved participating source across `location.root` and its
inheriting sibling profiles, including `.local` overrides and disconnected
global registries. `home` is explicit and resolves `~/` source paths. Each
entry in `retained_policies` is a `LoadoutRetainedSkillPolicy(skill, manifest,
profile, profile_manifest, source_name, skill_path)` ordered canonically.
`preview_loadout_removal` keeps its source-free signature and behavior.
`preview_loadout_guarded_removal` returns an inapplicable preview with
diagnostic code `skill-policy-retained` (error code `CONFLICT`) when a policy is
still needed for either `replace_modified=False` or `True`, or the underlying
manifest, profile, or concurrent-change diagnostic when verification fails. When
removal is allowed, it attaches captured read preconditions (including the
`location.root` `*.toml` listing) so `apply_loadout` detects concurrent changes.

`LoadoutActivationToken(bundle_id, context_digest, activation_id)` is an
immutable snapshot. A host can persist the three strings and reconstruct the
token later. The context digest has 64 lowercase hexadecimal characters. The
activation ID has 32 lowercase hexadecimal characters. The phase is a
`LoadoutActivationPhase` with values `UNTRACKED`, `PENDING`, `CLEANUP_PENDING`,
and `CONFIRMED`. Assets are reported as an ordered tuple of absolute paths.

Capture the token before updating generated configurations and draining
consumers. Confirmation may return `APPLIED` when there are no retired paths,
because it records the phase change. A fresh preview with a completed token
returns `UNCHANGED` when applied. Inspect errors and recovery paths through the
usual lifecycle result. Use `apply_loadout` or `apply_loadout_confirmation` for
the corresponding preview. The exposed `lifecycle` remains available for
summary and inspection through the usual APIs.

See the [consumer workflow](integration.md#install-into-a-global-loadout-source)
and [public types and functions](../src/flyrail/loadout.py).

## Plan summaries

`ChangeAction` classifies one planned resource: `CREATE`, `UPDATE`, `DELETE`,
`UNCHANGED` or `CONFLICT`. `CONFLICT` covers both a resource whose plan carries an
error and one whose plan needs recovery, which together are what make
`LifecyclePreview.applicable` false.

`PlannedChange(artifact_ids, families, kind, destination, action, error,
recovery_paths)` describes one resource of a `LifecyclePreview`. Several rendered
artifacts can share one destination — two skills in one skill container, two
instruction artifacts in one `AGENTS.md`, two MCP servers in one `.mcp.json` — so
`artifact_ids` and `families` are parallel tuples covering every artifact that
lands there, ordered by artifact id: `families[i]` is the family of
`artifact_ids[i]`. Both are empty when no rendered artifact matches, such as in a
removal plan. `error` and `recovery_paths` come from the resource's own plan and
say what a `CONFLICT` is.

`PlanSummary(agent, scope, surface, applicable, changes, notices, error)` is a
read-only view of a preview: `agent`, `scope` and `surface` come from the
preview's routing context and are `None` for a `Target.directory` installation;
the remaining fields are copied from the preview unchanged. `error` is the
target-level error; per-resource errors live on each `PlannedChange`.

`summarize(preview)` builds a `PlanSummary` from the `LifecyclePreview` returned
by `preview` or `preview_removal`, performing no filesystem or environment reads.
Use it to show a user what a pending `apply_preview` call would do before making
it. [The developer integration walkthrough](integration.md) prints one per agent.

## Skill convenience API

`Target.directory`, `Target.project` and `Target.user` select skill containers.
`install`, `update`, `uninstall` and `inspect` adapt skill-only bundles to the
same resource lifecycle. Each takes a nonempty target iterable and an explicit
keyword-only `store`, and returns ordered tuples, retaining alias attribution.
They do not translate non-skill artifacts.
Expected filesystem failures produce results for the affected targets; independent
targets continue in request order. Invalid arguments and unsupported skill bundle
contents are validated before mutation.
Bundles with support assets or dependencies raise `ValueError` before mutation.
Use `render` with an explicit `RenderContext` and the configuration lifecycle for
those bundles so every dependency has a destination.

`install` requires `update` when an existing bundle has another version or digest.
`update` can also install an absent bundle. `uninstall` needs only its ID and
targets. See [destinations and observations](inspection.md).

## Errors and host handling

An `InstallationResult` has aggregate status, final observation, per-resource
results, notices and an optional operation error. Check all of them:
`PARTIAL` means resources committed before another step failed;
`INCOMPLETE` means unresolved recovery work remains. When recovery reports
`INCOMPLETE` with `ErrorCode.RECOVERY_NEEDED`, report the error and
`recovery_paths` without clearing the store or its per-destination records; see
[missing destinations and interrupted recovery](lifecycle.md#missing-destinations-and-interrupted-recovery).
An individual resource can be committed while its cleanup still reports an error.

`TargetError` carries a code, message, optional path and OS errno. Expected
filesystem/conflict/recovery failures become results. Invalid public arguments
raise `TypeError` or `ValueError`; source I/O, import and archive errors retain
their normal exceptions. A finite nonnegative `lock_timeout` bounds lock waiting,
not the duration of the operation.

`preview` and `preview_removal` return a non-applicable `LifecyclePreview` with a
`TargetError` when filesystem or index observation fails. If observation of the
overall preview fails, `preview.error` carries the failure and there is no
`index_revision` or resource plan; absent evidence does not mean an empty index.
Resource-specific planning failures retain their observed plans and per-resource
errors. `apply_preview` returns an overall preview error without mutation, even if
the filesystem has since been repaired. Create a fresh preview after resolving the error.

`sync` also returns a failed result when initial destination resolution encounters
an expected filesystem error, including an unsafe link. Invalid request types and
destination/source overlaps still raise their normal exceptions.

Ordinary observations expose claim attribution, versions, digests and diagnostics.
Full foreign bytes and restoration baselines are reserved for explicit previews
and private state. Do not serialize a preview as ordinary CLI status output.
