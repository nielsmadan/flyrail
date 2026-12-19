//go:build darwin || linux

package flyrail

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/nielsmadan/flyrail/go/flyrail/store"
	"github.com/nielsmadan/flyrail/go/internal/seams"
)

func TestLoadoutActivationIndexVectors(t *testing.T) {
	var fixtureData struct {
		Records []struct {
			Name   string
			Key    string
			Decode *string
			Error  *string
			UTF8   string
		}
	}
	if err := json.Unmarshal(fixture(t, "loadout-activation.json"), &fixtureData); err != nil {
		t.Fatal(err)
	}
	for _, vector := range fixtureData.Records {
		t.Run(vector.Name, func(t *testing.T) {
			data := []byte(vector.UTF8)
			decoded, err := bridgeCanonicalStateRecord(data)
			if vector.Decode != nil {
				if err != nil || string(decoded) != vector.UTF8 {
					t.Fatalf("state record round trip = %s, %v", decoded, err)
				}
			} else if err == nil {
				t.Fatalf("invalid record decoded as %s", decoded)
			}
			st := store.NewMemoryStore()
			written, err := st.Write(t.Context(), vector.Key, data, store.Absent())
			if err != nil || !written {
				t.Fatalf("write fixture: %v, %v", written, err)
			}
			recorded, failed := readInstallationIndex(t.Context(), st, vector.Key, true)
			if vector.Error != nil {
				wantFailure(t, failed, CodeInvalidState, "Loadout activation index is invalid", "")
			} else if failed != nil || recorded == nil || string(encodeRecord(*recorded)) != vector.UTF8 {
				t.Fatalf("index at %s = %#v, %v", vector.Key, recorded, failed)
			}
		})
	}
}

type activationCountingStore struct {
	store.Store
	operations atomic.Int32
}

func (s *activationCountingStore) Read(ctx context.Context, key string) ([]byte, bool, error) {
	s.operations.Add(1)
	return s.Store.Read(ctx, key)
}

func (s *activationCountingStore) Write(ctx context.Context, key string, value []byte, expected store.Expected) (bool, error) {
	s.operations.Add(1)
	return s.Store.Write(ctx, key, value, expected)
}

func (s *activationCountingStore) Delete(ctx context.Context, key string, expected []byte) (bool, error) {
	s.operations.Add(1)
	return s.Store.Delete(ctx, key, expected)
}

func (s *activationCountingStore) Keys(ctx context.Context, prefix string) ([]string, error) {
	s.operations.Add(1)
	return s.Store.Keys(ctx, prefix)
}

func (s *activationCountingStore) Lock(ctx context.Context, name string, timeout time.Duration) (store.Unlocker, error) {
	s.operations.Add(1)
	return s.Store.Lock(ctx, name, timeout)
}

type activationFixture struct {
	root     string
	location LoadoutLocation
	state    *activationCountingStore
	spec     struct {
		Files          map[string]string
		BundleManifest map[string]json.RawMessage   `json:"bundle_manifest"`
		BundleVersions map[string]map[string]string `json:"bundle_versions"`
		Assets         map[string]struct{ Path, File, Text string }
	}
}

func newActivationFixture(t *testing.T) *activationFixture {
	t.Helper()
	root := must(filepath.EvalSymlinks(t.TempDir()))
	setup := filepath.Join(root, "home", "setup")
	state := must(store.NewDirectoryStore(t.Context(), filepath.Join(root, "state")))
	fixtureData := &activationFixture{
		root:     root,
		location: must(NewLoadoutLocation(setup, "default", "local", setup)),
		state:    &activationCountingStore{Store: state},
	}
	if err := json.Unmarshal(fixture(t, "loadout-activation.json"), &fixtureData.spec); err != nil {
		t.Fatal(err)
	}
	for path, contents := range fixtureData.spec.Files {
		loadoutFixtureFile(t, root, path, contents)
	}
	return fixtureData
}

func (f *activationFixture) bundle(version string) *Bundle {
	manifest := f.spec.BundleManifest
	snapshot := make(map[string]json.RawMessage, len(manifest))
	for field, value := range manifest {
		snapshot[field] = value
	}
	snapshot["version"] = must(json.Marshal(version))
	var entries []BundleEntry
	for path, content := range f.spec.BundleVersions[version] {
		entries = append(entries, BundleEntry{Path: path, Data: []byte(content)})
	}
	return must(NewBundleFromEntries(must(json.Marshal(snapshot)), entries))
}

func (f *activationFixture) preview(t *testing.T, version string, agent Agent, replaceModified bool) *LoadoutPreview {
	t.Helper()
	return f.previewBundle(t, f.bundle(version), agent, replaceModified)
}

func (f *activationFixture) previewBundle(t *testing.T, bundle *Bundle, agent Agent, replaceModified bool) *LoadoutPreview {
	t.Helper()
	discovery := must(DiscoverLoadout(filepath.Join(f.root, "home"), "", nil))
	if discovery.Setup == nil {
		t.Fatalf("discover Loadout: %v", discovery.Diagnostic)
	}
	destination := must(discovery.Setup.Select("local", []Agent{agent}, false))
	return must(PreviewLoadout(t.Context(), bundle, destination, f.state,
		LoadoutOptions{Platform: PlatformMacOS, ReplaceModified: replaceModified}))
}

func (f *activationFixture) apply(t *testing.T, version string) {
	t.Helper()
	result := ApplyLoadout(t.Context(), f.preview(t, version, AgentClaude, false), LockOptions{})
	wantStatus(t, "apply Loadout "+version, result.Lifecycle, StatusApplied)
}

func (f *activationFixture) observe(t *testing.T) LoadoutActivationObservation {
	t.Helper()
	return must(InspectLoadoutActivation(t.Context(), "activation", f.location, f.state))
}

func (f *activationFixture) confirmation(t *testing.T) *LoadoutConfirmationPreview {
	t.Helper()
	activation := f.observe(t)
	if activation.Err != nil || activation.Token == nil {
		t.Fatalf("settled token unavailable: %+v", activation)
	}
	preview := must(PreviewLoadoutConfirmation(t.Context(), *activation.Token, f.location, f.state))
	if !preview.Applicable() {
		t.Fatalf("confirmation preview: %v", preview.Lifecycle().Failure())
	}
	return preview
}

func (f *activationFixture) assetPath(name string) string {
	return filepath.Join(f.root, f.spec.Assets[name].Path)
}

func (f *activationFixture) assertAsset(t *testing.T, name string) {
	t.Helper()
	asset := f.spec.Assets[name]
	path := filepath.Join(f.assetPath(name), asset.File)
	content, err := os.ReadFile(path)
	if err != nil || string(content) != asset.Text {
		t.Fatalf("asset %s = %q, %v", name, content, err)
	}
}

func TestLoadoutConfirmationRejectsReplacementTokenBeforeStoreIO(t *testing.T) {
	f := newActivationFixture(t)
	f.apply(t, "A")
	f.apply(t, "B")
	plan := f.confirmation(t)
	other := must(NewLoadoutLocation(f.location.Root(), "other", "local", f.location.SourcePath()))
	otherTarget := must(other.Installation(f.state))
	token := plan.Token()
	wrong := must(NewLoadoutActivationToken(token.BundleID(), otherTarget.ContextDigest(), token.ActivationID()))
	f.state.operations.Store(0)
	rejected := must(PreviewLoadoutConfirmation(t.Context(), wrong, f.location, f.state))
	wantFailure(t, rejected.Lifecycle().Err(), CodeConflict, tokenScopeConflict().Message, "")
	if calls := f.state.operations.Load(); calls != 0 {
		t.Fatalf("wrong-scope preview called the store %d times", calls)
	}
	plan.token = wrong
	result := ApplyLoadoutConfirmation(t.Context(), plan, LockOptions{})
	wantStatus(t, "wrong scope", result.Lifecycle, StatusFailed)
	wantFailure(t, result.Lifecycle.Err, CodeConflict, tokenScopeConflict().Message, "")
	wantFailure(t, result.Activation.Err, CodeConflict, tokenScopeConflict().Message, "")
	if calls := f.state.operations.Load(); calls != 0 {
		t.Fatalf("wrong-scope apply called the store %d times", calls)
	}
	state := f.observe(t)
	if state.Phase != LoadoutActivationPending || state.Token == nil || *state.Token != token {
		t.Fatalf("wrong-scope confirmation changed state: %+v", state)
	}
	f.assertAsset(t, "A")
}

func TestGenericApplyRejectsLoadoutPreviewsBeforeStoreIO(t *testing.T) {
	f := newActivationFixture(t)
	valid := f.preview(t, "A", AgentClaude, false)
	unavailable := f.preview(t, "A", AgentCodex, false)
	if unavailable.Diagnostic() == nil {
		t.Fatal("fixture unexpectedly exposes the Codex MCP slice")
	}
	for _, plan := range []*LoadoutPreview{valid, unavailable} {
		f.state.operations.Store(0)
		result := ApplyPreview(t.Context(), plan.Lifecycle(), LockOptions{})
		wantStatus(t, "generic source apply", result, StatusFailed)
		wantFailure(t, result.Err, CodeConflict, directLoadoutWrite, storeLocation(f.state))
		if calls := f.state.operations.Load(); calls != 0 {
			t.Fatalf("generic source apply called the store %d times", calls)
		}
	}
	wantStatus(t, "source apply", ApplyLoadout(t.Context(), valid, LockOptions{}).Lifecycle, StatusApplied)
	confirmation := f.confirmation(t)
	f.state.operations.Store(0)
	result := ApplyPreview(t.Context(), confirmation.Lifecycle(), LockOptions{})
	wantFailure(t, result.Err, CodeConflict, directLoadoutWrite, storeLocation(f.state))
	if calls := f.state.operations.Load(); calls != 0 {
		t.Fatalf("generic confirmation called the store %d times", calls)
	}
}

func TestLoadoutConfirmationPreservesSkillContainerEvidence(t *testing.T) {
	f := newActivationFixture(t)
	ctx := t.Context()
	entry := BundleEntry{Path: "SKILL.md", Data: []byte("---\nname: review\ndescription: Review the change\n---\nReview.\n")}
	skill := must(NewSkillArtifact("review", "review", must(NewTreeContent([]BundleEntry{entry}))))
	bundle := must(NewBundle(must(NewBundleIdentity("activation", "A")), []Artifact{skill}, nil, nil))
	plan := f.previewBundle(t, bundle, AgentClaude, false)
	wantStatus(t, "publish skill", ApplyLoadout(ctx, plan, LockOptions{}).Lifecycle, StatusApplied)
	skills := filepath.Join(f.location.SourcePath(), "skills")
	ref := ResourceRef{Destination: skills, Kind: ResourceSkillContainer}
	key := receiptKey(ref)
	before := storeValue(t, f.state, key)
	recorded, failed := storedReceipt(ctx, f.state, ref)
	if failed != nil || recorded == nil || len(recorded.createdDirectories) != 1 {
		t.Fatalf("created container receipt: %+v, %v", recorded, failed)
	}
	mode := must(os.Stat(skills)).Mode().Perm()
	if err := os.Chmod(skills, mode^0o040); err != nil {
		t.Fatal(err)
	}
	stale := f.confirmation(t)
	if err := os.Chmod(skills, mode^0o050); err != nil {
		t.Fatal(err)
	}
	rejected := ApplyLoadoutConfirmation(ctx, stale, LockOptions{})
	wantStatus(t, "confirmation with changed preimage", rejected.Lifecycle, StatusFailed)
	wantCode(t, "changed container preimage", rejected.Lifecycle.Err, CodeConcurrentChange)
	if rejected.Lifecycle.Err.Path != skills || !slices.Equal(storeValue(t, f.state, key), before) {
		t.Fatalf("changed container preimage: %v", rejected.Lifecycle.Err)
	}
	confirmed := ApplyLoadoutConfirmation(ctx, f.confirmation(t), LockOptions{})
	wantStatus(t, "confirm skill", confirmed.Lifecycle, StatusApplied)
	if confirmed.Activation.Phase != LoadoutActivationConfirmed || !slices.Equal(storeValue(t, f.state, key), before) {
		t.Fatalf("confirmed skill state: %+v", confirmed.Activation)
	}
	if err := os.Chmod(skills, mode); err != nil {
		t.Fatal(err)
	}
	removal := must(PreviewLoadoutRemoval(ctx, bundle.ID(), f.location, f.state, false))
	wantStatus(t, "remove skill", ApplyLoadout(ctx, removal, LockOptions{}).Lifecycle, StatusApplied)
	if exists(t, skills) {
		t.Fatal("removal left the originally created skills container")
	}
}

func interruptActivationCleanup(t *testing.T, f *activationFixture) LoadoutActivationToken {
	t.Helper()
	f.apply(t, "A")
	f.apply(t, "B")
	preview := f.confirmation(t)
	ctx := seams.With(t.Context(), faultAt(seams.IndexCompletion))
	result := ApplyLoadoutConfirmation(ctx, preview, LockOptions{})
	wantStatus(t, "interrupted cleanup", result.Lifecycle, StatusPartial)
	token := preview.Token()
	if result.Activation.Phase != LoadoutActivationCleanupPending || result.Activation.Token == nil ||
		*result.Activation.Token != token || !slices.Equal(result.Activation.RetainedAssets, []string{f.assetPath("common")}) {
		t.Fatalf("interrupted cleanup observation: %+v", result.Activation)
	}
	return token
}

func TestCompletedLoadoutRetirementLeavesForeignReplacementAlone(t *testing.T) {
	for _, action := range []string{"confirm", "recover", "update"} {
		t.Run(action, func(t *testing.T) {
			f := newActivationFixture(t)
			token := interruptActivationCleanup(t, f)
			replacement := f.assetPath("A")
			if err := os.Symlink(f.assetPath("foreign"), replacement); err != nil {
				t.Fatal(err)
			}
			switch action {
			case "confirm":
				result := ApplyLoadoutConfirmation(t.Context(), f.confirmation(t), LockOptions{})
				wantStatus(t, action, result.Lifecycle, StatusApplied)
			case "recover":
				result := must(RecoverLoadout(t.Context(), "activation", f.location, f.state, LockOptions{}))
				wantStatus(t, action, result.Lifecycle, StatusApplied)
			case "update":
				f.apply(t, "C")
			}
			if got := must(os.Readlink(replacement)); got != f.assetPath("foreign") {
				t.Fatalf("foreign replacement links to %q", got)
			}
			f.assertAsset(t, "foreign")
			state := f.observe(t)
			if state.Err != nil || state.Token == nil {
				t.Fatalf("settled observation: %+v", state)
			}
			if action == "update" {
				if state.Phase != LoadoutActivationPending || *state.Token == token ||
					!slices.Equal(state.RetainedAssets, []string{f.assetPath("common"), f.assetPath("B")}) {
					t.Fatalf("new activation: %+v", state)
				}
				f.assertAsset(t, "B")
				return
			}
			if state.Phase != LoadoutActivationConfirmed || *state.Token != token || len(state.RetainedAssets) != 0 {
				t.Fatalf("confirmed activation: %+v", state)
			}
			f.assertAsset(t, "B")
		})
	}
}

func TestCompletedLoadoutRetirementEvidenceStalesPreview(t *testing.T) {
	f := newActivationFixture(t)
	interruptActivationCleanup(t, f)
	preview := f.confirmation(t)
	evidence := preview.lifecycle.completed[0]
	replaced := evidence
	replaced.transactionID = newTransactionID()
	if failed := writeRecord(t.Context(), f.state, receiptKey(evidence.resource), replaced, &evidence); failed != nil {
		t.Fatal(failed)
	}
	result := ApplyLoadoutConfirmation(t.Context(), preview, LockOptions{})
	wantStatus(t, "receipt precondition", result.Lifecycle, StatusFailed)
	wantFailure(t, result.Lifecycle.Err, CodeConcurrentChange, "preview retirement evidence changed", f.assetPath("A"))
	if result.Activation.Phase != LoadoutActivationCleanupPending || result.Activation.Token == nil ||
		*result.Activation.Token != preview.Token() {
		t.Fatalf("rejected confirmation observed %+v", result.Activation)
	}
}

func TestLoadoutConfirmationRevalidatesReceiptAuthority(t *testing.T) {
	f := newActivationFixture(t)
	f.apply(t, "A")
	f.apply(t, "B")
	preview := f.confirmation(t)
	destination := f.assetPath("A")
	ref := ResourceRef{Destination: destination, Kind: ResourceTree}
	key := resourceKey(destination, "authority")
	deleted, err := f.state.Delete(t.Context(), key, encodeRecord(ref))
	if err != nil || !deleted {
		t.Fatalf("remove fixture authority: %v, %v", deleted, err)
	}
	result := ApplyLoadoutConfirmation(t.Context(), preview, LockOptions{})
	wantStatus(t, "changed authority", result.Lifecycle, StatusFailed)
	wantFailure(t, result.Lifecycle.Err, CodeInvalidState, invalidActivationClaim(destination).Message, destination)
	if result.Activation.Phase != LoadoutActivationPending || result.Activation.Token != nil {
		t.Fatalf("invalid authority observation: %+v", result.Activation)
	}
	f.assertAsset(t, "A")
}

func TestLoadoutConfirmationRecreatesMissingStaging(t *testing.T) {
	f := newActivationFixture(t)
	f.apply(t, "A")
	f.apply(t, "B")
	staging, ok := f.state.StagingDirectory()
	if !ok {
		t.Fatal("directory store has no staging path")
	}
	if err := os.Remove(staging); err != nil {
		t.Fatal(err)
	}
	preview := f.confirmation(t)
	result := ApplyLoadoutConfirmation(t.Context(), preview, LockOptions{})
	wantStatus(t, "confirmation with missing staging", result.Lifecycle, StatusApplied)
	if !must(os.Stat(staging)).IsDir() || exists(t, f.assetPath("A")) ||
		result.Activation.Phase != LoadoutActivationConfirmed || result.Activation.Token == nil ||
		*result.Activation.Token != preview.Token() {
		t.Fatalf("confirmation with missing staging: %+v", result.Activation)
	}
	f.assertAsset(t, "B")
}

func TestLoadoutConfirmationRespectsCancellationBoundaries(t *testing.T) {
	f := newActivationFixture(t)
	f.apply(t, "A")
	f.apply(t, "B")
	preview := f.confirmation(t)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	result := ApplyLoadoutConfirmation(ctx, preview, LockOptions{})
	wantStatus(t, "cancelled before admission", result.Lifecycle, StatusFailed)
	state := f.observe(t)
	if state.Phase != LoadoutActivationPending || state.Token == nil || *state.Token != preview.Token() {
		t.Fatalf("cancelled confirmation changed activation: %+v", state)
	}
	f.assertAsset(t, "A")
	ctx, cancel = context.WithCancel(t.Context())
	defer cancel()
	result = ApplyLoadoutConfirmation(seams.With(ctx, cancelAt(cancel, seams.ResourcePrecondition)), preview, LockOptions{})
	wantStatus(t, "cancelled before preparation", result.Lifecycle, StatusFailed)
	if !errors.Is(result.Lifecycle.Failure(), context.Canceled) || result.Activation.Phase != LoadoutActivationCleanupPending ||
		result.Activation.Token == nil || *result.Activation.Token != preview.Token() {
		t.Fatalf("confirmation cancelled before preparation: %+v", result)
	}
	f.assertAsset(t, "A")
	ctx, cancel = context.WithCancel(t.Context())
	defer cancel()
	settled := ApplyLoadoutConfirmation(seams.With(ctx, cancelAt(cancel, seams.ReceiptCommitted)), f.confirmation(t), LockOptions{})
	wantStatus(t, "cancelled after the receipt commit", settled.Lifecycle, StatusApplied)
	if settled.Activation.Phase != LoadoutActivationConfirmed || settled.Activation.Token == nil ||
		*settled.Activation.Token != preview.Token() {
		t.Fatalf("confirmation did not settle after receipt commit: %+v", settled.Activation)
	}
	f.assertAsset(t, "B")
}

func TestLoadoutCleanupRecoveryHonorsCancelledContext(t *testing.T) {
	f := newActivationFixture(t)
	token := interruptActivationCleanup(t, f)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	result := must(RecoverLoadout(ctx, "activation", f.location, f.state, LockOptions{}))
	wantStatus(t, "cancelled recovery", result.Lifecycle, StatusFailed)
	state := f.observe(t)
	if !errors.Is(result.Lifecycle.Failure(), context.Canceled) || state.Phase != LoadoutActivationCleanupPending ||
		state.Token == nil || *state.Token != token || !slices.Equal(state.RetainedAssets, []string{f.assetPath("common")}) {
		t.Fatalf("cancelled recovery: %+v, activation: %+v", result, state)
	}
	wantStatus(t, "retry recovery", must(RecoverLoadout(t.Context(), "activation", f.location, f.state, LockOptions{})).Lifecycle, StatusApplied)
	state = f.observe(t)
	if state.Phase != LoadoutActivationConfirmed || state.Token == nil || *state.Token != token {
		t.Fatalf("recovered activation: %+v", state)
	}
	f.assertAsset(t, "B")
}

func TestLoadoutActivationKeepsRetirementEvidenceOnSourceReadFailure(t *testing.T) {
	f := newActivationFixture(t)
	interruptActivationCleanup(t, f)
	ctx := t.Context()
	ref := ResourceRef{Destination: filepath.Join(f.location.SourcePath(), "mcp.toml"), Kind: ResourceDocument}
	receipt := replaceRecord(t, f.state, receiptKey(ref), []byte("truncated active receipt\n"))
	key := installationKey("activation", must(f.location.Installation(f.state)))
	before, present, err := f.state.Read(ctx, key)
	if err != nil || !present {
		t.Fatalf("read cleanup wrapper: %v, %v", present, err)
	}
	state := f.observe(t)
	wantCode(t, "damaged source receipt", state.Err, CodeInvalidState)
	if state.Phase != LoadoutActivationCleanupPending || state.Token != nil ||
		!slices.Equal(state.RetainedAssets, []string{f.assetPath("common")}) {
		t.Fatalf("cleanup observation after receipt damage: %+v", state)
	}
	if after, present, err := f.state.Read(ctx, key); err != nil || !present || !slices.Equal(after, before) {
		t.Fatalf("cleanup wrapper after inspection: %q, %v, %v", after, present, err)
	}
	replaceRecord(t, f.state, receiptKey(ref), receipt)
	wantStatus(t, "recover cleanup", must(RecoverLoadout(ctx, "activation", f.location, f.state, LockOptions{})).Lifecycle, StatusApplied)
}

func TestLoadoutConfirmationResultsAreDetachedFromPreview(t *testing.T) {
	f := newActivationFixture(t)
	ctx := t.Context()
	f.apply(t, "A")
	old := f.confirmation(t).Token()
	f.apply(t, "B")
	stale := must(PreviewLoadoutConfirmation(ctx, old, f.location, f.state))
	result := ApplyLoadoutConfirmation(ctx, stale, LockOptions{})
	wantStatus(t, "stale confirmation", result.Lifecycle, StatusFailed)
	const staleMessage = "Loadout activation token is stale"
	wantFailure(t, result.Lifecycle.Err, CodeConcurrentChange, staleMessage, "")
	result.Lifecycle.Err.Message = "caller annotated error"
	*result.Lifecycle.Observation.Target = InstallationTarget{}
	wantFailure(t, stale.Lifecycle().Err(), CodeConcurrentChange, staleMessage, "")
	if stale.Lifecycle().Target().Store() != f.state {
		t.Fatal("stale preview lost its store")
	}
	preview := f.confirmation(t)
	result = ApplyLoadoutConfirmation(ctx, preview, LockOptions{})
	wantStatus(t, "confirmation", result.Lifecycle, StatusApplied)
	*result.Lifecycle.Observation.Target = InstallationTarget{}
	if preview.Lifecycle().Target().Store() != f.state {
		t.Fatal("applied preview lost its store")
	}
	replay := must(PreviewLoadoutConfirmation(ctx, preview.Token(), f.location, preview.Lifecycle().Target().Store()))
	wantStatus(t, "replay detached confirmation", ApplyLoadoutConfirmation(ctx, replay, LockOptions{}).Lifecycle, StatusUnchanged)
}

func TestLoadoutConfirmationBusyCausesAreDetached(t *testing.T) {
	f := newActivationFixture(t)
	f.apply(t, "A")
	token := f.confirmation(t).Token()
	key := installationKey("activation", must(f.location.Installation(f.state)))
	held := holdLock(t, f.state, key)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	preview := must(PreviewLoadoutConfirmation(ctx, token, f.location, f.state))
	wantCode(t, "blocked preview", preview.Lifecycle().Err(), CodeBusy)
	if err := held.Unlock(); err != nil {
		t.Fatal(err)
	}
	result := ApplyLoadoutConfirmation(t.Context(), preview, LockOptions{})
	wantStatus(t, "apply blocked preview", result.Lifecycle, StatusFailed)
	for _, exposed := range []error{preview.Lifecycle().Failure(), result.Lifecycle.Failure()} {
		cause, ok := errors.AsType[*store.BusyError](exposed)
		if !ok || cause.Name != key || !errors.Is(exposed, store.ErrBusy) || !errors.Is(exposed, context.Canceled) {
			t.Fatalf("busy error chain for %s: %v", key, exposed)
		}
		cause.Name = "caller annotation"
	}
	saved, ok := errors.AsType[*store.BusyError](preview.Lifecycle().Failure())
	if !ok || saved.Name != key {
		t.Fatalf("saved preview busy cause: %v, want %s", saved, key)
	}
}

func TestLoadoutSourceRejectionDetachesStoreDiagnostics(t *testing.T) {
	f := newActivationFixture(t)
	st := hooked(f.state.Store)
	f.state.Store = st
	key := installationKey("activation", must(f.location.Installation(f.state)))
	path := filepath.Join(f.root, "state", "records")
	const message = "fixture store read failed"
	ioError := &store.IOError{Message: message, Path: path, Errno: syscall.EIO}
	readError := &fs.PathError{Op: "read", Path: path, Err: ioError}
	st.set(func(call storeCall) error {
		if call.op == opRead && !call.after && call.key == key {
			return readError
		}
		return nil
	})
	preview := f.preview(t, "A", AgentClaude, false)
	wantCode(t, "failed source preview", preview.Lifecycle().Err(), CodeIOError)
	result := ApplyLoadout(t.Context(), preview, LockOptions{})
	wantStatus(t, "reject source preview", result.Lifecycle, StatusFailed)
	for _, exposed := range []error{preview.Lifecycle().Failure(), result.Lifecycle.Failure(), result.Lifecycle.Observation.Failure()} {
		outer, pathOK := errors.AsType[*fs.PathError](exposed)
		inner, ioOK := errors.AsType[*store.IOError](exposed)
		if !pathOK || outer.Path != path || !ioOK || inner.Message != message || !errors.Is(exposed, syscall.EIO) {
			t.Fatalf("store read error chain: %v", exposed)
		}
		outer.Path = "caller annotation"
		inner.Message = "caller annotation"
	}
	outer, pathOK := errors.AsType[*fs.PathError](preview.Lifecycle().Failure())
	inner, ioOK := errors.AsType[*store.IOError](preview.Lifecycle().Failure())
	if !pathOK || outer.Path != path || !ioOK || inner.Message != message || readError.Path != path || ioError.Message != message {
		t.Fatalf("saved preview and store diagnostics: %v, %v, %v", outer, inner, readError)
	}
}

func TestLoadoutStandardWrappersSnapshotKnownCauses(t *testing.T) {
	for _, scenario := range []struct {
		name   string
		single bool
		wrap   func(error) error
	}{
		{"fmt single", true, func(cause error) error { return fmt.Errorf("wrapped: %w", cause) }},
		{"fmt multiple", false, func(cause error) error { return fmt.Errorf("wrapped: %w, %w", cause, syscall.EIO) }},
		{"join", false, func(cause error) error { return errors.Join(cause, syscall.EIO) }},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			f := newActivationFixture(t)
			ctx := t.Context()
			f.apply(t, "A")
			token := f.confirmation(t).Token()
			st := hooked(f.state.Store)
			f.state.Store = st
			key := installationKey("activation", must(f.location.Installation(f.state)))
			busy := store.NewBusyError(key, errors.Join(context.Canceled, syscall.EIO))
			wrapped := scenario.wrap(busy)
			message := wrapped.Error()
			st.set(func(call storeCall) error {
				if call.op == opRead && !call.after && call.key == key {
					return wrapped
				}
				return nil
			})
			source := f.preview(t, "A", AgentClaude, false)
			confirmation := must(PreviewLoadoutConfirmation(ctx, token, f.location, f.state))
			sourceResult := ApplyLoadout(ctx, source, LockOptions{}).Lifecycle
			confirmationResult := ApplyLoadoutConfirmation(ctx, confirmation, LockOptions{})
			st.clear()
			wantStatus(t, "blocked source", sourceResult, StatusFailed)
			wantStatus(t, "blocked confirmation", confirmationResult.Lifecycle, StatusFailed)
			for _, exposed := range []*TargetError{source.Lifecycle().Err(), confirmation.Lifecycle().Err(),
				sourceResult.Err, sourceResult.Observation.Err, confirmationResult.Lifecycle.Err,
				confirmationResult.Lifecycle.Observation.Err, confirmationResult.Activation.Err} {
				wantFailure(t, exposed, CodeBusy, message, "")
				children := exposed.Unwrap()
				if len(children) != 1 || any(children[0]) == any(wrapped) || children[0].Error() != message ||
					(errors.Unwrap(children[0]) != nil) != scenario.single {
					t.Fatalf("wrapped error chain: %v", children)
				}
				cause, ok := errors.AsType[*store.BusyError](exposed)
				if !ok || cause.Name != key || !errors.Is(exposed, wrapped) || !errors.Is(exposed, store.ErrBusy) ||
					!errors.Is(exposed, context.Canceled) || !errors.Is(exposed, syscall.EIO) {
					t.Fatalf("wrapped busy diagnostic: %v", exposed)
				}
				exposed.Message = "caller annotation"
				cause.Name = "caller annotation"
			}
			for _, preview := range []*LifecyclePreview{source.Lifecycle(), confirmation.Lifecycle()} {
				failed := preview.Err()
				wantFailure(t, failed, CodeBusy, message, "")
				cause, ok := errors.AsType[*store.BusyError](failed)
				if !ok || cause.Name != key || !errors.Is(failed, wrapped) {
					t.Fatalf("saved preview diagnostic: %v", failed)
				}
			}
			if busy.Name != key || wrapped.Error() != message {
				t.Fatalf("original store diagnostic: %v", wrapped)
			}
		})
	}
}

func TestLoadoutConfirmationNegativeTimeoutDetachesDiagnostics(t *testing.T) {
	f := newActivationFixture(t)
	f.apply(t, "A")
	result := ApplyLoadoutConfirmation(t.Context(), f.confirmation(t), LockOptions{LockTimeout: -time.Second})
	wantStatus(t, "confirmation with negative timeout", result.Lifecycle, StatusFailed)
	const message = "lock timeout must be finite and nonnegative"
	for _, exposed := range []*TargetError{result.Lifecycle.Err, result.Lifecycle.Observation.Err, result.Activation.Err} {
		wantFailure(t, exposed, CodeInvalidState, message, "")
		cause, ok := errors.AsType[*ValueError](exposed)
		if !ok || cause.Message != message {
			t.Fatalf("timeout cause: %v", cause)
		}
		exposed.Message = "caller annotation"
		cause.Message = "caller annotation"
	}
}

func TestGoLoadoutResultPositionalLiteral(t *testing.T) {
	location := must(NewLoadoutLocation("/loadout", "default", "local", "/loadout/source"))
	result := LoadoutResult{location, InstallationResult{Status: StatusUnchanged}}
	if result.Location != location || !result.SyncRequired() {
		t.Fatalf("source result = %+v", result)
	}
}

func TestLoadoutIndexEnumerationIgnoresNonIndexKeys(t *testing.T) {
	f := newActivationFixture(t)
	ctx := t.Context()
	key := "index/activation/host-metadata"
	data := []byte("host metadata\n")
	if written, err := f.state.Write(ctx, key, data, store.Absent()); err != nil || !written {
		t.Fatalf("write host metadata: %v, %v", written, err)
	}
	f.apply(t, "A")
	if got, present, err := f.state.Read(ctx, key); err != nil || !present || !slices.Equal(got, data) {
		t.Fatalf("read host metadata: %q, %v, %v", got, present, err)
	}
	key = "index/activation/" + strings.Repeat("0", 64)
	if written, err := f.state.Write(ctx, key, data, store.Absent()); err != nil || !written {
		t.Fatalf("seed malformed index: %v, %v", written, err)
	}
	plan := f.preview(t, "B", AgentClaude, false)
	wantCode(t, "malformed index", plan.Lifecycle().Err(), CodeInvalidState)
}

func TestGenericPreviewFencesNewLoadoutScope(t *testing.T) {
	f := newActivationFixture(t)
	ctx, bundle := t.Context(), f.bundle("A")
	plan := f.preview(t, "A", AgentClaude, false)
	selected := plan.Lifecycle()
	loadout, rendered := selected.Target(), selected.Rendered()
	legacy := must(Sync(ctx, bundle, rendered, loadout, SyncOptions{}))
	wantStatus(t, "legacy source", legacy, StatusApplied)
	direct := must(NewInstallationTarget(f.state, map[string]string{"fixture": "direct"}, nil))
	wantStatus(t, "legacy direct scope", must(Sync(ctx, bundle, rendered, direct, SyncOptions{})), StatusApplied)
	stale := must(PreviewRemoval(ctx, bundle.ID(), direct, false))
	if !stale.Applicable() {
		t.Fatalf("legacy direct removal: %v", stale.Failure())
	}
	f.apply(t, "A")
	wantFailure(t, ApplyPreview(ctx, stale, LockOptions{}).Err, CodeConcurrentChange,
		"preview Loadout ownership changed", storeLocation(f.state))
	blocked := must(Remove(ctx, bundle.ID(), direct, RemoveOptions{}))
	if blocked.Err == nil || blocked.Err.Code != CodeConflict || blocked.Err.Message != loadoutScopeOwned {
		t.Fatalf("direct removal across wrapped scope: %+v", blocked)
	}
	f.assertAsset(t, "A")

	ordinary := must(NewInstallationTarget(f.state, map[string]string{"fixture": "ordinary"}, nil))
	path := filepath.Join(f.root, "ordinary.txt")
	content := must(NewFileContent([]byte("ordinary\n"), ModeReadable))
	artifact := must(NewRenderedArtifact(RenderedArtifactParams{
		ID: loadoutScopePrefix(loadout) + "ordinary", Family: FamilyMCP, Destination: path, Content: content,
	}))
	input := must(NewRenderedBundle([]RenderedArtifact{artifact}, nil, nil, nil))
	wantStatus(t, "ordinary prefix-shaped ID", must(Sync(ctx, bundle, input, ordinary, SyncOptions{})), StatusApplied)
	if data := must(os.ReadFile(path)); string(data) != "ordinary\n" {
		t.Fatalf("ordinary file = %q", data)
	}
}

func (f *activationFixture) withRoute(t *testing.T) {
	t.Helper()
	name := "home/setup/loadout.toml"
	loadoutFixtureFile(t, f.root, name, f.spec.Files[name]+"instructions = []\n")
}

func (f *activationFixture) withSettings(version, assetVersion, text string, mode DependencyMode) *Bundle {
	base := f.bundle(assetVersion)
	identity := must(NewBundleIdentity(base.ID(), version))
	setting := must(NewInstructionArtifact("settings", text))
	dependencies := base.Dependencies()
	if mode != "" {
		dependencies = append(dependencies, must(NewDependency("common", "settings", mode)))
	}
	return must(NewBundle(identity, append(base.Artifacts(), setting), base.Assets(), dependencies))
}

func TestLoadoutHeldRuntimePreservesMutableDependency(t *testing.T) {
	f := newActivationFixture(t)
	f.withRoute(t)
	publish := func(version, asset string) {
		t.Helper()
		bundle := f.withSettings(version, asset, "original\n", DependencyRevision)
		p := f.previewBundle(t, bundle, AgentClaude, false)
		wantStatus(t, "publish "+version, ApplyLoadout(t.Context(), p, LockOptions{}).Lifecycle, StatusApplied)
	}
	publish("A", "A")
	changed := f.withSettings("B", "A", "would change\n", DependencyRevision)
	refused := f.previewBundle(t, changed, AgentClaude, false).Diagnostic()
	if refused == nil || refused.Code != "mutable-runtime-dependency" || refused.Message != mutableRequirement {
		t.Fatalf("same-path dependency edit: %+v", refused)
	}
	publish("B", "B")
	before := f.observe(t)
	if before.Token == nil || !slices.Contains(before.RetainedAssets, f.assetPath("common")) {
		t.Fatalf("common asset is not held: %+v", before)
	}
	for _, mode := range []DependencyMode{"", DependencyStableReference} {
		bundle := f.withSettings("C", "C", "original\n", mode)
		preview := f.previewBundle(t, bundle, AgentClaude, false)
		issue := preview.Diagnostic()
		if issue == nil || issue.Code != "mutable-runtime-dependency" || issue.Path != refused.Path {
			t.Fatalf("changed dependency mode %q: %+v", mode, issue)
		}
		wantFailure(t, ApplyLoadout(t.Context(), preview, LockOptions{}).Lifecycle.Err, CodeUnsupported, mutableRequirement, issue.Path)
	}
	if after := f.observe(t); after.Token == nil || *after.Token != *before.Token {
		t.Fatalf("refused edit changed activation: %+v", after)
	}
}

func TestLoadoutStableRouteChangesWhileDependentIsUnheld(t *testing.T) {
	f := newActivationFixture(t)
	f.withRoute(t)
	preview := func(version, assetVersion, text string) *LoadoutPreview {
		return f.previewBundle(t, f.withSettings(version, assetVersion, text, DependencyStableReference), AgentClaude, false)
	}
	wantStatus(t, "install", ApplyLoadout(t.Context(), preview("A", "A", "original\n"), LockOptions{}).Lifecycle, StatusApplied)
	wantStatus(t, "update stable route", ApplyLoadout(t.Context(), preview("B", "A", "route B\n"), LockOptions{}).Lifecycle, StatusApplied)
	if current := f.observe(t); current.Err != nil || current.Token == nil || len(current.RetainedAssets) != 0 {
		t.Fatalf("stable route unexpectedly held the runtime: %+v", current)
	}
	wantStatus(t, "publish new runtime", ApplyLoadout(t.Context(), preview("C", "C", "route B\n"), LockOptions{}).Lifecycle, StatusApplied)
	refused := preview("D", "C", "would change\n")
	issue := refused.Diagnostic()
	if issue == nil || issue.Code != "mutable-runtime-dependency" {
		t.Fatalf("held stable dependency edit: %+v", issue)
	}
	if data := must(os.ReadFile(issue.Path)); string(data) != "route B\n" {
		t.Fatalf("stable route = %q", data)
	}
}

func TestLoadoutConfirmationReportsBusyWithoutMixedObservation(t *testing.T) {
	f := newActivationFixture(t)
	f.apply(t, "A")
	f.apply(t, "B")
	preview := f.confirmation(t)
	started, release := make(chan struct{}), make(chan struct{})
	result := make(chan LoadoutConfirmationResult, 1)
	hooks := &seams.Hooks{Observe: func(event seams.Event) {
		if event.Kind == seams.KindBoundary && event.Boundary == seams.ResourcePrecondition {
			close(started)
			<-release
		}
	}}
	go func() {
		result <- ApplyLoadoutConfirmation(seams.With(t.Context(), hooks), preview, LockOptions{})
	}()
	defer func() {
		close(release)
		select {
		case finished := <-result:
			wantStatus(t, "released confirmation", finished.Lifecycle, StatusApplied)
			if finished.Activation.Phase != LoadoutActivationConfirmed || finished.Activation.Token == nil ||
				*finished.Activation.Token != preview.Token() {
				t.Errorf("released confirmation: %+v", finished)
			}
		case <-time.After(10 * time.Second):
			t.Error("confirmation did not settle after release")
		}
	}()
	select {
	case <-started:
	case <-time.After(10 * time.Second):
		t.Fatal("confirmation did not reach its admitted retirement")
	}
	competing := ApplyLoadoutConfirmation(t.Context(), preview, LockOptions{})
	wantStatus(t, "competing confirmation", competing.Lifecycle, StatusFailed)
	wantFailure(t, competing.Lifecycle.Err, CodeConcurrentChange, "installation index changed", storeLocation(f.state))
	if competing.Lifecycle.Observation.Err == nil || competing.Lifecycle.Observation.Err.Code != CodeBusy ||
		competing.Activation.Err == nil || competing.Activation.Err.Code != CodeBusy ||
		competing.Activation.Err.Message != competing.Lifecycle.Observation.Err.Message || competing.Activation.Token != nil {
		t.Fatalf("competing observations: %+v", competing)
	}
	busy := f.observe(t)
	if busy.Err == nil || busy.Err.Code != CodeBusy || busy.Token != nil {
		t.Fatalf("inspection while cleanup holds locks: %+v", busy)
	}
}

func TestLoadoutSourceInspectionChecksActiveScopeAttribution(t *testing.T) {
	f := newActivationFixture(t)
	f.apply(t, "A")
	f.apply(t, "B")
	ctx := t.Context()
	ref := ResourceRef{Destination: f.assetPath("common"), Kind: ResourceTree}
	previous, failed := storedReceipt(ctx, f.state, ref)
	if failed != nil || previous == nil {
		t.Fatalf("shared asset receipt: %v", failed)
	}
	replaced := *previous
	replaced.claims = slices.Clone(previous.claims)
	replaced.claims[0].artifactID = "different-scope"
	if failed := writeRecord(ctx, f.state, receiptKey(ref), replaced, previous); failed != nil {
		t.Fatal(failed)
	}
	source := must(InspectLoadout(ctx, "activation", f.location, f.state))
	if source.Current || source.Version != "B" {
		t.Fatalf("source with altered scope attribution: %+v", source)
	}
	activation := f.observe(t)
	wantFailure(t, activation.Err, CodeInvalidState, invalidActivationClaim(ref.Destination).Message, ref.Destination)
	if activation.Token != nil || activation.Phase != LoadoutActivationPending {
		t.Fatalf("activation with altered scope attribution: %+v", activation)
	}
}

func TestLoadoutSourceInspectionChecksActiveAuthority(t *testing.T) {
	for _, test := range []struct {
		name, path string
		kind       ResourceKind
		current    bool
	}{
		{name: "active", path: "mcp.toml", kind: ResourceDocument},
		{name: "retained-only", path: "A", kind: ResourceTree, current: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			f := newActivationFixture(t)
			f.apply(t, "A")
			f.apply(t, "B")
			ctx := t.Context()
			path := filepath.Join(f.location.SourcePath(), test.path)
			if test.kind == ResourceTree {
				path = f.assetPath(test.path)
			}
			ref := ResourceRef{Destination: path, Kind: test.kind}
			key := resourceKey(path, "authority")
			if deleted, err := f.state.Delete(ctx, key, encodeRecord(ref)); err != nil || !deleted {
				t.Fatalf("delete authority: %v, %v", deleted, err)
			}
			source := must(InspectLoadout(ctx, "activation", f.location, f.state))
			if source.Current != test.current || source.Version != "B" {
				t.Fatalf("inspect source: %+v", source)
			}
			i := slices.IndexFunc(source.Resources, func(item ResourceObservation) bool { return item.Destination == path })
			if test.current {
				if i >= 0 {
					t.Fatalf("source reports retained-only path %q", path)
				}
			} else {
				if i < 0 {
					t.Fatalf("no source observation for %q", path)
				}
				wantFailure(t, source.Resources[i].Err, CodeInvalidState, invalidActivationClaim(path).Message, path)
			}
			wantFailure(t, f.observe(t).Err, CodeInvalidState, invalidActivationClaim(path).Message, path)
		})
	}
}

func TestMalformedLoadoutSourceReportsModifiedAtItsDestination(t *testing.T) {
	f := newActivationFixture(t)
	f.apply(t, "A")
	token := f.confirmation(t).Token()
	path := "home/setup/mcp.toml"
	loadoutFixtureFile(t, f.root, path, "[malformed\n")
	expectedPath := filepath.Join(f.root, path)
	observation := f.observe(t)
	wantFailure(t, observation.Err, CodeModified, "Loadout activation requires intact owned content", expectedPath)
	if observation.Phase != LoadoutActivationPending || observation.Token != nil {
		t.Fatalf("malformed source observation: %+v", observation)
	}
	plan := must(PreviewLoadoutConfirmation(t.Context(), token, f.location, f.state))
	wantFailure(t, plan.Lifecycle().Err(), CodeModified, observation.Err.Message, expectedPath)
}

func TestSameGenerationLoadoutRepairFencesTheOldToken(t *testing.T) {
	f := newActivationFixture(t)
	f.apply(t, "A")
	original := f.confirmation(t).Token()
	path := "home/setup/mcp.toml"
	data := must(os.ReadFile(filepath.Join(f.root, path)))
	edited := strings.Replace(string(data), "fixture-review", "locally-edited", 1)
	if edited == string(data) {
		t.Fatal("fixture is missing its owned command")
	}
	loadoutFixtureFile(t, f.root, path, edited)
	repaired := ApplyLoadout(t.Context(), f.preview(t, "A", AgentClaude, true), LockOptions{})
	wantStatus(t, "repair source", repaired.Lifecycle, StatusApplied)
	if restored := must(os.ReadFile(filepath.Join(f.root, path))); string(restored) != string(data) {
		t.Fatalf("restored source = %q", restored)
	}
	current := f.observe(t)
	if current.Token == nil || *current.Token == original || current.Phase != LoadoutActivationPending {
		t.Fatalf("repair did not create a new activation: %+v", current)
	}
	old := must(PreviewLoadoutConfirmation(t.Context(), original, f.location, f.state))
	wantFailure(t, old.Lifecycle().Err(), CodeConcurrentChange, "Loadout activation token is stale", "")
}
