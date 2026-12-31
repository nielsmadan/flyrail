//go:build darwin || linux

package flyrail

import (
	"context"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"

	"github.com/google/go-cmp/cmp"

	"github.com/nielsmadan/flyrail/go/flyrail/store"
	"github.com/nielsmadan/flyrail/go/internal/seams"
)

type skillSource struct {
	home   string
	source string
	skills string
	st     store.Store
}

func skillDocument(name, version string) string {
	return "---\nname: " + name + "\ndescription: Version " + version + "\n---\n"
}

func newSkillSource(t *testing.T) skillSource {
	t.Helper()
	root := tempRoot(t)
	source := filepath.Join(root, "source")
	loadoutFixtureFile(t, root, "home/.config/loadout/config.toml", "source='{root}/source'\n")
	loadoutFixtureFile(t, root, "source/loadout.toml", "[[source]]\nname='local'\npath='.'\n[claude]\n")
	return skillSource{
		home: filepath.Join(root, "home"), source: source, skills: filepath.Join(source, "skills"),
		st: openStore(t, filepath.Join(root, "state")),
	}
}

func newSkillNeighborhood(t *testing.T) skillSource {
	t.Helper()
	s := newSkillSource(t)
	plant(t, s.skills, map[string]any{
		"dangling":          map[string]any{"link": "missing"},
		"neighbor/SKILL.md": skillDocument("neighbor", "1"),
		"neighbor/dangling": map[string]any{"link": "missing"},
	})
	return s
}

func (s skillSource) preview(t *testing.T, identifier, version string, names ...string) *LoadoutPreview {
	t.Helper()
	artifacts := make([]Artifact, 0, len(names))
	for _, name := range names {
		tree := must(NewTreeContent([]BundleEntry{{Path: "SKILL.md", Data: []byte(skillDocument(name, version))}}))
		artifacts = append(artifacts, must(NewSkillArtifact(name, name, tree)))
	}
	bundle := must(NewBundle(must(NewBundleIdentity(identifier, version)), artifacts, nil, nil))
	found := must(DiscoverLoadout(s.home, "", nil))
	if found.Setup == nil {
		t.Fatalf("discover: %+v", found.Diagnostic)
	}
	selected := must(found.Setup.Select("local", []Agent{AgentClaude}, false))
	return must(PreviewLoadout(t.Context(), bundle, selected, s.st, LoadoutOptions{Platform: PlatformLinux}))
}

func (s skillSource) install(t *testing.T, identifier, version string, names ...string) LoadoutLocation {
	t.Helper()
	proposal := s.preview(t, identifier, version, names...)
	wantStatus(t, "install "+identifier+" "+version, ApplyLoadout(t.Context(), proposal, LockOptions{}).Lifecycle, StatusApplied)
	return proposal.Location()
}

func (s skillSource) withdraw(ctx context.Context, t *testing.T, identifier string, location LoadoutLocation) InstallationResult {
	t.Helper()
	return ApplyLoadout(ctx, must(PreviewLoadoutRemoval(t.Context(), identifier, location, s.st, false)), LockOptions{}).Lifecycle
}

func skillEvidence(t *testing.T, root string) map[string]entrySignature {
	t.Helper()
	var names []string
	err := filepath.WalkDir(root, func(path string, _ fs.DirEntry, err error) error {
		if err == nil && path != root {
			names = append(names, must(filepath.Rel(root, path)))
		}
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return signaturesOf(t, root, names)
}

func wantSkillEvidence(t *testing.T, label string, want, got map[string]entrySignature) {
	t.Helper()
	if diff := cmp.Diff(want, got); diff != "" {
		t.Fatalf("%s: neighboring entries (-want +got):\n%s", label, diff)
	}
}

func TestLoadoutLifecycleLeavesNeighboringSkillsAndLinksAlone(t *testing.T) {
	t.Parallel()
	s := newSkillNeighborhood(t)
	before, container := skillEvidence(t, s.skills), signatureOf(t, s.skills).Inode
	var location LoadoutLocation
	for _, version := range []string{"1", "2"} {
		location = s.install(t, "toolbox", version, "probe")
		if got := readText(t, filepath.Join(s.skills, "probe", "SKILL.md")); got != skillDocument("probe", version) {
			t.Fatalf("installed skill = %q", got)
		}
		neighbors := skillEvidence(t, s.skills)
		for name := range neighbors {
			if strings.HasPrefix(name, "probe") {
				delete(neighbors, name)
			}
		}
		wantSkillEvidence(t, "version "+version, before, neighbors)
	}
	wantStatus(t, "remove", s.withdraw(t.Context(), t, "toolbox", location), StatusApplied)
	wantSkillEvidence(t, "remove", before, skillEvidence(t, s.skills))
	if got := signatureOf(t, s.skills).Inode; got != container {
		t.Errorf("container inode = %d, want %d", got, container)
	}
}

func TestLoadoutRefusesALinkAtTheSelectedSkill(t *testing.T) {
	t.Parallel()
	s := newSkillNeighborhood(t)
	probe := filepath.Join(s.skills, "probe")
	if err := os.Symlink("neighbor", probe); err != nil {
		t.Fatal(err)
	}
	before := skillEvidence(t, s.source)
	proposal := s.preview(t, "toolbox", "1", "probe")
	if proposal.Applicable() {
		t.Fatal("the preview is applicable")
	}
	result := ApplyLoadout(t.Context(), proposal, LockOptions{}).Lifecycle
	wantCode(t, "apply", result.Err, CodeUnsafePath)
	if result.Err.Path != probe {
		t.Errorf("path = %s, want %s", result.Err.Path, probe)
	}
	wantSkillEvidence(t, "apply", before, skillEvidence(t, s.source))
}

func TestInstallationsInOneSkillContainerLeaveEachOtherAlone(t *testing.T) {
	t.Parallel()
	s := newSkillNeighborhood(t)
	first := s.install(t, "first", "1", "alpha")
	before := skillEvidence(t, s.skills)
	s.install(t, "second", "1", "beta")
	second := s.install(t, "second", "2", "beta")
	if observed := must(InspectLoadout(t.Context(), "first", first, s.st)); !observed.Current || observed.Err != nil {
		t.Errorf("first installation = %+v", observed)
	}
	wantStatus(t, "remove second", s.withdraw(t.Context(), t, "second", second), StatusApplied)
	wantSkillEvidence(t, "remove second", before, skillEvidence(t, s.skills))
	wantStatus(t, "remove first", s.withdraw(t.Context(), t, "first", first), StatusApplied)
}

func TestInspectionReportsAnotherOwnersDamagedSkillAsModified(t *testing.T) {
	t.Parallel()
	s := newSkillNeighborhood(t)
	first := s.install(t, "first", "1", "alpha")
	s.install(t, "second", "1", "beta")
	beta := filepath.Join(s.skills, "beta")
	if err := os.RemoveAll(beta); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("neighbor", beta); err != nil {
		t.Fatal(err)
	}
	observed := must(InspectLoadout(t.Context(), "first", first, s.st))
	if observed.Err != nil {
		t.Fatalf("inspection = %v", observed.Err)
	}
	statuses := map[string]EditStatus{}
	for _, resource := range observed.Resources {
		if resource.Err != nil {
			t.Errorf("resource %s = %v", resource.Destination, resource.Err)
		}
		if resource.Destination == s.skills {
			for _, claim := range resource.Claims {
				statuses[claim.BundleID] = claim.Status
			}
		}
	}
	if diff := cmp.Diff(map[string]EditStatus{"first": EditCurrent, "second": EditModified}, statuses); diff != "" {
		t.Errorf("claim statuses (-want +got):\n%s", diff)
	}
}

func TestInterruptionBetweenTwoSkillsRestoresBothUnderOneReceipt(t *testing.T) {
	t.Parallel()
	s := newSkillNeighborhood(t)
	location := s.install(t, "toolbox", "1", "alpha", "beta")
	ref := ResourceRef{Destination: s.skills, Kind: ResourceSkillContainer}
	before, recorded := skillEvidence(t, s.skills), storeValue(t, s.st, receiptKey(ref))
	update := s.preview(t, "toolbox", "2", "alpha", "beta")
	beta := filepath.Join(s.skills, "beta")
	hooks := crashWhen(func(event seams.Event) bool { return event.Destination == beta && !event.Done })
	interrupted(t, func() { ApplyLoadout(seams.With(t.Context(), hooks), update, LockOptions{}) })
	if got := readText(t, filepath.Join(s.skills, "alpha", "SKILL.md")); got != skillDocument("alpha", "2") {
		t.Fatalf("alpha = %q", got)
	}
	recordedJournal, failed := readJournal(t.Context(), s.st, ref)
	mustSucceed(t, failed)
	if _, ok := recordedJournal.(subtreeJournal); !ok || exists(t, beta) {
		t.Fatalf("interrupted journal = %T, beta present %v", recordedJournal, exists(t, beta))
	}
	late := filepath.Join(s.skills, "late")
	if err := os.Symlink("missing", late); err != nil {
		t.Fatal(err)
	}
	recovered := must(RecoverLoadout(t.Context(), "toolbox", location, s.st, LockOptions{}))
	wantStatus(t, "recover", recovered.Lifecycle, StatusApplied)
	if err := os.Remove(late); err != nil {
		t.Fatal(err)
	}
	wantSkillEvidence(t, "recover", before, skillEvidence(t, s.skills))
	if !slices.Equal(storeValue(t, s.st, receiptKey(ref)), recorded) {
		t.Error("recovery changed the receipt")
	}
	s.install(t, "toolbox", "2", "alpha", "beta")
}

func TestRecoveryAfterTheCommitLeavesAReplacedContainerAlone(t *testing.T) {
	t.Parallel()
	s := newSkillSource(t)
	location := s.install(t, "toolbox", "1", "probe")
	ref := ResourceRef{Destination: s.skills, Kind: ResourceSkillContainer}
	hooks := crashWhen(func(event seams.Event) bool {
		return event.Boundary == seams.ReceiptCommitted && !exists(t, filepath.Join(s.skills, "probe"))
	})
	interrupted(t, func() { s.withdraw(seams.With(t.Context(), hooks), t, "toolbox", location) })
	outside := filepath.Join(s.source, "elsewhere")
	mkdir(t, outside)
	if err := os.Remove(s.skills); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, s.skills); err != nil {
		t.Fatal(err)
	}
	result := must(RecoverLoadout(t.Context(), "toolbox", location, s.st, LockOptions{})).Lifecycle
	wantCode(t, "recover", result.Err, CodeUnsafePath)
	if got := must(os.Readlink(s.skills)); got != outside || !exists(t, outside) {
		t.Errorf("container link = %s", got)
	}
	if hasRecord(t, s.st, journalKey(ref)) || hasRecord(t, s.st, preparationKey(ref)) {
		t.Error("the committed transaction was not finished")
	}
	if err := os.Remove(s.skills); err != nil {
		t.Fatal(err)
	}
	again := must(RecoverLoadout(t.Context(), "toolbox", location, s.st, LockOptions{})).Lifecycle
	if again.Err != nil {
		t.Errorf("recovery without the container = %v", again.Err)
	}
}

func TestPublicationStopsWhenTheContainerBecomesALink(t *testing.T) {
	t.Parallel()
	s := newSkillSource(t)
	mkdir(t, s.skills)
	outside, moved := filepath.Join(s.source, "outside"), filepath.Join(s.source, "moved")
	mkdir(t, outside)
	update := s.preview(t, "toolbox", "1", "alpha", "beta")
	hooks := &seams.Hooks{Observe: func(event seams.Event) {
		if event.Boundary != seams.NextMove {
			return
		}
		rename(t, s.skills, moved)
		if err := os.Symlink(outside, s.skills); err != nil {
			t.Fatal(err)
		}
	}}
	result := ApplyLoadout(seams.With(t.Context(), hooks), update, LockOptions{}).Lifecycle
	index := slices.IndexFunc(result.Resources, func(item ResourceResult) bool { return item.Resource.Destination == s.skills })
	if index < 0 || result.Resources[index].Status != StatusIncomplete {
		t.Fatalf("result = %+v", result)
	}
	if diff := cmp.Diff([]string{"alpha"}, directoryNames(t, moved)); diff != "" {
		t.Errorf("moved container (-want +got):\n%s", diff)
	}
	if diff := cmp.Diff([]string{}, directoryNames(t, outside)); diff != "" {
		t.Errorf("link target (-want +got):\n%s", diff)
	}
}

type journalRefusingStore struct{ store.Store }

func (s *journalRefusingStore) Write(ctx context.Context, key string, value []byte, expected store.Expected) (bool, error) {
	if strings.Contains(string(value), `"type":"SubtreeJournal"`) {
		return false, &store.IOError{Message: "[Errno 28] No space left on device", Errno: syscall.ENOSPC}
	}
	return s.Store.Write(ctx, key, value, expected)
}

func TestFailedJournalWriteLeavesNoTransactionData(t *testing.T) {
	t.Parallel()
	s := newSkillSource(t)
	s.st = &journalRefusingStore{Store: s.st}
	result := ApplyLoadout(t.Context(), s.preview(t, "toolbox", "1", "alpha", "beta"), LockOptions{}).Lifecycle
	if result.Err == nil || result.Err.Errno != syscall.ENOSPC {
		t.Fatalf("apply = %+v", result.Err)
	}
	if exists(t, s.skills) || hasRecord(t, s.st, preparationKey(ResourceRef{Destination: s.skills, Kind: ResourceSkillContainer})) {
		t.Error("the failed preparation left its record or the container")
	}
	staging, _ := s.st.StagingDirectory()
	if diff := cmp.Diff([]string{}, directoryNames(t, staging)); diff != "" {
		t.Errorf("staging directory (-want +got):\n%s", diff)
	}
}

func TestInterruptedRollbackResumesBesideANewContainer(t *testing.T) {
	t.Parallel()
	s := newSkillSource(t)
	ref := ResourceRef{Destination: s.skills, Kind: ResourceSkillContainer}
	proposal := s.preview(t, "toolbox", "1", "probe")
	publication := crashWhen(func(event seams.Event) bool {
		return event.Kind == seams.KindRename && !event.Done && event.Destination == filepath.Join(s.skills, "probe")
	})
	interrupted(t, func() { ApplyLoadout(seams.With(t.Context(), publication), proposal, LockOptions{}) })
	deletion := crashWhen(func(event seams.Event) bool {
		return event.Kind == seams.KindUnlink && parentIs(event.Path, "subtree-0")
	})
	interrupted(t, func() {
		_, _ = RecoverLoadout(seams.With(t.Context(), deletion), "toolbox", proposal.Location(), s.st, LockOptions{})
	})
	if exists(t, s.skills) {
		t.Fatal("the interrupted rollback kept the created container")
	}
	mkdir(t, s.skills)
	recovered := must(RecoverLoadout(t.Context(), "toolbox", proposal.Location(), s.st, LockOptions{})).Lifecycle
	wantStatus(t, "recover", recovered, StatusApplied)
	if hasRecord(t, s.st, journalKey(ref)) || hasRecord(t, s.st, preparationKey(ref)) {
		t.Error("the rollback was not finished")
	}
	if diff := cmp.Diff([]string{}, directoryNames(t, s.skills)); diff != "" {
		t.Errorf("new container (-want +got):\n%s", diff)
	}
}

func TestPublicationRechecksEachCreatedDirectory(t *testing.T) {
	cases := map[string]func(t *testing.T, source, destination, moved, outside string){
		"parent": func(t *testing.T, _, destination, moved, outside string) {
			rename(t, destination, moved)
			if err := os.Symlink(outside, destination); err != nil {
				t.Fatal(err)
			}
		},
		"staged": func(t *testing.T, source, _, moved, _ string) {
			staged := filepath.Join(filepath.Dir(source), "directory-2")
			rename(t, staged, moved)
			mkdir(t, staged)
		},
	}
	for name, replace := range cases {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			base := tempRoot(t)
			root, outside, moved := filepath.Join(base, "skills"), filepath.Join(base, "outside"), filepath.Join(base, "moved")
			mkdir(t, outside)
			hooks := &seams.Hooks{Observe: func(event seams.Event) {
				if event.Kind == seams.KindRename && event.Done && event.Destination == filepath.Join(root, "first") {
					replace(t, event.Source, event.Destination, moved, outside)
				}
			}}
			rendered := skillsRendered(t, root, map[string]string{"first/second/probe": "text"})
			result := syncWith(seams.With(t.Context(), hooks), t, instructionsBundle(t, "toolbox", "1", "guide"), rendered,
				stateTarget(t, base), SyncOptions{LockTimeout: testLockTimeout})
			wantStatus(t, "sync", result, StatusIncomplete)
			if !exists(t, moved) {
				t.Fatal("the directory was not replaced")
			}
			if diff := cmp.Diff([]string{}, directoryNames(t, outside)); diff != "" {
				t.Errorf("link target (-want +got):\n%s", diff)
			}
			if exists(t, filepath.Join(root, "first", "second")) {
				t.Error("the second created directory was published")
			}
		})
	}
}
