package flyrail

import (
	"context"
	"errors"
	"slices"
	"strings"
	"syscall"
	"time"

	"github.com/nielsmadan/flyrail/go/flyrail/store"
	"github.com/nielsmadan/flyrail/go/internal/native"
	"github.com/nielsmadan/flyrail/go/internal/pathx"
	"github.com/nielsmadan/flyrail/go/internal/seams"
	"github.com/nielsmadan/flyrail/go/internal/sysx"
)

func readReceipt(ctx context.Context, st store.Store, reference ResourceRef) (*receipt, *TargetError) {
	recorded, ok, failed := readRecord(ctx, st, receiptKey(reference), "Receipt", receiptFromState)
	if failed != nil || !ok {
		return nil, failed
	}
	return &recorded, nil
}

func preparationFor(ctx context.Context, st store.Store, recorded transactionJournal) (preparation, *TargetError) {
	prepared, ok, failed := readRecord(ctx, st, preparationKey(recorded.reference()), "Preparation", preparationFromState)
	if failed != nil {
		return preparation{}, failed
	}
	var selected *preparation
	if ok {
		if !knownPreparation(st, prepared) {
			return preparation{}, unrecognizedDirectory(st)
		}
		selected = &prepared
	}
	return matchingPreparation(st, selected, recorded)
}

func transactionDirectory(ctx context.Context, st store.Store, recorded transactionJournal) (string, *TargetError) {
	prepared, failed := preparationFor(ctx, st, recorded)
	if failed != nil {
		return "", failed
	}
	return prepared.directory, nil
}

func pathExists(path string) (bool, *TargetError) {
	_, err := sysx.LstatMetadata(path)
	switch {
	case err == nil:
		return true, nil
	case notFound(err):
		return false, nil
	}
	return false, ioFailure(err, path)
}

func children(directory string) ([]string, *TargetError) {
	names, err := sysx.ReadDirNames(directory)
	switch {
	case notFound(err):
		return nil, nil
	case err != nil:
		return nil, ioFailure(err, directory)
	}
	result := make([]string, 0, len(names))
	for _, name := range names {
		result = append(result, pathx.Join(directory, name))
	}
	slices.SortFunc(result, comparePaths)
	return result, nil
}

func isTransactionEntry(name string) bool {
	if name == "resource" {
		return true
	}
	index, found := strings.CutPrefix(name, "subtree-")
	if !found {
		index, found = strings.CutPrefix(name, "directory-")
	}
	if !found || index == "" || strings.Trim(index, "0123456789") != "" {
		return false
	}
	return index == "0" || index[0] != '0'
}

// Without a journal, any well-formed entry name is recognized.
func layout(directory string, recorded transactionJournal) *TargetError {
	recognized := func(entry string) bool {
		name, _ := pathx.FileName(entry)
		return isTransactionEntry(name)
	}
	if recorded != nil {
		known := transactionEntryPaths(recorded, directory)
		recognized = func(entry string) bool { return known[entry] }
	}
	if err := native.ManagedSpelling(directory); err != nil {
		return nativeFailure(err)
	}
	entries, failed := children(directory)
	if failed != nil {
		return failed
	}
	for _, child := range entries {
		if name, _ := pathx.FileName(child); name != "staging" && name != "backup" {
			return failure(CodeRecoveryNeeded, "unknown transaction data", child)
		}
		metadata, err := sysx.LstatMetadata(child)
		if err != nil {
			return ioFailure(err, child)
		}
		if failed := managedMetadata(metadata, child); failed != nil {
			return failed
		}
		if !metadata.IsDir() {
			return failure(CodeUnsafePath, "expected a directory", child)
		}
		contents, failed := children(child)
		if failed != nil {
			return failed
		}
		if slices.ContainsFunc(contents, func(entry string) bool { return !recognized(entry) }) {
			return failure(CodeRecoveryNeeded, "unknown transaction data", child)
		}
	}
	return nil
}

func transactionAncestors(destination, directory string, subtrees ...string) ([]ancestor, *TargetError) {
	staged, backup := transactionPaths(directory)
	return resourceAncestors(destination, append(slices.Clone(subtrees), staged, backup)...)
}

func pathWithin(path, base string) bool {
	components, prefix := pathx.Components(path), pathx.Components(base)
	return len(components) >= len(prefix) && slices.Equal(components[:len(prefix)], prefix)
}

func ensureExistingPrivate(directory string) *TargetError {
	for _, path := range []string{directory, pathx.Join(directory, "staging"), pathx.Join(directory, "backup")} {
		exists, failed := pathExists(path)
		if failed != nil {
			return failed
		}
		if exists {
			if failed := ensurePrivate(path); failed != nil {
				return failed
			}
		}
	}
	return nil
}

func sameAncestors(a, b []ancestor) bool {
	covers := func(items, others []ancestor) bool {
		return !slices.ContainsFunc(others, func(item ancestor) bool { return !slices.ContainsFunc(items, item.equal) })
	}
	return covers(a, b) && covers(b, a)
}

// A path whose staged directory is still in place may hold another writer's directory.
func createdAncestors(recorded subtreeJournal, directory string) ([]string, *TargetError) {
	var accepted []string
	for index, item := range recorded.created {
		path := nodePath(recorded.resource.Destination, item)
		staged, failed := pathExists(createdDirectoryPath(directory, index))
		if failed != nil {
			return nil, failed
		}
		if !staged {
			present, failed := pathExists(path)
			if failed != nil {
				return nil, failed
			}
			if !present {
				continue
			}
			matches, failed := isRecordedDirectory(recorded.resource.Destination, item)
			if failed != nil {
				return nil, failed
			}
			if !matches {
				return nil, failure(CodeConcurrentChange, "resource ancestor changed", path)
			}
		}
		accepted = append(accepted, path)
	}
	return accepted, nil
}

func requireRecordedAncestors(recorded transactionJournal, directory string, settled bool) *TargetError {
	destination := recorded.reference().Destination
	var subtrees, created []string
	if selected, ok := recorded.(subtreeJournal); ok && !settled {
		var failed *TargetError
		if created, failed = createdAncestors(selected, directory); failed != nil {
			return failed
		}
		subtrees = selectedPaths(selected.resource, selected.selectors())
	}
	current, failed := transactionAncestors(destination, directory, subtrees...)
	if failed != nil {
		return failed
	}
	current = slices.DeleteFunc(current, func(item ancestor) bool {
		return slices.ContainsFunc(created, func(path string) bool { return pathsEqual(path, item.path) })
	})
	retained := slices.DeleteFunc(slices.Clone(recorded.evidence()), func(item ancestor) bool {
		return !slices.ContainsFunc(current, item.equal) &&
			(pathWithin(item.path, directory) || settled && pathWithin(item.path, destination))
	})
	if !sameAncestors(current, retained) {
		return failure(CodeConcurrentChange, "resource ancestor changed", destination)
	}
	return nil
}

func validateAncestors(ctx context.Context, st store.Store, recorded transactionJournal, directory string, settled bool) *TargetError {
	if failed := requireRecordedAncestors(recorded, directory, settled); failed != nil {
		return failed
	}
	if failed := ensureExistingPrivate(directory); failed != nil {
		return failed
	}
	reference := recorded.reference()
	if settled && reference.Kind == ResourceSkillContainer {
		return nil
	}
	authority, failed := authorityChecked(ctx, reference)
	if failed != nil {
		return failed
	}
	var conflicts []string
	if selected, partial := recorded.(subtreeJournal); partial {
		conflicts, failed = fences(ctx, st, authority, reference.Kind, selected.selectors())
	} else {
		conflicts, failed = hierarchyConflicts(ctx, st, authority, reference.Kind != ResourceDocument)
	}
	if failed != nil {
		return failed
	}
	if len(conflicts) > 0 {
		return failure(CodeConflict, "resource hierarchy reservation changed", conflicts[0])
	}
	return nil
}

func requireJournal(ctx context.Context, st store.Store, recorded transactionJournal, directory string) *TargetError {
	current, failed := readJournal(ctx, st, recorded.reference())
	if failed != nil {
		return failed
	}
	if current == nil || !sameRecord(current, recorded) {
		return failure(CodeRecoveryNeeded, "transaction record changed", directory)
	}
	return nil
}

func removeDirectories(directory string, ignoreFailures bool) *TargetError {
	for _, path := range []string{pathx.Join(directory, "staging"), pathx.Join(directory, "backup"), directory} {
		if err := sysx.Rmdir(path); err != nil && !notFound(err) && !ignoreFailures {
			return ioFailure(err, path)
		}
	}
	return nil
}

func release(ctx context.Context, st store.Store, prepared preparation) {
	if _, present, err := st.Read(ctx, journalKey(prepared.resource)); err == nil && !present {
		_ = deleteRecord(ctx, st, preparationKey(prepared.resource), prepared)
	}
}

func discard(ctx context.Context, directory string, staged []stagedContent) {
	for _, item := range staged {
		current, failed := observe(item.path)
		if failed == nil && len(current.nodes) > 0 && slices.ContainsFunc(item.revisions, current.equal) {
			failed = destroy(ctx, item.path, current)
		}
		if failed != nil {
			return
		}
	}
	_ = removeDirectories(directory, true)
}

func cleanStaged(ctx context.Context, path string, expected ...revision) *TargetError {
	current, failed := observe(path)
	if failed != nil || len(current.nodes) == 0 {
		return failed
	}
	if !slices.ContainsFunc(expected, func(item revision) bool { return cleanupRevision(current, item) }) {
		return failure(CodeRecoveryNeeded, "unexpected cleanup revision", path)
	}
	return destroy(ctx, path, current)
}

// A directory that cannot be checked or removed stays, so the rest of the cleanup goes on.
func removeCreated(reference ResourceRef, directories []node) {
	for _, item := range slices.Backward(directories) {
		if matches, failed := isRecordedDirectory(reference.Destination, item); failed == nil && matches {
			_ = removeEmpty(nodePath(reference.Destination, item))
		}
	}
}

func publishedDirectories(recorded subtreeJournal, directory string) ([]node, *TargetError) {
	var published []node
	for index, item := range recorded.created {
		staged, failed := pathExists(createdDirectoryPath(directory, index))
		if failed != nil {
			return nil, failed
		}
		if !staged {
			published = append(published, item)
		}
	}
	return published, nil
}

// Removing the backup directory first marks a rollback that passed its checks.
func cleanupDirectories(ctx context.Context, st store.Store, recorded subtreeJournal, directory string) *TargetError {
	backup := pathx.Join(directory, "backup")
	err := sysx.Rmdir(backup)
	if err != nil && !notFound(err) {
		return ioFailure(err, backup)
	}
	if err == nil {
		current, failed := readReceipt(ctx, st, recorded.resource)
		if failed != nil {
			return failed
		}
		unneeded := recorded.pruned
		if current == nil || !sameRecord(*current, recorded.receipt) {
			if unneeded, failed = publishedDirectories(recorded, directory); failed != nil {
				return failed
			}
		}
		removeCreated(recorded.resource, unneeded)
	}
	for index, item := range recorded.created {
		if failed := cleanStaged(ctx, createdDirectoryPath(directory, index), item.asRoot()); failed != nil {
			return failed
		}
	}
	return nil
}

func cleanup(ctx context.Context, st store.Store, recorded transactionJournal) *TargetError {
	prepared, failed := preparationFor(ctx, st, recorded)
	if failed != nil {
		return failed
	}
	directory := prepared.directory
	if failed := requireJournal(ctx, st, recorded, directory); failed != nil {
		return failed
	}
	if failed := layout(directory, recorded); failed != nil {
		return failed
	}
	if failed := validateAncestors(ctx, st, recorded, directory, true); failed != nil {
		return failed
	}
	moves := recorded.moves(directory)
	for _, move := range moves {
		if failed := cleanStaged(ctx, move.vault, move.backup, move.before); failed != nil {
			return failed
		}
	}
	if subtrees, ok := recorded.(subtreeJournal); ok {
		if failed := cleanupDirectories(ctx, st, subtrees, directory); failed != nil {
			return failed
		}
	}
	for _, move := range moves {
		if failed := cleanStaged(ctx, move.stage, move.staged, move.published); failed != nil {
			return failed
		}
	}
	if failed := removeDirectories(directory, false); failed != nil {
		return failed
	}
	if failed := inject(ctx, seams.Cleanup); failed != nil {
		return failed
	}
	if failed := deleteRecord(ctx, st, journalKey(recorded.reference()), recorded); failed != nil {
		return failed
	}
	return deleteRecord(ctx, st, preparationKey(recorded.reference()), prepared)
}

func preparationTime(directory string) (time.Time, *TargetError) {
	metadata, err := sysx.LstatMetadata(directory)
	if err != nil {
		return time.Time{}, ioFailure(err, directory)
	}
	return time.Unix(metadata.MtimeSec, metadata.MtimeNsec), nil
}

type observedMove struct {
	contentMove
	actual revision
	stored revision
	saved  revision
}

func observeMoves(moves []contentMove) ([]observedMove, *TargetError) {
	observed := make([]observedMove, 0, len(moves))
	for _, move := range moves {
		item := observedMove{contentMove: move}
		var failed *TargetError
		if item.actual, failed = observe(move.destination); failed != nil {
			return nil, failed
		}
		if item.stored, failed = observe(move.stage); failed != nil {
			return nil, failed
		}
		if item.saved, failed = observe(move.vault); failed != nil {
			return nil, failed
		}
		observed = append(observed, item)
	}
	return observed, nil
}

func isReplaced(path string, recorded node) (bool, *TargetError) {
	metadata, err := sysx.LstatMetadata(path)
	switch {
	case notFound(err) || errors.Is(err, syscall.ENOTDIR):
		return false, nil
	case err != nil:
		return false, ioFailure(err, path)
	}
	return !metadata.IsDir() || countOf(metadata.Dev) != recorded.device || countOf(metadata.Ino) != recorded.inode, nil
}

func rolledBack(recorded subtreeJournal, directory string) (bool, *TargetError) {
	if exists, failed := pathExists(pathx.Join(directory, "backup")); failed != nil || exists {
		return false, failed
	}
	root := recorded.resource.Destination
	var foreign []string
	belowForeign := func(path string) bool {
		return slices.ContainsFunc(foreign, func(base string) bool { return pathWithin(path, base) })
	}
	for _, item := range recorded.created {
		path := nodePath(root, item)
		if belowForeign(path) {
			continue
		}
		replaced, failed := isReplaced(path, item)
		if failed != nil {
			return false, failed
		}
		if replaced {
			foreign = append(foreign, path)
		}
	}
	for _, change := range recorded.changes {
		path := pathx.Join(root, change.path)
		if belowForeign(path) {
			if len(change.before.nodes) > 0 {
				return false, nil
			}
			continue
		}
		actual, failed := observe(path)
		if failed != nil || !actual.equal(change.before) {
			return false, failed
		}
	}
	return true, nil
}

func rollback(ctx context.Context, st store.Store, recorded transactionJournal) *TargetError {
	directory, failed := transactionDirectory(ctx, st, recorded)
	if failed != nil {
		return failed
	}
	if failed := layout(directory, recorded); failed != nil {
		return failed
	}
	if subtrees, ok := recorded.(subtreeJournal); ok {
		finished, failed := rolledBack(subtrees, directory)
		if failed != nil {
			return failed
		}
		if finished {
			return cleanup(ctx, st, recorded)
		}
	}
	if failed := validateAncestors(ctx, st, recorded, directory, false); failed != nil {
		return failed
	}
	observed, failed := observeMoves(recorded.moves(directory))
	if failed != nil {
		return failed
	}
	if failed := requireUntouched(observed, directory); failed != nil {
		return failed
	}
	if slices.ContainsFunc(observed, func(item observedMove) bool { return !item.actual.equal(item.before) || len(item.saved.nodes) > 0 }) {
		if failed := restoreMoves(ctx, recorded, observed, directory); failed != nil {
			return failed
		}
	}
	if failed := inject(ctx, seams.Rollback); failed != nil {
		return failed
	}
	return cleanup(ctx, st, recorded)
}

func requireUntouched(observed []observedMove, directory string) *TargetError {
	exists, failed := pathExists(directory)
	if failed != nil || !exists {
		return failed
	}
	boundary, failed := preparationTime(directory)
	if failed != nil {
		return failed
	}
	for _, item := range observed {
		if !item.actual.equal(item.before) && !item.actual.equal(item.staged) && !item.actual.equal(item.published) {
			continue
		}
		if failed := requireUnchangedSince(item.destination, item.actual, boundary); failed != nil {
			return failed
		}
	}
	return nil
}

func restoreMoves(ctx context.Context, recorded transactionJournal, observed []observedMove, directory string) *TargetError {
	for _, item := range observed {
		if failed := item.requireRestorable(); failed != nil {
			return failed
		}
	}
	for _, item := range observed {
		if failed := requireRecordedAncestors(recorded, directory, false); failed != nil {
			return failed
		}
		if failed := item.restore(ctx); failed != nil {
			return failed
		}
	}
	return nil
}

func (o observedMove) requireRestorable() *TargetError {
	if len(o.stored.nodes) > 0 && !o.stored.equal(o.staged) && !o.stored.equal(o.published) {
		return failure(CodeRecoveryNeeded, "unexpected staged revision", o.stage)
	}
	if len(o.saved.nodes) > 0 && !o.saved.equal(o.before) && !o.saved.equal(o.backup) {
		return failure(CodeRecoveryNeeded, "unexpected backup revision", o.vault)
	}
	switch {
	case !o.changed():
		return require(o.destination, o.before)
	case len(o.saved.nodes) > 0:
		if len(o.actual.nodes) > 0 && (!o.actual.equal(o.published) && !o.actual.equal(o.staged) || len(o.stored.nodes) > 0) {
			return failure(CodeRecoveryNeeded, "unrecognized published revision", o.destination)
		}
	case !o.actual.equal(o.before) && (len(o.before.nodes) > 0 || !o.actual.equal(o.published) || len(o.stored.nodes) > 0):
		return failure(CodeRecoveryNeeded, "cannot restore complete previous revision", o.destination)
	}
	return nil
}

func (o observedMove) restore(ctx context.Context) *TargetError {
	if !o.changed() || o.actual.equal(o.before) && len(o.saved.nodes) == 0 {
		return nil
	}
	if len(o.actual.nodes) > 0 {
		if failed := moveRevision(ctx, o.destination, o.stage, o.actual); failed != nil {
			return failed
		}
	}
	if len(o.saved.nodes) == 0 {
		return nil
	}
	if failed := moveRevision(ctx, o.vault, o.destination, o.saved); failed != nil {
		return failed
	}
	return require(o.destination, o.before)
}

func abandonedContent(directory string) ([]stagedContent, *TargetError) {
	if failed := layout(directory, nil); failed != nil {
		return nil, failed
	}
	if failed := ensureExistingPrivate(directory); failed != nil {
		return nil, failed
	}
	retained, failed := children(pathx.Join(directory, "backup"))
	if failed != nil {
		return nil, failed
	}
	if len(retained) > 0 {
		return nil, failure(CodeRecoveryNeeded, "unrecognized transaction data retained", directory)
	}
	entries, failed := children(pathx.Join(directory, "staging"))
	if failed != nil {
		return nil, failed
	}
	staged := make([]stagedContent, 0, len(entries))
	for _, path := range entries {
		current, failed := observe(path)
		if failed != nil {
			return nil, failed
		}
		staged = append(staged, stagedContent{path: path, revisions: []revision{current}})
	}
	return staged, nil
}

func abandon(ctx context.Context, st store.Store, prepared preparation) *TargetError {
	directory := prepared.directory
	exists, failed := pathExists(directory)
	if failed != nil {
		return failed
	}
	if exists {
		if !knownPreparation(st, prepared) {
			return unrecognizedDirectory(st)
		}
		staged, failed := abandonedContent(directory)
		if failed != nil {
			if failed.Errno == 0 || failed.Errno == syscall.ENOTSUP {
				return failure(CodeRecoveryNeeded, "unrecognized transaction data retained", directory)
			}
			return failed
		}
		for _, item := range staged {
			if failed := destroy(ctx, item.path, item.revisions[0]); failed != nil {
				return failed
			}
		}
		if failed := removeDirectories(directory, false); failed != nil {
			return failed
		}
	}
	return deleteRecord(ctx, st, preparationKey(prepared.resource), prepared)
}

func finishCommitted(ctx context.Context, st store.Store, reference ResourceRef) *TargetError {
	if reference.Kind != ResourceSkillContainer {
		return nil
	}
	_, recorded, failed := transactionRecords(ctx, st, reference)
	if failed != nil {
		return failed
	}
	subtrees, ok := recorded.(subtreeJournal)
	if !ok || subtrees.previous != nil && sameRecord(*subtrees.previous, subtrees.receipt) {
		return nil
	}
	current, failed := readReceipt(ctx, st, reference)
	if failed != nil || current == nil || !sameRecord(*current, subtrees.receipt) {
		return failed
	}
	return cleanup(ctx, st, subtrees)
}

// Ignores cancellation: an interrupted transaction must be resolved once started.
func recoverResource(ctx context.Context, st store.Store, guard *resourceLock) *TargetError {
	ctx = context.WithoutCancel(ctx)
	reference := guard.reference
	prepared, recorded, failed := transactionRecords(ctx, st, reference)
	if failed != nil || prepared == nil {
		return failed
	}
	if !resourceRefsEqual(prepared.resource, reference) {
		return failure(CodeRecoveryNeeded, "transaction record disagrees", prepared.directory)
	}
	if recorded == nil {
		return abandon(ctx, st, *prepared)
	}
	if previous := recorded.prior(); previous != nil && sameRecord(*previous, recorded.intended()) {
		return failure(CodeRecoveryNeeded, "transaction record repeats the previous receipt", prepared.directory)
	}
	current, failed := readReceipt(ctx, st, reference)
	switch {
	case failed != nil:
		return failed
	case current != nil && sameRecord(*current, recorded.intended()):
		return cleanup(ctx, st, recorded)
	case sameOptionalReceipt(current, recorded.prior()):
		return rollback(ctx, st, recorded)
	}
	return failure(CodeRecoveryNeeded, "receipt disagrees with transaction", reference.Destination)
}
