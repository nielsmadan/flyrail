package flyrail

import (
	"encoding/json"
	"testing"
)

type containerVectors struct {
	Records []struct {
		Name  string
		UTF8  string
		Valid bool
	}
	Lifecycles      []containerLifecycle
	Recoveries      []subtreeRecovery
	Preparations    []containerPreparation
	WholeRecoveries []wholeRecovery `json:"whole_recoveries"`
}

type containerLifecycle struct {
	Name       string
	Tree       map[string]any
	Unreadable []string
	Kept       []string
	Identity   []string
	Steps      []struct {
		Write      map[string]any
		Unreadable []string
		Delete     []string
		Inspect    string
		Current    bool
		Install    *struct {
			Bundle  string
			Version string
			Skills  map[string]string
		}
		Remove *struct{ Bundle string }
		Status OperationStatus
		Code   ErrorCode
		Tree   *map[string]any
	}
}

type recoveryExpectation struct {
	Status string
	Code   ErrorCode
	Tree   map[string]any
}

type containerPreparation struct {
	Name     string
	Staging  map[string]any
	Backup   map[string]any
	Expected recoveryExpectation
}

type containerRecovery struct {
	Name        string
	Committed   bool
	Replaced    map[string]any
	Removed     []string
	Disturbance map[string]any
	Touched     []string
	Cleaning    string
	Unknown     map[string]any
	Modes       map[string]string
	Expected    recoveryExpectation
}

type subtreeRecovery struct {
	containerRecovery
	Neighbors map[string]any
	Created   []struct{ Path, State string }
	Pruned    []string
	Changes   []struct {
		Path   string
		Before *string
		After  *string
		State  string
	}
}

type wholeRecovery struct {
	containerRecovery
	Before map[string]any
	After  map[string]any
	State  string
}

func readContainerVectors(t *testing.T) containerVectors {
	t.Helper()
	var vectors containerVectors
	if err := json.Unmarshal(fixture(t, "containers.json"), &vectors); err != nil {
		t.Fatal(err)
	}
	for section, size := range map[string]int{
		"records": len(vectors.Records), "lifecycles": len(vectors.Lifecycles), "recoveries": len(vectors.Recoveries),
		"preparations": len(vectors.Preparations), "whole_recoveries": len(vectors.WholeRecoveries),
	} {
		if size == 0 {
			t.Fatalf("containers.json section %s is missing or empty", section)
		}
	}
	return vectors
}

func TestSubtreeJournalRecordVectors(t *testing.T) {
	for _, vector := range readContainerVectors(t).Records {
		t.Run(vector.Name, func(t *testing.T) {
			encoded, err := roundTrip([]byte(vector.UTF8), subtreeJournalFromState)
			if !vector.Valid {
				if err == nil {
					t.Fatalf("invalid record decoded as %s", encoded)
				}
				return
			}
			if err != nil || string(encoded) != vector.UTF8 {
				t.Fatalf("round trip = %s, %v", encoded, err)
			}
		})
	}
}
