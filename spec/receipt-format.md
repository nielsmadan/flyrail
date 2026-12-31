# Resource state encoding

All bundle input formats use the same resource receipts and installation indexes.
A physical document, tree or skill container has one authority, held in the
host's state store; see [resource authority](resource-authority.md) for
canonicalization and naming. Receipts reconcile every owner's claims at that
boundary, including missing content.

## Layout

State lives in the host's [state store](state-store.md); flyrail never creates
sibling metadata files for it. Each record and lock uses a fixed key:

| Store key | Record |
| --- | --- |
| `index/<bundle-id>/<context-digest>` | `Index` or `LoadoutIndex` |
| `resource/<destination-key>/authority` | `ResourceRef` |
| `resource/<destination-key>/receipt` | `Receipt` |
| `resource/<destination-key>/preparation` | `Preparation` |
| `resource/<destination-key>/journal` | `Journal` or `SubtreeJournal` |

Lock names follow the same scheme: `index/<bundle-id>/<context-digest>` for an
index, `resource/<destination-key>` for a resource. `destination-key` is
defined in [the state store contract](state-store.md#keys).

A transaction's private directory lives in the store's staging directory when
that directory is on the destination's mount, and otherwise beside the
resource; the [transaction protocol](transaction-protocol.md#transaction-directory)
defines the choice:

```text
<staging-directory>/
    <destination-key>-<transaction-id>/
        staging/resource
        backup/resource

<resource-parent>/
    <resource>
    .flyrail-<portable-basename-sha256>-<transaction-id>.txn/
        staging/resource
        backup/resource
```

A skill container's transaction uses `subtree-<n>` and `directory-<n>` in place
of `resource`; see [skill containers](transaction-protocol.md#skill-containers).
The fallback name's hash uses the portable basename encoding from the authority
specification, over the resource's own basename only, not the full destination
or the bundle ID. `transaction-id` is the transaction ID of the journal's
intended receipt.
Every journaled transaction mints that ID fresh, as the
[transaction protocol](transaction-protocol.md#immutable-journal) requires, so
each transaction, in any store, has its own directory. `prepare` records a
`Preparation` naming the transaction directory before it creates the directory,
and `cleanup` removes the directory before it deletes the journal and then the
preparation. Only a preparation record in the host's store attributes a
transaction directory to that store; a transaction directory that no record in
the store names is never reported, removed or treated as blocking.
Store entries are optional before first use. Uninstall may leave an empty
receipt; an empty receipt grants no ownership. Unknown entries, unsafe links,
ambiguous paths and invalid records prevent mutation.

## Closed tagged records

State is UTF-8 JSON. Writers sort object keys, omit inter-token whitespace and add
one trailing LF. Readers reject duplicate keys, unknown record tags/fields,
noncanonical encoded values and invalid types; no coercion or legacy migration
takes place. JSON booleans are not integers.

| Value | Encoding |
| --- | --- |
| Record | `{"type":"RecordTag","fields":{...}}` with every declared field |
| Enum | `{"enum":"EnumTag","value":"wire-value"}` |
| Bytes | `{"bytes":"<lowercase hexadecimal>"}` |
| Absolute path | `{"path":"<slash-separated absolute path>"}` |
| Semantic JSON/TOML value | `{"value":<semantic encoding 1 record>}` |
| Sequence | JSON array, retaining order |
| Plain scalar | String, integer, boolean or null |

All declared record fields are required even when their values match a model
default. Empty requirement sequences are encoded as `[]`, never omitted.

These tags are wire names; another language may expose idiomatic native types.
Paths reject traversal. Identifiers/digests use their separately validated
contracts. Transaction IDs are 32 lowercase hexadecimal characters and SHA-256
digests are 64. Resource records and `Index` use integer `2` for their
schema version. `LoadoutIndex` and `SubtreeJournal` have their own schema version.

| Record tag | Required fields |
| --- | --- |
| `ResourceRef` | `destination`, `kind`, `schema_version` |
| `Receipt` | `resource`, `transaction_id`, `claims`, `provenance`, `created_directories`, `schema_version` |
| `OwnedClaim` | `claim`, `claim_id`, `bundle_id`, `artifact_id`, `version`, `bundle_digest`, `render_digest`, `selection`, `installed`, `disposition`, `baseline`, `requirements`, `stable_requirements`, `schema_requirements` |
| `DocumentSchema` | `format`, `key`, `value` |
| `Generation` | `version`, `bundle_digest`, `render_digest`, `membership` |
| `Index` | `bundle_id`, `context_digest`, `current`, `pending`, `previous`, `residual`, `schema_version` |
| `LoadoutIndex` | `index`, `activation_id`, `phase`, `retained`, `schema_version` |
| `Preparation` | `resource`, `transaction_id`, `directory`, `schema_version` |
| `Journal` | `resource`, `previous`, `receipt`, `before`, `staged`, `published`, `backup`, `ancestors`, `schema_version` |
| `SubtreeJournal` | `resource`, `previous`, `receipt`, `changes`, `created`, `pruned`, `ancestors`, `schema_version` |
| `SubtreeChange` | `path`, `before`, `staged`, `published`, `backup` |
| `Revision` | `nodes` |
| `Node` | `path`, `data`, `mode`, `uid`, `gid`, `device`, `inode`, `security` |
| `Ancestor` | `path`, `device`, `inode`, `mode`, `uid`, `gid`, `security` |

`ResourceKind` is `document`, `tree` or `skill-container`.
`Disposition` is `created`, `taken-over` or `adopted`.
`Claim`, `Ownership` and selector tags follow
[resource authority](resource-authority.md). `OwnedSelection`,
`SelectionSnapshot`, `ArrayPosition`, `CreatedContainer` and
`DocumentProvenance` follow [document editing](document-editing.md);
persist all fields, including selected syntax, separator and TOML layout bytes.
`DocumentSchema.format` uses the `DocumentFormat` enum (`json` or `jsonc`),
`key` is a top-level object-key string, and `value` uses the semantic scalar
encoding above. Its fields match the [configuration model](configuration-format.md#bundle-and-rendering-digests),
with values encoded by the state rules in this document.

`LoadoutActivationPhase` is `pending`, `cleanup-pending` or `confirmed` in
a persisted record. The `untracked` observation has no persisted phase.

## Receipt validation

The authority record is a `ResourceRef`, held at
`resource/<destination-key>/authority`. The receipt's resource must match it.
Claim IDs are recomputed from physical destination, ownership kind and
selector; artifact IDs only attribute the content.

Claims must be mutually nonoverlapping and compatible with the resource kind.
Shared section/structured claims use `selection` and leave whole `installed`
and `baseline` revisions null. Whole file/tree/subtree claims use `installed`;
only takeover has a nonempty whole baseline. Both forms retain the first baseline
through updates. `requirements` records required resource/claim pairs for safe
asset retirement. `stable_requirements` is a unique subset of those pairs;
`schema_requirements` contains `DocumentSchema` records with distinct keys and
formats matching the owned structured selection. Their lifecycle is defined in
[configuration state](configuration-state.md#conformance).

A revision is an ordered tree with one root node at empty relative path.
Empty `nodes` means absence; `data:null` identifies a directory and empty bytes
identify an empty file. Every parent exists in the revision. Modes and native
identity/security evidence bind observation and recovery; they are not substituted
with file timestamps. The revision content digest hashes the state encoding of
the ordered `(path, data, mode)` tuples. Full recovery equality also includes
identity, ownership and security evidence.

Resource provenance belongs to the shared document, so the first creator's
retirement does not remove another owner's required container or separator.
For skill containers, `created_directories` retains directory `Node` evidence for
the resource root and namespace parents created outside owned subtrees. Other
resource kinds require an empty sequence. This evidence is shared across owners:
the last removal prunes only recorded empty unchanged directories. Foreign contents
or changed metadata prevent pruning and relinquish that directory's evidence.

## Index validation

Each membership entry pairs a `ResourceRef` with its claim ID sequence.
`residual` contains resource references; traversal uses the union of current,
pending, previous and residual membership. Duplicate IDs and contradictory
resource kinds at the same destination are invalid.

The context digest binds the sorted string context pairs through the state
encoding. Readers require the requested bundle and context to match. The index
locates claims; it never grants ownership or overrides a resource receipt. See
[index lifecycle](configuration-state.md).

### Loadout index

`LoadoutIndex` uses integer schema version `1`. Its `index` is the complete
schema-2 `Index` record. Validate the nested index exactly as a standalone
index, including the bundle and context in the store key. Its
`activation_id` is a string of 32 lowercase hexadecimal characters. The
`phase` uses `{"enum":"LoadoutActivationPhase","value":"pending"}` syntax.
Only `pending` can contain a nested pending, previous or residual membership.
During source admission, the nested `previous` can include receipt-backed claims
from several interrupted generations. Its descriptor anchors the record and each
carried claim retains its own receipt attribution. See the
[admission rules](configuration-state.md#loadout-membership-and-scope-protection)
for the descriptor, canonical ordering and receipt requirements.

`retained` is a sequence of `[ResourceRef, claim IDs]` pairs. Each claim ID
sequence is nonempty, sorted in ascending ASCII order, and consists of
64-character lowercase hexadecimal IDs. Destinations are unique and strictly
ordered by the UTF-8 bytes of their canonical slash form. Claim IDs are unique
across the sequence. Reject resource kinds that disagree at the same destination
anywhere in the nested index and retained references. The same resource and
claim can appear in both the nested index and `retained`. A `confirmed` record
has empty `retained`. The nested index can be empty after source removal.

Readers require exactly the five wrapper fields. They validate the whole
envelope and require canonical UTF-8 JSON bytes including the trailing LF.
Retention relies on the authority-bound receipt at each referenced resource.
A retained claim must match its explicit ID, bundle and installation scope,
and must be an immutable runtime asset in the recorded location. Missing
receipts and ownership mismatches are invalid state. A valid receipt without
the referenced claim can record a completed retirement under
`cleanup-pending`, as specified in the [activation lifecycle](loadout.md#confirmation).

The wrapper is written at the ordinary index key. All index compare-and-set
operations carry the full encoded record. A standalone schema-2 `Index` is
still a valid record with the same bytes, including at a legacy Loadout key.
Only surviving explicit membership can establish exact scope protection at
migration. Residual entries carry destination references.
An older reader encounters an unknown tag at the same key after migration
and fails before resource mutation.

State hashes detect inconsistent data, not a malicious writer able to rewrite
state and hashes together. Full synthetic records and executable recovery cases
live in `fixtures/configurations.json`, those of skill containers in
`fixtures/containers.json`. Exact wrapper and legacy byte vectors
live in `fixtures/loadout-activation.json`.

## Security evidence framing

POSIX ancestor security uses compact UTF-8 JSON with sorted object keys and no
whitespace: `acl` is lowercase hex of native ACL text bytes, `flags` is an integer,
`schema_version` is integer `1`, and `xattrs` is an array of raw attribute-name/value
hex pairs sorted by raw name bytes. An absent ACL is empty hex. This portable
framing retains opaque native payloads without Python-specific representations.

Windows security bytes are the native owner/group/DACL descriptor returned by
`GetFileSecurityW`. Resource-level macOS provenance evidence is the ASCII bytes
`com.apple.provenance`, one NUL, then its opaque native value. Unsupported resource
metadata refuses mutation; see the implementation's [support boundary](../python/docs/support.md).
