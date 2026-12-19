package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"

	"github.com/nielsmadan/flyrail/go/flyrail"
	"github.com/nielsmadan/flyrail/go/flyrail/store"
	"github.com/nielsmadan/flyrail/go/internal/jsonx"
)

type activationRequest struct {
	Action   string
	BundleID string `json:"bundle_id"`
	Bundle   string
	Store    string
	Home     string
	Fault    string
	Location struct {
		Root       string
		Profile    string
		SourceName string `json:"source_name"`
		SourcePath string `json:"source_path"`
	}
	Token *struct {
		BundleID      string `json:"bundle_id"`
		ContextDigest string `json:"context_digest"`
		ActivationID  string `json:"activation_id"`
	}
}

type activationFaultStore struct {
	*store.DirectoryStore
	fault       string
	retirements atomic.Int32
}

func (s *activationFaultStore) Write(ctx context.Context, key string, data []byte, expected store.Expected) (bool, error) {
	if s.fault == "final-index" && strings.HasPrefix(key, "index/") {
		var envelope struct {
			Fields struct {
				Phase struct{ Value string }
				Index struct {
					Fields struct {
						Pending  *json.RawMessage
						Previous *json.RawMessage
						Residual []json.RawMessage
					}
				}
			}
		}
		if err := json.Unmarshal(data, &envelope); err != nil {
			return false, err
		}
		fields := envelope.Fields
		index := fields.Index.Fields
		if index.Pending == nil && index.Previous == nil && len(index.Residual) == 0 &&
			(fields.Phase.Value == "pending" || fields.Phase.Value == "confirmed") {
			return false, nil
		}
	}
	if s.fault == "second-retirement" && strings.HasSuffix(key, "/preparation") && s.retirements.Add(1) == 2 {
		return false, nil
	}
	return s.DirectoryStore.Write(ctx, key, data, expected)
}

func activationErrorJSON(failed *flyrail.TargetError) jsonx.Value {
	if failed == nil {
		return jsonx.Null()
	}
	errno := jsonx.Null()
	if failed.Errno != 0 {
		errno = jsonx.BigInt(strconv.FormatUint(uint64(failed.Errno), 10))
	}
	return jsonx.Object(
		member("code", jsonx.String(string(failed.Code))),
		member("message", jsonx.String(failed.Message)),
		member("path", optionalText(failed.Path)),
		member("errno", errno),
	)
}

func activationObservationJSON(observation flyrail.LoadoutActivationObservation) jsonx.Value {
	token := jsonx.Null()
	if value := observation.Token; value != nil {
		token = jsonx.Object(
			member("bundle_id", jsonx.String(value.BundleID())),
			member("context_digest", jsonx.String(value.ContextDigest())),
			member("activation_id", jsonx.String(value.ActivationID())),
		)
	}
	retained := make([]jsonx.Value, 0, len(observation.RetainedAssets))
	for _, path := range observation.RetainedAssets {
		retained = append(retained, jsonx.String(path))
	}
	return jsonx.Object(
		member("phase", jsonx.String(string(observation.Phase))),
		member("token", token),
		member("retained_assets", jsonx.Array(retained...)),
		member("error", activationErrorJSON(observation.Err)),
	)
}

func activationSourceApply(ctx context.Context, request activationRequest, location flyrail.LoadoutLocation, st store.Store) (flyrail.InstallationResult, error) {
	bundle, err := flyrail.OpenBundle(ctx, request.Bundle)
	if err != nil {
		return flyrail.InstallationResult{}, err
	}
	if bundle.ID() != request.BundleID {
		return flyrail.InstallationResult{}, errors.New("activation bundle id disagrees with request")
	}
	found, err := flyrail.DiscoverLoadout(request.Home, "", nil)
	if err != nil {
		return flyrail.InstallationResult{}, err
	}
	if found.Setup == nil {
		if found.Diagnostic != nil {
			return flyrail.InstallationResult{}, fmt.Errorf("no Loadout setup: %w", found.Diagnostic)
		}
		return flyrail.InstallationResult{}, errors.New("no Loadout setup")
	}
	destination, err := found.Setup.Select(location.SourceName(), []flyrail.Agent{flyrail.AgentClaude}, false)
	if err != nil {
		return flyrail.InstallationResult{}, err
	}
	if destination.Location() != location {
		return flyrail.InstallationResult{}, errors.New("discovered Loadout location disagrees with request")
	}
	platform := flyrail.PlatformLinux
	if runtime.GOOS == "darwin" {
		platform = flyrail.PlatformMacOS
	}
	preview, err := flyrail.PreviewLoadout(ctx, bundle, destination, st, flyrail.LoadoutOptions{Platform: platform})
	if err != nil {
		return flyrail.InstallationResult{}, err
	}
	return flyrail.ApplyLoadout(ctx, preview, flyrail.LockOptions{}).Lifecycle, nil
}

func activationOperation(ctx context.Context, request activationRequest, location flyrail.LoadoutLocation, st store.Store) (flyrail.InstallationResult, flyrail.LoadoutActivationObservation, error) {
	var result flyrail.InstallationResult
	var activation flyrail.LoadoutActivationObservation
	var err error
	switch request.Action {
	case "apply":
		result, err = activationSourceApply(ctx, request, location, st)
	case "inspect":
		result.Observation, err = flyrail.InspectLoadout(ctx, request.BundleID, location, st)
	case "remove":
		preview, err := flyrail.PreviewLoadoutRemoval(ctx, request.BundleID, location, st, false)
		if err != nil {
			return result, activation, err
		}
		result = flyrail.ApplyLoadout(ctx, preview, flyrail.LockOptions{}).Lifecycle
	case "recover":
		recovered, recoverErr := flyrail.RecoverLoadout(ctx, request.BundleID, location, st, flyrail.LockOptions{})
		result, err = recovered.Lifecycle, recoverErr
	case "confirm":
		if request.Token == nil || request.Token.BundleID != request.BundleID {
			return result, activation, errors.New("confirmation action requires the bundle's token")
		}
		token, err := flyrail.NewLoadoutActivationToken(request.Token.BundleID, request.Token.ContextDigest, request.Token.ActivationID)
		if err != nil {
			return result, activation, err
		}
		preview, err := flyrail.PreviewLoadoutConfirmation(ctx, token, location, st)
		if err != nil {
			return result, activation, err
		}
		confirmed := flyrail.ApplyLoadoutConfirmation(ctx, preview, flyrail.LockOptions{})
		return confirmed.Lifecycle, confirmed.Activation, nil
	default:
		return result, activation, fmt.Errorf("unknown Loadout activation action %q", request.Action)
	}
	if err != nil {
		return result, activation, err
	}
	activation, err = flyrail.InspectLoadoutActivation(ctx, request.BundleID, location, st)
	return result, activation, err
}

func loadoutActivationCommand(ctx context.Context, _ options, stdin io.Reader, stdout io.Writer) error {
	var request activationRequest
	if err := json.NewDecoder(io.LimitReader(stdin, maxStateInput)).Decode(&request); err != nil {
		return err
	}
	value := request.Location
	location, err := flyrail.NewLoadoutLocation(value.Root, value.Profile, value.SourceName, value.SourcePath)
	if err != nil {
		return err
	}
	directory, err := store.NewDirectoryStore(ctx, request.Store)
	if err != nil {
		return err
	}
	st := &activationFaultStore{DirectoryStore: directory, fault: request.Fault}
	result, activation, err := activationOperation(ctx, request, location, st)
	if err != nil {
		return err
	}
	source := result.Observation
	return emit(stdout, jsonx.Object(
		member("status", optionalText(string(result.Status))),
		member("error", activationErrorJSON(result.Err)),
		member("source", jsonx.Object(
			member("current", jsonx.Bool(source.Current)),
			member("pending", jsonx.Bool(source.Pending)),
			member("version", optionalText(source.Version)),
		)),
		member("activation", activationObservationJSON(activation)),
	))
}
