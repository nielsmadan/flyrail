package flyrail

import (
	"context"
	"time"

	"github.com/nielsmadan/flyrail/go/flyrail/store"
)

// LoadoutActivationPhase is the state of a Loadout source publication and its retained assets.
type LoadoutActivationPhase string

// The Loadout activation phases, spelled as on the wire.
const (
	LoadoutActivationUntracked      LoadoutActivationPhase = "untracked"
	LoadoutActivationPending        LoadoutActivationPhase = "pending"
	LoadoutActivationCleanupPending LoadoutActivationPhase = "cleanup-pending"
	LoadoutActivationConfirmed      LoadoutActivationPhase = "confirmed"
)

// ParseLoadoutActivationPhase returns the phase spelled s.
func ParseLoadoutActivationPhase(s string) (LoadoutActivationPhase, error) {
	return parseEnum(s, "LoadoutActivationPhase", LoadoutActivationUntracked, LoadoutActivationPending,
		LoadoutActivationCleanupPending, LoadoutActivationConfirmed)
}

// LoadoutActivationToken binds a host confirmation to one settled source publication.
type LoadoutActivationToken struct {
	bundleID, contextDigest, activationID string
}

// NewLoadoutActivationToken reconstructs a token from its recorded fields.
func NewLoadoutActivationToken(bundleID, contextDigest, activationID string) (LoadoutActivationToken, error) {
	if err := validateBundleID(bundleID); err != nil {
		return LoadoutActivationToken{}, err
	}
	if err := checkHexadecimal(contextDigest, 64); err != nil {
		return LoadoutActivationToken{}, err
	}
	if err := checkHexadecimal(activationID, 32); err != nil {
		return LoadoutActivationToken{}, err
	}
	return LoadoutActivationToken{bundleID: bundleID, contextDigest: contextDigest, activationID: activationID}, nil
}

// BundleID returns the bundle the token confirms.
func (t LoadoutActivationToken) BundleID() string { return t.bundleID }

// ContextDigest returns the digest of the recorded installation scope.
func (t LoadoutActivationToken) ContextDigest() string { return t.contextDigest }

// ActivationID returns the opaque identifier of the source publication.
func (t LoadoutActivationToken) ActivationID() string { return t.activationID }

func (t LoadoutActivationToken) matches(recorded index) bool {
	return recorded.activation != nil && t.bundleID == recorded.bundleID &&
		t.contextDigest == recorded.contextDigest && t.activationID == recorded.activation.id
}

// LoadoutActivationObservation describes the phase and assets still held for older consumers.
type LoadoutActivationObservation struct {
	Phase          LoadoutActivationPhase
	Token          *LoadoutActivationToken
	RetainedAssets []string
	Err            *TargetError
}

// Failure returns the activation diagnostic, or nil when there is no failure.
func (o LoadoutActivationObservation) Failure() error { return failureOf(o.Err) }

// LoadoutConfirmationPreview binds a host assertion to an immutable cleanup plan.
type LoadoutConfirmationPreview struct {
	location  LoadoutLocation
	token     LoadoutActivationToken
	lifecycle *LifecyclePreview
}

// Location returns the installation scope to confirm.
func (p *LoadoutConfirmationPreview) Location() LoadoutLocation {
	if p == nil {
		return LoadoutLocation{}
	}
	return p.location
}

// Token returns the activation token that authorizes this cleanup.
func (p *LoadoutConfirmationPreview) Token() LoadoutActivationToken {
	if p == nil {
		return LoadoutActivationToken{}
	}
	return p.token
}

// Lifecycle returns the immutable cleanup plan.
func (p *LoadoutConfirmationPreview) Lifecycle() *LifecyclePreview {
	if p == nil {
		return nil
	}
	return copyLifecycle(p.lifecycle)
}

// Applicable reports whether the confirmation plan can be applied.
func (p *LoadoutConfirmationPreview) Applicable() bool {
	return p != nil && p.lifecycle.Applicable()
}

// LoadoutConfirmationResult reports the outcome and observed activation of a confirmation.
type LoadoutConfirmationResult struct {
	Location   LoadoutLocation
	Lifecycle  InstallationResult
	Activation LoadoutActivationObservation
}

func rejectedLoadoutPreview(p *LifecyclePreview, issue *TargetError) InstallationResult {
	target := copyInstallationTarget(p.Target())
	if issue == nil {
		path := ""
		if target.valid() {
			path = storeLocation(target.store)
		}
		issue = failure(CodeConflict, directLoadoutWrite, path)
	}
	return InstallationResult{
		Status: StatusFailed, Err: issue,
		Observation: InstallationObservation{BundleID: p.BundleID(), Target: target, Err: copyTargetError(issue)},
	}
}

func settledLoadoutResources(ctx context.Context, target *InstallationTarget, recorded index, refs []ResourceRef) (resourceSnapshots, []membership, []receipt, *TargetError) {
	recovering, failed := hasResourceRecovery(ctx, target, refs)
	if failed != nil {
		return nil, nil, nil, failed
	}
	if recorded.incomplete() || recovering {
		return nil, nil, nil, failure(CodeRecoveryNeeded, recoverActivation, "")
	}
	remaining, completed, failed := retainedState(ctx, target, recorded, nil)
	if failed != nil {
		return nil, nil, nil, failed
	}
	snapshots, failed := snapshotResources(ctx, target.store, recorded.bundleID, nil, refs, completed)
	return snapshots, remaining, completed, failed
}

func retainedAssets(members []membership) []string {
	paths := make([]string, 0, len(members))
	for _, member := range members {
		paths = append(paths, member.resource.Destination)
	}
	return paths
}

func activationError(recorded *index, failed *TargetError) LoadoutActivationObservation {
	observation := LoadoutActivationObservation{Phase: LoadoutActivationUntracked, Err: copyTargetError(failed)}
	if recorded != nil && recorded.activation != nil {
		observation.Phase = recorded.activation.phase
		observation.RetainedAssets = retainedAssets(recorded.activation.retained)
	}
	return observation
}

func activationState(ctx context.Context, target *InstallationTarget, recorded *index, refs []ResourceRef) LoadoutActivationObservation {
	observation := activationError(recorded, nil)
	if recorded == nil {
		return observation
	}
	snapshots, remaining, _, failed := settledLoadoutResources(ctx, target, *recorded, refs)
	if failed == nil || remaining != nil {
		observation.RetainedAssets = retainedAssets(remaining)
	}
	if failed != nil {
		observation.Err = failed
		return observation
	}
	if _, failed := settledLoadoutClaims(ctx, target, *recorded, snapshots, remaining, true, nil); failed != nil {
		observation.Err = failed
		return observation
	}
	if recorded.activation != nil {
		observation.Token = &LoadoutActivationToken{
			bundleID: recorded.bundleID, contextDigest: recorded.contextDigest, activationID: recorded.activation.id,
		}
	}
	return observation
}

func lockLoadoutSnapshot(ctx context.Context, bundleID string, target *InstallationTarget, timeout time.Duration,
	check func(*index) *TargetError,
) (*index, []ResourceRef, *transactionLocks, *TargetError) {
	key := installationKey(bundleID, target)
	held, failed := storeLock(ctx, target.store, key, timeout)
	if failed != nil {
		return nil, nil, nil, failed
	}
	recorded, failed := installationIndex(ctx, bundleID, target)
	if failed == nil && check != nil {
		failed = check(recorded)
	}
	if failed != nil {
		_ = held.Unlock()
		return recorded, nil, nil, failed
	}
	refs, built := references(ctx, EmptyRenderedBundle(), recorded, target, nil, nil)
	if built != nil {
		_ = held.Unlock()
		return recorded, nil, nil, built.failure()
	}
	resources, failed := lockResources(ctx, target.store, refs, timeout)
	if failed != nil {
		_ = held.Unlock()
		return recorded, nil, nil, failed
	}
	return recorded, refs, &transactionLocks{store: target.store, indexKey: key, index: held, resources: resources}, nil
}

// InspectLoadoutActivation observes the settled token and retained ownership under installation and resource locks.
func InspectLoadoutActivation(ctx context.Context, bundleID string, location LoadoutLocation, st store.Store) (LoadoutActivationObservation, error) {
	if err := requireContext(ctx); err != nil {
		return LoadoutActivationObservation{}, err
	}
	if err := validateBundleID(bundleID); err != nil {
		return LoadoutActivationObservation{}, err
	}
	target, err := location.Installation(st)
	if err != nil {
		return LoadoutActivationObservation{}, err
	}
	recorded, refs, locks, failed := lockLoadoutSnapshot(ctx, bundleID, target, 0, nil)
	if failed != nil {
		return activationError(recorded, failed), nil
	}
	defer func() { _ = locks.Unlock() }()
	return activationState(ctx, target, recorded, refs), nil
}

func tokenScopeConflict() *TargetError {
	return failure(CodeConflict, "Loadout activation token belongs to another installation scope", "")
}

func checkConfirmationToken(token LoadoutActivationToken, recorded *index) *TargetError {
	if recorded == nil || recorded.activation == nil {
		return failure(CodeConflict, "Loadout activation is untracked", "")
	}
	if !token.matches(*recorded) {
		return failure(CodeConcurrentChange, "Loadout activation token is stale", "")
	}
	return nil
}

func confirmationResources(ctx context.Context, p *LifecyclePreview, refs []ResourceRef) *TargetError {
	target, recorded := p.target, *p.index
	snapshots, remaining, completed, failed := settledLoadoutResources(ctx, target, recorded, refs)
	if failed != nil {
		return failed
	}
	retire, failed := settledLoadoutClaims(ctx, target, recorded, snapshots, remaining, true, nil)
	if failed != nil {
		return failed
	}
	ownsClaim := func(key requirement) bool { return retire[key] }
	plans := make([]ResourcePlan, 0, len(snapshots))
	for _, ref := range refs {
		snapshot, relevant := snapshots[ref]
		if !relevant {
			continue
		}
		plan, failed := planObservedResource(target.store, planInputs{
			reference: ref, identifier: p.bundleID, rendered: p.rendered,
			acquisition: AcquireConflict, ownsClaim: ownsClaim,
		}, snapshot)
		if failed != nil {
			return failed
		}
		plans = append(plans, plan)
	}
	ordered, invalid := orderPlans(plans, p.rendered, nil)
	if invalid != nil {
		return invalidState(invalid)
	}
	scopes, failed := loadoutScopeIndexes(ctx, p.bundleID, target, refs)
	if failed != nil {
		return failed
	}
	p.resources, p.scopeIndexes, p.completed = ordered, scopes, completed
	return nil
}

// PreviewLoadoutConfirmation plans cleanup for a token after the host has fenced and drained older consumers.
func PreviewLoadoutConfirmation(ctx context.Context, token LoadoutActivationToken, location LoadoutLocation, st store.Store) (*LoadoutConfirmationPreview, error) {
	if err := requireContext(ctx); err != nil {
		return nil, err
	}
	if _, err := NewLoadoutActivationToken(token.bundleID, token.contextDigest, token.activationID); err != nil {
		return nil, err
	}
	target, err := location.Installation(st)
	if err != nil {
		return nil, err
	}
	planned := &LifecyclePreview{
		bundleID: token.bundleID, target: target, rendered: EmptyRenderedBundle(),
		acquisition: AcquireConflict, confirmation: &token,
	}
	p := &LoadoutConfirmationPreview{location: location, token: token, lifecycle: planned}
	if token.contextDigest != target.ContextDigest() {
		planned.err = tokenScopeConflict()
		return p, nil
	}
	recorded, refs, locks, failed := lockLoadoutSnapshot(ctx, token.bundleID, target, 0, func(recorded *index) *TargetError {
		return checkConfirmationToken(token, recorded)
	})
	planned.index = recorded
	if failed != nil {
		planned.err = failed
		return p, nil
	}
	defer func() { _ = locks.Unlock() }()
	planned.generation = recorded.current
	planned.err = confirmationResources(ctx, planned, refs)
	return p, nil
}

func confirmationIdentity(p *LoadoutConfirmationPreview) *TargetError {
	preview, token := p.lifecycle, p.token
	target := preview.target
	if !target.valid() {
		return failure(CodeInvalidState, "apply requires a LoadoutConfirmationPreview", "")
	}
	selected, err := p.location.Installation(target.store)
	if err != nil {
		return failure(CodeInvalidState, err.Error(), "")
	}
	if token.contextDigest != selected.ContextDigest() {
		return tokenScopeConflict()
	}
	if preview.confirmation == nil || *preview.confirmation != token || preview.bundleID != token.bundleID ||
		preview.loadoutSource || !target.Equal(selected) {
		return stateFailure(target.store, CodeConflict, directLoadoutWrite)
	}
	return nil
}

// ApplyLoadoutConfirmation commits the host assertion and returns source and activation observations from the same locked state.
func ApplyLoadoutConfirmation(ctx context.Context, p *LoadoutConfirmationPreview, options LockOptions) LoadoutConfirmationResult {
	if ctx == nil || p == nil || p.lifecycle == nil {
		failed := failure(CodeInvalidState, "apply requires a context and LoadoutConfirmationPreview", "")
		return LoadoutConfirmationResult{
			Location: p.Location(), Lifecycle: rejectedLoadoutPreview(nil, failed), Activation: activationError(nil, failed),
		}
	}
	preview := p.lifecycle
	if failed := confirmationIdentity(p); failed != nil {
		return LoadoutConfirmationResult{p.location, rejectedLoadoutPreview(preview, failed), activationError(nil, failed)}
	}
	if err := checkLockTimeout(options.LockTimeout); err != nil {
		failed := newTargetError(CodeInvalidState, err.Error(), "", 0, err)
		return LoadoutConfirmationResult{p.location, rejectedLoadoutPreview(preview, failed), activationError(nil, failed)}
	}
	identifier, target := preview.bundleID, copyInstallationTarget(preview.target)
	preflight := firstPlanError(preview)
	if preflight == nil {
		preflight = requireIndex(ctx, target.store, installationKey(identifier, target), preview.index)
	}
	recorded, refs, locks, failed := lockLoadoutSnapshot(ctx, identifier, target, options.LockTimeout, nil)
	if failed != nil {
		result := rejectedLoadoutPreview(preview, failed)
		if preflight != nil {
			result.Err = preflight
		}
		return LoadoutConfirmationResult{p.location, result, activationError(recorded, failed)}
	}
	defer func() { _ = locks.Unlock() }()
	result := InstallationResult{Status: StatusFailed, Err: preflight}
	if result.Err == nil {
		if !sameOptionalIndex(recorded, preview.index) {
			result.Err = stateFailure(target.store, CodeConcurrentChange, "installation index changed")
		} else {
			result = runLocked(ctx, preview, locks)
			ctx = context.WithoutCancel(ctx)
			recorded, failed = installationIndex(ctx, identifier, target)
			if recorded != nil {
				refs = recorded.resources()
			}
		}
	}
	if failed != nil {
		result.Observation = InstallationObservation{BundleID: identifier, Target: target, Err: failed}
		return LoadoutConfirmationResult{p.location, result, activationError(recorded, failed)}
	}
	result.Observation = inspectRecorded(ctx, identifier, target, recorded)
	return LoadoutConfirmationResult{p.location, result, activationState(ctx, target, recorded, refs)}
}
