package flyrail

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"slices"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/nielsmadan/flyrail/go/flyrail/store"
	"github.com/nielsmadan/flyrail/go/internal/jsonx"
	"github.com/nielsmadan/flyrail/go/internal/native"
	"github.com/nielsmadan/flyrail/go/internal/pathx"
	"github.com/nielsmadan/flyrail/go/internal/seams"
	"github.com/nielsmadan/flyrail/go/internal/sysx"
)

func resourceLockName(destination string) string {
	return "resource/" + destinationKey(destination)
}

type resourceLock struct {
	reference ResourceRef
	held      store.Unlocker
}

func acquireResourceLock(ctx context.Context, st store.Store, reference ResourceRef, timeout time.Duration) (*resourceLock, *TargetError) {
	held, failed := storeLock(ctx, st, resourceLockName(reference.Destination), timeout)
	if failed != nil {
		return nil, failed
	}
	return &resourceLock{reference: reference, held: held}, nil
}

// Unlock releases the resource lock; it is idempotent.
func (l *resourceLock) Unlock() error {
	return l.held.Unlock()
}

func unlockResources(locks []*resourceLock) error {
	var failures []error
	for _, held := range slices.Backward(locks) {
		failures = append(failures, held.Unlock())
	}
	return errors.Join(failures...)
}

func lockResources(ctx context.Context, st store.Store, references []ResourceRef, timeout time.Duration) ([]*resourceLock, *TargetError) {
	var acquired []*resourceLock
	for _, reference := range destinationOrder(references) {
		held, failed := acquireResourceLock(ctx, st, reference, timeout)
		if failed != nil {
			_ = unlockResources(acquired)
			return nil, failed
		}
		acquired = append(acquired, held)
	}
	return acquired, nil
}

type transactionLocks struct {
	store     store.Store
	indexKey  string
	index     store.Unlocker
	resources []*resourceLock
	created   []ancestor
	completed []receipt
}

const preparationDirectoryPrefix = `{"fields":{"directory":{"path":`

func unencodableStaging(st store.Store) *TargetError {
	staging, ok := st.StagingDirectory()
	if !ok {
		return nil
	}
	if physical, err := native.PhysicalLocation(staging); err == nil {
		staging = physical
	}
	if utf8.ValidString(staging) {
		return nil
	}
	path := normalizedPosixPath(staging)
	invalid := func(at int) bool {
		character, size := utf8.DecodeRuneInString(path[at:])
		return character == utf8.RuneError && size == 1
	}
	start := 0
	for !invalid(start) {
		_, size := utf8.DecodeRuneInString(path[start:])
		start += size
	}
	end := start + 1
	for end < len(path) && invalid(end) {
		end++
	}
	position := utf8.RuneCountInString(preparationDirectoryPrefix) + utf8.RuneCount(jsonx.AppendEscaped(nil, path[:start])) - 1
	message := fmt.Sprintf("'utf-8' codec can't encode characters in position %d-%d: surrogates not allowed", position, position+end-start-1)
	if end-start == 1 {
		message = fmt.Sprintf("'utf-8' codec can't encode character '\\udc%02x' in position %d: surrogates not allowed", path[start], position)
	}
	return failure(CodeInvalidState, message, "")
}

// Locks the index, then each resource in destination order; every lock gets the full timeout.
func acquireTransactionLocks(ctx context.Context, st store.Store, indexKey string, references []ResourceRef, timeout time.Duration, validate func() *TargetError) (*transactionLocks, *TargetError) {
	locks, failed := lockTransaction(ctx, st, indexKey, references, timeout, validate)
	if failed != nil {
		return nil, failed
	}
	if failed := locks.admitResources(ctx, admission{}); failed != nil {
		_ = locks.Unlock()
		return nil, failed
	}
	return locks, nil
}

func lockTransaction(ctx context.Context, st store.Store, indexKey string, references []ResourceRef, timeout time.Duration, validate func() *TargetError) (*transactionLocks, *TargetError) {
	locks := &transactionLocks{store: st, indexKey: indexKey}
	if failed := locks.prepareStore(); failed != nil {
		return nil, failed
	}
	index, failed := storeLock(ctx, st, indexKey, timeout)
	if failed != nil {
		return nil, failed
	}
	locks.index = index
	if validate != nil {
		if failed := validate(); failed != nil {
			_ = locks.Unlock()
			return nil, failed
		}
	}
	locks.resources, failed = lockResources(ctx, st, references, timeout)
	if failed != nil {
		_ = locks.Unlock()
		return nil, failed
	}
	return locks, nil
}

func (l *transactionLocks) prepareStore() *TargetError {
	if failed := unencodableStaging(l.store); failed != nil {
		return failed
	}
	created, failed := createStoreParents(l.store, l.created)
	if failed == nil {
		l.created = created
	}
	return failed
}

type admission struct {
	identifier string
	selectors  map[string][]string
	completed  []receipt
}

func (l *transactionLocks) admitResources(ctx context.Context, a admission) *TargetError {
	l.completed = a.completed
	for _, held := range l.resources {
		ref := held.reference
		if slices.ContainsFunc(a.completed, func(recorded receipt) bool { return resourceRefsEqual(recorded.resource, ref) }) {
			continue
		}
		if failed := l.admitResource(ctx, ref, a); failed != nil {
			if failed.Errno == 0 && ctx.Err() == nil {
				_ = finishCommitted(context.WithoutCancel(ctx), l.store, ref)
			}
			return failed
		}
	}
	return nil
}

func (l *transactionLocks) admitResource(ctx context.Context, ref ResourceRef, a admission) *TargetError {
	if failed := validateKind(ref); failed != nil {
		return failed
	}
	created, failed := createParents(ref.Destination, l.created)
	if failed != nil {
		return failed
	}
	l.created = created
	recorded, failed := recordedSelectors(ctx, l.store, ref, a.identifier)
	if failed != nil {
		return failed
	}
	return admit(ctx, l.store, ref, slices.Concat(recorded, a.selectors[refKey(ref)]))
}

// Unlock releases the resource locks in reverse order and then the index lock; it is idempotent.
func (l *transactionLocks) Unlock() error {
	return errors.Join(unlockResources(l.resources), l.index.Unlock())
}

func (l *transactionLocks) lockFor(reference ResourceRef) *resourceLock {
	for _, held := range l.resources {
		if resourceRefsEqual(held.reference, reference) {
			return held
		}
	}
	return nil
}

type transactionOutcome struct {
	completed []ResourceRef
	unchanged []ResourceRef
	failed    *ResourceRef
	err       *TargetError
}

func sameRecord(a, b stateRecord) bool {
	return bytes.Equal(encodeRecord(a), encodeRecord(b))
}

func sameOptionalReceipt(a, b *receipt) bool {
	if a == nil || b == nil {
		return a == b
	}
	return sameRecord(*a, *b)
}

func inject(ctx context.Context, boundary string) *TargetError {
	if seams.Inject(ctx, boundary) {
		return newTargetError(CodeIOError, "injected "+boundary+" fault", "", syscall.EIO, nil)
	}
	err := seams.Failure(ctx, boundary)
	var timedOut seams.BarrierTimedOut
	var pathErr *fs.PathError
	switch {
	case errors.As(err, &timedOut):
		return newTargetError(CodeIOError, err.Error(), timedOut.Path, 0, nil)
	case errors.As(err, &pathErr):
		return ioFailure(err, pathErr.Path)
	case err != nil:
		return newTargetError(CodeIOError, err.Error(), "", 0, nil)
	}
	return nil
}

func requireIndex(ctx context.Context, st store.Store, key string, expected *index) *TargetError {
	data, present, err := st.Read(ctx, key)
	if err != nil {
		return storeFailure(err)
	}
	if present != (expected != nil) || expected != nil && !bytes.Equal(data, encodeRecord(*expected)) {
		return stateFailure(st, CodeConcurrentChange, "installation index changed")
	}
	return nil
}

func executeTransaction(ctx context.Context, locks *transactionLocks, plans []ResourcePlan, previous *index, pending, completed index, inputs ...loadoutInput) (transactionOutcome, *TargetError) {
	st := locks.store
	expected, err := transactionCompletion(pending)
	if err != nil {
		return transactionOutcome{}, stateFailure(st, CodeInvalidState, err.Error())
	}
	if !sameRecord(completed, expected) {
		return transactionOutcome{}, stateFailure(st, CodeInvalidState, "installation index completion disagrees with preparation")
	}
	if len(plans)+len(locks.completed) != len(locks.resources) ||
		slices.ContainsFunc(plans, func(plan ResourcePlan) bool { return locks.lockFor(plan.resource) == nil }) {
		return transactionOutcome{}, stateFailure(st, CodeConcurrentChange, "resource locks disagree")
	}
	for _, plan := range plans {
		if plan.err != nil {
			return transactionOutcome{err: plan.Err()}, nil
		}
	}
	if slices.ContainsFunc(plans, func(plan ResourcePlan) bool { return len(plan.recoveryPaths) > 0 }) {
		return transactionOutcome{err: failure(CodeRecoveryNeeded, "preview requires recovery and re-observation", "")}, nil
	}
	if err := ctx.Err(); err != nil && pending.activation != nil {
		return transactionOutcome{}, newTargetError(CodeIOError, err.Error(), "", 0, err)
	}
	if failed := writeRecord(ctx, st, locks.indexKey, pending, previous); failed != nil {
		return transactionOutcome{}, failed
	}
	var applied, unchanged []ResourceRef
	changed := make(map[string]revision)
	checkRoute := func() *TargetError {
		for _, input := range inputs {
			if revision, found := changed[input.resolved]; found {
				if failed := input.requireBinding(); failed != nil {
					return failed
				}
				if failed := require(input.resolved, revision); failed != nil {
					return failed
				}
			} else {
				if failed := input.require(); failed != nil {
					return failed
				}
			}
		}
		return nil
	}
	for _, plan := range plans {
		if plan.previous != nil && sameRecord(*plan.previous, plan.receipt) && plan.before.equal(plan.after) {
			unchanged = append(unchanged, plan.resource)
			continue
		}
		attempt := applyResource(ctx, locks, plan, pending, checkRoute)
		ctx = context.WithoutCancel(ctx)
		if attempt.err == nil {
			applied = append(applied, plan.resource)
			if whole, ok := attempt.journal.(journal); ok && len(inputs) != 0 {
				changed[plan.resource.Destination] = whole.published
			}
			continue
		}
		committed := attempt.committed
		if !committed && attempt.journal != nil {
			current, failed := readReceipt(ctx, st, plan.resource)
			committed = failed == nil && current != nil && sameRecord(*current, attempt.journal.intended())
		}
		final := attempt.err
		if attempt.guard != nil {
			if recovery := recoverResource(ctx, st, attempt.guard); recovery != nil {
				final = newTargetError(final.Code, final.Message+"; recovery: "+recovery.Message, final.Path, final.Errno, final.cause)
			}
		}
		if committed {
			applied = append(applied, plan.resource)
		}
		failedResource := plan.resource
		return transactionOutcome{completed: applied, unchanged: unchanged, failed: &failedResource, err: final}, nil
	}
	failed := inject(ctx, seams.IndexCompletion)
	if failed == nil {
		failed = writeRecord(ctx, st, locks.indexKey, completed, &pending)
	}
	return transactionOutcome{completed: applied, unchanged: unchanged, err: failed}, nil
}

func transactionCompletion(pending index) (index, error) {
	a := pending.activation
	if a != nil && a.phase == LoadoutActivationCleanupPending {
		return pending.withActivation(a.id, LoadoutActivationConfirmed, nil)
	}
	completed, err := completedIndex(pending.bundleID, pending.contextDigest, pending.pending)
	if err != nil || a == nil {
		return completed, err
	}
	return completed.withActivation(a.id, a.phase, a.retained)
}

type resourceAttempt struct {
	journal   transactionJournal
	guard     *resourceLock
	committed bool
	err       *TargetError
}

func applyResource(ctx context.Context, locks *transactionLocks, plan ResourcePlan, pending index, checkRoute func() *TargetError) resourceAttempt {
	st := locks.store
	for _, boundary := range []string{seams.ResourcePrecondition, seams.IndexRequire} {
		if failed := inject(ctx, boundary); failed != nil {
			return resourceAttempt{err: failed}
		}
	}
	if failed := requireIndex(ctx, st, locks.indexKey, &pending); failed != nil {
		return resourceAttempt{err: failed}
	}
	if failed := inject(ctx, seams.GuardLookup); failed != nil {
		return resourceAttempt{err: failed}
	}
	guard := locks.lockFor(plan.resource)
	if guard == nil {
		return resourceAttempt{err: failure(CodeConcurrentChange, "resource lock disagrees", plan.resource.Destination)}
	}
	prepared, failed := prepare(ctx, st, plan, guard)
	if failed != nil {
		return resourceAttempt{guard: guard, err: failed}
	}
	ctx = context.WithoutCancel(ctx)
	attempt := resourceAttempt{journal: prepared, guard: guard}
	if attempt.err = requireIndex(ctx, st, locks.indexKey, &pending); attempt.err != nil {
		return attempt
	}
	if attempt.err = checkRoute(); attempt.err != nil {
		return attempt
	}
	if attempt.committed, attempt.err = publish(ctx, st, prepared); attempt.err != nil {
		return attempt
	}
	attempt.err = cleanup(ctx, st, prepared)
	return attempt
}

func invalidRecord(err error, path string) *TargetError {
	return failure(CodeInvalidState, err.Error(), path)
}

// Ignores cancellation once the preparation exists.
func prepare(ctx context.Context, st store.Store, plan ResourcePlan, guard *resourceLock) (transactionJournal, *TargetError) {
	reference := plan.resource
	destination := reference.Destination
	if !resourceRefsEqual(guard.reference, reference) {
		return nil, failure(CodeConcurrentChange, "resource lock disagrees", destination)
	}
	directory := plan.transactionDirectory
	if !recognizedTransactionDirectory(st, destination, plan.receipt.transactionID, directory) {
		return nil, failure(CodeInvalidState, "planned transaction directory is not recognized", "")
	}
	current, failed := planAncestors(plan)
	if failed != nil {
		return nil, failed
	}
	if !ancestorsEqual(current, plan.ancestors) {
		return nil, failure(CodeConcurrentChange, "resource ancestor changed", destination)
	}
	if failed := requireResource(reference, plan.selectors, plan.before); failed != nil {
		return nil, failed
	}
	if plan.requireExisting && len(plan.before.nodes) == 0 {
		return nil, failure(CodeConcurrentChange, "required existing resource disappeared", destination)
	}
	recorded, failed := readReceipt(ctx, st, reference)
	if failed != nil {
		return nil, failed
	}
	if !sameOptionalReceipt(recorded, plan.previous) {
		return nil, failure(CodeConcurrentChange, "receipt changed during preparation", destination)
	}
	retained, _, failed := transactionRecords(ctx, st, reference)
	if failed != nil {
		return nil, failed
	}
	if retained != nil {
		return nil, failure(CodeRecoveryNeeded, "transaction record retained", retained.directory)
	}
	prepared, err := newPreparation(reference, plan.receipt.transactionID, directory, stateSchemaVersion)
	if err != nil {
		return nil, invalidRecord(err, destination)
	}
	if failed := storeFailure(ctx.Err()); failed != nil {
		return nil, failed
	}
	if failed := writeRecord(ctx, st, preparationKey(reference), prepared, nil); failed != nil {
		return nil, failed
	}
	ctx = context.WithoutCancel(ctx)
	if failed := inject(ctx, seams.Preparation); failed != nil {
		return nil, failed
	}
	if err := sysx.Mkdir(directory, 0o700); err != nil {
		release(ctx, st, prepared)
		if errors.Is(err, syscall.EEXIST) {
			return nil, failure(CodeRecoveryNeeded, "unrecognized transaction data retained", directory)
		}
		return nil, ioFailure(err, directory)
	}
	recordedJournal, staged, failed := stage(ctx, st, plan, directory)
	if failed != nil {
		discard(ctx, directory, staged)
		if exists, checked := pathExists(directory); checked == nil && !exists {
			release(ctx, st, prepared)
		}
		return nil, failed
	}
	if failed := inject(ctx, seams.Prepare); failed != nil {
		return nil, failed
	}
	return recordedJournal, nil
}

type stagedContent struct {
	path      string
	revisions []revision
}

func stage(ctx context.Context, st store.Store, plan ResourcePlan, directory string) (transactionJournal, []stagedContent, *TargetError) {
	storageAncestors, failed := storage(plan, directory)
	if failed != nil {
		return nil, nil, failed
	}
	if failed := inject(ctx, seams.Directory); failed != nil {
		return nil, nil, failed
	}
	stageContent := stageWhole
	if plan.resource.Kind == ResourceSkillContainer {
		stageContent = stageSubtrees
	}
	recorded, staged, failed := stageContent(ctx, plan, directory, storageAncestors)
	if failed != nil {
		return nil, staged, failed
	}
	if failed := validateAncestors(ctx, st, recorded, directory, false); failed != nil {
		return nil, staged, failed
	}
	if failed := requireResource(plan.resource, plan.selectors, plan.before); failed != nil {
		return nil, staged, failed
	}
	if failed := touch(directory); failed != nil {
		return nil, staged, failed
	}
	if failed := inject(ctx, seams.Journal); failed != nil {
		return nil, staged, failed
	}
	if failed := writeStored(ctx, st, journalKey(plan.resource), recorded, store.Absent()); failed != nil {
		return nil, staged, failed
	}
	return recorded, staged, nil
}

func stageWhole(ctx context.Context, plan ResourcePlan, directory string, storageAncestors []ancestor) (transactionJournal, []stagedContent, *TargetError) {
	selected := plan.before
	var staged []stagedContent
	if !plan.after.equal(plan.before) {
		stagingPath, _ := transactionPaths(directory)
		written, failed := writeRevision(stagingPath, plan.after)
		if failed != nil {
			return nil, nil, failed
		}
		if failed := inject(ctx, seams.Staged); failed != nil {
			return nil, nil, failed
		}
		selected = written
		staged = append(staged, stagedContent{path: stagingPath, revisions: []revision{written}})
	}
	recorded, err := newJournal(journal{
		resource:  plan.resource,
		previous:  plan.previous,
		receipt:   plan.receipt,
		before:    plan.before,
		staged:    selected,
		published: selected,
		backup:    plan.before,
		ancestors: storageAncestors,
	}, stateSchemaVersion)
	if err != nil {
		return nil, staged, invalidRecord(err, plan.resource.Destination)
	}
	return recorded, staged, nil
}

func stageSubtrees(ctx context.Context, plan ResourcePlan, directory string, storageAncestors []ancestor) (transactionJournal, []stagedContent, *TargetError) {
	destination := plan.resource.Destination
	if failed := checkRevisionBudget(plan.after, destination); failed != nil {
		return nil, nil, failed
	}
	var staged []stagedContent
	write := func(path string, planned revision) (revision, *TargetError) {
		written, failed := writeRevision(path, planned)
		if failed == nil {
			staged = append(staged, stagedContent{path: path, revisions: []revision{written}})
		}
		return written, failed
	}
	recorded := subtreeJournal{resource: plan.resource, previous: plan.previous, ancestors: storageAncestors}
	for _, planned := range missingNodes(plan.after, plan.before, plan.selectors) {
		written, failed := write(createdDirectoryPath(directory, len(recorded.created)), planned.asRoot())
		if failed != nil {
			return nil, staged, failed
		}
		created := written.nodes[0]
		created.path = planned.path
		recorded.created = append(recorded.created, created)
	}
	for index, selector := range plan.selectors {
		before, err := selectedRevision(plan.before, selector, true)
		if err != nil {
			return nil, staged, invalidRecord(err, destination)
		}
		after, err := selectedRevision(plan.after, selector, true)
		if err != nil {
			return nil, staged, invalidRecord(err, destination)
		}
		if !after.equal(before) {
			var failed *TargetError
			stagingPath, _ := subtreeTransactionPaths(directory, index)
			if after, failed = write(stagingPath, after); failed != nil {
				return nil, staged, failed
			}
		}
		change, err := newSubtreeChange(subtreeChange{path: selector, before: before, staged: after, published: after, backup: before})
		if err != nil {
			return nil, staged, invalidRecord(err, destination)
		}
		recorded.changes = append(recorded.changes, change)
	}
	if len(staged) > 0 {
		if failed := inject(ctx, seams.Staged); failed != nil {
			return nil, staged, failed
		}
	}
	recorded.pruned = missingNodes(plan.before, plan.after, plan.selectors)
	intended, err := receiptWithIdentities(plan.receipt, recorded.created)
	if err != nil {
		return nil, staged, invalidRecord(err, destination)
	}
	recorded.receipt = intended
	result, err := newSubtreeJournal(recorded, subtreeJournalSchemaVersion)
	if err != nil {
		return nil, staged, invalidRecord(err, destination)
	}
	return result, staged, nil
}

func missingNodes(present, absent revision, selectors []string) []node {
	known := make(map[string]bool, len(absent.nodes))
	for _, item := range absent.nodes {
		known[item.path] = true
	}
	return slices.DeleteFunc(slices.Clone(present.nodes), func(item node) bool { return known[item.path] || within(item.path, selectors) })
}

func receiptWithIdentities(planned receipt, created []node) (receipt, error) {
	markers := make([]node, 0, len(planned.createdDirectories))
	for _, marker := range planned.createdDirectories {
		if index := slices.IndexFunc(created, func(item node) bool { return item.path == marker.path }); index >= 0 {
			marker = created[index]
		}
		markers = append(markers, marker)
	}
	return newReceipt(planned.resource, planned.transactionID, planned.claims, planned.provenance, markers, stateSchemaVersion)
}

func ensurePrivate(path string) *TargetError {
	if err := native.EnsurePrivate(path); err != nil {
		return nativeFailure(err)
	}
	return nil
}

func storage(plan ResourcePlan, directory string) ([]ancestor, *TargetError) {
	destination := plan.resource.Destination
	if failed := ensurePrivate(directory); failed != nil {
		return nil, failed
	}
	created := []string{directory, pathx.Join(directory, "staging"), pathx.Join(directory, "backup")}
	expected := make([]revision, 0, 2)
	for _, path := range created[1:] {
		if err := sysx.Mkdir(path, 0o700); err != nil {
			return nil, ioFailure(err, path)
		}
		observed, failed := observe(path)
		if failed != nil {
			return nil, failed
		}
		if failed := ensurePrivate(path); failed != nil {
			return nil, failed
		}
		expected = append(expected, observed)
	}
	storageAncestors, failed := transactionAncestors(destination, directory, plan.subtreePaths()...)
	if failed != nil {
		return nil, failed
	}
	for index, path := range created[1:] {
		if failed := require(path, expected[index]); failed != nil {
			return nil, failed
		}
	}
	retained := slices.DeleteFunc(slices.Clone(storageAncestors), func(item ancestor) bool {
		return slices.ContainsFunc(created, func(path string) bool { return pathsEqual(path, item.path) })
	})
	if !ancestorsEqual(retained, plan.ancestors) {
		return nil, failure(CodeConcurrentChange, "resource ancestor changed", destination)
	}
	return storageAncestors, nil
}

// The modification time is the preparation boundary recovery compares against.
func touch(directory string) *TargetError {
	if err := sysx.TouchNow(directory); err != nil {
		return ioFailure(err, directory)
	}
	return nil
}

func publish(ctx context.Context, st store.Store, recorded transactionJournal) (committed bool, failed *TargetError) {
	directory, failed := transactionDirectory(ctx, st, recorded)
	if failed != nil {
		return false, failed
	}
	if failed := requireJournal(ctx, st, recorded, directory); failed != nil {
		return false, failed
	}
	if failed := validateAncestors(ctx, st, recorded, directory, false); failed != nil {
		return false, failed
	}
	moves := recorded.moves(directory)
	for _, move := range moves {
		if failed := require(move.destination, move.before); failed != nil {
			return false, failed
		}
	}
	if subtrees, ok := recorded.(subtreeJournal); ok {
		if failed := publishDirectories(ctx, subtrees, directory); failed != nil {
			return false, failed
		}
	}
	for index, move := range moves {
		if !move.changed() {
			continue
		}
		if index > 0 {
			if failed := inject(ctx, seams.NextMove); failed != nil {
				return false, failed
			}
		}
		if failed := requireRecordedAncestors(recorded, directory, false); failed != nil {
			return false, failed
		}
		if failed := publishMove(ctx, move); failed != nil {
			return false, failed
		}
	}
	if failed := inject(ctx, seams.Publish); failed != nil {
		return false, failed
	}
	if failed := validateAncestors(ctx, st, recorded, directory, false); failed != nil {
		return false, failed
	}
	for _, move := range moves {
		if failed := require(move.destination, move.published); failed != nil {
			return false, failed
		}
	}
	return publishReceipt(ctx, st, recorded)
}

func publishDirectories(ctx context.Context, recorded subtreeJournal, directory string) *TargetError {
	for index, item := range recorded.created {
		if failed := requireRecordedAncestors(recorded, directory, false); failed != nil {
			return failed
		}
		staged := createdDirectoryPath(directory, index)
		if failed := require(staged, item.asRoot()); failed != nil {
			return failed
		}
		if failed := renameExclusive(ctx, staged, nodePath(recorded.resource.Destination, item)); failed != nil {
			return failed
		}
	}
	return nil
}

func publishMove(ctx context.Context, move contentMove) *TargetError {
	if failed := require(move.stage, move.staged); failed != nil {
		return failed
	}
	if len(move.before.nodes) > 0 {
		if failed := inject(ctx, seams.BackupMove); failed != nil {
			return failed
		}
		if failed := moveRevision(ctx, move.destination, move.vault, move.backup); failed != nil {
			return failed
		}
		for _, boundary := range []string{seams.Backup, seams.Rename} {
			if failed := inject(ctx, boundary); failed != nil {
				return failed
			}
		}
		if failed := require(move.vault, move.backup); failed != nil {
			return failed
		}
	}
	if len(move.staged.nodes) > 0 {
		for _, boundary := range []string{seams.Staging, seams.Rename} {
			if failed := inject(ctx, boundary); failed != nil {
				return failed
			}
		}
		if failed := moveRevision(ctx, move.stage, move.destination, move.staged); failed != nil {
			return failed
		}
	}
	return require(move.destination, move.published)
}

func requirePublished(moves []contentMove) *TargetError {
	for _, move := range moves {
		if failed := require(move.stage, revision{}); failed != nil {
			return failed
		}
		if failed := require(move.destination, move.published); failed != nil {
			return failed
		}
		expectedBackup := move.backup
		if !move.changed() {
			expectedBackup = revision{}
		}
		if failed := require(move.vault, expectedBackup); failed != nil {
			return failed
		}
	}
	return nil
}

func publishReceipt(ctx context.Context, st store.Store, recorded transactionJournal) (committed bool, failed *TargetError) {
	reference := recorded.reference()
	if failed := inject(ctx, seams.PublishReceipt); failed != nil {
		return false, failed
	}
	directory, failed := transactionDirectory(ctx, st, recorded)
	if failed != nil {
		return false, failed
	}
	if failed := requireJournal(ctx, st, recorded, directory); failed != nil {
		return false, failed
	}
	if failed := layout(directory, recorded); failed != nil {
		return false, failed
	}
	if failed := validateAncestors(ctx, st, recorded, directory, false); failed != nil {
		return false, failed
	}
	if failed := requirePublished(recorded.moves(directory)); failed != nil {
		return false, failed
	}
	current, failed := readReceipt(ctx, st, reference)
	if failed != nil {
		return false, failed
	}
	if !sameOptionalReceipt(current, recorded.prior()) {
		return false, failure(CodeConcurrentChange, "receipt changed before commit", reference.Destination)
	}
	if failed := inject(ctx, seams.Receipt); failed != nil {
		return false, failed
	}
	if failed := writeRecord(ctx, st, receiptKey(reference), recorded.intended(), recorded.prior()); failed != nil {
		return false, failed
	}
	for _, boundary := range []string{seams.ReceiptReread, seams.ReceiptCommitted} {
		if failed := inject(ctx, boundary); failed != nil {
			return true, failed
		}
	}
	return true, nil
}
