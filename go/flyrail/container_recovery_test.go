//go:build darwin || linux

package flyrail

import (
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/google/go-cmp/cmp"

	"github.com/nielsmadan/flyrail/go/flyrail/store"
)

func plant(t *testing.T, root string, entries map[string]any) {
	t.Helper()
	for _, name := range slices.Sorted(maps.Keys(entries)) {
		path := filepath.Join(root, name)
		mkdir(t, filepath.Dir(path))
		switch value := entries[name].(type) {
		case nil:
			mkdir(t, path)
		case string:
			writeFile(t, path, value)
		case map[string]any:
			if err := os.Symlink(value["link"].(string), path); err != nil {
				t.Fatal(err)
			}
		default:
			t.Fatalf("unknown fixture entry %s: %v", name, value)
		}
	}
}

func plantedTree(t *testing.T, root string) map[string]any {
	t.Helper()
	entries := map[string]any{}
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if os.IsNotExist(err) && path == root {
			return nil
		}
		if err != nil {
			return err
		}
		name := must(filepath.Rel(root, path))
		switch {
		case entry.Type()&fs.ModeSymlink != 0:
			entries[name] = map[string]any{"link": must(os.Readlink(path))}
		case entry.IsDir():
			if len(must(os.ReadDir(path))) == 0 {
				entries[name] = nil
			}
		default:
			entries[name] = readText(t, path)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return entries
}

type entrySignature struct {
	Inode    uint64
	Modified int64
	Mode     fs.FileMode
	Content  string
}

func chmod(t *testing.T, path string, mode fs.FileMode) {
	t.Helper()
	if err := os.Chmod(path, mode); err != nil {
		t.Fatal(err)
	}
}

func withdrawPermissions(t *testing.T, root string, names []string) {
	t.Helper()
	for _, name := range names {
		chmod(t, filepath.Join(root, name), 0)
	}
}

func signatureOf(t *testing.T, path string) entrySignature {
	t.Helper()
	info := must(os.Lstat(path))
	item := entrySignature{Inode: info.Sys().(*syscall.Stat_t).Ino, Modified: info.ModTime().UnixNano(), Mode: info.Mode()}
	switch {
	case info.Mode()&fs.ModeSymlink != 0:
		item.Content = must(os.Readlink(path))
	case info.Mode().IsRegular() && info.Mode().Perm() != 0:
		item.Content = readText(t, path)
	}
	return item
}

func signaturesOf(t *testing.T, root string, names []string) map[string]entrySignature {
	t.Helper()
	signatures := map[string]entrySignature{}
	for _, name := range names {
		signatures[name] = signatureOf(t, filepath.Join(root, name))
	}
	return signatures
}

func inodesOf(t *testing.T, root string, names []string) map[string]uint64 {
	t.Helper()
	inodes := map[string]uint64{}
	for name, item := range signaturesOf(t, root, names) {
		inodes[name] = item.Inode
	}
	return inodes
}

func skillsRendered(t *testing.T, root string, skills map[string]string) *RenderedBundle {
	t.Helper()
	var artifacts []RenderedArtifact
	for _, selector := range slices.Sorted(maps.Keys(skills)) {
		artifacts = append(artifacts, must(NewRenderedArtifact(RenderedArtifactParams{
			ID:          strings.ToLower(strings.ReplaceAll(selector, "/", "-")),
			Family:      FamilySkills,
			Destination: root,
			Content:     must(NewTreeContent([]BundleEntry{{Path: "SKILL.md", Data: []byte(skills[selector])}})),
			Subtree:     selector,
		})))
	}
	return renderedOf(t, artifacts...)
}

func TestContainerLifecycleVectors(t *testing.T) {
	for _, vector := range readContainerVectors(t).Lifecycles {
		t.Run(vector.Name, func(t *testing.T) {
			t.Parallel()
			base := tempRoot(t)
			root := filepath.Join(base, "skills")
			plant(t, root, vector.Tree)
			withdrawPermissions(t, root, vector.Unreadable)
			target := stateTarget(t, base)
			kept, identity := signaturesOf(t, root, vector.Kept), inodesOf(t, root, vector.Identity)
			for index, step := range vector.Steps {
				if step.Write != nil {
					plant(t, root, step.Write)
					withdrawPermissions(t, root, step.Unreadable)
					continue
				}
				if step.Delete != nil {
					for _, name := range step.Delete {
						if err := os.RemoveAll(filepath.Join(root, name)); err != nil {
							t.Fatal(err)
						}
					}
					continue
				}
				if step.Inspect != "" {
					if got := must(InspectInstallation(t.Context(), step.Inspect, target)); got.Current != step.Current {
						t.Fatalf("step %d: %s = %+v, want current %v", index, step.Inspect, got, step.Current)
					}
					continue
				}
				var result InstallationResult
				if step.Install != nil {
					bundle := instructionsBundle(t, step.Install.Bundle, step.Install.Version, "guide")
					result = syncOnce(t, bundle, skillsRendered(t, root, step.Install.Skills), target)
				} else {
					result = must(Remove(t.Context(), step.Remove.Bundle, target, RemoveOptions{LockTimeout: testLockTimeout}))
				}
				wantStatus(t, "step "+strconv.Itoa(index), result, step.Status)
				if step.Code != "" {
					wantCode(t, "step "+strconv.Itoa(index), result.Err, step.Code)
				} else if result.Err != nil {
					t.Fatalf("step %d: %v", index, result.Err)
				}
				if step.Tree != nil {
					if diff := cmp.Diff(*step.Tree, plantedTree(t, root)); diff != "" {
						t.Fatalf("step %d: tree (-want +got):\n%s", index, diff)
					}
				}
				if diff := cmp.Diff(kept, signaturesOf(t, root, vector.Kept)); diff != "" {
					t.Fatalf("step %d: kept entries (-want +got):\n%s", index, diff)
				}
				if diff := cmp.Diff(identity, inodesOf(t, root, vector.Identity)); diff != "" {
					t.Fatalf("step %d: identities (-want +got):\n%s", index, diff)
				}
			}
		})
	}
}

type containerWorkspace struct {
	root      string
	origin    string
	directory string
	st        store.Store
	ref       ResourceRef
	previous  receipt
	next      receipt
}

type originContent struct {
	path     string
	observed revision
}

func newContainerWorkspace(t *testing.T) containerWorkspace {
	t.Helper()
	base := tempRoot(t)
	root := authority(t, filepath.Join(base, "skills")).Destination()
	ref := ResourceRef{Destination: root, Kind: ResourceSkillContainer}
	space := containerWorkspace{
		root: root, origin: filepath.Join(base, "origin"), st: openStore(t, filepath.Join(base, "state")),
		ref: ref, previous: testReceipt(t, ref, '1'), next: testReceipt(t, ref, '2'),
	}
	space.directory = must(TransactionPath(root, space.next.transactionID))
	mkdir(t, space.origin)
	mkdir(t, filepath.Join(space.directory, "staging"))
	mkdir(t, filepath.Join(space.directory, "backup"))
	return space
}

func (s containerWorkspace) content(t *testing.T, name string, entries map[string]any) originContent {
	t.Helper()
	path := filepath.Join(s.origin, name)
	plant(t, path, entries)
	return originContent{path: path, observed: mustObserve(t, path)}
}

func (s containerWorkspace) skill(t *testing.T, name string, text *string) originContent {
	t.Helper()
	if text == nil {
		return originContent{path: filepath.Join(s.origin, name)}
	}
	return s.content(t, name, map[string]any{"SKILL.md": *text})
}

func (s containerWorkspace) discard(t *testing.T, name string) {
	t.Helper()
	if err := os.Remove(filepath.Join(s.directory, name)); err != nil {
		t.Fatal(err)
	}
}

func (s containerWorkspace) writePreparation(t *testing.T) {
	t.Helper()
	mustSucceed(t, writeRecord(t.Context(), s.st, authorityKey(s.ref), s.ref, nil))
	mustSucceed(t, writeRecord(t.Context(), s.st, preparationKey(s.ref),
		must(newPreparation(s.ref, s.next.transactionID, s.directory, stateSchemaVersion)), nil))
}

func (s containerWorkspace) records(t *testing.T) map[string]string {
	t.Helper()
	records := map[string]string{}
	for _, key := range must(s.st.Keys(t.Context(), "")) {
		records[key] = string(storeValue(t, s.st, key))
	}
	return records
}

func (s containerWorkspace) checkRecovery(t *testing.T, expected recoveryExpectation) {
	t.Helper()
	records, evidence, origin := s.records(t), plantedTree(t, s.directory), plantedTree(t, s.origin)
	guard := lockOne(t, s.st, s.ref)
	failed := recoverResource(t.Context(), s.st, guard)
	switch expected.Status {
	case "recovered":
		mustSucceed(t, failed)
		mustSucceed(t, recoverResource(t.Context(), s.st, guard))
		if exists(t, s.directory) || hasRecord(t, s.st, journalKey(s.ref)) || hasRecord(t, s.st, preparationKey(s.ref)) {
			t.Error("recovery left transaction data")
		}
	case "incomplete":
		wantCode(t, "recovery", failed, expected.Code)
		if diff := cmp.Diff(records, s.records(t)); diff != "" {
			t.Errorf("records (-want +got):\n%s", diff)
		}
		if diff := cmp.Diff(evidence, plantedTree(t, s.directory)); diff != "" {
			t.Errorf("transaction directory (-want +got):\n%s", diff)
		}
	default:
		t.Fatalf("unknown expected status %q", expected.Status)
	}
	if diff := cmp.Diff(origin, plantedTree(t, s.origin)); diff != "" {
		t.Errorf("origin (-want +got):\n%s", diff)
	}
}

func rename(t *testing.T, source, destination string) {
	t.Helper()
	if err := os.Rename(source, destination); err != nil {
		t.Fatal(err)
	}
}

func place(t *testing.T, state string, move contentMove, before, after originContent) contentMove {
	t.Helper()
	planned := after.observed
	if before.observed.contentDigest() == planned.contentDigest() {
		planned = before.observed
	}
	move.before, move.staged, move.published, move.backup = before.observed, planned, planned, before.observed
	if !move.changed() {
		if len(before.observed.nodes) > 0 {
			rename(t, before.path, move.destination)
		}
		return move
	}
	if len(before.observed.nodes) > 0 && state != "lost" {
		location := move.vault
		if state == "prepared" {
			location = move.destination
		}
		rename(t, before.path, location)
	}
	if len(after.observed.nodes) > 0 && state != "cleaned" {
		location := move.stage
		if state == "published" || state == "lost" {
			location = move.destination
		}
		rename(t, after.path, location)
	}
	return move
}

func (s containerWorkspace) recover(t *testing.T, recorded transactionJournal, c containerRecovery) {
	t.Helper()
	current := s.previous
	if c.Committed {
		current = s.next
	}
	s.writePreparation(t)
	putReceipt(t, s.st, s.ref, current)
	mustSucceed(t, writeStored(t.Context(), s.st, journalKey(s.ref), recorded, store.Absent()))
	now := time.Now()
	if err := os.Chtimes(s.directory, now, now); err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(filepath.Dir(s.root), "elsewhere")
	plant(t, outside, map[string]any{"namespace": nil})
	for index, path := range slices.Sorted(maps.Keys(c.Replaced)) {
		rename(t, filepath.Join(s.root, path), filepath.Join(s.origin, "replaced-"+strconv.Itoa(index)))
		plant(t, s.root, map[string]any{path: c.Replaced[path]})
	}
	for index, path := range c.Removed {
		rename(t, filepath.Join(s.root, path), filepath.Join(s.origin, "removed-"+strconv.Itoa(index)))
	}
	plant(t, s.root, c.Disturbance)
	for _, path := range c.Touched {
		if err := os.Chtimes(filepath.Join(s.root, path), now, preparationBoundary(t, s.directory).Add(time.Second)); err != nil {
			t.Fatal(err)
		}
	}
	if c.Cleaning != "" {
		s.discard(t, "backup")
	}
	if c.Cleaning == "finished" {
		s.discard(t, "staging")
		s.discard(t, "")
	}
	plant(t, s.directory, c.Unknown)
	func() {
		for path, mode := range c.Modes {
			chmod(t, filepath.Join(s.root, path), fs.FileMode(must(strconv.ParseUint(mode, 8, 12))))
			defer chmod(t, filepath.Join(s.root, path), 0o700)
		}
		s.checkRecovery(t, c.Expected)
	}()
	if diff := cmp.Diff(c.Expected.Tree, plantedTree(t, s.root)); diff != "" {
		t.Errorf("tree (-want +got):\n%s", diff)
	}
	if diff := cmp.Diff(map[string]any{"namespace": nil}, plantedTree(t, outside)); diff != "" {
		t.Errorf("outside tree (-want +got):\n%s", diff)
	}
	if got := receiptOf(t, s.st, s.ref); got == nil || !sameRecord(*got, current) {
		t.Errorf("receipt = %+v", got)
	}
}

func TestSubtreeRecoveryVectors(t *testing.T) {
	for _, vector := range readContainerVectors(t).Recoveries {
		t.Run(vector.Name, func(t *testing.T) {
			t.Parallel()
			space := newContainerWorkspace(t)
			recorded := subtreeJournal{resource: space.ref, previous: &space.previous, receipt: space.next}
			var createdPaths, subtrees []string
			for index, item := range vector.Created {
				name := "directory-" + strconv.Itoa(index)
				mkdir(t, filepath.Join(space.origin, name))
				origin := space.content(t, name, nil)
				created := origin.observed.nodes[0]
				created.path = item.Path
				recorded.created = append(recorded.created, created)
				path := nodePath(space.root, created)
				createdPaths = append(createdPaths, path)
				if item.State != "published" {
					path = filepath.Join(space.directory, "staging", name)
				}
				rename(t, origin.path, path)
			}
			if len(vector.Created) == 0 {
				mkdir(t, space.root)
			}
			for _, path := range vector.Pruned {
				mkdir(t, filepath.Join(space.root, path))
			}
			plant(t, space.root, vector.Neighbors)
			for index, item := range vector.Changes {
				stage := filepath.Join(space.directory, "staging", "subtree-"+strconv.Itoa(index))
				vault := filepath.Join(space.directory, "backup", "subtree-"+strconv.Itoa(index))
				move := place(t, item.State, contentMove{destination: filepath.Join(space.root, item.Path), stage: stage, vault: vault},
					space.skill(t, "before-"+strconv.Itoa(index), item.Before), space.skill(t, "after-"+strconv.Itoa(index), item.After))
				subtrees = append(subtrees, move.destination)
				recorded.changes = append(recorded.changes, must(newSubtreeChange(subtreeChange{
					path: item.Path, before: move.before, staged: move.staged, published: move.published, backup: move.backup,
				})))
			}
			captured, failed := transactionAncestors(space.root, space.directory, subtrees...)
			mustSucceed(t, failed)
			recorded.ancestors = slices.DeleteFunc(captured, func(item ancestor) bool { return slices.Contains(createdPaths, item.path) })
			for _, path := range vector.Pruned {
				pruned := mustObserve(t, filepath.Join(space.root, path)).nodes[0]
				pruned.path = path
				recorded.pruned = append(recorded.pruned, pruned)
			}
			space.recover(t, must(newSubtreeJournal(recorded, subtreeJournalSchemaVersion)), vector.containerRecovery)
		})
	}
}

func TestWholeContainerRecoveryVectors(t *testing.T) {
	for _, vector := range readContainerVectors(t).WholeRecoveries {
		t.Run(vector.Name, func(t *testing.T) {
			t.Parallel()
			space := newContainerWorkspace(t)
			stage := filepath.Join(space.directory, "staging", "resource")
			vault := filepath.Join(space.directory, "backup", "resource")
			move := place(t, vector.State, contentMove{destination: space.root, stage: stage, vault: vault},
				space.content(t, "before", vector.Before), space.content(t, "after", vector.After))
			captured, failed := transactionAncestors(space.root, space.directory)
			mustSucceed(t, failed)
			space.recover(t, must(newJournal(journal{
				resource: space.ref, previous: &space.previous, receipt: space.next, before: move.before,
				staged: move.staged, published: move.published, backup: move.backup, ancestors: captured,
			}, stateSchemaVersion)), vector.containerRecovery)
		})
	}
}

func TestContainerPreparationVectors(t *testing.T) {
	for _, vector := range readContainerVectors(t).Preparations {
		t.Run(vector.Name, func(t *testing.T) {
			t.Parallel()
			space := newContainerWorkspace(t)
			plant(t, filepath.Join(space.directory, "staging"), vector.Staging)
			plant(t, filepath.Join(space.directory, "backup"), vector.Backup)
			space.writePreparation(t)
			space.checkRecovery(t, vector.Expected)
		})
	}
}
