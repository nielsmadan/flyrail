//go:build darwin || linux

package flyrail

import (
	"maps"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/nielsmadan/flyrail/go/flyrail/store"
	"github.com/nielsmadan/flyrail/go/internal/seams"
)

func activationMCPBundle(f *activationFixture, baseVersion, version, name string) *Bundle {
	base := f.bundle(baseVersion)
	old := base.Artifacts()[0].(MCPArtifact)
	server := must(NewMCPArtifact(old.ID(), name, old.Transport()))
	return must(NewBundle(must(NewBundleIdentity(base.ID(), version)), []Artifact{server}, base.Assets(), base.Dependencies()))
}

func activationMCPRendering(t *testing.T, path, artifactID, name string) *RenderedBundle {
	t.Helper()
	server := modelObject(field("transport", modelText("stdio")), field("command", modelText("direct-command")))
	content := must(loadoutStructured([]string{name}, server, false))
	return renderedOf(t, must(NewRenderedArtifact(RenderedArtifactParams{
		ID: artifactID, Family: FamilyMCP, Destination: path, Content: content,
	})))
}

func interruptedLoadoutSource(t *testing.T, preview *LoadoutPreview, hooks *seams.Hooks, status OperationStatus) {
	t.Helper()
	if !preview.Applicable() {
		t.Fatalf("source preview: %v (%v)", preview.Lifecycle().Failure(), preview.Diagnostic())
	}
	result := ApplyLoadout(seams.With(t.Context(), hooks), preview, LockOptions{}).Lifecycle
	wantStatus(t, "interrupted source admission", result, status)
	wantCode(t, "interrupted source admission", result.Err, CodeIOError)
}

func activationSourceIndex(t *testing.T, f *activationFixture) index {
	t.Helper()
	target := must(f.location.Installation(f.state))
	recorded, failed := installationIndex(t.Context(), "activation", target)
	if failed != nil || recorded == nil || recorded.activation == nil {
		t.Fatalf("read wrapped index: %+v, %v", recorded, failed)
	}
	return *recorded
}

func loadoutStoreRecords(t *testing.T, st store.Store) map[string][]byte {
	t.Helper()
	records := make(map[string][]byte)
	for _, key := range must(st.Keys(t.Context(), "")) {
		value, present, err := st.Read(t.Context(), key)
		if err != nil || !present {
			t.Fatalf("read %s: %v, %v", key, present, err)
		}
		records[key] = value
	}
	return records
}

func TestLoadoutInterruptedAdmissionsProtectCommittedSelections(t *testing.T) {
	f := newActivationFixture(t)
	ctx := t.Context()
	a := activationMCPBundle(f, "A", "A", "server-a")
	b := activationMCPBundle(f, "B", "B", "server-b")
	c := activationMCPBundle(f, "C", "C", "server-c")
	d := activationMCPBundle(f, "C", "D", "server-d")
	wantStatus(t, "initial source", ApplyLoadout(ctx, f.previewBundle(t, a, AgentClaude, false), LockOptions{}).Lifecycle, StatusApplied)
	interruptedLoadoutSource(t, f.previewBundle(t, b, AgentClaude, false), faultAt(seams.IndexCompletion), StatusPartial)
	ref := ResourceRef{Destination: filepath.Join(f.location.SourcePath(), "mcp.toml"), Kind: ResourceDocument}
	before := readText(t, ref.Destination)
	if !strings.Contains(before, "[server-b]") {
		t.Fatalf("published B selection: %q", before)
	}
	interrupted := activationSourceIndex(t, f)
	if interrupted.current == nil || interrupted.pending == nil {
		t.Fatalf("interrupted B generations: %+v", interrupted)
	}
	idsB := resourceClaimIDs(interrupted.pending.membership, ref)
	if len(idsB) != 1 {
		t.Fatalf("pending B claim IDs: %q", idsB)
	}
	direct := must(NewInstallationTarget(f.state, map[string]string{"fixture": "direct"}, nil))
	for _, desired := range []*Bundle{c, d} {
		preview := f.previewBundle(t, desired, AgentClaude, false)
		interruptedLoadoutSource(t, preview, faultAt(seams.ResourcePrecondition), StatusFailed)
		recorded := activationSourceIndex(t, f)
		if !sameOptionalGeneration(recorded.current, interrupted.current) ||
			!sameOptionalGeneration(recorded.pending, preview.lifecycle.generation) || recorded.previous == nil ||
			recorded.previous.version != "A" || !slices.Contains(resourceClaimIDs(recorded.previous.membership, ref), idsB[0]) ||
			!slices.IsSorted(resourceClaimIDs(recorded.previous.membership, ref)) {
			t.Fatalf("nested generations after %s admission: %+v", desired.Version(), recorded)
		}
		wantFailure(t, f.observe(t).Err, CodeRecoveryNeeded, recoverActivation, "")
		for _, selection := range []string{"server-b", "direct"} {
			rendering := activationMCPRendering(t, ref.Destination, "direct", selection)
			blocked := must(Preview(ctx, desired, rendering, direct, PreviewOptions{}))
			wantFailure(t, blocked.Err(), CodeConflict, loadoutScopeOwned, ref.Destination)
			result := must(Sync(ctx, desired, rendering, direct, SyncOptions{}))
			wantStatus(t, "direct sync", result, StatusFailed)
			wantFailure(t, result.Err, CodeConflict, loadoutScopeOwned, ref.Destination)
		}
		if after := readText(t, ref.Destination); after != before {
			t.Fatalf("source after %s admission and direct syncs: %q", desired.Version(), after)
		}
	}
	recorded := activationSourceIndex(t, f)
	wantStatus(t, "source recovery", must(RecoverLoadout(ctx, "activation", f.location, f.state, LockOptions{})).Lifecycle, StatusUnchanged)
	if recovered := activationSourceIndex(t, f); !sameRecord(recorded, recovered) {
		t.Fatalf("recovery changed the admitted index: %+v", recovered)
	}
	removal := must(PreviewLoadoutRemoval(ctx, "activation", f.location, f.state, false))
	wantStatus(t, "remove interrupted source", ApplyLoadout(ctx, removal, LockOptions{}).Lifecycle, StatusApplied)
	if final := activationSourceIndex(t, f); final.incomplete() || final.current != nil {
		t.Fatalf("settled removal index: %+v", final)
	}
	if after := readText(t, ref.Destination); after != f.spec.Files["home/setup/mcp.toml"] {
		t.Fatalf("source after local removal: %q", after)
	}
	f.assertAsset(t, "A")
	f.assertAsset(t, "B")
	confirmation := ApplyLoadoutConfirmation(ctx, f.confirmation(t), LockOptions{})
	wantStatus(t, "confirm retired source", confirmation.Lifecycle, StatusApplied)
	if confirmation.Activation.Phase != LoadoutActivationConfirmed || exists(t, f.assetPath("A")) || exists(t, f.assetPath("B")) {
		t.Fatalf("retired source activation: %+v", confirmation.Activation)
	}
	f.assertAsset(t, "foreign")
}

func TestLoadoutFirstPartialInstallCarriesPublishedClaimsOnly(t *testing.T) {
	f := newActivationFixture(t)
	ctx := t.Context()
	interruptedLoadoutSource(t, f.preview(t, "B", AgentClaude, false), faultAfter(seams.ResourcePrecondition, 1), StatusPartial)
	common := ResourceRef{Destination: f.assetPath("common"), Kind: ResourceTree}
	missing := ResourceRef{Destination: f.assetPath("B"), Kind: ResourceTree}
	initial := activationSourceIndex(t, f)
	if initial.pending == nil {
		t.Fatalf("no pending membership after partial first install: %+v", initial)
	}
	ids := resourceClaimIDs(initial.pending.membership, common)
	if initial.current != nil || initial.previous != nil || len(ids) != 1 || len(resourceClaimIDs(initial.pending.membership, missing)) != 1 {
		t.Fatalf("first partial install index: %+v", initial)
	}
	if _, present, err := f.state.Read(ctx, receiptKey(missing)); err != nil || present {
		t.Fatalf("receipt for prospective B runtime: %v, %v", present, err)
	}
	f.assertAsset(t, "common")
	c := f.preview(t, "C", AgentClaude, false)
	interruptedLoadoutSource(t, c, faultAt(seams.ResourcePrecondition), StatusFailed)
	carried := activationSourceIndex(t, f)
	if carried.current != nil || carried.previous == nil || carried.previous.version != "B" ||
		!slices.Equal(resourceClaimIDs(carried.previous.membership, common), ids) ||
		len(carried.previous.membership) != 1 || !containsRef(carried.residual, missing) ||
		!sameOptionalGeneration(carried.pending, c.lifecycle.generation) {
		t.Fatalf("first install carry-forward: %+v", carried)
	}
	wantStatus(t, "recover partial first install", must(RecoverLoadout(ctx, "activation", f.location, f.state, LockOptions{})).Lifecycle, StatusUnchanged)
	f.apply(t, "C")
	if settled := activationSourceIndex(t, f); settled.incomplete() || settled.current == nil || settled.current.version != "C" {
		t.Fatalf("retried source index: %+v", settled)
	}
	f.assertAsset(t, "C")
}

func TestLoadoutScopePreservesDirectMCPRemoval(t *testing.T) {
	for _, scenario := range []struct {
		name, selector                             string
		residualOnly, droppedUpdate, scopeShapedID bool
	}{
		{name: "disjoint from pending", selector: "direct"},
		{name: "residual only", selector: "direct", residualOnly: true},
		{name: "pending ID with different attribution", selector: "activation-review", scopeShapedID: true},
		{name: "update drops the resource", selector: "direct", droppedUpdate: true},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			f := newActivationFixture(t)
			if scenario.residualOnly || scenario.droppedUpdate {
				name := "home/setup/loadout.toml"
				loadoutFixtureFile(t, f.root, name, f.spec.Files[name]+"instructions = []\n")
			}
			ctx := t.Context()
			bundle := f.bundle("B")
			target := must(f.location.Installation(f.state))
			direct := must(NewInstallationTarget(f.state, map[string]string{"fixture": "direct"}, nil))
			ref := ResourceRef{Destination: filepath.Join(f.location.SourcePath(), "mcp.toml"), Kind: ResourceDocument}
			artifactID := "direct"
			if scenario.scopeShapedID {
				artifactID = loadoutScopePrefix(target) + artifactID
			}
			rendering := activationMCPRendering(t, ref.Destination, artifactID, scenario.selector)
			if scenario.residualOnly {
				spare := activationMCPRendering(t, ref.Destination, "spare", "spare")
				rendering = renderedOf(t, slices.Concat(rendering.Artifacts(), spare.Artifacts())...)
			}
			interruptedLoadoutSource(t, f.preview(t, "A", AgentClaude, false), faultAt(seams.ResourcePrecondition), StatusFailed)
			wantStatus(t, "direct install", must(Sync(ctx, bundle, rendering, direct, SyncOptions{})), StatusApplied)
			if scenario.residualOnly {
				original, failed := storedReceipt(ctx, f.state, ref)
				if failed != nil || original == nil || len(original.claims) != 2 {
					t.Fatalf("direct receipt: %+v, %v", original, failed)
				}
				reordered := *original
				reordered.claims = slices.Clone(original.claims)
				slices.Reverse(reordered.claims)
				if failed := writeRecord(ctx, f.state, receiptKey(ref), reordered, original); failed != nil {
					t.Fatal(failed)
				}
			}
			before := readText(t, ref.Destination)
			records := loadoutStoreRecords(t, f.state)
			blocked := f.preview(t, "A", AgentClaude, false)
			if issue := blocked.Diagnostic(); issue == nil || issue.Code != "source-ownership" {
				t.Fatalf("blocked source diagnostic: %v", issue)
			}
			blockedResult := ApplyLoadout(ctx, blocked, LockOptions{}).Lifecycle
			wantStatus(t, "reject desired direct resource", blockedResult, StatusFailed)
			wantFailure(t, blockedResult.Err, CodeConflict, loadoutScopeOwned, ref.Destination)
			if readText(t, ref.Destination) != before || !maps.EqualFunc(records, loadoutStoreRecords(t, f.state), slices.Equal) {
				t.Fatal("rejected source apply changed the direct payload or store")
			}
			if scenario.residualOnly || scenario.droppedUpdate {
				instructions := instructionsBundle(t, "activation", "C", "guide")
				elsewhere := f.previewBundle(t, instructions, AgentClaude, false)
				if scenario.residualOnly {
					interruptedLoadoutSource(t, elsewhere, faultAt(seams.ResourcePrecondition), StatusFailed)
				} else {
					wantStatus(t, "update drops direct MCP", ApplyLoadout(ctx, elsewhere, LockOptions{}).Lifecycle, StatusApplied)
					if source := must(InspectLoadout(ctx, bundle.ID(), f.location, f.state)); !source.Current || source.Version != "C" {
						t.Fatalf("source after dropped resource update: %+v", source)
					}
				}
			}
			if !scenario.droppedUpdate {
				recorded := activationSourceIndex(t, f)
				if recorded.current != nil || recorded.previous != nil || recorded.pending == nil || !containsRef(recorded.residual, ref) ||
					(len(resourceClaimIDs(recorded.pending.membership, ref)) == 0) != scenario.residualOnly {
					t.Fatalf("interrupted direct coexistence index: %+v", recorded)
				}
				removal := must(PreviewLoadoutRemoval(ctx, bundle.ID(), f.location, f.state, false))
				wantStatus(t, "remove Loadout source", ApplyLoadout(ctx, removal, LockOptions{}).Lifecycle, StatusApplied)
				if settled := activationSourceIndex(t, f); settled.incomplete() || settled.current != nil {
					t.Fatalf("source index after removal: %+v", settled)
				}
			}
			after := loadoutStoreRecords(t, f.state)
			for _, key := range []string{installationKey(bundle.ID(), direct), receiptKey(ref)} {
				if !slices.Equal(after[key], records[key]) {
					t.Fatalf("direct state at %s changed", key)
				}
			}
			if directState := must(InspectInstallation(ctx, bundle.ID(), direct)); !directState.Current || readText(t, ref.Destination) != before {
				t.Fatalf("direct installation after source mutation: %+v", directState)
			}
			removal := must(PreviewRemoval(ctx, bundle.ID(), direct, false))
			if !removal.Applicable() {
				t.Fatalf("direct removal preview: %v", removal.Failure())
			}
			wantStatus(t, "direct removal", ApplyPreview(ctx, removal, LockOptions{}), StatusApplied)
			if after := readText(t, ref.Destination); after != f.spec.Files["home/setup/mcp.toml"] {
				t.Fatalf("source after direct removal: %q", after)
			}
		})
	}
}

func TestLoadoutScopePreservesSiblingProfileClaim(t *testing.T) {
	f := newActivationFixture(t)
	ctx := t.Context()
	first := f.previewBundle(t, activationMCPBundle(f, "A", "A", "pending"), AgentClaude, false)
	interruptedLoadoutSource(t, first, faultAt(seams.ResourcePrecondition), StatusFailed)
	loadoutFixtureFile(t, f.root, "home/setup/work.toml", "extends = 'default'\n")
	const registration = "home/.config/loadout/config.toml"
	loadoutFixtureFile(t, f.root, registration, f.spec.Files[registration]+"profile = 'work'\n")
	bundle := activationMCPBundle(f, "B", "B", "sibling")
	sibling := f.previewBundle(t, bundle, AgentClaude, false)
	if sibling.Location().Profile() != "work" || sibling.Location().SourcePath() != first.Location().SourcePath() {
		t.Fatalf("sibling location: %+v", sibling.Location())
	}
	wantStatus(t, "publish sibling source", ApplyLoadout(ctx, sibling, LockOptions{}).Lifecycle, StatusApplied)
	removal := func() *LoadoutPreview {
		t.Helper()
		plan := must(PreviewLoadoutRemoval(ctx, bundle.ID(), first.Location(), f.state, false))
		if !plan.Applicable() {
			t.Fatalf("preserving removal preview: %v", plan.Lifecycle().Failure())
		}
		return plan
	}
	stale := removal()
	activation := must(InspectLoadoutActivation(ctx, bundle.ID(), sibling.Location(), f.state))
	if activation.Phase != LoadoutActivationPending || activation.Token == nil || activation.Err != nil {
		t.Fatalf("sibling activation: %+v", activation)
	}
	confirmation := must(PreviewLoadoutConfirmation(ctx, *activation.Token, sibling.Location(), f.state))
	confirmed := ApplyLoadoutConfirmation(ctx, confirmation, LockOptions{})
	wantStatus(t, "confirm sibling", confirmed.Lifecycle, StatusApplied)
	wantFailure(t, ApplyLoadout(ctx, stale, LockOptions{}).Lifecycle.Err, CodeConcurrentChange,
		"preview Loadout ownership changed", storeLocation(f.state))
	ref := ResourceRef{Destination: filepath.Join(sibling.Location().SourcePath(), "mcp.toml"), Kind: ResourceDocument}
	before := readText(t, ref.Destination)
	if !strings.Contains(before, "[sibling]") {
		t.Fatalf("published sibling MCP: %q", before)
	}
	key := installationKey(bundle.ID(), must(sibling.Location().Installation(f.state)))
	state, receipt := storeValue(t, f.state, key), storeValue(t, f.state, receiptKey(ref))
	wantStatus(t, "remove interrupted profile", ApplyLoadout(ctx, removal(), LockOptions{}).Lifecycle, StatusApplied)
	if settled := activationSourceIndex(t, f); settled.incomplete() || settled.current != nil {
		t.Fatalf("interrupted profile after removal: %+v", settled)
	}
	if readText(t, ref.Destination) != before || !slices.Equal(storeValue(t, f.state, key), state) ||
		!slices.Equal(storeValue(t, f.state, receiptKey(ref)), receipt) {
		t.Fatal("removal changed the sibling payload or store records")
	}
	observed := must(InspectLoadout(ctx, bundle.ID(), sibling.Location(), f.state))
	if !observed.Current || observed.Version != "B" {
		t.Fatalf("sibling installation after removal: %+v", observed)
	}
}

func TestLoadoutRemovalPreservesUnpublishedPendingRuntimeClaim(t *testing.T) {
	f := newActivationFixture(t)
	ctx := t.Context()
	bundle := f.bundle("A")
	first := f.preview(t, "A", AgentClaude, false)
	ref := ResourceRef{Destination: f.assetPath("common"), Kind: ResourceTree}
	selected := first.Lifecycle().Rendered().Artifacts()
	i := slices.IndexFunc(selected, func(artifact RenderedArtifact) bool { return artifact.Destination() == ref.Destination })
	if i < 0 {
		t.Fatal("source preview lacks common runtime")
	}
	rendering := renderedOf(t, selected[i])
	interruptedLoadoutSource(t, first, faultAt(seams.ResourcePrecondition), StatusFailed)
	direct := must(NewInstallationTarget(f.state, map[string]string{"fixture": "direct runtime"}, nil))
	wantStatus(t, "direct runtime install", must(Sync(ctx, bundle, rendering, direct, SyncOptions{})), StatusApplied)
	index := activationSourceIndex(t, f)
	receipt, failed := storedReceipt(ctx, f.state, ref)
	if failed != nil || receipt == nil || len(receipt.claims) != 1 || index.pending == nil {
		t.Fatalf("inspect pending runtime: %+v, %v", receipt, failed)
	}
	own := receipt.claims[0]
	if !slices.Contains(resourceClaimIDs(index.pending.membership, ref), own.claimID) || own.bundleID != bundle.ID() ||
		own.version != index.pending.version || own.bundleDigest != index.pending.bundleDigest || own.renderDigest == index.pending.renderDigest {
		t.Fatalf("direct runtime attribution: %+v", own)
	}
	before := loadoutStoreRecords(t, f.state)
	removal := must(PreviewLoadoutRemoval(ctx, bundle.ID(), f.location, f.state, false))
	wantStatus(t, "remove interrupted Loadout runtime", ApplyLoadout(ctx, removal, LockOptions{}).Lifecycle, StatusApplied)
	confirmed := ApplyLoadoutConfirmation(ctx, f.confirmation(t), LockOptions{})
	wantStatus(t, "confirm source removal", confirmed.Lifecycle, StatusApplied)
	if confirmed.Activation.Phase != LoadoutActivationConfirmed || len(confirmed.Activation.RetainedAssets) != 0 {
		t.Fatalf("activation after preserving direct runtime: %+v", confirmed.Activation)
	}
	after := loadoutStoreRecords(t, f.state)
	for _, key := range []string{receiptKey(ref), installationKey(bundle.ID(), direct)} {
		if !slices.Equal(before[key], after[key]) {
			t.Fatalf("direct runtime state at %s changed", key)
		}
	}
	f.assertAsset(t, "common")
	if state := must(InspectInstallation(ctx, bundle.ID(), direct)); !state.Current {
		t.Fatalf("direct runtime installation: %+v", state)
	}
	wantStatus(t, "direct runtime removal", must(Remove(ctx, bundle.ID(), direct, RemoveOptions{})), StatusApplied)
	if exists(t, ref.Destination) {
		t.Fatalf("direct runtime remained at %q", ref.Destination)
	}
}

func TestLoadoutRemovalProtectsDependencyOfPreservedSelection(t *testing.T) {
	for _, scenario := range []struct {
		name    string
		runtime bool
	}{{name: "shared document"}, {name: "retained runtime", runtime: true}} {
		t.Run(scenario.name, func(t *testing.T) {
			f := newActivationFixture(t)
			ctx := t.Context()
			bundle := f.bundle("A")
			target := must(f.location.Installation(f.state))
			direct := must(NewInstallationTarget(f.state, map[string]string{"fixture": "direct dependency"}, nil))
			path := filepath.Join(f.location.SourcePath(), "mcp.toml")
			ref := ResourceRef{Destination: path, Kind: ResourceDocument}
			var rendered *RenderedBundle
			if scenario.runtime {
				ref = ResourceRef{Destination: f.assetPath("common"), Kind: ResourceTree}
				rendered = f.preview(t, "A", AgentClaude, false).Lifecycle().Rendered()
			} else {
				base := loadoutScopePrefix(target)
				asset := activationMCPRendering(t, path, base+"asset", "asset").Artifacts()[0]
				dependent := activationMCPRendering(t, path, base+"dependent", "dependent").Artifacts()[0]
				edge := must(NewDependency(dependent.ID(), asset.ID(), DependencyRevision))
				rendered = must(NewRenderedBundle([]RenderedArtifact{asset, dependent}, []Dependency{edge}, nil, nil))
			}
			wantStatus(t, "install related claims", must(Sync(ctx, bundle, rendered, direct, SyncOptions{})), StatusApplied)
			directIndex, failed := installationIndex(ctx, bundle.ID(), direct)
			if failed != nil || directIndex == nil {
				t.Fatalf("direct index: %+v, %v", directIndex, failed)
			}
			receipt, failed := storedReceipt(ctx, f.state, ref)
			if failed != nil || receipt == nil {
				t.Fatalf("required resource receipt: %+v, %v", receipt, failed)
			}
			index := slices.IndexFunc(receipt.claims, func(claim ownedClaim) bool { return len(claim.requirements) == 0 })
			if index < 0 {
				t.Fatal("receipt is missing the required claim")
			}
			active := must(newGeneration(bundle.Version(), bundle.ContentDigest(), rendered.ContentDigest(),
				[]membership{{resource: ref, claimIDs: []string{receipt.claims[index].claimID}}}))
			prior := must(completedIndex(bundle.ID(), target.ContextDigest(), &active))
			if scenario.runtime {
				prior = must(newIndex(bundle.ID(), target.ContextDigest(), &active, nil, nil, directIndex.resources(), stateSchemaVersion))
			} else {
				prior = must(prior.withActivation(newTransactionID(), LoadoutActivationPending, nil))
			}
			if failed := writeRecord(ctx, f.state, installationKey(bundle.ID(), target), prior, nil); failed != nil {
				t.Fatal(failed)
			}
			before := loadoutStoreRecords(t, f.state)
			text := readText(t, path)
			removal := must(PreviewLoadoutRemoval(ctx, bundle.ID(), f.location, f.state, false))
			result := ApplyLoadout(ctx, removal, LockOptions{}).Lifecycle
			wantStatus(t, "reject retirement of required claim", result, StatusFailed)
			wantFailure(t, result.Err, CodeConflict, activeReferenceRetirement, ref.Destination)
			if readText(t, path) != text || !maps.EqualFunc(before, loadoutStoreRecords(t, f.state), slices.Equal) {
				t.Fatal("rejected retirement changed preserved ownership")
			}
			if state := must(InspectInstallation(ctx, bundle.ID(), direct)); !state.Matches(bundle, rendered) {
				t.Fatalf("preserved direct dependency: %+v", state)
			}
		})
	}
}
