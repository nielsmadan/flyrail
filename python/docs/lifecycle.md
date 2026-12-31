# Installation, update and removal

Flyrail synchronizes an immutable bundle and explicit rendering into a logical
`InstallationTarget`, backed by the application's `StateStore`. One resource
receipt owns a physical document, tree or skill container across callers and
bundles, within that store. A separate private index, held in the same store,
locates the resources belonging to one installation, including interrupted or
retired claims. Authority records are permanent within a store: nothing ever
deletes one, so a failed child admission keeps excluding an enclosing tree, and
a failed tree admission keeps excluding every descendant it already reserved.

## Planning and applying

`preview` and `preview_removal` are read-only. They capture desired content,
context, complete resource bytes, identities, security metadata, ancestors,
receipts, index and recovery state. `applicable` reports whether the proposal has
known errors or pending recovery.

`apply_preview` rejects any changed precondition, including an edit outside an
owned section. It never silently refreshes an old proposal. `sync` and `remove`
instead recover recognized interrupted transactions under locks, then plan afresh.

Applications that need to select content from observed files can call source-free
`recover_installation(bundle_id, target, *, lock_timeout=0)` first. It recovers
recognized interrupted resource transactions without publishing new desired
content or removing healthy claims. Re-read file existence, imports and other
selection conditions afterward, then construct and apply a new preview.
Successful recovery can leave pending/residual logical membership for that next
mutation to reconcile. It reports `APPLIED` for recovery work or `UNCHANGED` when
none was needed; an absent index creates no metadata. Unknown preparations retain
their evidence and return an error.

All known conflicts in a logical target are checked before content publication.
Physical resources commit independently. Once publication starts, a failure stops
the remaining resource sequence and retains pending membership for retry or
source-free removal. Successful resource commits are preserved.

`RenderedArtifact.require_existing` prevents an absent destination from being
created and binds the observed file through publication. It closes the gap
between an application's existence check and the later write.

## Loadout source lifecycle

The Loadout adapter uses the same state store, claims, and per-resource
transaction boundaries. It owns individual selector members and policy or server
entries in shared documents, along with its source payloads. Apply checks the
registry, profile chain, and relevant source inputs captured during discovery
and planning. If routing inputs changed, rediscover the setup and build a fresh
preview before retrying.

Persist the bundle ID and `LoadoutLocation` with the identity of the application's
state store. The locator holds the canonical Loadout `root`, `profile`,
`source_name`, and canonical `source_path`. Recreate it from those fields when
opening the same store later. `inspect_loadout` and `recover_loadout` take the
bundle ID, recorded location and store. To remove, call
`preview_loadout_removal` with the same three inputs, review the plan, then call
`apply_loadout` with that preview. These operations use the recorded index and
resource paths even when the original bundle or registration is gone.

Updates preserve unmatched claims on dropped resources, and source-free
removal preserves them across all affected resources. A same-bundle claim on
a desired resource must match this installation's recorded ownership.

Use the result's `lifecycle` to check status and recovery evidence, and
`sync_required` to signal a pending Loadout sync. The sync flag can be set
after an unchanged retry or a partial result, so use the lifecycle status to
decide whether the requested operation succeeded.

### Runtime retention and confirmation

Updating or removing a Loadout bundle preserves owned runtime revisions used by
previously generated hook and MCP configurations. `inspect_loadout` continues
to describe source configuration. Use `inspect_loadout_activation` to see
retained paths and get the token for a settled publication or removal.

Flyrail rejects source edits that would change or drop a retained runtime's
requirements on mutable source claims or alter those claims. Changing those
dependencies may require publishing a distinct immutable runtime revision and
keeping the old dependencies intact through retirement confirmation. An active,
unheld runtime can continue using an unchanged stable-reference edge when its
whole-file routing claim is updated. See the
[Loadout dependency rules](../../spec/loadout.md#source-mutations).

Capture the token before beginning the host work. Fence in-flight sync writers,
captured old renders and future launches that could use old paths. Update every
affected configuration and drain consumers that can still use superseded paths.
This includes other profiles or projects that share the source. Keep the files
by leaving activation pending when affected consumers are unknown.

With that work complete, preview and apply confirmation using the captured token.
Flyrail retires eligible receipt-backed claims through its usual transactions. A
new source mutation makes the prior token stale, including a repair under the
same version label. Capture a fresh token and repeat the host work before
confirming the new publication. Flyrail never starts a sync or runs a consumer.

An interrupted source publication has no usable token. To resume interrupted
cleanup, use `recover_loadout` to recover existing resource transactions and
reconcile completed retirements. Re-observe before making a fresh confirmation
preview with the same token. Retirement that has yet to start requires a
confirmation apply. The recorded location and store are sufficient to finish
cleanup after source-free removal.

An absent or legacy index is `UNTRACKED`. Inspecting or recovering a legacy
installation leaves its schema unchanged. The first applicable Loadout apply
wraps the index and creates a pending token, including for an otherwise unchanged
installation. Older library releases refuse the wrapped record at that key.
Keep the application's state store private and intact so receipts can continue
to establish ownership and completed cleanup. Replacing or rolling back the
store invalidates those guarantees.

## Ownership and replacement

| Acquisition | Existing unowned selection | Removal while intact |
| --- | --- | --- |
| `CONFLICT` (default) | Refuse even a matching selection. | Remove content created by this installation. |
| `TAKEOVER` | Record the original selected content and position. | Restore that first baseline. |
| `ADOPT` | Require the desired selection to match. | Remove adopted content without restoring it. |

Acquisition cannot take another bundle's claim, and this holds within one store
only: content recorded in a different store is foreign to flyrail, which
recognizes neither its claims nor its authority records as fences. Applications
sharing one store share its receipts and fences.
Content installed through a store the application has since lost or replaced
becomes foreign the same way, even though flyrail itself wrote it: default
`CONFLICT` acquisition refuses it, and explicit `Acquisition.ADOPT` re-owns
content that matches exactly, per the table above. A later edit by another
application to content this store still records as owned is reported as a
modification like any other change, not overwritten without
`replace_modified=True`. Sections use exact boundary lines; structured
selections use keys or unambiguous stable array members. The
[editor contract](../../spec/document-editing.md) defines matching and restoration.

A changed or missing owned unit blocks its resource by default, including a
retired unit. `replace_modified=True` authorizes replacement of the safely
observed same-owner unit; it retains the first takeover baseline. It cannot repair
malformed boundaries, follow unsafe links or override another owner's claim.

An artifact rename at the same physical selector retains ownership and baseline.
Moving to another destination or selector acquires a new claim and retires the
old one. Unresolved retirements remain indexed and owned. Dependencies publish
support assets before references and retire references before their assets;
partially updated references keep their old required resources discoverable.
Changing the bytes of a referenced asset requires a distinct revision destination,
so the old reference can continue to use its original bytes after a partial update.

Compatible artifact aliases at one physical claim share ownership. Dependencies
on several aliases of the same required claim are recorded once, including
stable references. Aliases of a dependent claim must agree on which physical
requirements are stable references.

## Version and current state

Version labels are compared for equality, without ordering. A new label with the
same content can update metadata without rewriting a resource; changed generated
or rendered bytes under the same label still require synchronization.

Source-free inspection reports whether actual owned content agrees with the
completed index generation. `observation.matches(bundle, rendered)` additionally
checks bundle identity, version, bundle/render digests and supported rendering.
Current state requires all desired
claims and retirements to reconcile, with no pending membership or recovery.
It does not assert that an agent has loaded the configuration.

## Results

| Status | Meaning |
| --- | --- |
| `APPLIED` | The requested change committed. Check resource cleanup and observation errors too. |
| `UNCHANGED` | The requested state already holds, possibly after recovery. |
| `PARTIAL` | Some resource commits succeeded but another resource or index step failed. |
| `FAILED` | The requested operation failed without a successful resource commit or reported incomplete resource recovery. |
| `INCOMPLETE` | Recovery data remains unresolved; retain the reported paths. |

A write stages in the store's staging directory when it is on the same
mount as the destination, and otherwise in `P/.flyrail-<hash>-<transaction-id>.txn`
beside destination `P/N`. A nonempty `recovery_paths` names the transaction
directory recorded by the resource's preparation — in the store's staging
directory or beside the destination, wherever that write staged — left behind
when a write was interrupted; the next successful recovery removes it, not the
caller. A write records its preparation
before it creates that directory, so an interruption at any point leaves the
directory attributed to the store. A write that fails before its journal is
written removes its own staged data, transaction directory and preparation in
the same call. A transaction directory that no record in the store names
belongs to another store, or outlived the store that created it: flyrail never
reports, removes or waits on it, and deleting it is the host's decision.

Inspect the aggregate error, final observation and each resource result. A resource
whose receipt committed stays `APPLIED` if cleanup later fails. A subsequent
mutation performs cleanup only for that committed transaction.

Removal is source-free. Intact created/adopted claims are deleted and intact
takeovers restored; foreign content survives. Empty resource receipts and permanent
authority records may remain in the store. Applications must keep the store's
location ignored independently of their disposable configuration files.

Flyrail never deletes an authority record, so a resource keeps fencing its
ancestors and descendants after removal; see
[resource authority](../../spec/resource-authority.md). To clear one, delete its
record from the store directly while no flyrail operation runs against it:

```python
import hashlib
import unicodedata

from flyrail import ResourceAuthority

destination = ResourceAuthority(path).destination.as_posix()
digest = hashlib.sha256(unicodedata.normalize("NFC", destination.casefold()).encode()).hexdigest()
key = f"resource/{digest}/authority"
if (data := store.read(key)) is not None:
    store.delete(key, expected=data)
```

Recovery deletes an interrupted preparation whose recorded transaction directory
no longer exists, as happens when a store is moved and its staging directory
moves with it. When the recorded directory still exists outside the store's
current staging location, for example after the store was copied rather than
moved, recovery reports `RECOVERY_NEEDED` and touches nothing. Clear it by hand
while holding the resource lock: delete the journal and preparation records,
then remove the stale directory. A directory whose journal survives can hold the
only copy of the original content in `backup/resource`, or for skills in
`backup/subtree-<n>`; reconcile the
destination from it first. Continuing the recipe above:

```python
import json
import shutil
from pathlib import Path

with store.lock(f"resource/{digest}", 10):
    preparation = store.read(f"resource/{digest}/preparation")
    if preparation is not None:
        stale = Path(json.loads(preparation)["fields"]["directory"]["path"])
        for record in ("journal", "preparation"):
            key = f"resource/{digest}/{record}"
            if (data := store.read(key)) is not None:
                store.delete(key, expected=data)
        shutil.rmtree(stale)
```

A resource referenced by the committed current or previous generation requires
its ownership receipt. A missing receipt reports `INVALID_STATE` and blocks
update, removal and recovery while preserving the index and payload. An index
cannot reconstruct lost ownership or baselines. A pending first-install resource
may legitimately have no receipt before its first commit. Valid retained receipts
with no matching claims also remain usable, including after another index
completed retirement at the shared authority.

## Skills beside other content

Installing, updating or removing a skill writes only that skill's directory. Other
entries in the same skills directory keep their content, identity and modification
time, and can be links: Flyrail never follows them. A link at the selected skill,
inside it or between it and the skills directory is refused with `UNSAFE_PATH`, and so
is an entry whose name differs from a selected one only in case or Unicode form.
This holds for `Target` skills directories and for the `skills/` of a Loadout source.

Flyrail creates missing directories above a skill and removes them with the last
skill that needs them. It keeps a directory that has other content, also when that
content arrives during an operation.

A bundle's skills change one after another under one receipt, so a reader can
briefly see new and old skills together. Recovery restores all of them or keeps all
of them.

Before the commit, an interrupted operation stays `INCOMPLETE` with its recovery data when
somebody edits a selected skill or replaces the skills directory. Undo that change,
then recover.

Versions through 0.7.0 replace the whole skills directory:

- An operation that such a version left interrupted is recovered as it was recorded. Before
  its commit, a link anywhere in the skills directory keeps it unresolved.
- Such a version refuses an operation that a newer one left interrupted, with
  `INVALID_STATE` or `RECOVERY_NEEDED`, and changes nothing. Recover with the newer
  version.
- Two stores do not coordinate. An older version with its own store still replaces the
  directory that a newer one writes to.

## Filesystem boundary

Full bytes, identity, mode/security evidence and ancestors are rechecked around
publication, including moved backups and staged data. A partial section/key claim
preserves the current file security metadata, including later restrictive chmod
changes; its original content baseline does not own file-wide permissions.
Whole file/tree modes follow their explicit content contract.

Private state, baselines and recovery payloads stay on the resource volume.
The unsupported Windows adapter's document publication journals its private-DACL
transition; interruption can leave the public file restricted until recovery
restores its original descriptor. Unsupported metadata fails without a weaker
in-place fallback. See [platform support](support.md).

Rollback requires complete recognized public revisions. Private cleanup can
resume partway through deleting a tree when every remaining node matches the
recorded deletion order, bytes, identity and security metadata. Unexpected owned
or foreign edits retain the journal and backups with `INCOMPLETE`; there is no
automatic selective inverse edit or force-recovery API. A destination that
matches a recorded revision but was modified (or, on macOS, created) after the
transaction was prepared is retained the same way, since a replacement can reuse
the original's inode. After the caller reconciles the resource to a recognized
revision, including its earlier modification time when it is restored in place,
a source-free retry can recover. A destination whose modification time already
lies in the future when the transaction is prepared, or a clock that steps
backwards, makes recovery refuse the same way until the destination's
modification time is no later than the time the transaction was prepared. The
[transaction protocol](../../spec/transaction-protocol.md) defines the states.

Locks coordinate Flyrail writers, not hostile same-user processes. There is no
cross-resource atomicity, simultaneous multi-file visibility or power-loss
durability guarantee.

## Missing destinations and interrupted recovery

A missing owned destination can mean either an ordinary local deletion with no
interrupted transaction, or an interrupted write whose rollback cannot find a
recognized revision. Check `recovery_paths` and pending state before deciding
how to respond.

| Situation | Observed state | Public recovery result |
| --- | --- | --- |
| Normal missing owned unit (no `preparation` or `journal`) | `recovery_paths` is empty. `inspect_installation` reports `EditStatus.MODIFIED` and `is_current=False`; skill `inspect` reports `ObservationState.UNKNOWN` with `ErrorCode.MODIFIED` (`owned resource has local modifications`). | `recover_installation` returns `UNCHANGED` with no error. Handle it as normal drift: default `preview` is non-applicable (`ChangeAction.CONFLICT` with `ErrorCode.MODIFIED`), and default `sync`, `remove`, `update`, and `uninstall` fail with `ErrorCode.MODIFIED` (whole files, trees, and skill containers can be replaced or removed with `replace_modified=True`). |
| Interrupted pre-commit write, recorded original still intact (including an edited resource captured before the interruption) | `recovery_paths` names the transaction directory; skill `inspect` reports `ObservationState.RECOVERY_NEEDED`. `preview` is non-applicable (`ChangeAction.CONFLICT`). | `recover_installation` returns `APPLIED`, clears `preparation`, `journal`, and the transaction directory, and leaves the original destination intact. Skill `update` recovers and converges in one call (pass `replace_modified=True` if the preserved original has local edits; otherwise `update` recovers and then fails with `ErrorCode.MODIFIED`). |
| Interrupted pre-commit write, usable backup present (`backup/resource` exists; destination is absent or holds the published revision) | `recovery_paths` names the transaction directory; skill `inspect` reports `ObservationState.RECOVERY_NEEDED`. | `recover_installation` restores the backup to the destination, clears `preparation`, `journal`, and the transaction directory, and returns `APPLIED`. Skill `update` recovers and converges in one call (pass `replace_modified=True` if the restored original has local edits; otherwise `update` recovers and then fails with `ErrorCode.MODIFIED`). |
| Interrupted pre-commit write before the first move (`backup/` is empty), original destination deleted, moved, or replaced | `recovery_paths` names the transaction directory; skill `inspect` reports `ObservationState.RECOVERY_NEEDED` (and can also carry the `ErrorCode.MODIFIED` claim error). `preview` is non-applicable (`ChangeAction.CONFLICT`). | `recover_installation`, `sync`, `remove`, and skill `update`/`uninstall` return `INCOMPLETE` with `ErrorCode.RECOVERY_NEEDED` (`cannot restore complete previous revision`), `path` set to the destination, and the transaction directory in `recovery_paths`. `replace_modified=True` does not bypass recovery. |

In a skills directory that several skills share, the table applies to each selected
skill. Its backup is `backup/subtree-<n>`, and a missing or changed skill of another
bundle does not affect recovery.

When recovery returns `INCOMPLETE` because neither the recorded original nor a
usable backup can be recognized:

- **Preserve all evidence.** Keep the installation index, receipts, `preparation`
  and `journal` records, authority records, and the reported transaction directory
  (including `staging/` and `backup/`). Do not delete the store or its per-destination
  state to clear the error; clearing state drops ownership records and leaves the
  store unable to reconcile the transaction or previous baselines.
- **Keep the manual staging recipe narrowly scoped.** The hand-written cleanup
  recipe under [Results](#results) handles only a copied store whose recorded
  transaction directory still exists outside the store's current staging location.
  Do not broaden it to a generic broken or unreconcilable journaled transaction.
- **Report the error and paths directly.** Surface the resource `destination`,
  `error.code`, `error.message`, `error.path`, and every path in `recovery_paths`.
  For `apply_preview` on a preview that already carries a resource `error` (such as
  `ErrorCode.MODIFIED` on a missing destination), `apply_preview` returns that
  error with `FAILED`; inspect `preview.resources` / `PlanSummary.changes` or call
  `recover_installation` to surface `recovery_paths` and the `RECOVERY_NEEDED` cause.
- **What the user can do.** If the original destination was moved rather than
  deleted, moving that exact original back untouched (preserving content, inode
  identity, permissions/security metadata, and modification/birth times no later
  than the transaction directory's preparation boundary) lets
  `recover_installation` (or `remove`/`uninstall` and `sync`/`update`, which
  recover before planning) clear the journal and preparation. `recover_installation`
  returns `APPLIED`; follow-on mutations return `FAILED` with `ErrorCode.MODIFIED`
  after recovery if the restored original has local edits and
  `replace_modified=True` is not passed. Restoring a copy with a new inode or
  replacing the path with different content remains refused with `INCOMPLETE` and
  `ErrorCode.RECOVERY_NEEDED` (`cannot restore complete previous revision`), and an
  exact inode with timestamps later than the preparation boundary is refused with
  `INCOMPLETE` and `ErrorCode.RECOVERY_NEEDED`
  (`destination revision changed after preparation`). If the original is permanently
  gone, the destination stays blocked while Flyrail preserves evidence; there is
  no force-reset or force-recovery API.
- **Scope of the block.** Destinations independent of the affected resource and
  its locks continue to install, update, and remove normally. Inside a single
  multi-resource installation, `recover_installation` returns on the first
  `INCOMPLETE` resource, so earlier resources in that call keep their `APPLIED`
  or `UNCHANGED` result while later resources are not attempted until the blocked
  resource resolves.

After `recover_installation` returns `APPLIED` or `UNCHANGED`, pending logical
membership can still remain on the installation index (`observation.pending` may
be `True`, in which case `observation.is_current` is `False`). Re-read file
existence, imports, and other host selection conditions, then build and apply a
fresh `preview` or `preview_removal` (or call `sync`/`remove`). A preview
captured before recovery remains stale: `apply_preview` returns `FAILED` with
`ErrorCode.RECOVERY_NEEDED` (`preview requires recovery and re-observation`)
before recovery when no resource plan error takes precedence, and with
`ErrorCode.CONCURRENT_CHANGE` (`preview recovery changed` or
`complete resource revision changed`) after recovery clears the transaction or
restores a backup.
