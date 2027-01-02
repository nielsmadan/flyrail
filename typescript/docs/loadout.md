# Global Loadout

A Loadout installation changes the inputs of a user's Loadout source. The host
offers the destination, the user selects it, and after a successful change the
host runs Loadout sync. The library never runs sync. The format, the
compatibility baseline and the transaction rules are in
[spec/loadout.md](../../spec/loadout.md).

```ts
import {
  DirectoryStore,
  applyLoadout,
  applyLoadoutConfirmation,
  discoverLoadout,
  inspectLoadoutActivation,
  previewLoadout,
  previewLoadoutConfirmation,
} from 'flyrail';

const found = await discoverLoadout({ home, environment: { XDG_CONFIG_HOME: configRoot } });
if (found.status === 'available') {
  const destination = found.setup.select('local', ['claude']);
  const store = await DirectoryStore.open(stateDirectory);
  const proposal = await previewLoadout(bundle, destination, store, { platform: 'macos' });
  if (proposal.applicable) {
    const result = await applyLoadout(proposal, { signal });
    if (result.syncRequired) {
      const activation = await inspectLoadoutActivation(bundle.id, result.location, store);
      if (activation.token !== null && (await syncAndVerifyConsumers())) {
        const confirmation = await previewLoadoutConfirmation(
          activation.token,
          result.location,
          store,
        );
        if (confirmation.applicable) {
          const cleaned = await applyLoadoutConfirmation(confirmation, { signal });
          showConfirmation(cleaned.lifecycle, cleaned.activation);
        }
      }
    }
  }
}
```

## Discovery and selection

`home` and `configHome` are absolute. A supplied `configHome` selects the
registration and `environment` is then ignored; otherwise a nonempty
`XDG_CONFIG_HOME` in `environment` does, and failing that it is
`.config/loadout/config.toml` under `home`. `status` is `absent` (no registration), `available` (a `LoadoutSetup`)
or `invalid` (a `LoadoutDiagnostic`).

`setup.eligibleSources(bundle, harnesses)` lists the declared sources that can
carry the bundle for the requested harnesses. `setup.select(name, harnesses,
{ acceptSharedScope })` returns a `LoadoutDestination` holding the chosen source.
A narrower selection than the source or selector can represent needs
`acceptSharedScope: true`; otherwise the preview carries the `shared-scope`
diagnostic.

## Preview, apply, inspect, recover and remove

- `previewLoadout(bundle, destination, store, options)` plans the source edits.
  `impact` lists the paths and harnesses affected, `scopeNotice` the shared-scope
  warning, `diagnostic` why a preview is not applicable.
- `previewLoadoutRemoval(bundleId, location, store)` plans a source-free removal
  from the recorded installation; apply it with `applyLoadout`.
- `inspectLoadoutRemoval(bundleId, location, store, { home, signal? })` checks
  whether retiring any owned `[skills.<name>]` policy would leave a surviving
  skill copy in another or moved participating source across `location.root` and
  its inheriting profiles (including `.local` overrides and disconnected global
  registries). It returns a frozen `LoadoutRemovalInspection` with
  `retainedPolicies` (`LoadoutRetainedSkillPolicy` entries) and an optional
  `diagnostic`.
- `previewLoadoutGuardedRemoval(bundleId, location, store, { home, replaceModified?, signal? })`
  returns an inapplicable `LoadoutPreview` with diagnostic code
  `skill-policy-retained` (`conflict`) when a surviving copy still depends on a
  retiring policy, or with the manifest/profile diagnostic on failure. When
  removal is allowed, it attaches read preconditions so `applyLoadout` detects
  concurrent profile, source, or skill changes.
- `applyLoadout(preview, { lockTimeoutMs, signal })` revalidates the recorded
  reads and publishes. Cancellation follows the
  [lifecycle checkpoints](lifecycle.md#abortsignal): an abort seen up to the
  post-lock check rejects with `signal.reason`; a later one resolves with the
  real result.
- `inspectLoadout(bundleId, location, store)` observes the installation.
- `recoverLoadout(bundleId, location, store, options)` completes or rolls back an
  interrupted transaction.

A `LoadoutSetup` or `LoadoutDestination` captures the source as it was read at
discovery. Once the source changes, including through this library's own
`applyLoadout` or removal, a preview from that setup or destination is not
applicable: its `diagnostic` has code `concurrent-change`. Run
`discoverLoadout` again and select a fresh destination before the next preview.

Keep the `LoadoutLocation` (`root`, `profile`, `sourceName`, `sourcePath`)
alongside the state store: it identifies the installation for later reads and
removal. `location.installation(store)` gives the `InstallationTarget`.

Updates preserve unmatched claims on dropped resources, and source-free
removal preserves them across all affected resources. A same-bundle claim on
a desired resource must match this installation's recorded ownership.

## Sync responsibility

Every successful change, removal included, needs Loadout sync before the
generated destinations reflect it. Source updates and removals retain superseded
runtime assets while generated hooks and MCP servers may still reference them.
The source result's `lifecycle.notices` includes `loadout-sync-required`.

Capture the settled activation token before starting the host work that
authorizes cleanup. In the example, `syncAndVerifyConsumers` fences in-flight
sync writers, captured old renders, and future launches that could use
superseded assets. It updates every affected generated configuration across
profiles and projects and drains all running consumers of the old assets.
It returns true once all configurations and consumers are clear. Keep the
assets when coverage is uncertain. Use the captured token to preview and apply
confirmation once the host work succeeds.
`LoadoutConfirmationResult` carries `location`, `lifecycle` and the matching
`activation` observation. The token is a readonly object with `bundleId`,
`contextDigest` and `activationId`, suitable for serialization.
Confirmation accepts those three own string fields on a restored token and
allows additional host metadata. Returned tokens contain the three identity
fields.

If a source change stales the token, observe again and repeat the host work
for the new token. Applying a fresh confirmation preview for the same completed
token returns `unchanged`. If cleanup is interrupted, `recoverLoadout` settles existing
transactions and reconciles completed retirements. Preview confirmation again
with the same token to authorize any remaining retirements.

## Coverage

| Rust                                                                                               | TypeScript                                                                       |
| -------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------- |
| `discover_loadout`                                                                                 | `discoverLoadout`                                                                |
| `LoadoutDiscovery::{Absent, Available, Invalid}`                                                   | `LoadoutDiscovery` tagged by `status`                                            |
| `LoadoutDiagnostic` `code`, `message`, `path`                                                      | `LoadoutDiagnostic` `code`, `message`, `path`                                    |
| `LoadoutSetup` `registry`, `root`, `profile`, `profile_chain`, `sources`, `harnesses`, `selectors` | `LoadoutSetup` properties of the same names in camel case                        |
| `LoadoutSetup::eligible_sources`, `select`                                                         | `eligibleSources`, `select`                                                      |
| `LoadoutSource`, `LoadoutHarness`, `LoadoutSelector`                                               | readonly interfaces; sets and maps become frozen arrays and records              |
| `LoadoutDestination::location`, `source`, `harnesses`                                              | `LoadoutDestination` properties                                                  |
| `LoadoutLocation::new`, accessors, `installation`                                                  | `new LoadoutLocation(...)`, properties, `installation(store)`                    |
| `LoadoutOptions`                                                                                   | `LoadoutOptions` (`platform`, `hookRuntime`, `executionRoot`, `replaceModified`) |
| `preview_loadout`, `preview_loadout_removal`                                                       | `previewLoadout`, `previewLoadoutRemoval`                                        |
| `inspect_loadout_removal`, `preview_loadout_guarded_removal`                                       | `inspectLoadoutRemoval`, `previewLoadoutGuardedRemoval`                          |
| `LoadoutRemovalInspection`, `LoadoutRetainedSkillPolicy`                                           | readonly interfaces with camel-case properties                                   |
| `LoadoutPreview` accessors, `applicable`, `scope_notice`                                           | `LoadoutPreview` properties                                                      |
| `LoadoutImpact`                                                                                    | `LoadoutImpact`                                                                  |
| `apply_loadout`, `LoadoutResult`                                                                   | `applyLoadout`, `LoadoutResult` (`syncRequired`)                                 |
| `inspect_loadout`, `recover_loadout`                                                               | `inspectLoadout`, `recoverLoadout`                                               |
| `inspect_loadout_activation`                                                                       | `inspectLoadoutActivation`                                                       |
| `preview_loadout_confirmation`, `apply_loadout_confirmation`                                       | `previewLoadoutConfirmation`, `applyLoadoutConfirmation`                         |
