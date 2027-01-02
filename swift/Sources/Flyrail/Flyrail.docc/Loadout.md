# Installing into global Loadout

Offer an existing global Loadout setup as a destination the user can select.
Flyrail is checked against Loadout 0.15.0. Installed skills need Loadout 0.13.0 or
later; `spec/loadout.md` in the repository covers older setups. The app or user runs `loadout sync`
after source installation or removal to update generated harness configuration.

## Discover, choose, and install

Call ``discoverLoadout(home:configHome:environment:)`` with an absolute home,
an optional `configHome`, and the host's environment snapshot. Discovery reads
`loadout/config.toml` under `configHome`, nonempty `XDG_CONFIG_HOME`, or
`<home>/.config`, in that order.
`.absent` means the registration is missing. `.invalid` provides a diagnostic
with a code, message, and path. `.available` exposes the active profile chain,
declared sources, harness slices, and effective selectors.

Use discovery when building the destination offer. This example checks again
after the user opts in. The host provides callbacks to show an invalid setup,
choose a declared source, review the preview, and save the locator alongside
its state store and bundle ID.

```swift
import Flyrail

func installIntoLoadout(
    bundle: FlyrailBundle,
    home: ResourcePath,
    environment: [String: String],
    harnesses: [Agent],
    store: any StateStore,
    options: LoadoutOptions,
    reportInvalid: (LoadoutDiagnostic) -> Void,
    chooseSource: ([LoadoutSource]) -> String?,
    review: (LoadoutPreview) -> Bool,
    saveLocation: (LoadoutLocation) throws -> Void
) throws -> LoadoutResult? {
    switch try discoverLoadout(home: home, environment: environment) {
    case .absent:
        return nil
    case let .invalid(_, diagnostic):
        reportInvalid(diagnostic)
        return nil
    case let .available(setup):
        let choices = setup.eligibleSources(bundle: bundle, harnesses: harnesses)
        guard !choices.isEmpty, let name = chooseSource(choices) else { return nil }
        let destination = try setup.select(source: name, harnesses: harnesses)
        let plan = try previewLoadout(bundle: bundle, destination: destination, store: store, options: options)
        guard review(plan), plan.applicable else { return nil }
        try saveLocation(plan.location)
        return applyLoadout(plan)
    }
}
```

Eligibility filters by the requested slices and source `use`. Preview checks
the content, edits, and scope. Use `summarize(plan.lifecycle)` for planned
resource paths and actions. Show any diagnostic or resource errors, `impact`,
and `scopeNotice` before applying.
Other profiles and projects that use a shared source may receive its content.
If preview reports `shared-scope`, show the impact and obtain explicit approval
before selecting again with `acceptSharedScope: true` and reviewing a fresh preview.
Use `LoadoutOptions(platform: .macOS)` for a skills-only bundle. Supply a
``HookRuntime`` for hook bundles, including an explicit Node 24+ executable for
Claude, Codex, and Cursor hooks.

## Supported source mappings

| Bundle content | Loadout source mapping |
| --- | --- |
| Skills | `skills/<name>/` with authored files and a manifest policy for harness coverage and `render = false`. |
| Instructions | Bundle-qualified Markdown fragments in `instructions/` and individual `source/fragment` entries in configured selector arrays. |
| MCP | Named `mcp.toml` tables. Stdio accepts command, arguments, and literal environment values. HTTP accepts a URL and an optional bearer environment variable name. |
| Hooks | JSON fragments and selectors for Claude, Codex, and Cursor. OpenCode plugins and Pi extensions under `module-config/` use Flyrail's bridges. |
| Native files | Single `.js`, `.mjs`, or `.ts` files directly under the OpenCode user CLI plugin directory or Pi user CLI extension directory, mapped through `module-config/`. |

Preview refuses disabled slices, conflicting source content, unsupported native
paths, MCP `cwd` and stdio environment references, Copilot, and Droid hooks.
Hook events and outcomes must also fit the chosen harness. Separate hook selector
arrays are required where the harnesses use different hook protocols.

## Apply, inspect, and remove

Apply rechecks the registration, profile, and relevant source inputs. Rediscover
and preview again if they changed. Read ``LoadoutResult/lifecycle`` for status,
errors, and recovery details. Use ``LoadoutResult/syncRequired`` to surface the
activation step. Report an applied install as a source change awaiting sync.
Handle partial results using the per-resource outcomes and the existing
<doc:Transactions> guarantees.

Persist the ``LoadoutLocation`` fields `root`, `profile`, `sourceName`, and
`sourcePath` with the bundle ID and the identity of the same <doc:Stores> store.
Reconstruct the locator with `LoadoutLocation(root:profile:sourceName:sourcePath:)`.
Use it with `inspectLoadout`, `recoverLoadout`, or `previewLoadoutRemoval` followed
by `applyLoadout`. These calls address the original installation even if the
registration changes or the bundle directory disappears. Successful removal
also requires sync for the generated destinations to reflect the source changes.

To avoid retiring an owned `[skills.<name>]` policy that a moved or second
participating source (or `.local` override) across `location.root` and its
inheriting profiles still needs, call `inspectLoadoutRemoval(bundleID:location:store:home:)`
or `previewLoadoutGuardedRemoval(bundleID:location:store:home:replaceModified:)`.
Both inspect `location.root` directly using the explicit `home` (no
`config.toml` required). `inspectLoadoutRemoval` returns a
``LoadoutRemovalInspection`` with canonically sorted
``LoadoutRetainedSkillPolicy`` entries and an optional diagnostic.
`previewLoadoutGuardedRemoval` returns an inapplicable ``LoadoutPreview`` with
diagnostic code `skill-policy-retained` (error code `conflict`) when any
surviving copy remains, or attaches read preconditions (including the root
`*.toml` listing) so `applyLoadout` detects concurrent changes when removal is
allowed.

Source changes retire only claims that match recorded Loadout membership and
authority-bound receipts. A dropped destination keeps unmatched claims and
their content. A desired destination with an unmatched same-bundle claim
reports a source-ownership conflict, including during migration from legacy
records with incomplete claim membership. A surviving claim can also block
removal of an asset it still requires.

## Confirm activation

Installed hook and MCP runtime revisions remain available while generated
configurations or running consumers may still need them. After applying a
source change, call `inspectLoadoutActivation` and keep its
``LoadoutActivationToken`` before starting sync. For source-free removal, use the
saved location to capture the token by observing the settled removal.
Prevent in-flight synchronization writers and previously captured renders from
publishing older configurations, and fence new launches during the transition.
Update every affected generated configuration and drain consumers of superseded
revisions before confirming.

```swift
let activation = try inspectLoadoutActivation(bundleID: bundleID, location: location, store: store)
if let token = activation.token {
    // The host completes sync and drains consumers before using this token.
    let preview = try previewLoadoutConfirmation(token: token, location: location, store: store)
    let confirmation = applyLoadoutConfirmation(preview)
    print(confirmation.activation.phase)
}
```

If any affected consumer might still use the old files, keep them. Confirmation
has no expiry.
A new source publication makes an earlier token stale. Repeat observation and
the host transition before confirming a new token.

If confirmation is interrupted, inspect activation and use `recoverLoadout` to
settle existing transactions. Preview the same token again while it remains
current. Applying a fresh confirmation preview for the same completed token
returns `.unchanged`.
