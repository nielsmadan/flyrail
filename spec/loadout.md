# Global Loadout source installation and activation

The compatibility baseline is Loadout 0.15.0 at revision
`bf3b792cee4837163b8e7884ef413020573917d1`. Installing a skill needs
Loadout 0.13.0 or later; see [skill policies](#skill-policies). Discovery refuses
manifests with the `[servers]`, `[agents]` and `[sync]` tables or a harness outside
Flyrail's set, such as `[antigravity]` and `[devin]`, as `unsupported-manifest`.

An installation changes inputs to Loadout. The host application offers this
destination and the user selects it. The result tells the host that Loadout sync is required.

## Discovery and selection

The caller supplies a home directory and an environment snapshot. A nonempty
`XDG_CONFIG_HOME` selects its `loadout/config.toml`. Otherwise the registration
is `.config/loadout/config.toml` beneath home. A caller can supply the
configuration directory directly instead of the environment variable. Only a
missing registration means absence. Unreadable files, invalid TOML, and a
registration whose source or profile cannot be used produce diagnostics.

The registration names an absolute source root or a path beginning with
`~/` and optionally an active profile, defaulting to `default`. Its
`harnesses` entries describe defaults for new projects. Determine active
harnesses, slices, source order, and selectors from the effective manifest.
The global source has a `loadout.toml` marker. The named sibling
`<profile>.toml` declares a profile through `extends`. When the sibling is missing, a
profile named by a legacy target in `loadout.toml` can select that target.
Inheritance resolves from the oldest ancestor through the active profile.
At each level apply `remove` paths before merging fields. Arrays replace
earlier arrays. The fields of each target in `instructions`, `permissions`,
and `skills` merge independently. Reject cycles, non-sibling profile
references, escaped files, and unsupported declarations. Keep the manifest
path that contributed each effective selector.

A declared source's relative path is relative to the global root. Absolute
and home-relative declarations can name shared roots. Below a declared source,
an input or destination must stay within that source. Only the categories
enabled by its `use` participate. A source with no filter offers every
category defined by the compatibility baseline.

The app presents eligible declared sources and the requested harness coverage.
The destination records the chosen source explicitly and uses only currently
configured slices. Selecting a narrower coverage than the source or selector
can represent needs the caller's explicit acceptance of that wider scope.
Changing an inherited selector or a legacy selector used by all profiles also
needs acceptance. The preview
shows those paths and affected harnesses. Other profiles and projects using a
source may receive its content.

## Source edits

- **Skills** write the named subtree under `skills/`, including authored
  assets. Other entries under `skills/` stay as they are and can be links; a link
  at the named skill, inside it or above it is refused. A skill policy selects the requested active skills harnesses and
  sets `render = false` to preserve the authored skill (see
  [skill policies](#skill-policies)). The policy is an
  individually owned manifest entry. Resolve same-name offerings and overrides
  in all sources participating in the skills slice.
- **Instructions** write one stable bundle-qualified Markdown fragment per
  instruction under `instructions/`. Select it by `source/fragment`, without
  the extension, using one owned member per existing instruction order.
  Preserve the existing order and substitutions. The same requirement applies
  to a shared `[all]` selector and legacy `instructions.<name>.order`.
- **MCP** writes one owned top-level server table per server to `mcp.toml`.
  Stdio uses `transport = "stdio"`, `command`, `args`, and literal `env`.
  HTTP uses `transport = "http"`, `url`, and an optional `auth_env_var`
  with the bearer variable name. Reject cwd and environment references whose
  semantics cannot be represented. The definition applies to all configured
  MCP slices, and a collision in any participating source is an error. In
  particular, a later source must never hide a Flyrail definition. Flyrail
  checks proposed OpenCode and Pi server namespaces against MCP rules in
  participating permission sources.
- **Hooks** use a Loadout JSON fragment selected by the applicable hook list
  or a native bridge module in `module-config/<harness>/`. Only mappings
  verified through Loadout rendering and bridge execution are supported.
  Runtime files and required bundle assets use the selected source. Reject
  disabled slices, unverified mappings, and registrations that cannot be
  scoped without breaking their protocol.
- **Native artifacts** require a known source mapping for their exact scoped
  destination and content kind. Unsupported paths and Copilot report a
  capability failure before any source edits.

### Skill policies

Loadout 0.13.0 renamed the harness selection in `[skills.<name>]` from `agents`
to `harnesses`. Loadout 0.11 and 0.12 accept only `agents`. Loadout 0.13 and
later accept only `harnesses` and refuse a manifest that uses `agents`.

- Discovery accepts either spelling, including different spellings in different
  policies. A policy that has both after profile inheritance is an `invalid-manifest`.
- A policy may omit the selection, set only `render`, or rename its skill with
  `name`. An empty policy is an `invalid-manifest`. Installing a skill whose
  name another policy assigns through `name` is a `source-collision`. As in
  Loadout, a `name` uses ASCII letters, digits, `.`, `_` and `-`, starts with a
  letter or digit, does not end in `.local`, and differs from every policy's own
  and assigned name.
- Flyrail always writes `harnesses`. It runs no processes, so it cannot check the
  version of the Loadout CLI. Loadout 0.11 and 0.12 refuse the manifest after
  a skill is installed or updated.
- Policies that Flyrail does not own stay as they are. While one uses `agents`,
  Loadout 0.13 and later refuse the manifest until the user renames the key. After
  a skill is installed beside such a policy, no Loadout version accepts the
  manifest. Upgrade Loadout, rename `agents` to `harnesses` in your own policies,
  then install the skill and sync.
- Applying a bundle again replaces the `agents` policy that an earlier Flyrail
  wrote for it. Source-free removal retires that policy without an update first.
- Renaming the key by hand in a policy that Flyrail owns counts as a user edit,
  so update and removal report it as modified. Change the key back to `agents`,
  or approve replacement of modified content, and apply the bundle again.
- An earlier Flyrail cannot discover a setup that uses `harnesses`. It can still
  remove its installations, because removal does not read the manifest's routes.

### Skill policy retention guard

Removing a Loadout skill installation retires its owned `[skills.<name>]` policy
from the recorded manifest. When the source directory has moved on disk, when a
second participating source in the active profile or an inheriting profile holds
a skill with that name, or when a `.local` override exists, retiring the policy
would leave the surviving skill unscoped on the next Loadout sync.

The existing `preview_loadout_removal` stays source-free and keeps its signature
and default behavior. Two immutable inspection and guarded-removal APIs inspect
the global root directly, without requiring `config.toml` to be present:

| Value | Fields |
| --- | --- |
| `LoadoutRetainedSkillPolicy` | `skill`, `manifest`, `profile`, `profile_manifest`, `source_name`, `skill_path` |
| `LoadoutRemovalInspection` | `location`, `retained_policies`, optional `diagnostic` |

- `inspect_loadout_removal(bundle_id, location, store, *, home)` reads the
  installation's recorded index and receipts under the store locks (never
  mutating state) and identifies retiring `[skills.<name>]` structured claims on
  manifests directly inside canonical `location.root` (including legacy `agents`
  policies). When no owned skill policies would be retired (including an
  untracked bundle), it returns empty `retained_policies` and no diagnostic.
- Otherwise it scans canonical `location.root` directly without consulting the
  global registry, resolving `~/` source paths against the explicit `home`:
  - Read `loadout.toml` and immediate sibling `*.toml` profile manifests,
    skipping hidden dotfiles, directories, and Loadout's non-profile data files
    (`mcp.toml`, `permissions.toml`, `mcp-permissions.toml`).
  - A sibling that is unreadable, malformed UTF-8/TOML, a dangling or escaping
    symlink, has an invalid or cyclic `extends` chain, or fails manifest
    validation produces the corresponding `LoadoutDiagnostic` and blocks guarded
    removal.
  - Load `loadout.toml`, any manifest in the retiring policies, and any sibling
    declaring `extends`. Skip profiles whose inheritance chain does not include
    a retiring policy's manifest, whose effective `skills.<name>` declarations
    no longer include that manifest (for example after `remove`), or that have
    no harness with the `skills` slice active.
  - For each effective participating source (`skills` in `use`, defaulting to
    all categories), check `skills/<name>/SKILL.md` and
    `skills/<name>.local/SKILL.md`, following symlinks and canonicalizing paths
    for case-insensitive filesystems. Ignore only a `SKILL.md` whose canonical
    physical path lies inside an owned skill subtree being removed by this
    installation. Record every surviving match, sorted in canonical UTF-8 byte
    order of `(manifest, skill, profile, profile_manifest, source_name,
    skill_path)`.
- `preview_loadout_guarded_removal(bundle_id, location, store, *, home, replace_modified=False)`
  runs the normal source-free removal preview together with the retention guard
  and returns a `LoadoutPreview` usable with `apply_loadout`:
  - If any surviving skill copy is found (for either `replace_modified=False` or
    `replace_modified=True`), return an inapplicable preview with diagnostic
    code `skill-policy-retained`, error code `conflict`, path set to the first
    retained `skill_path`, and exact message:
    `Skill policy for '<skill>' is still used by source '<source_name>' in profile '<profile>'`.
  - If manifest/profile/root inspection fails (and the lifecycle preview is not
    already blocked by a store/recovery error, including per-resource
    `recovery_paths` or `invalid_state`/`io_error`/`busy`/`recovery_needed`
    errors), return an inapplicable preview with that `LoadoutDiagnostic`
    (mapping `concurrent-change` to `concurrent_change` and other validation
    codes to `unsupported`).
  - When removal is allowed, attach all captured read preconditions (including a
    listing precondition on immediate profile candidate `*.toml` filenames in
    `location.root`, excluding non-profile data files not in the retiring policy
    manifests and files inside owned skill subtrees being deleted, and directory
    preconditions on skipped `*.toml` subdirectories) so `apply_loadout` refuses
    with `concurrent_change` if profiles, sources, or surviving skills change
    before apply.

## Lifecycle

Planning reads the route and its relevant inputs and reports the proposed
source edits, policy and selector changes, and impact. Revalidate the routing
observations in apply before publishing changes. Changed inputs require a fresh
preview. Store the ownership of individual selections and source payloads
in the application's Flyrail state store. A second installation of the same
bundle cannot claim resources already owned through another locator. Preserve the existing transaction
and recovery boundaries per resource.

The destination locator identifies the canonical global root, profile,
declared source name and canonical source path. Retain it alongside the
appropriate state store. Source-free reads and removal address that
installation's index and its recorded resource locations. Successful source
changes, including removal, need Loadout sync before generated destinations
reflect them. The existing Loadout result, including `sync_required`, keeps
its public shape and semantics.

Routing inputs resolve to the same physical spelling as resource
destinations. Symbolic links resolve first; the nearest existing ancestor
directory adopts its on-disk spelling; a remaining component adopts a stored
spelling only when the declared spelling addresses the same directory entry,
which happens for case aliases on case-insensitive filesystems; a tail that
names nothing that exists keeps its declared spelling. Discovery, the
manifest chain, source paths and read preconditions therefore agree with
destinations byte for byte, and case-sensitive filesystems keep their declared
spellings unchanged.

## Host confirmation

After applying a source change, the host captures the token from
`inspect_loadout_activation(bundle_id, location, store)` before starting the
work that will justify confirmation. The host fences in-flight sync writers,
captured old renders and future launches that could use old paths. It updates
every affected generated configuration and drains the running consumers of
old assets. A single sync can leave other profiles, projects or consumers
using superseded configurations. Confirm only once every affected generated
configuration and running consumer is clear of superseded assets. Keep files
when that conclusion is unknown.

Flyrail preserves owned runtime revisions until this explicit assertion. It
does no sync, process execution, network work, timed expiry or automatic
garbage collection. A token binds the assertion to the captured installation
and publication attempt. If a mutation intervenes, observe again and repeat
the host work for the new token. An assertion made for a stale token cannot
be reused with a replacement token. Replacing or rolling back the trusted state
store is outside this guarantee. Hook runtime paths and asset references are
local to the installation machine.

Retained revisions and their receipts consume storage until confirmation.
Inspection and cleanup hold payload and receipt snapshots in memory and lock
all affected resources together. File-backed stores can need one open lock
descriptor per resource. Available memory, store capacity and lock limits
affect whether inspection and cleanup can finish as retained history grows.

## Activation API

The following immutable public values have idiomatic names in each port.

| Value | Fields |
| --- | --- |
| `LoadoutActivationToken` | `bundle_id`, `context_digest`, `activation_id` |
| `LoadoutActivationObservation` | `phase`, optional `token`, `retained_assets`, optional `error` |
| `LoadoutConfirmationPreview` | `location`, `token`, `lifecycle` preview |
| `LoadoutConfirmationResult` | `location`, `lifecycle` result, `activation` observation |

The token's bundle ID uses the ordinary bundle ID grammar. Its context digest
uses the same sorted context pairs as the existing location's installation
target. Its activation ID is an opaque 128-bit nonce encoded as 32 lowercase
hexadecimal characters. Mint each source admission ID using the existing
transaction-ID entropy mechanism. Recovery and same-token confirmation keep it.

`inspect_loadout_activation(bundle_id, location, store)` takes an observation
under the index lock and the pertinent sorted resource locks. It reports
distinct retained resource paths in canonical UTF-8 byte order, including
resources shared with the current generation while held. It omits retirements
already reconciled by authority-bound receipts during cleanup. Inspection does
no admission, migration or receipt or index writes.

| Phase | Observation |
| --- | --- |
| `untracked` | No index, or a legacy `Index`. No token or retained paths. |
| `pending` | A source mutation has been admitted. A token is available once its source generation or removal is settled and ownership and recovery checks pass. |
| `cleanup-pending` | The token was accepted and cleanup has unfinished work or bookkeeping. Return the same token when source and receipt checks pass and resource recovery has settled. |
| `confirmed` | Cleanup and its metadata transition are complete. Return the same token with empty retained paths. |

Missing or corrupt state that prevents reading an envelope yields an
`untracked` observation with an error and empty paths. For a readable
envelope, keep its phase when reporting resource or recovery errors. Every
observation with an error has no token. For an absent index, `untracked`
has no error. A legacy index can have its own ownership and recovery errors.
A removed installation can have a token even though its source observation
has no current generation. The existing `inspect_loadout` still describes
source ownership and content.

`preview_loadout_confirmation(token, location, store)` returns an immutable
confirmation preview. An inapplicable preview carries its diagnostic in
the ordinary lifecycle error (or a resource error). The token selects the
bundle key and the location independently selects its context digest. The
preview binds the token, complete envelope, operation, receipt and filesystem
preimages. Foreign-only edits can stale it. Its exposed lifecycle value carries
the same policy at the execution boundary.

`apply_loadout_confirmation(plan, lock_timeout=0)` returns a confirmation
result using the ordinary lifecycle status and diagnostics. It includes a
matching activation observation captured with the operation's result under
the same locks. The source bundle, registry,
manifest selection and original preview are unnecessary for confirmation of a
settled removal. A caller may reconstruct the token from its three fields.

### Diagnostics

The activation-specific diagnostics below have these exact messages. They
use the usual `TargetError` shape. For these protocol errors, `errno` is
absent. A missing expected receipt and normal filesystem, lock and stale
preview failures use the existing lifecycle diagnostics.

| Condition | Code | Message | Path |
| --- | --- | --- | --- |
| Token context differs from location | `conflict` | Loadout activation token belongs to another installation scope | Absent |
| No envelope for the token's bundle and context | `conflict` | Loadout activation is untracked | Absent |
| Valid token for a superseded activation | `concurrent_change` | Loadout activation token is stale | Absent |
| Invalid envelope or mismatched nested index identity | `invalid_state` | Loadout activation index is invalid | Store location, if present |
| Nested source state or resource transactions need recovery | `recovery_needed` | Recover the Loadout installation and observe activation again | Absent |
| Expected active or retained claim is missing from a valid receipt, or its owner, scope, kind or active attribution disagrees | `invalid_state` | Loadout activation claim disagrees with recorded ownership | Resource destination |
| Expected active or retained payload is modified or missing | `modified` | Loadout activation requires intact owned content | Resource destination |
| Direct mutation of a wrapped target | `conflict` | Use the Loadout lifecycle to mutate this installation | Store location, if present |
| Mutation of another scope's protected claim or unmatched same-bundle ownership at a desired resource | `conflict` | This bundle already owns the resource through another installation scope | Resource destination |
| A retained runtime needs a mutable source claim that the proposed edit would change or remove | `unsupported` | A retained Loadout runtime depends on a mutable source claim | Required claim's destination |
| Mutation would overwrite a held runtime revision | `conflict` | Loadout retained runtime assets are immutable | Resource destination |

The unsupported dependency also reports the Loadout preview diagnostic code
`mutable-runtime-dependency`. Malformed input values follow each public API's
normal input-validation convention before it accesses the store. A token with
a well-formed bundle ID and matching location but no corresponding envelope
is untracked. A stored record whose nested bundle ID or context disagrees
with its key is invalid state. For confirmation, validate input shape and
scope first, then read the envelope and check the nonce. Check recovery and
ownership before applying a valid token. An inapplicable preview authorizes
no writes.

## Source mutations

Use the existing source routing, scope and per-resource transaction preflight.
Discover retention candidates through exact recorded membership and the
corresponding authority-bound receipts, using the
[scope protection lookup](configuration-state.md#loadout-membership-and-scope-protection).
Use the same exact matches to authorize implicit retirement of claims that
are neither held nor desired. If any same-bundle receipt claim at a desired
resource has no match, fail preflight with the `source-ownership` diagnostic.
This rule includes claims with the same physical ID as a desired claim and
claims with disjoint selectors. An update dropping a resource or a source-free
removal preserves unmatched claims, including claims owned by another wrapped
profile. The preview still binds that ownership and revalidates it under the
resource locks. Reject a source change that would retire an asset still
required by a preserved claim, including retirement enabled by a later
activation confirmation.

Stored ownership must name the same bundle and scope using the artifact attribution
prefix `<first 32 context-digest characters>-`. The runtime assets are owned immutable
revisions under the recorded source's `.flyrail-assets` directory, including the
generated hook launchers and runtime and the assets referenced by hook and MCP
arguments. Resolve dependencies transitively through `OwnedClaim.requirements`
and their `stable_requirements` contracts. Source selectors, fragments and
registrations remain mutable source claims. A proposed mutation that changes
or removes a mutable source claim required by a retained runtime fails
preflight. Preserve first-acquisition baselines and the installed bytes of
all held assets. Reusing a held runtime cannot remove or change an existing
requirement on a mutable source claim before confirmation, even when that
source claim's bytes stay unchanged in this operation. Its receipt must keep
that requirement discoverable for older consumers. Report the same unsupported
dependency diagnostic at the required source claim's destination. Superseded
immutable dependencies can instead remain independently retained.

A previously installed runtime that remains active without retained membership
still protects its revision-bound mutable dependencies, including owned
structured selections. An unchanged stable-reference edge on that unheld runtime
continues to permit the whole-file routing update defined by the hook protocol;
revision protection stops at that edge. Dropping an old edge or changing its mode
makes the reused runtime a retention candidate before checking its old dependency
closure. Actual and prospective retained runtimes require their mutable source
dependencies to remain intact, including stable routing claims. Selecting assets
by scanning a directory grants no authority.

Before publishing source changes at any destination, write a fresh `pending`
wrapper in the pending-index compare-and-set. Include all prior retained
claims that still exist and every retiring runtime claim backed by a receipt.
Record desired publication in nested `pending` and preserve still-published
claim IDs from superseded attempts in nested `previous`. The completed descriptor
remains in `current`, and `residual` keeps resource destinations discoverable.
A retry or removal traverses these references and holds published runtimes using
exact membership and receipts. Pending references without committed claims can
remain discoverable before they have receipts. Only committed runtime claims
can enter `retained`.

Complete source publication with the new active generation (or complete source
removal) and the same nonce in `pending`. The active generation excludes
retired claims. An unchanged apply keeps the current nonce and phase. Its one
migration exception is a legacy index: wrap it at admission even when source
bytes are unchanged, leave unchanged resources alone, and return `applied`
after the metadata transition. Legacy residual-only destinations provide
discovery during migration. If explicit membership was lost, a source removal
can leave those claims in place and an update targeting their resources can
report an ownership conflict. Removal of a never-installed bundle stays
`untracked` when it is a no-op.

A publication attempt that changes bytes, membership or attribution, including
same-generation byte repair, invalidates previous tokens at admission.
Repairs of held paths remain subject to immutable retention. A prior revision
with the same desired bytes can become current again without rewriting its
payload. Update its source-generation attribution while preserving the held
dependency closure independently before changing any of its recorded edges.
This includes A → B → A and repeated installation after removal. Recovering
existing transactions alone keeps the nonce. An interrupted source admission
provides no token until source publication settles.

## Confirmation

Under the existing index and sorted resource locks, revalidate the immutable
preview, then write the same token's `cleanup-pending` phase before retiring
any claim. Start with the closure of the current and any genuinely surviving
pending roots. Within the retained set, retire the maximal subset outside that
closure. Retire dependents before dependencies in the same confirmation; a
requirement of a retiring launcher alone cannot pin its runtime.
Use normal receipt-authorized retirement, preserving other owners, foreign
content and any baseline restoration. Once older consumers are clear, any
remaining claims required by current roots stay active and lose their old
retention. A confirmation commits `confirmed` with empty retained membership
only after all eligible work is reconciled. An empty source index and this
wrapper remain after removal and confirmation.

The retained membership written at cleanup admission stays in the envelope
until the final compare-and-set or a later explicit recovery or source
admission reconciles it. Each retirement commits its receipt independently of
the envelope and of source pending and residual membership. An interrupted
cleanup preserves that admission list and nonce. Resolve existing resource
journals before interpreting cleanup progress. A valid receipt for the same
resource and authority that no longer contains the exact retained claim
records a completed retirement under `cleanup-pending`. Read-only inspection
omits those completed retirements from the reported retained assets and leaves
the envelope intact. This absence can only settle bookkeeping. Claims expected
by the current generation still require their full ownership evidence. A
missing receipt, malformed receipt, or wrong owner or scope fails.

Explicit recovery completes existing resource transactions, then prunes
completed retirements from the envelope before returning. If outstanding
retirements remain, recovery preserves `cleanup-pending` and the same token.
If all eligible receipts committed before the final index write, recovery
finishes confirmation with a metadata-only write. Recovery returns
`applied` when it changes the envelope. Any remaining retirements require a
fresh confirmation preview and apply with the same token.

Before a new source mutation supersedes an interrupted confirmation, reconcile
any completed retirements from valid receipts and carry forward all still-held
claims in the new admission. The new token starts in `pending` and requires
its own host confirmation.

| Operation | Resulting activation on success | Lifecycle status |
| --- | --- | --- |
| First install, changed update, repair, removal or legacy migration | `pending`, fresh nonce | `applied` |
| Unchanged tracked source apply | Same phase and nonce | `unchanged` |
| Applicable confirmation, including an empty retirement set | `confirmed`, same nonce | `applied` |
| Valid replay of completed confirmation | `confirmed`, same nonce and bytes | `unchanged` |
| Interrupted source or cleanup publication | Keep admitted phase, nonce and recovery evidence | Ordinary `failed`, `incomplete` or `partial` rules |

## Conformance

`fixtures/loadout.json` uses synthetic trees. A test substitutes its root for
`{root}`, writes the files relative to that root, and uses `home/` as the
explicit home. Results report portable status and diagnostic codes and paths
relative to the test root. The `skill_lifecycles` cases install a skill, update
its harness selection and remove it, and compare the whole manifest after each
step. Diagnostic messages explain the offending path or
setting. The MCP preview cases exercise disabled slices, scope, collisions,
permission rules, and environment references across the four ports.

Run the opt-in interop gate from the Flyrail root with Node 24 and Bun on
`PATH`. The Python integration gate provisions the Flyrail environment and
the hook tooling. Set `LOADOUT_CHECKOUT` to a Loadout checkout containing the
pinned revision, then provision a separate environment for its parser and
renderer.

```sh
loadout_ref=.cache/loadout-interop/reference
mkdir -p "$loadout_ref"
git -C "$LOADOUT_CHECKOUT" archive bf3b792cee4837163b8e7884ef413020573917d1 \
  pyproject.toml uv.lock src/loadout | tar -x -C "$loadout_ref"
UV_CACHE_DIR="$PWD/.cache/uv/cache" UV_PYTHON_INSTALL_DIR="$PWD/.cache/uv/python" \
  timeout 240 uv sync --project "$loadout_ref" --locked --no-dev --no-install-project
run_dir=$(mktemp -d .cache/loadout-interop/run.XXXXXX)
timeout 900 python/.venv/bin/python spec/check_loadout_interop.py \
  --loadout "$loadout_ref" --evidence "$run_dir/evidence" \
  --producer python --producer go --producer rust --producer swift
```

The gate calls Loadout's `render_global` against each producer's disposable
source and home.
To check an upgrade from an `agents` policy, extract an older release and pass it
with `--upgrade-from`. Its Python producer installs first, and each selected
producer then removes that installation and upgrades a second one:

```sh
legacy=.cache/loadout-interop/legacy
mkdir -p "$legacy"
git archive python-v0.7.0 python/src | tar -x -C "$legacy"
```

The gate checks generated instructions, skills, MCP, native modules and the hook
bridge responses, followed by the rendered output after source-free removal.

### Activation vectors and driver

`fixtures/loadout-activation.json` includes exact UTF-8 state records,
protocol diagnostics and executable scenarios. For each `records` vector,
decode the supplied `utf8` using the production state decoder. A non-null
`decode` gives the expected tag and requires exact byte re-encoding. A null
`decode` requires rejection. Validate the bundle and context against the
supplied `key` separately. `error` specifies the expected diagnostic for
either rejection. These wire vectors use synthetic paths and leave live
receipt and filesystem checks to the scenarios. The existing schema-2
vectors continue to run with their original bytes.

Run `python3 spec/check_loadout_interop.py --check-activation-fixture` for
the fixture structure and references. To exercise the scenarios, pass
`--activation-driver 'NAME=["executable","argument",...]'` for each driver
and `--evidence` with a fresh evidence directory. Optionally repeat
`--activation-case` to select scenarios. This invocation is independent of
the pinned Loadout renderer gate above.

The driver runs one operation per process. It reads a UTF-8 JSON request
from stdin and writes one UTF-8 JSON response followed by LF to stdout.
The request always has `action`, `bundle_id`, `location`, `store`, `home`,
`bundle`, `token` and `fault`. The location has `root`, `profile`,
`source_name` and `source_path`. Filesystem paths are absolute slash-form
paths. Use a directory-backed store at `store`. Use discovery with the
explicit `home` and empty environment when applying a source bundle, select
the location's source and the Claude harness, and use the native platform.

| Action | Driver behavior |
| --- | --- |
| `apply` | Load the source bundle from `bundle`, preview and apply it. |
| `inspect` | Observe source and activation state. |
| `remove` | Preview and apply source-free removal using `location` and `bundle_id`. |
| `confirm` | Reconstruct `token` from its three public fields, preview and apply confirmation. |
| `recover` | Recover existing work using `location` and `bundle_id`. |

`bundle` and `token` are null outside their respective actions. A `fault`
of `final-index` makes the final index compare-and-set of an apply or confirm
return false after resource commits. A `second-retirement` fault makes the
second resource preparation compare-and-set return false after the first
receipt has committed. During confirmation, the first retirement removes the
versioned server asset. The common asset remains intact through recovery, and
a later process must create and apply a
fresh confirmation preview with the same token to retire it. Inject faults
only in the driver. Requests without a fault use null. The harness performs
fixture-only setup steps such as removing bundle inputs or seeding a legacy
index between calls.

The response fields are `status` and `error` from the operation, `source`
with `current`, `pending` and `version`, and `activation` with `phase`,
`token`, `retained_assets` and `error`. Use null operation status and
error for inspection. The two error fields each use null or the
`TargetError` fields `code`, `message`, `path` and `errno`. Return driver
exit status zero for domain errors reported in the response. The harness
checks retained bytes and modes, source registrations and exact claim
references in the persisted index against fixture destinations and receipts.
Persisted nonce identity is checked even when the operation exposes no public
token. A fixture's `retained` gives the observed assets. Where the persisted
membership differs, `stored_retained` gives the exact admission or recovery
membership. In both cases, `retired` requires an authority-bound receipt
showing that the fixture's completed claims are gone.

Interrupted source steps can name the last completed `current`, the desired
`pending`, and the earlier generations contributing to `previous`. The harness
checks the carried claim IDs against authoritative receipts and compares their
canonical membership after successive interruptions and recovery. Unpublished
pending claims can lack receipts. The `published` version identifies the MCP
registration still present after a partial source write.

Handoff mode runs steps in given driver order, cycling for longer
scenarios. Each process uses the same physical root and exact store files,
and confirmation receives the serialized token captured by an earlier call.
Compare mode (`--activation-mode compare`) rebuilds a fresh workspace at the
same canonical path for each independent driver. It compares payload bytes
and modes and canonical record bytes after normalizing transaction IDs,
including those in staging and fallback transaction-directory path components,
and native identity/security evidence. Activation IDs map to stable labels by
first occurrence, preserving identity across steps. Source content, keys,
claim IDs, digests, phases and membership compare exactly. Normalization is
for comparison only. Handoff uses unmodified store bytes except for the
explicit fixture setup steps.
