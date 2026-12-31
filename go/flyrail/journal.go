package flyrail

import (
	"context"
	"strconv"

	"github.com/nielsmadan/flyrail/go/flyrail/store"
	"github.com/nielsmadan/flyrail/go/internal/pathx"
)

type transactionJournal interface {
	stateRecord
	reference() ResourceRef
	prior() *receipt
	intended() receipt
	evidence() []ancestor
	moves(directory string) []contentMove
}

type contentMove struct {
	destination string
	stage       string
	vault       string
	before      revision
	staged      revision
	published   revision
	backup      revision
}

func (m contentMove) changed() bool { return !m.before.equal(m.staged) }

func (j journal) reference() ResourceRef { return j.resource }
func (j journal) prior() *receipt        { return j.previous }
func (j journal) intended() receipt      { return j.receipt }
func (j journal) evidence() []ancestor   { return j.ancestors }

func (j journal) moves(directory string) []contentMove {
	stage, vault := transactionPaths(directory)
	return []contentMove{{
		destination: j.resource.Destination, stage: stage, vault: vault,
		before: j.before, staged: j.staged, published: j.published, backup: j.backup,
	}}
}

func (j subtreeJournal) reference() ResourceRef { return j.resource }
func (j subtreeJournal) prior() *receipt        { return j.previous }
func (j subtreeJournal) intended() receipt      { return j.receipt }
func (j subtreeJournal) evidence() []ancestor   { return j.ancestors }

func (j subtreeJournal) moves(directory string) []contentMove {
	moves := make([]contentMove, 0, len(j.changes))
	for index, change := range j.changes {
		stage, vault := subtreeTransactionPaths(directory, index)
		moves = append(moves, contentMove{
			destination: pathx.Join(j.resource.Destination, change.path), stage: stage, vault: vault,
			before: change.before, staged: change.staged, published: change.published, backup: change.backup,
		})
	}
	return moves
}

func transactionPaths(directory string) (staged, backup string) {
	return pathx.Join(directory, "staging", "resource"), pathx.Join(directory, "backup", "resource")
}

func subtreeTransactionPaths(directory string, index int) (staged, backup string) {
	name := "subtree-" + strconv.Itoa(index)
	return pathx.Join(directory, "staging", name), pathx.Join(directory, "backup", name)
}

func createdDirectoryPath(directory string, index int) string {
	return pathx.Join(directory, "staging", "directory-"+strconv.Itoa(index))
}

func transactionEntryPaths(recorded transactionJournal, directory string) map[string]bool {
	paths := map[string]bool{}
	for _, move := range recorded.moves(directory) {
		paths[move.stage], paths[move.vault] = true, true
	}
	if subtrees, ok := recorded.(subtreeJournal); ok {
		for index := range subtrees.created {
			paths[createdDirectoryPath(directory, index)] = true
		}
	}
	return paths
}

func (n node) asRoot() revision {
	n.path = ""
	return revision{nodes: []node{n}}
}

func readJournal(ctx context.Context, st store.Store, reference ResourceRef) (transactionJournal, *TargetError) {
	key := journalKey(reference)
	data, present, err := st.Read(ctx, key)
	if err != nil {
		return nil, storeFailure(err)
	}
	if !present {
		return nil, nil
	}
	raw, err := parseState(data)
	if tag, _ := raw.Get("type"); reference.Kind == ResourceSkillContainer && stringOf(tag) == "SubtreeJournal" {
		recorded, failed := decodeStoredState(st, key, data, raw, err, "SubtreeJournal", subtreeJournalFromState)
		if failed != nil {
			return nil, failed
		}
		return recorded, nil
	}
	recorded, failed := decodeStoredState(st, key, data, raw, err, "Journal", journalFromState)
	if failed != nil {
		return nil, failed
	}
	return recorded, nil
}
