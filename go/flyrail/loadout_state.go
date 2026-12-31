package flyrail

import (
	"bytes"
	"cmp"
	"context"
	"maps"
	"slices"
	"strings"

	"github.com/nielsmadan/flyrail/go/flyrail/store"
	"github.com/nielsmadan/flyrail/go/internal/pathx"
)

const (
	recoverActivation         = "Recover the Loadout installation and observe activation again"
	directLoadoutWrite        = "Use the Loadout lifecycle to mutate this installation"
	loadoutScopeOwned         = "This bundle already owns the resource through another installation scope"
	mutableRequirement        = "A retained Loadout runtime depends on a mutable source claim"
	immutableRuntime          = "Loadout retained runtime assets are immutable"
	activeReferenceRetirement = "cannot retire an asset with an active reference"
)

type claimSet map[requirement]bool
type resourceSnapshots map[ResourceRef]resourceSnapshot

func membershipClaims(members []membership) claimSet {
	claims := make(claimSet)
	for _, member := range members {
		for _, id := range member.claimIDs {
			claims[requirement{path: member.resource.Destination, identifier: id}] = true
		}
	}
	return claims
}

func generationClaims(g *generation) claimSet {
	if g == nil {
		return nil
	}
	return membershipClaims(g.membership)
}

func orderedClaimKeys[V any](claims map[requirement]V) []requirement {
	return slices.SortedFunc(maps.Keys(claims), func(a, b requirement) int {
		if order := strings.Compare(posixPath(a.path), posixPath(b.path)); order != 0 {
			return order
		}
		return strings.Compare(a.identifier, b.identifier)
	})
}

func resourceClaimIDs(members []membership, ref ResourceRef) []string {
	for _, member := range members {
		if resourceRefsEqual(member.resource, ref) {
			return member.claimIDs
		}
	}
	return nil
}

func generationHasClaim(g *generation, ref ResourceRef, id string) bool {
	return g != nil && slices.Contains(resourceClaimIDs(g.membership, ref), id)
}

func claimMatchesGeneration(claim ownedClaim, g *generation) bool {
	return claim.version == g.version && claim.bundleDigest == g.bundleDigest && claim.renderDigest == g.renderDigest
}

func pendingHasPublishedClaim(g *generation, ref ResourceRef, claim ownedClaim) bool {
	return generationHasClaim(g, ref, claim.claimID) && claimMatchesGeneration(claim, g)
}

func recordedLoadoutClaim(x index, ref ResourceRef, claim ownedClaim) bool {
	return inLoadoutScope(claim, x) && (generationHasClaim(x.current, ref, claim.claimID) ||
		generationHasClaim(x.previous, ref, claim.claimID) ||
		x.activation != nil && slices.Contains(resourceClaimIDs(x.activation.retained, ref), claim.claimID) ||
		pendingHasPublishedClaim(x.pending, ref, claim))
}

func loadoutPrevious(x index, plans []ResourcePlan) (*generation, error) {
	if x.previous == nil && x.pending == nil {
		return x.current, nil
	}
	carried := make(map[string]membership)
	for _, plan := range plans {
		ref := plan.resource
		var ids []string
		for _, claim := range previousClaims(plan) {
			if inLoadoutScope(claim, x) && !generationHasClaim(x.current, ref, claim.claimID) &&
				(generationHasClaim(x.previous, ref, claim.claimID) || pendingHasPublishedClaim(x.pending, ref, claim)) {
				ids = append(ids, claim.claimID)
			}
		}
		if len(ids) != 0 {
			carried[refKey(ref)] = membership{resource: ref, claimIDs: ids}
		}
	}
	if len(carried) == 0 {
		return x.current, nil
	}
	if x.current != nil {
		for _, member := range x.current.membership {
			key := refKey(member.resource)
			member.claimIDs = append(carried[key].claimIDs, member.claimIDs...)
			carried[key] = member
		}
	}
	members := slices.Collect(maps.Values(carried))
	slices.SortFunc(members, func(a, b membership) int {
		return strings.Compare(posixPath(a.resource.Destination), posixPath(b.resource.Destination))
	})
	for _, member := range members {
		slices.Sort(member.claimIDs)
	}
	anchor := cmp.Or(x.current, x.previous, x.pending)
	previous, err := newGeneration(anchor.version, anchor.bundleDigest, anchor.renderDigest, members)
	if err != nil {
		return nil, err
	}
	return &previous, nil
}

func scopePrefix(digest string) string { return digest[:32] + "-" }

func inLoadoutScope(claim ownedClaim, x index) bool {
	return claim.bundleID == x.bundleID && strings.HasPrefix(claim.artifactID, scopePrefix(x.contextDigest))
}

type scopeIndex struct {
	key    string
	record index
}

func loadoutScopeIndexes(ctx context.Context, bundleID string, t *InstallationTarget, refs []ResourceRef) ([]scopeIndex, *TargetError) {
	if len(refs) == 0 {
		return nil, nil
	}
	own := installationKey(bundleID, t)
	prefix := "index/" + bundleID + "/"
	keys, err := t.store.Keys(ctx, prefix)
	if err != nil {
		return nil, storeFailure(err)
	}
	destinations := make(map[string]bool, len(refs))
	for _, ref := range refs {
		destinations[pathKey(ref.Destination)] = true
	}
	var records []scopeIndex
	for _, key := range keys {
		digest, underPrefix := strings.CutPrefix(key, prefix)
		if key == own || !underPrefix || checkHexadecimal(digest, 64) != nil {
			continue
		}
		record, failed := readInstallationIndex(ctx, t.store, key, false)
		if failed != nil {
			return nil, failed
		}
		if record != nil && record.activation != nil && slices.ContainsFunc(record.resources(), func(ref ResourceRef) bool {
			return destinations[pathKey(ref.Destination)]
		}) {
			records = append(records, scopeIndex{key: key, record: *record})
		}
	}
	slices.SortFunc(records, func(a, b scopeIndex) int { return strings.Compare(a.key, b.key) })
	return records, nil
}

func requireLoadoutScopes(ctx context.Context, bundleID string, t *InstallationTarget, refs []ResourceRef, expected []scopeIndex) *TargetError {
	current, failed := loadoutScopeIndexes(ctx, bundleID, t, refs)
	if failed != nil {
		return failed
	}
	if !slices.EqualFunc(current, expected, func(a, b scopeIndex) bool {
		return a.key == b.key && sameRecord(a.record, b.record)
	}) {
		return stateFailure(t.store, CodeConcurrentChange, "preview Loadout ownership changed")
	}
	return nil
}

func protectLoadoutScopes(ctx context.Context, st store.Store, scopes []scopeIndex, receipts []receipt) *TargetError {
	for _, scope := range scopes {
		for _, receipt := range receipts {
			if slices.ContainsFunc(receipt.claims, func(claim ownedClaim) bool {
				return recordedLoadoutClaim(scope.record, receipt.resource, claim)
			}) {
				if failed := requireLoadoutAuthority(ctx, st, receipt.resource); failed != nil {
					return failed
				}
				return failure(CodeConflict, loadoutScopeOwned, receipt.resource.Destination)
			}
		}
	}
	return nil
}

func hasResourceRecovery(ctx context.Context, t *InstallationTarget, refs []ResourceRef) (bool, *TargetError) {
	for _, ref := range refs {
		for _, key := range []string{preparationKey(ref), journalKey(ref)} {
			present, failed := recordPresent(ctx, t, key)
			if present || failed != nil {
				return present, failed
			}
		}
	}
	return false, nil
}

func requireCompletedRetirements(ctx context.Context, t *InstallationTarget, completed []receipt) *TargetError {
	for _, evidence := range completed {
		ref := evidence.resource
		current, present, err := t.store.Read(ctx, receiptKey(ref))
		if err != nil {
			return storeFailure(err)
		}
		if !present || !bytes.Equal(current, encodeRecord(evidence)) {
			return failure(CodeConcurrentChange, "preview retirement evidence changed", ref.Destination)
		}
		recovering, failed := hasResourceRecovery(ctx, t, []ResourceRef{ref})
		if failed != nil {
			return failed
		}
		if recovering {
			return failure(CodeConcurrentChange, "preview retirement evidence changed", ref.Destination)
		}
		if failed := requireLoadoutAuthority(ctx, t.store, ref); failed != nil {
			return failed
		}
	}
	return nil
}

func runtimeRoot(t *InstallationTarget) string {
	context := t.Context()
	if context["destination"] != "loadout" || context["source-path"] == "" {
		return ""
	}
	return pathx.Join(context["source-path"], ".flyrail-assets")
}

func isLoadoutRuntime(root, path string, claim Claim) bool {
	return root != "" && !pathsEqual(path, root) && pathWithin(path, root) &&
		(claim.kind == OwnershipFile || claim.kind == OwnershipTree)
}

func invalidActivationClaim(path string) *TargetError {
	return failure(CodeInvalidState, "Loadout activation claim disagrees with recorded ownership", path)
}

func requireLoadoutAuthority(ctx context.Context, st store.Store, ref ResourceRef) *TargetError {
	key := resourceKey(ref.Destination, "authority")
	recorded, present, failed := readRecord(ctx, st, key, "ResourceRef", resourceRefFromState)
	if failed != nil {
		return failed
	}
	if !present || !resourceRefsEqual(recorded, ref) {
		return invalidActivationClaim(ref.Destination)
	}
	return nil
}

func retainedState(ctx context.Context, t *InstallationTarget, x index, acquired []ResourceRef) ([]membership, []receipt, *TargetError) {
	if x.activation == nil {
		return nil, nil, nil
	}
	root, current, sourceRefs := runtimeRoot(t), generationClaims(x.current), x.sourceResources()
	remaining := make([]membership, 0, len(x.activation.retained))
	var completed []receipt
	for _, member := range x.activation.retained {
		ref := member.resource
		kind := OwnershipFile
		if ref.Kind == ResourceTree {
			kind = OwnershipTree
		}
		claim := Claim{kind: kind, selector: WholeSelector{}}
		id, err := claim.identity(ref.Destination)
		if err != nil || ref.Kind == ResourceSkillContainer || !isLoadoutRuntime(root, ref.Destination, claim) ||
			!slices.Equal(member.claimIDs, []string{id}) {
			return nil, nil, invalidActivationClaim(ref.Destination)
		}
		recorded, failed := storedReceipt(ctx, t.store, ref)
		if failed != nil {
			return nil, nil, failed
		}
		if recorded == nil {
			return nil, nil, missingReceipt(ref)
		}
		if failed := requireLoadoutAuthority(ctx, t.store, ref); failed != nil {
			return nil, nil, failed
		}
		owned := findClaim(recorded.claims, id)
		key := requirement{path: ref.Destination, identifier: id}
		if owned == nil && x.activation.phase == LoadoutActivationCleanupPending && !current[key] {
			if !containsRef(sourceRefs, ref) && !containsRef(acquired, ref) {
				completed = append(completed, *recorded)
			}
			continue
		}
		if owned == nil || !inLoadoutScope(*owned, x) || !isLoadoutRuntime(root, ref.Destination, owned.claim) {
			return nil, nil, invalidActivationClaim(ref.Destination)
		}
		remaining = append(remaining, member)
	}
	return remaining, completed, nil
}

func snapshotResources(ctx context.Context, st store.Store, identifier string, selectors map[string][]string, refs []ResourceRef, completed []receipt) (resourceSnapshots, *TargetError) {
	snapshots := make(resourceSnapshots, len(refs)-len(completed))
	for _, ref := range refs {
		if slices.ContainsFunc(completed, func(recorded receipt) bool { return resourceRefsEqual(recorded.resource, ref) }) {
			continue
		}
		snapshot, failed := snapshotResource(ctx, st, ref, identifier, selectors[refKey(ref)])
		if failed != nil {
			return nil, failed
		}
		snapshots[ref] = snapshot
	}
	return snapshots, nil
}

func (s resourceSnapshots) receipts(refs []ResourceRef) []receipt {
	var receipts []receipt
	for _, ref := range refs {
		if previous := s[ref].previous; previous != nil {
			receipts = append(receipts, *previous)
		}
	}
	return receipts
}

func (s resourceSnapshots) claims() map[requirement]ownedClaim {
	claims := make(map[requirement]ownedClaim)
	for ref, snapshot := range s {
		if snapshot.previous != nil {
			for _, claim := range snapshot.previous.claims {
				claims[requirement{path: ref.Destination, identifier: claim.claimID}] = claim
			}
		}
	}
	return claims
}

func claimClosure(roots claimSet, claims map[requirement]ownedClaim, revisionOnly bool) (claimSet, *TargetError) {
	reached := make(claimSet, len(roots))
	maps.Copy(reached, roots)
	pending := orderedClaimKeys(roots)
	for len(pending) != 0 {
		key := pending[0]
		pending = pending[1:]
		claim, found := claims[key]
		if !found {
			return nil, invalidActivationClaim(key.path)
		}
		for _, dependency := range claim.requirements {
			if reached[dependency] || revisionOnly && containsRequirement(claim.stableRequirements, dependency) {
				continue
			}
			reached[dependency] = true
			pending = append(pending, dependency)
		}
	}
	return reached, nil
}

func intactLoadoutClaims(snapshots resourceSnapshots, expected claimSet) *TargetError {
	for _, ref := range destinationOrder(slices.Collect(maps.Keys(snapshots))) {
		snapshot := snapshots[ref]
		if snapshot.previous == nil || !slices.ContainsFunc(snapshot.previous.claims, func(claim ownedClaim) bool {
			return expected[requirement{path: ref.Destination, identifier: claim.claimID}]
		}) {
			continue
		}
		observed, err := claimObservations(*snapshot.previous, snapshot.before)
		if err != nil || slices.ContainsFunc(observed, func(claim ClaimObservation) bool {
			return expected[requirement{path: ref.Destination, identifier: claim.ClaimID}] && claim.Status != EditCurrent
		}) {
			return failure(CodeModified, "Loadout activation requires intact owned content", ref.Destination)
		}
	}
	return nil
}

func settledLoadoutClaims(ctx context.Context, t *InstallationTarget, x index, snapshots resourceSnapshots, remaining []membership,
	checkContent bool, unmatched map[ResourceRef][]string,
) (claimSet, *TargetError) {
	active, held := generationClaims(x.current), membershipClaims(remaining)
	claims := snapshots.claims()
	if g := x.current; g != nil {
		for _, member := range g.membership {
			ref := member.resource
			recorded := snapshots[ref].previous
			if recorded == nil {
				return nil, missingReceipt(ref)
			}
			if failed := requireLoadoutAuthority(ctx, t.store, ref); failed != nil {
				return nil, failed
			}
			for _, id := range member.claimIDs {
				c, present := claims[requirement{path: ref.Destination, identifier: id}]
				if !present || !inLoadoutScope(c, x) || !claimMatchesGeneration(c, g) {
					return nil, invalidActivationClaim(ref.Destination)
				}
			}
			for _, c := range recorded.claims {
				key := requirement{path: ref.Destination, identifier: c.claimID}
				if c.bundleID == x.bundleID && !active[key] && !held[key] && !slices.Contains(unmatched[ref], c.claimID) {
					return nil, invalidActivationClaim(ref.Destination)
				}
			}
		}
	}
	expected := maps.Clone(held)
	maps.Copy(expected, active)
	if checkContent {
		if failed := intactLoadoutClaims(snapshots, expected); failed != nil {
			return nil, failed
		}
	}
	live, failed := claimClosure(active, claims, false)
	if failed != nil {
		return nil, failed
	}
	for _, key := range orderedClaimKeys(live) {
		if !active[key] {
			return nil, invalidActivationClaim(key.path)
		}
	}
	dependencies, failed := claimClosure(held, claims, false)
	if failed != nil {
		return nil, failed
	}
	for _, key := range orderedClaimKeys(dependencies) {
		if !expected[key] {
			return nil, invalidActivationClaim(key.path)
		}
	}
	maps.DeleteFunc(held, func(key requirement, _ bool) bool { return live[key] })
	return held, nil
}

type sourceRetention struct {
	members []membership
	mutable claimSet
}

type loadoutSourceClaims struct {
	owned     map[requirement]ownedClaim
	runtime   claimSet
	unmatched map[ResourceRef][]string
}

func observedLoadoutSourceClaims(ctx context.Context, t *InstallationTarget, bundleID string, x *index, refs []ResourceRef,
	snapshots resourceSnapshots, selected map[string][]RenderedArtifact,
) (loadoutSourceClaims, *TargetError) {
	observed := loadoutSourceClaims{
		owned: make(map[requirement]ownedClaim), runtime: make(claimSet), unmatched: make(map[ResourceRef][]string),
	}
	root := runtimeRoot(t)
	for _, ref := range refs {
		previous := snapshots[ref].previous
		if previous == nil {
			continue
		}
		hasOwn := false
		for _, claim := range previous.claims {
			if claim.bundleID != bundleID {
				continue
			}
			if x == nil || !recordedLoadoutClaim(*x, ref, claim) {
				if len(selected[refKey(ref)]) != 0 {
					return loadoutSourceClaims{}, failure(CodeConflict, loadoutScopeOwned, ref.Destination)
				}
				observed.unmatched[ref] = append(observed.unmatched[ref], claim.claimID)
				continue
			}
			hasOwn = true
			key := requirement{path: ref.Destination, identifier: claim.claimID}
			observed.owned[key] = claim
			if isLoadoutRuntime(root, ref.Destination, claim.claim) {
				observed.runtime[key] = true
			}
		}
		if hasOwn || len(observed.unmatched[ref]) != 0 {
			if failed := requireLoadoutAuthority(ctx, t.store, ref); failed != nil {
				return loadoutSourceClaims{}, failed
			}
		}
	}
	return observed, nil
}

func desiredSourceClaims(refs []ResourceRef, selected map[string][]RenderedArtifact) (map[requirement]RenderedArtifact, *buildError) {
	desired := make(map[requirement]RenderedArtifact)
	for _, ref := range refs {
		for _, artifact := range selected[refKey(ref)] {
			id, err := artifactClaim(artifact).identity(ref.Destination)
			if err != nil {
				return nil, invalidBuild(err)
			}
			desired[requirement{path: ref.Destination, identifier: id}] = artifact
		}
	}
	return desired, nil
}

func priorRuntimeEdges(old ownedClaim, next, stable []requirement) []requirement {
	var changed []requirement
	for _, edge := range old.requirements {
		if !containsRequirement(next, edge) || containsRequirement(old.stableRequirements, edge) != containsRequirement(stable, edge) {
			changed = append(changed, edge)
		}
	}
	return changed
}

func heldMembership(refs []ResourceRef, held claimSet) []membership {
	byPath := make(map[string][]string)
	for key := range held {
		byPath[key.path] = append(byPath[key.path], key.identifier)
	}
	var members []membership
	for _, ref := range refs {
		if ids := byPath[ref.Destination]; len(ids) != 0 {
			slices.Sort(ids)
			members = append(members, membership{resource: ref, claimIDs: ids})
		}
	}
	return members
}

func planSourceRetention(ctx context.Context, t *InstallationTarget, x *index, refs []ResourceRef, snapshots resourceSnapshots,
	claims loadoutSourceClaims, desired map[requirement]RenderedArtifact, requirements, stable map[string][]requirement,
	replaceModified bool, previous []membership,
) (sourceRetention, *TargetError) {
	if x == nil {
		return sourceRetention{}, nil
	}
	if x.activation != nil && !x.incomplete() {
		if _, failed := settledLoadoutClaims(ctx, t, *x, snapshots, previous, false, claims.unmatched); failed != nil {
			return sourceRetention{}, failed
		}
	}
	owned, runtime := claims.owned, claims.runtime
	roots := membershipClaims(previous)
	superseded := make(map[requirement][]requirement)
	for key := range runtime {
		artifact, present := desired[key]
		if !present {
			roots[key] = true
			continue
		}
		edges := priorRuntimeEdges(owned[key], requirements[artifact.id], stable[artifact.id])
		if len(edges) != 0 {
			roots[key], superseded[key] = true, edges
		}
	}
	closure, failed := claimClosure(roots, owned, false)
	if failed != nil {
		return sourceRetention{}, failed
	}
	held, mutable, unheld := make(claimSet), make(claimSet), make(claimSet)
	for key := range closure {
		if runtime[key] {
			held[key] = true
		} else {
			mutable[key] = true
		}
	}
	for key := range runtime {
		if !held[key] {
			unheld[key] = true
		}
	}
	revisionBound, failed := claimClosure(unheld, owned, true)
	if failed != nil {
		return sourceRetention{}, failed
	}
	for key := range revisionBound {
		if !runtime[key] {
			mutable[key] = true
		}
	}
	observed := make(map[string]revision, len(snapshots))
	for ref, snapshot := range snapshots {
		observed[ref.Destination] = snapshot.before
	}
	for _, key := range orderedClaimKeys(held) {
		artifact, present := desired[key]
		if !present {
			continue
		}
		old := owned[key]
		next, err := desiredRevision(artifact.content)
		if err != nil || old.installed == nil || !intact(next, *old.installed) ||
			replaceModified && !intact(observed[key.path], *old.installed) {
			return sourceRetention{}, failure(CodeConflict, immutableRuntime, key.path)
		}
		for _, edge := range superseded[key] {
			if mutable[edge] {
				return sourceRetention{}, failure(CodeUnsupported, mutableRequirement, edge.path)
			}
		}
	}
	if failed := intactLoadoutClaims(snapshots, held); failed != nil {
		return sourceRetention{}, failed
	}
	for _, key := range orderedClaimKeys(mutable) {
		if _, present := desired[key]; !present {
			return sourceRetention{}, failure(CodeUnsupported, mutableRequirement, key.path)
		}
	}
	return sourceRetention{members: heldMembership(refs, held), mutable: mutable}, nil
}

func protectPreservedSourceDependencies(snapshots resourceSnapshots, owned map[requirement]ownedClaim, desired map[requirement]RenderedArtifact) *TargetError {
	if len(owned) == 0 {
		return nil
	}
	blocked := make(claimSet)
	for key, preserved := range snapshots.claims() {
		if _, matched := owned[key]; matched {
			continue
		}
		for _, required := range preserved.requirements {
			_, recorded := owned[required]
			_, stays := desired[required]
			if recorded && !stays {
				blocked[required] = true
			}
		}
	}
	if len(blocked) > 0 {
		return failure(CodeConflict, activeReferenceRetirement, orderedClaimKeys(blocked)[0].path)
	}
	return nil
}

func sameRequiredPayload(before, after ownedClaim) bool {
	sameSelection := before.selection == nil && after.selection == nil ||
		before.selection != nil && after.selection != nil && before.selection.installed.equal(after.selection.installed)
	return sameSelection && optionalRevisionsEqual(before.installed, after.installed) &&
		requirementsEqual(before.requirements, after.requirements) &&
		requirementsEqual(before.stableRequirements, after.stableRequirements) &&
		schemasEqual(before.schemaRequirements, after.schemaRequirements)
}

func protectLoadoutRequirements(retention sourceRetention, plans []ResourcePlan) *TargetError {
	for _, plan := range plans {
		if plan.previous == nil {
			continue
		}
		path := plan.resource.Destination
		var required []string
		for _, old := range plan.previous.claims {
			if !retention.mutable[requirement{path: path, identifier: old.claimID}] {
				continue
			}
			next := findClaim(plan.receipt.claims, old.claimID)
			if next == nil || !sameRequiredPayload(old, *next) {
				return failure(CodeUnsupported, mutableRequirement, path)
			}
			required = append(required, old.claimID)
		}
		if len(required) != 0 {
			observed, err := claimObservations(*plan.previous, plan.before)
			if err != nil || slices.ContainsFunc(observed, func(claim ClaimObservation) bool {
				return slices.Contains(required, claim.ClaimID) && claim.Status != EditCurrent
			}) {
				return failure(CodeUnsupported, mutableRequirement, path)
			}
		}
	}
	return nil
}
