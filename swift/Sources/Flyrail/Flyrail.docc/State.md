# Durable state

Schema-2 state records preserve complete resource ownership, revision and recovery
evidence. ``ResourceRef`` locates a physical authority; ``Receipt`` grants claims
at that boundary. ``Index`` records logical installation membership and does not
grant ownership. ``Preparation`` names the transaction directory a resource's
transaction will use, and is recorded before that directory exists. ``Journal``
binds a transaction's complete before, staged, published and backup revisions.
`SubtreeJournal` binds the same revisions for each selected subtree of a skill
container, with the directories the transaction creates and prunes.

Loadout stores its source ``Index`` inside a canonical `LoadoutIndex` envelope at
the same key. The envelope carries the activation ID, phase and exact retained
claim references. The complete envelope is the compare-and-set preimage during
source publication and confirmation. Legacy indexes stay readable and migrate on
an explicit Loadout apply. Source inspection describes the active generation.
Activation inspection also checks retained claims and recovery state before
returning a token.

During Loadout source publication, `current` describes the last completed
generation and `pending` describes the desired generation. The `previous`
descriptor comes from the old current, previous, or pending generation in
that order. Its membership can also include claims that have committed during
interrupted publications, backed by their exact authority-bound receipts.
A pending-only claim counts once its receipt matches the pending version,
bundle digest, and render digest.
Residual references locate resources for inspection and recovery. Scope
protection uses exact claim IDs from the recorded generations and retained
membership. Successful source publication clears the interrupted membership.
Source retirement uses that same exact receipt match. A legacy residual
reference with missing claim IDs still locates the resource and preserves
claims whose ownership cannot be established from the recorded membership.

Every record is a value in the host's ``StateStore`` under a fixed key scheme (see
<doc:Stores>); nothing is stored beside a managed resource. Lifecycle operations
accept a stored record only in its exact canonical encoding and with the record
tag its key implies; anything else is reported as `invalid_state`.

Values are immutable and `Sendable`. ``Count`` retains nonnegative decimal
metadata tokens, including values beyond `UInt64`. Semantic integers remain
signed 64-bit values. Text and path identities preserve exact UTF-8 bytes rather
than Unicode-equivalent spelling.

The package-internal codec implements the closed tags in
`spec/receipt-format.md`. Encoders sort object keys, use compact UTF-8 JSON and
append one LF. Decoders accept object-key order and JSON whitespace independently
of value identity for legacy records. The `LoadoutIndex` decoder requires the
exact canonical bytes, including the final LF. Decoders reject duplicate or
undeclared fields, missing fields, invalid types, noncanonical semantic/byte/path
values and trailing input.
JSON input is bounded to 16 MiB, strings to 8 MiB, nesting to 512 levels, tokens
to one million and decimal integers to 4300 digits.

`FlyrailInterop encode` and `decode` canonicalize one state value on standard
input. Optional `--type RecordTag` checks its type. `records` accepts an array of
`{"path":"/absolute/path","bytes":"base64"}` entries and reports their raw and
canonical base64 bytes and record tags; `records --state DIRECTORY` instead lists
every record in that ``DirectoryStore`` with its key, tag and raw and canonical
bytes. These commands do not access managed resources. The lifecycle commands
take `--state DIRECTORY`, a ``DirectoryStore`` location; each driver in a
cross-language check gets its own store. `hold` keeps a store lock held for that
driver's contention checks. Native authority admission, publication and recovery
are separate layers.
