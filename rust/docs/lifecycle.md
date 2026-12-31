# Installation, update, and removal

Flyrail synchronizes an immutable `Bundle` and explicit `RenderedBundle` into a
logical `InstallationTarget`, backed by the application's `StateStore`. One
receipt owns each physical document, tree, or skill container across callers
and bundles, within that store. A separate private index, held in the same
store, locates the resources belonging to one installation, including
interrupted or retired claims. Authority records are permanent within a
store: nothing ever deletes one, so a failed child admission keeps excluding
an enclosing tree, and a failed tree admission keeps excluding every
descendant it already reserved.

## Planning and applying

`preview` and `preview_removal` are read-only. They capture desired content,
context, complete resource revisions, security metadata, ancestors, receipts,
index state, and recovery evidence. `LifecyclePreview::applicable` is false when
known errors or pending recovery prevent application.

`summarize` converts a preview into a presentation-oriented `PlanSummary`. Each
`PlannedChange` maps a destination to its artifact IDs and families and classifies
it as create, update, delete, unchanged, or conflict. Routing, notices, errors,
and recovery paths remain available in the summary.

`apply_preview` rejects any changed precondition, including foreign bytes outside
an owned section. It never refreshes a stale proposal. `sync` and `remove` instead
recover recognized interrupted work under locks and plan again.

Call `recover_installation` before reading files whose post-recovery state chooses
new desired content. It recovers recognized interrupted resource transactions
without publishing new content or removing healthy ownership; pending and
residual membership in the index stays for the next mutation to reconcile.
Re-read selection inputs and create a fresh preview afterward.

Known conflicts across the logical target are checked before publication.
Resources then commit independently in dependency order. A later failure
preserves earlier successful commits and pending membership for retry or
source-free removal.

`RenderedArtifact::require_existing` prevents creation of an absent destination
and binds the observed file through publication.

`cancellable` runs a lifecycle, skill or Loadout call under a `Cancellation`
token. Cancellation is checked before each lock attempt, during lock waits, and
once more after every transaction lock is held; it is ignored from the first
durable write onward, so a scope that reached it returns its real result.
`Err(Cancelled)` means no index, receipt, journal or preparation was written,
no destination content was published or removed, and no recovery ran. Lock
files, store/staging/destination parent directories and authority records may
persist, the same footprint a busy timeout leaves. A target that ends
`Unchanged` or fails preflight leaves later targets cancellable. The internal
10 s `DirectoryStore` mutation lock inside a single store write is not
cancellable, so cancellation latency can reach that bound.

Lock waits under a token are sliced into 20 ms polls, so a cancellable waiter
can lose fairness to a non-cancellable one in another process; the lock timeout
still bounds the wait.

That mutation lock is store-wide, has a fixed 10 s timeout independent of the
caller's lock timeout, polls unfairly and is held across fsyncs. Under heavy
concurrency a writer can be starved into a timeout.

## Global Loadout sources

Present `LoadoutPreview::impact`, `scope_notice`, and any `diagnostic` alongside
`summarize(plan.lifecycle())`. A shared-scope refusal reports the affected
paths and harnesses. If the user accepts wider scope, select the destination
again with shared scope enabled, then show the new preview before applying it.
Other profiles and projects that use the source can receive the content.

Source updates use `Acquisition::Conflict` and the same per-resource commit and
recovery rules as direct installs. Apply revalidates the registration, profile
chain, and observed routing inputs before source writes. Rediscover and preview
again after a stale plan. Recover interrupted work at its recorded location
before preparing a new preview.

Updates preserve unmatched claims on dropped resources, and source-free
removal preserves them across all affected resources. A same-bundle claim on
a desired resource must match this installation's recorded ownership.

Persist `LoadoutLocation` from the preview alongside the bundle ID and state
store identity before applying so interrupted writes remain recoverable. Save
its canonical global root, profile, source name, and canonical source path.
Reconstruct it with `LoadoutLocation::new`. Inspection, recovery, and removal
address the stored location even if the registration changes or the original
bundle is unavailable.

Check `LoadoutResult::lifecycle()` for operation status and `sync_required()`
for activation guidance. After source changes, including removal, the user or
host application runs `loadout sync` so generated configuration reflects them.

Source updates and removals retain superseded runtime assets that generated
hooks or MCP servers may still reference. Read `inspect_loadout_activation`
after applying the source change and capture the token before starting the work
that authorizes cleanup. Fence in-flight sync writers, captured old renders,
and future launches that could use superseded assets. Update every affected
generated configuration across profiles and projects, and drain all running
consumers of the old assets. Keep the assets if any configuration or consumer
is unaccounted for. When all are clear, pass the captured token to
`preview_loadout_confirmation` and apply the applicable preview with
`apply_loadout_confirmation`. Confirmation returns the lifecycle result and
a matching activation observation.

An activation token is available only after publication and transaction
recovery have settled. If a later source change supersedes it, observe again
and repeat the host work for the new token. Applying a fresh confirmation
preview for the same completed token returns `Unchanged`. After interrupted cleanup,
use `recover_loadout` to settle existing transactions and observe the activation
again. Recovery can finish bookkeeping. A fresh confirmation with the same token
authorizes any remaining retirement.

A retained runtime's mutable dependencies must stay intact until confirmation.
An active runtime with an unchanged stable-reference edge can follow a routing
update while that runtime has no retained membership.

## Ownership and replacement

| `Acquisition` | Existing unowned selection | Intact removal |
| --- | --- | --- |
| `Conflict` | Refuse, even when content matches. | Remove content created by this owner. |
| `Takeover` | Record the original selected content and position. | Restore the first baseline. |
| `Adopt` | Require an exact matching selection. | Remove the adopted unit without restoration. |

Acquisition cannot take another owner's claim, and this holds within one
store only: content recorded in a different store is foreign to flyrail,
which recognizes neither its claims nor its authority records as fences.
Targets sharing one store share its receipts and fences. Content installed
through a store the application has since lost or replaced becomes foreign
the same way, even though flyrail itself wrote it: default `Conflict`
acquisition refuses it, and explicit `Acquisition::Adopt` re-owns content
that matches exactly, per the table above.

A changed or missing owned unit blocks its resource by default, including a
retiring unit. `replace_modified` authorizes replacement of the safely
observed same-owner unit and retains the first takeover baseline. It cannot
repair malformed boundaries, follow unsafe links, or override another owner.

Renaming an artifact at the same physical claim retains ownership and baseline.
Moving it acquires a new claim and retires the old one. Dependencies publish
required resources before dependents and retire dependents before requirements.
Partially updated generations keep old required resources discoverable.

## Current state and results

Bundle labels compare for equality, without ordering. A new label with unchanged
content can update metadata without rewriting a resource. Changed generated bytes
or destinations under the same label still require synchronization.

`InstallationObservation::is_current` compares actual owned content with the
recorded completed generation. `matches` also verifies desired bundle identity,
label, bundle digest, render digest, and rendering support. Neither proves that an
agent loaded or activated the configuration.

| `OperationStatus` | Meaning |
| --- | --- |
| `Applied` | Requested work committed; still inspect cleanup and observation errors. |
| `Unchanged` | Requested state already holds, possibly after recovery. |
| `Partial` | Some resource commits succeeded before another resource or index step failed. |
| `Failed` | No requested resource commit completed, or recovery failed. |
| `Incomplete` | Unresolved recovery evidence remains. |

A write stages in the store's staging directory when it is on the same mount
as the destination, and otherwise in `P/.flyrail-<hash>-<transaction-id>.txn`
beside destination `P/N`. A nonempty `recovery_paths` names the transaction
directory recorded by the resource's preparation — in the store's staging
directory or beside the destination, wherever that write staged — left
behind when a write was interrupted; the next successful recovery removes
it, not the caller. A write records its preparation before it creates that
directory, so an interruption at any point leaves the directory attributed
to the store. A write that fails before its journal is written removes its
own staged data, transaction directory, and preparation in the same call. A
transaction directory that no record in the store names belongs to another
store, or outlived the store that created it: flyrail never reports,
removes, or waits on it, and deleting it is the host's decision.

Removal needs only the bundle ID and index. Intact created and adopted claims are
removed, takeovers are restored, and foreign content survives. Empty receipts
and permanent authority records may remain in the store. Applications must
keep the store's location ignored independently of their disposable
configuration files.

Flyrail never deletes an authority record, so a resource keeps fencing its
ancestors and descendants after removal; see
[resource authority](../../spec/resource-authority.md). To clear one, delete
its record from the store directly while no flyrail operation runs against
it:

```rust
use caseless::default_case_fold_str;
use flyrail::{DirectoryStore, ResourceAuthority, StateStore};
use sha2::{Digest as _, Sha256};
use std::path::Path;
use std::sync::Arc;
use unicode_normalization::UnicodeNormalization as _;

let path = Path::new("project/AGENTS.md");
let store: Arc<dyn StateStore> = Arc::new(DirectoryStore::new(".cache/project-guide")?);

let destination = ResourceAuthority::new(path)?.destination().to_path_buf();
let folded: String = default_case_fold_str(&destination.to_string_lossy())
    .nfc()
    .collect();
let key = format!("resource/{:x}/authority", Sha256::digest(folded.as_bytes()));
if let Some(bytes) = store.read(&key)? {
    store.delete(&key, &bytes)?;
}
# Ok::<(), Box<dyn std::error::Error>>(())
```

Recovery deletes an interrupted preparation whose recorded transaction
directory no longer exists, as happens when a store is moved and its staging
directory moves with it. When the recorded directory still exists outside the
store's current staging location, for example after the store was copied
rather than moved, recovery reports `RecoveryNeeded` and touches nothing. Clear
it by hand while holding the resource lock: delete the journal and preparation
records, then remove the stale directory. A directory whose journal survives
can hold the only copy of the original content in `backup/resource`, or for
skills in `backup/subtree-<n>`; reconcile the destination from it first.
Continuing the recipe above:

```rust
use flyrail::{Preparation, decode};
use std::time::Duration;

let digest = format!("{:x}", Sha256::digest(folded.as_bytes()));
let _lock = store.lock(&format!("resource/{digest}"), Duration::from_secs(10))?;
if let Some(preparation) = store.read(&format!("resource/{digest}/preparation"))? {
    let stale = decode::<Preparation>(&preparation)?.directory().to_path_buf();
    for record in ["journal", "preparation"] {
        let key = format!("resource/{digest}/{record}");
        if let Some(bytes) = store.read(&key)? {
            store.delete(&key, &bytes)?;
        }
    }
    std::fs::remove_dir_all(stale)?;
}
# Ok::<(), Box<dyn std::error::Error>>(())
```

A receipt referenced by committed current or previous membership is required.
Missing or malformed ownership metadata blocks update, removal, and recovery
without discarding the payload or index; an index cannot reconstruct lost
baselines.

## Skills beside other content

Installing, updating or removing a skill writes only that skill's directory. Other
entries in the same skills directory keep their content, identity and modification
time, and can be links: Flyrail never follows them. A link at the selected skill,
inside it or between it and the skills directory is refused with `UnsafePath`, and
so is an entry whose name differs from a selected one only in case or Unicode form.
This holds for `Target` skills directories and for the `skills/` of a Loadout source.

Flyrail creates missing directories above a skill and removes them with the last
skill that needs them. It keeps a directory that has other content, also when that
content arrives during an operation.

A bundle's skills change one after another under one receipt, so a reader can
briefly see new and old skills together. Recovery restores all of them or keeps all
of them.

Before the commit, an interrupted operation stays `Incomplete` with its recovery
data when somebody edits a selected skill or replaces the skills directory. Undo
that change, then recover.

Versions through 0.2.0 replace the whole skills directory:

- An operation that such a version left interrupted is recovered as it was recorded.
  Before its commit, a link anywhere in the skills directory keeps it unresolved.
- Such a version refuses an operation that a newer one left interrupted, with
  `InvalidState` or `RecoveryNeeded`, and changes nothing. Recover with the newer
  version.
- Two stores do not coordinate. An older version with its own store still replaces
  the directory that a newer one writes to.

## Filesystem boundary

Publication rechecks complete bytes, identity, supported security metadata, and
ancestors. Partial document claims preserve current file-wide metadata. Whole
file/tree claims follow their explicit mode contract.

Recovery also retains a destination that matches a recorded revision but was
modified — or, on macOS, created — after the transaction was prepared, since a
replacement can reuse the original's inode. It compares modification time on
every platform and creation time only on macOS. After the caller reconciles
the resource to a recognized revision, including its earlier modification
time when it is restored in place, a source-free retry can recover. A
destination whose modification time already lies in the future when the
transaction is prepared, or a clock that steps backwards, makes recovery refuse
the same way until the destination's modification time is no later than the
time the transaction was prepared.

Rollback requires a complete recognized public revision. Unexpected edits retain
journals and backups with an incomplete result; there is no force-recovery API.
Locks coordinate Flyrail writers, not hostile same-user processes. There is no
cross-resource atomicity, simultaneous multi-file visibility, network-filesystem
guarantee, or power-loss durability guarantee.

See the shared [transaction protocol](../../spec/transaction-protocol.md).
