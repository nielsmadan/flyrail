# Resource ownership and installation indexes

Every supported bundle input uses the
[schema-2 state encoding](receipt-format.md). One physical document, tree or
skill container is the authority, lock, receipt and journal domain, each held
at its own `resource/<destination-key>/*` key in the host's
[state store](state-store.md). The caller's logical installation index is
separate membership bookkeeping, held at `index/<bundle-id>/<context-digest>`.

## Ownership

A claim identifies canonical destination, ownership kind and selector. Its bundle
ID identifies the owner; artifact ID is attribution. Changing the artifact label
at the same claim retains the original baseline. Moving a selector or destination
requires a fresh acquisition and retirement of the old claim.

Created claims have no original content. Takeover retains the first selected
baseline and original array-position anchors; subsequent updates retain it.
Adoption requires a matching selection and deliberately records no baseline.
Uninstall removes intact created/adopted units and restores intact takeovers.

Changed or missing retirement content remains owned and indexed until reconciled.
It never becomes an empty receipt merely because removal failed. Another bundle
cannot acquire an overlapping claim, including an absent one. Shared-document
creation provenance survives while related claims remain; foreign content can
prevent pruning and relinquish that provenance after the last claim retires.
Skill-container receipts similarly retain created root/namespace directory evidence
across owners and prune only empty unchanged directories after their last use.

The [document editor](document-editing.md) defines syntax ownership, typed member
identity and conditional array restoration. Full-file metadata remains outside a
partial section/key claim: update/restoration preserves the currently observed
security metadata, including later restrictive mode changes.

## Logical generations

Before any resource content is published, the index records desired `pending`
membership, the completed `current` generation as the basis for `previous`, and
resource references needed for interrupted or retired claims. Loadout source
admission can extend `previous` with receipt-backed claims. Source-free inspection
and removal traverse the union of all generations and `residual`.

A completed generation records version, bundle digest, render digest and exact
resource/claim membership. Current state requires all expected claims with those
identities and intact content, no extra same-owner claims and no pending membership
or resource recovery. An index may have no completed generation while an interrupted
first install already owns resources.

A comparison against an application's desired generation requires this intact
recorded state, supported rendering and exact equality of bundle ID, opaque
version, bundle digest and render digest. This is a pure comparison of snapshots;
it does not discover a newer bundle, re-read resources or prove host readiness.

Successful resource receipts remain authoritative after a later resource or index
write fails. Pending references retain their discoverability. The next mutation
re-observes receipts and reconciles membership; only completion replaces the index
with the new current generation. An empty completed removal has no active bundle
generation.

Resources in current and previous membership require a valid resource receipt.
A missing receipt is invalid ownership state: inspection reports the
resource error, and mutation preserves the index, payload and remaining recovery
evidence. The index never supplies deletion or baseline-restoration authority.
Pending first-install resources can lack receipts before committing. A valid
retained receipt with no matching claims can reflect completed retirement by
another logical index and does not constitute a missing receipt.

The index lock is acquired before resource locks, each held in a fixed
destination order within the store. Its context digest binds explicit
installation identity separately from the route selected for an individual
call: two installations sharing a store must use distinct contexts, since the
same context digest is the same index. A render context's default installation
context is its own routing context — agent, scope, surface, platform and the
resolved routing paths — so a caller only needs an explicit context to
deliberately share or separate installations that would otherwise collide or
differ. Equivalent skill routes bind the same physical container identity;
their agent, scope, home and routing variables remain immutable preview
context without changing the index's context digest.
An index cannot relocate authority or grant ownership by pointing to an arbitrary
metadata file.

## Loadout membership and scope protection

A [Loadout wrapper](receipt-format.md#loadout-index) keeps two memberships.
The nested index records current source and interrupted source work. The retained
pairs keep precise runtime claims reachable through a later update or removal.
Enumerate and lock the union. Source inspection checks the nested membership
and generation attribution, omitting retained-only claims. A claim present
in both memberships must still be intact and have the current attribution
for the source observation to be current. Activation inspection validates
the retained claims against their own receipts and reports cleanup progress.

Loadout resolves runtime retention under its installation index lock followed by
the ordinary sorted resource locks. Source planning preserves held claims
explicitly, alongside the desired source-generation membership. Cleanup plans
bind the exact claims authorized to retire. A preview and its lifecycle value
must carry the operation policy. Generic application of a Loadout lifecycle
value must enforce that policy or reject the value before it performs I/O.
Apply, preimage revalidation and pending and final compare-and-set use the
complete wrapper, including the activation ID, phase and retained references.

After existing journal resolution and preview revalidation under the installation
and resource locks, begin the new `previous` with the old `current` membership.
Add exact claims from the old `previous` and `pending` that still appear in their
validated prepublication receipts with matching resource, bundle and scope.
Pending-only evidence also requires matching version, bundle digest and render
digest. Validate their recorded resource authority before admission can create it.
Carry a published claim even when the new `pending` contains its physical ID.
Deduplicate per resource and sort merged destinations by canonical UTF-8 bytes
and IDs by ASCII. Keep the old `current` representation when no IDs are added.

The old `current`, then the old `previous`, then the old `pending` supplies the
first available descriptor for the merged membership. The descriptor anchors the
record. Carried claims keep their own receipt attribution, which can span several
interrupted generations. With no completed generation and no carried claims,
`previous` is null. `current` continues to describe the last completed generation
and `pending` describes the desired generation or is null on removal. Recovery
keeps the admitted wrapper. Successful source finalization clears `previous`,
`pending` and `residual`.

An ordinary direct mutation targeting a wrapped index fails with `conflict`.
Direct inspection and recovery can use wrapper-aware paths. Recovery can finish
previously recorded transactions without obtaining authority to start deletions.

Generic mutation via a different index must protect the same bundle's Loadout
claims from replacement and implicit retirement. Consult the bundle's index keys
with a 64-character lowercase hexadecimal context suffix. Match a receipt claim
by exact resource and ID in current, previous, pending or retained membership and
validate its resource authority. The bundle ID must agree and the artifact ID
must begin with the protecting context digest's first 32 characters followed by
a hyphen. A receipt claim that matches only pending membership must also match
the pending version, bundle digest and render digest. Wrapped source retention
and implicit retirement use the same lookup. Residual references supply
destinations for inspection, recovery and removal. Only explicit membership
supplies claim IDs.

A Loadout source update or removal may implicitly retire a matched claim only
when the claim is outside the desired and held memberships. Preserve unmatched
claims and their payloads on dropped resources and during source-free removal.
A desired resource with any unmatched same-bundle claim fails preflight with
`conflict` at that resource, including disjoint selectors and matching physical
claim IDs. A preserved claim on an affected resource must keep its requirements
through source publication and subsequent activation confirmation. The ordinary
direct lifecycle continues to use its existing receipt ownership rules.

Bind the provenance relevant to every affected resource, including empty
provenance, in the immutable preview. Re-enumerate the bundle's index keys
and validate that provenance under the sorted resource locks before publisher
preflight. This detects new keys and newly migrated or changed wrappers.
The writer changing protection must also hold those resource locks. Acquiring
the locks of other indexes while holding resource locks can deadlock these
writers and is forbidden.

Legacy inspection reads a schema-2 index without migration. The first admitted
Loadout source mutation wraps surviving explicit evidence through the ordinary
pending-index compare-and-set. Exact protection starts with memberships still
present at migration. A legacy writer can discard IDs by superseding pending
membership. A residual destination alone cannot recover those IDs. Removal can
leave ownership and payloads for claims whose explicit membership was lost.
Updates targeting those resources can fail with an ownership conflict. Identical
physical claim IDs with indistinguishable receipt attribution remain aliases
under the [claim identity model](resource-authority.md#claim-identity-and-overlap).
See [source mutations](loadout.md#source-mutations) for a same-content legacy apply
and retries after partial source publication. Older readers fail closed when
they see a wrapper at the same key. Coordinating old and new writers or protecting
against old generic callers using a different index is outside this protocol.

## Preview and preflight

A preview binds immutable bundle/render content, context, dependency graph,
complete preimages, receipts, security metadata, ancestors, index and recovery
state. Foreign-only edits stale it. Applying a preview never refreshes its
preconditions or silently recovers and substitutes a new observation.

Convenience mutation calls recover recognized pending work under locks, then plan
afresh. All known target conflicts are checked before content publication.
An explicit source-free recovery boundary may perform only that recovery phase.
It retains pending/residual membership for the next mutation and does not select
or publish new desired content. Hosts re-observe their selection conditions and
create a fresh immutable preview afterward.
Admission fences can remain after failed preflight. Creating the operation's own
fence does not invalidate its preview; ancestor identity/safety is bound without
treating an unrelated directory mtime change as replacement.

Required-existing resources must exist both at planning and publication. Compare
actual outputs and metadata with retained bundle source roots; a project can
contain a bundle source and still edit a different document safely.

## Dependencies and partial outcomes

Resource grouping must preserve dependency order and reject cycles introduced by
grouping several artifacts into one resource. Publish required assets before
references; retire references before their old required assets. A partial failure
must retain every old resource still required by an active or pending claim.
An updated referenced asset therefore needs a distinct revision destination;
overwriting its existing path cannot preserve the old reference's required bytes.

`PARTIAL` is an aggregate outcome: some resource commits succeeded while another
step failed. `INCOMPLETE` identifies unresolved recovery within a resource.
A resource receipt commit is permanent even when later cleanup fails.

Configuration-current describes stored ownership/content, not host activation,
trust or runtime prerequisites. There is no cross-resource atomicity or simultaneous
multi-file visibility. [Transactions](transaction-protocol.md) specify exact
process-recovery behavior.

## Conformance

`fixtures/configurations.json` contains complete tagged receipts, journals and
observed transitions. Consumers exercise real receipt validation, removal and
recovery using these records; loading fixtures or comparing hashes alone is
insufficient. Synthetic identity tokens are mapped to real isolated filesystem
identities before invoking native transaction code. A consumer that
materializes a transaction sets the transaction directory's modification time
after placing the observed revisions and before writing the journal record, as
a writer does.

Hook dependency and schema refinements are specified in [hook-protocol.md](hook-protocol.md).
Owned claims persist `stable_requirements` as a unique subset of their ordinary
`requirements` pairs, plus `schema_requirements` of top-level `DocumentSchema`
records. Resource `DocumentProvenance` carries created `schema_fields` selection
evidence and optional whitespace `schema_empty_document` preimage. These fields
are part of the closed receipt/journal encoding and share its transaction boundary.
