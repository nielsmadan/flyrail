package flyrail

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/nielsmadan/flyrail/go/flyrail/store"
)

type discoveryVector struct {
	Name            string
	Files           map[string]string
	Env             map[string]string
	Status          LoadoutStatus
	Code            string
	Profile         string
	Chain           []string
	Sources         []string
	SourcePaths     []string `json:"source_paths"`
	Harnesses       []Agent
	InstructionPath string   `json:"instruction_path"`
	InstructionKey  []string `json:"instruction_key"`
}

func loadoutFixtureFile(t *testing.T, root, relative, data string) {
	t.Helper()
	path := filepath.Join(root, relative)
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(strings.ReplaceAll(data, "{root}", root)), 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestLoadoutDiscoveryVectors(t *testing.T) {
	var values struct{ Discovery []discoveryVector }
	if err := json.Unmarshal(fixture(t, "loadout.json"), &values); err != nil {
		t.Fatal(err)
	}
	for _, example := range values.Discovery {
		t.Run(example.Name, func(t *testing.T) {
			root, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			for name, text := range example.Files {
				loadoutFixtureFile(t, root, name, text)
			}
			for key, value := range example.Env {
				example.Env[key] = strings.ReplaceAll(value, "{root}", root)
			}
			found, err := DiscoverLoadout(filepath.Join(root, "home"), "", example.Env)
			if err != nil || found.Status != example.Status {
				t.Fatalf("discover got status %s, diagnostic %v, error %v", found.Status, found.Diagnostic, err)
			}
			if example.Status == LoadoutInvalid {
				if found.Diagnostic == nil || found.Diagnostic.Code != example.Code {
					t.Fatalf("expected %s, got %+v", example.Code, found.Diagnostic)
				}
			}
			if example.Status != LoadoutAvailable {
				return
			}
			setup := found.Setup
			chain := setup.ProfileChain()
			for i, path := range chain {
				chain[i], err = filepath.Rel(root, path)
				if err != nil {
					t.Fatal(err)
				}
			}
			var sources []string
			for _, source := range setup.Sources() {
				sources = append(sources, source.Name())
			}
			if example.SourcePaths != nil {
				paths := make([]string, 0, len(sources))
				for _, item := range setup.Sources() {
					path, err := filepath.Rel(root, item.Path())
					if err != nil {
						t.Fatal(err)
					}
					paths = append(paths, filepath.ToSlash(path))
				}
				if !slices.Equal(paths, example.SourcePaths) {
					t.Fatalf("source paths: %v", paths)
				}
			}
			var agents []Agent
			for _, h := range setup.Harnesses() {
				agents = append(agents, h.Agent())
			}
			if setup.Profile() != example.Profile || !slices.Equal(chain, example.Chain) ||
				!slices.Equal(sources, example.Sources) || !slices.Equal(agents, example.Harnesses) {
				t.Fatalf("wrong setup profile=%q chain=%v sources=%v agents=%v", setup.Profile(), chain, sources, agents)
			}
			if example.InstructionPath != "" {
				selectors := setup.Selectors()
				if len(selectors) != 1 || selectors[0].Manifest() != filepath.Join(root, example.InstructionPath) ||
					!slices.Equal(selectors[0].Key(), example.InstructionKey) {
					t.Fatalf("wrong selector: %+v", selectors)
				}
			}
		})
	}
}

func TestLoadoutSharedMCPPreviews(t *testing.T) {
	var vectors struct {
		Previews []struct {
			Name         string
			Files        map[string]string
			Harnesses    []Agent
			Code         *string
			EnvReference bool `json:"env_reference"`
		} `json:"mcp_previews"`
	}
	if err := json.Unmarshal(fixture(t, "loadout.json"), &vectors); err != nil {
		t.Fatal(err)
	}
	for _, vector := range vectors.Previews {
		t.Run(vector.Name, func(t *testing.T) {
			root, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			for path, data := range vector.Files {
				loadoutFixtureFile(t, root, path, data)
			}
			found, err := DiscoverLoadout(filepath.Join(root, "home"), "", nil)
			if err != nil || found.Setup == nil {
				t.Fatalf("discover: %+v %v", found, err)
			}
			selected, err := found.Setup.Select("local", vector.Harnesses, false)
			if err != nil {
				t.Fatal(err)
			}
			state, err := store.NewDirectoryStore(t.Context(), filepath.Join(root, "state"))
			if err != nil {
				t.Fatal(err)
			}
			var environment map[string]EnvironmentValue
			if vector.EnvReference {
				token, err := NewEnvRef("REVIEW_TOKEN")
				if err != nil {
					t.Fatal(err)
				}
				environment = map[string]EnvironmentValue{"TOKEN": token}
			}
			command, err := NewCommand([]CommandArgument{ArgText("review")}, environment, nil)
			if err != nil {
				t.Fatal(err)
			}
			mcp, err := NewMCPArtifact("server", "review", command)
			if err != nil {
				t.Fatal(err)
			}
			identity, err := NewBundleIdentity("toolbox", "1")
			if err != nil {
				t.Fatal(err)
			}
			bundle, err := NewBundle(identity, []Artifact{mcp}, nil, nil)
			if err != nil {
				t.Fatal(err)
			}
			plan, err := PreviewLoadout(t.Context(), bundle, selected, state, LoadoutOptions{Platform: PlatformMacOS})
			if err != nil {
				t.Fatal(err)
			}
			if plan.Applicable() != (vector.Code == nil) {
				t.Fatalf("preview: %+v %v", plan.Diagnostic(), plan.Lifecycle().Err())
			}
			if vector.Code != nil && (plan.Diagnostic() == nil || plan.Diagnostic().Code != *vector.Code) {
				t.Fatalf("want %q got %+v", *vector.Code, plan.Diagnostic())
			}
		})
	}
}

func TestLoadoutSharedSkillLifecycles(t *testing.T) {
	var vectors struct {
		Lifecycles []struct {
			Name             string
			Files            map[string]string
			Harnesses        []Agent
			UpdatedHarnesses []Agent `json:"updated_harnesses"`
			Code             *string
			Installed        string
			Updated          string
		} `json:"skill_lifecycles"`
	}
	if err := json.Unmarshal(fixture(t, "loadout.json"), &vectors); err != nil {
		t.Fatal(err)
	}
	for _, vector := range vectors.Lifecycles {
		t.Run(vector.Name, func(t *testing.T) {
			root, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			for path, data := range vector.Files {
				loadoutFixtureFile(t, root, path, data)
			}
			state, err := store.NewDirectoryStore(t.Context(), filepath.Join(root, "state"))
			if err != nil {
				t.Fatal(err)
			}
			tree, err := NewTreeContent([]BundleEntry{
				{Path: "SKILL.md", Data: []byte("---\nname: review\ndescription: Review\n---\n")},
			})
			if err != nil {
				t.Fatal(err)
			}
			skill, err := NewSkillArtifact("skill", "review", tree)
			if err != nil {
				t.Fatal(err)
			}
			identity, err := NewBundleIdentity("toolbox", "1")
			if err != nil {
				t.Fatal(err)
			}
			bundle, err := NewBundle(identity, []Artifact{skill}, nil, nil)
			if err != nil {
				t.Fatal(err)
			}
			plan := func(agents []Agent) *LoadoutPreview {
				t.Helper()
				found, err := DiscoverLoadout(filepath.Join(root, "home"), "", nil)
				if err != nil || found.Setup == nil {
					t.Fatalf("discover: %+v %v", found, err)
				}
				selected, err := found.Setup.Select("local", agents, false)
				if err != nil {
					t.Fatal(err)
				}
				preview, err := PreviewLoadout(t.Context(), bundle, selected, state, LoadoutOptions{Platform: PlatformMacOS})
				if err != nil {
					t.Fatal(err)
				}
				return preview
			}
			apply := func(preview *LoadoutPreview, expected string) {
				t.Helper()
				if result := ApplyLoadout(t.Context(), preview, LockOptions{}); result.Lifecycle.Status != StatusApplied {
					t.Fatalf("apply: %+v", result.Lifecycle)
				}
				raw, err := os.ReadFile(filepath.Join(root, "setup", "loadout.toml"))
				if err != nil || string(raw) != expected {
					t.Fatalf("manifest: %q %v, want %q", raw, err, expected)
				}
			}
			first := plan(vector.Harnesses)
			if vector.Code != nil {
				if issue := first.Diagnostic(); issue == nil || issue.Code != *vector.Code {
					t.Fatalf("want %q got %+v", *vector.Code, issue)
				}
				return
			}
			apply(first, vector.Installed)
			apply(plan(vector.UpdatedHarnesses), vector.Updated)
			removal, err := PreviewLoadoutRemoval(t.Context(), bundle.ID(), first.Location(), state, false)
			if err != nil {
				t.Fatal(err)
			}
			apply(removal, vector.Files["setup/loadout.toml"])
		})
	}
}

func loadoutTestBundle(t *testing.T, version, guide string) *Bundle {
	t.Helper()
	bundleID, err := NewBundleIdentity("loadout-probe", version)
	if err != nil {
		t.Fatal(err)
	}
	instruction, err := NewInstructionArtifact("guide", guide)
	if err != nil {
		t.Fatal(err)
	}
	token, err := NewEnvRef("REVIEW_TOKEN")
	if err != nil {
		t.Fatal(err)
	}
	transport, err := NewHTTPTransport("https://example.test/mcp", &token)
	if err != nil {
		t.Fatal(err)
	}
	mcp, err := NewMCPArtifact("server", "review-http", transport)
	if err != nil {
		t.Fatal(err)
	}
	tree, err := NewTreeContent([]BundleEntry{
		{Path: "SKILL.md", Data: []byte("---\nname: review\ndescription: Review\n---\n")},
		{Path: "assets/input.bin", Data: []byte{0, 255}},
	})
	if err != nil {
		t.Fatal(err)
	}
	skill, err := NewSkillArtifact("skill", "review", tree)
	if err != nil {
		t.Fatal(err)
	}
	bundle, err := NewBundle(bundleID, []Artifact{instruction, mcp, skill}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	return bundle
}

func TestLoadoutSourceLifecycle(t *testing.T) {
	ctx := t.Context()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	home := filepath.Join(root, "home")
	source := filepath.Join(root, "source")
	const registration = "home/.config/loadout/config.toml"
	const manifest = "# keep me\n[[source]]\nname='local'\npath='.'\n[claude]\ninstructions=[]\n[codex]\ninstructions=[]\n"
	const valid = "source='{root}/source'\n"
	loadoutFixtureFile(t, root, registration, valid)
	loadoutFixtureFile(t, root, "source/loadout.toml", manifest)
	state, err := store.NewDirectoryStore(ctx, filepath.Join(root, "state"))
	if err != nil {
		t.Fatal(err)
	}
	options := LoadoutOptions{Platform: PlatformMacOS}
	plan := func(bundle *Bundle, agents []Agent, accept bool) *LoadoutPreview {
		t.Helper()
		found, err := DiscoverLoadout(home, "", nil)
		if err != nil || found.Setup == nil {
			t.Fatalf("discover: %+v %v", found, err)
		}
		selected, err := found.Setup.Select("local", agents, accept)
		if err != nil {
			t.Fatal(err)
		}
		preview, err := PreviewLoadout(ctx, bundle, selected, state, options)
		if err != nil {
			t.Fatal(err)
		}
		return preview
	}
	bundle := loadoutTestBundle(t, "1", "Read the diff.")
	denied := plan(bundle, []Agent{AgentClaude}, false)
	if issue := denied.Diagnostic(); issue == nil || issue.Code != "shared-scope" {
		t.Fatalf("expected shared scope: %+v", issue)
	}
	agents := []Agent{AgentClaude, AgentCodex}
	stale := plan(bundle, agents, false)
	loadoutFixtureFile(t, root, registration, valid+"# changed\n")
	if result := ApplyLoadout(ctx, stale, LockOptions{}); result.Lifecycle.Err == nil || result.Lifecycle.Err.Code != CodeConcurrentChange {
		t.Fatalf("stale result: %+v", result)
	}
	first := plan(bundle, agents, false)
	if result := ApplyLoadout(ctx, first, LockOptions{}); !result.SyncRequired() || result.Lifecycle.Status != StatusApplied {
		t.Fatalf("install result: %+v", result.Lifecycle)
	}
	raw, err := os.ReadFile(filepath.Join(source, "skills", "review", "assets", "input.bin"))
	if err != nil || string(raw) != "\x00\xff" {
		t.Fatalf("skill asset: %v %v", raw, err)
	}
	metadata, err := os.ReadFile(filepath.Join(source, "mcp.toml"))
	if err != nil || !strings.Contains(string(metadata), `auth_env_var = "REVIEW_TOKEN"`) {
		t.Fatalf("invalid stored definition: %s %v", metadata, err)
	}
	if repeated := ApplyLoadout(ctx, plan(bundle, agents, false), LockOptions{}); repeated.Lifecycle.Status != StatusUnchanged {
		t.Fatalf("repeat: %+v", repeated.Lifecycle)
	}
	upgrade := plan(loadoutTestBundle(t, "2", "Review the patch."), agents, false)
	if result := ApplyLoadout(ctx, upgrade, LockOptions{}); result.Lifecycle.Status != StatusApplied {
		t.Fatalf("upgrade: %+v", result.Lifecycle)
	}
	loadoutFixtureFile(t, root, registration, "source='~/missing'\n")
	observed, err := InspectLoadout(ctx, bundle.ID(), first.Location(), state)
	if err != nil || !observed.Current {
		t.Fatalf("source-free inspection: %+v %v", observed, err)
	}
	retirement, err := PreviewLoadoutRemoval(ctx, bundle.ID(), first.Location(), state, false)
	if err != nil {
		t.Fatal(err)
	}
	if result := ApplyLoadout(ctx, retirement, LockOptions{}); !result.SyncRequired() || result.Lifecycle.Status != StatusApplied {
		t.Fatalf("remove: %+v", result.Lifecycle)
	}
	current, err := os.ReadFile(filepath.Join(source, "loadout.toml"))
	if err != nil || string(current) != manifest {
		t.Fatalf("restored manifest: %s %v", current, err)
	}
}

func loadoutCaseAliasingSupported(t *testing.T, root string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(root, "flyrail-case-probe"), []byte("probe"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(filepath.Join(root, "FLYRAIL-CASE-PROBE")); err != nil {
		t.Skip("case-alias routing needs a case-insensitive filesystem")
	}
}

func loadoutCaseAliasSkill(t *testing.T, version string) *Bundle {
	t.Helper()
	tree, err := NewTreeContent([]BundleEntry{
		{Path: "SKILL.md", Data: []byte("---\nname: review\ndescription: Review\n---\n")},
	})
	if err != nil {
		t.Fatal(err)
	}
	skill, err := NewSkillArtifact("skill", "review", tree)
	if err != nil {
		t.Fatal(err)
	}
	identity, err := NewBundleIdentity("toolbox", version)
	if err != nil {
		t.Fatal(err)
	}
	bundle, err := NewBundle(identity, []Artifact{skill}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	return bundle
}

func TestLoadoutCaseAliasRegistrationAppliesUpdatesAndRemovesInOnePass(t *testing.T) {
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	loadoutCaseAliasingSupported(t, root)
	source := filepath.Join(root, "source")
	nested := filepath.Join(source, "extra")
	if err := os.MkdirAll(nested, 0o700); err != nil {
		t.Fatal(err)
	}
	manifest := "[[source]]\nname = 'local'\npath = '.'\n[[source]]\nname = 'spare'\npath = './Extra'\n[claude]\n[codex]\n"
	if err := os.WriteFile(filepath.Join(source, "loadout.toml"), []byte(manifest), 0o600); err != nil {
		t.Fatal(err)
	}
	loadoutFixtureFile(t, root, "home/.config/loadout/config.toml",
		"source = '"+filepath.Join(root, "Source")+"'\n")
	state, err := store.NewDirectoryStore(t.Context(), filepath.Join(root, "state"))
	if err != nil {
		t.Fatal(err)
	}
	agents := []Agent{AgentClaude, AgentCodex}
	chosen := func() *LoadoutDestination {
		found, err := DiscoverLoadout(filepath.Join(root, "home"), "", nil)
		if err != nil || found.Setup == nil {
			t.Fatalf("discover: %+v %v", found, err)
		}
		if found.Setup.Root() != source {
			t.Fatalf("setup root %q, want %q", found.Setup.Root(), source)
		}
		if paths := []string{found.Setup.Sources()[0].Path(), found.Setup.Sources()[1].Path()}; paths[0] != source || paths[1] != nested {
			t.Fatalf("source paths %v, want [%s %s]", paths, source, nested)
		}
		selected, err := found.Setup.Select("local", agents, false)
		if err != nil {
			t.Fatal(err)
		}
		if selected.Location().Root() != source || selected.Location().SourcePath() != source {
			t.Fatalf("location: %+v", selected.Location())
		}
		return selected
	}
	plan := func(bundle *Bundle) *LoadoutPreview {
		t.Helper()
		preview, err := PreviewLoadout(t.Context(), bundle, chosen(), state, LoadoutOptions{Platform: PlatformMacOS})
		if err != nil {
			t.Fatal(err)
		}
		return preview
	}
	installed := manifest + "[skills]\n[skills.review]\nharnesses = [\"claude\", \"codex\"]\nrender = false\n"
	first := plan(loadoutCaseAliasSkill(t, "1"))
	if !first.Applicable() {
		t.Fatalf("preview: %+v", first.Diagnostic())
	}
	if result := ApplyLoadout(t.Context(), first, LockOptions{}); result.Lifecycle.Status != StatusApplied {
		t.Fatalf("apply: %+v", result.Lifecycle)
	}
	if raw, err := os.ReadFile(filepath.Join(source, "loadout.toml")); err != nil || string(raw) != installed {
		t.Fatalf("installed manifest: %q %v", raw, err)
	}
	if raw, err := os.ReadFile(filepath.Join(source, "skills", "review", "SKILL.md")); err != nil || len(raw) == 0 {
		t.Fatalf("skill document: %q %v", raw, err)
	}
	upgrade := plan(loadoutCaseAliasSkill(t, "2"))
	if result := ApplyLoadout(t.Context(), upgrade, LockOptions{}); result.Lifecycle.Status != StatusApplied {
		t.Fatalf("upgrade: %+v", result.Lifecycle)
	}
	removal, err := PreviewLoadoutRemoval(t.Context(), "toolbox", first.Location(), state, false)
	if err != nil {
		t.Fatal(err)
	}
	if result := ApplyLoadout(t.Context(), removal, LockOptions{}); result.Lifecycle.Status != StatusApplied {
		t.Fatalf("removal: %+v", result.Lifecycle)
	}
	if raw, err := os.ReadFile(filepath.Join(source, "loadout.toml")); err != nil || string(raw) != manifest {
		t.Fatalf("restored manifest: %q %v", raw, err)
	}
	if _, err := os.Lstat(filepath.Join(source, "skills", "review", "SKILL.md")); !os.IsNotExist(err) {
		t.Fatalf("skill document survived removal: %v", err)
	}
}

func TestLoadoutCaseAliasManifestFileNameAppliesInOnePass(t *testing.T) {
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	loadoutCaseAliasingSupported(t, root)
	source := filepath.Join(root, "source")
	if err := os.MkdirAll(source, 0o700); err != nil {
		t.Fatal(err)
	}
	manifest := "[[source]]\nname = 'local'\npath = '.'\n[claude]\n[codex]\n"
	if err := os.WriteFile(filepath.Join(source, "Loadout.toml"), []byte(manifest), 0o600); err != nil {
		t.Fatal(err)
	}
	loadoutFixtureFile(t, root, "home/.config/loadout/config.toml", "source = '"+source+"'\n")
	state, err := store.NewDirectoryStore(t.Context(), filepath.Join(root, "state"))
	if err != nil {
		t.Fatal(err)
	}
	found, err := DiscoverLoadout(filepath.Join(root, "home"), "", nil)
	if err != nil || found.Setup == nil {
		t.Fatalf("discover: %+v %v", found, err)
	}
	chain := found.Setup.ProfileChain()
	if len(chain) != 1 || chain[0] != filepath.Join(source, "Loadout.toml") {
		t.Fatalf("profile chain %v", chain)
	}
	selected, err := found.Setup.Select("local", []Agent{AgentClaude, AgentCodex}, false)
	if err != nil {
		t.Fatal(err)
	}
	first, err := PreviewLoadout(t.Context(), loadoutCaseAliasSkill(t, "1"), selected, state,
		LoadoutOptions{Platform: PlatformMacOS})
	if err != nil {
		t.Fatal(err)
	}
	if !first.Applicable() {
		t.Fatalf("preview: %+v", first.Diagnostic())
	}
	if result := ApplyLoadout(t.Context(), first, LockOptions{}); result.Lifecycle.Status != StatusApplied {
		t.Fatalf("apply: %+v", result.Lifecycle)
	}
	if raw, err := os.ReadFile(filepath.Join(source, "Loadout.toml")); err != nil ||
		!strings.Contains(string(raw), "[skills.review]") {
		t.Fatalf("installed manifest: %q %v", raw, err)
	}
	removal, err := PreviewLoadoutRemoval(t.Context(), "toolbox", first.Location(), state, false)
	if err != nil {
		t.Fatal(err)
	}
	if result := ApplyLoadout(t.Context(), removal, LockOptions{}); result.Lifecycle.Status != StatusApplied {
		t.Fatalf("removal: %+v", result.Lifecycle)
	}
	if raw, err := os.ReadFile(filepath.Join(source, "Loadout.toml")); err != nil || string(raw) != manifest {
		t.Fatalf("restored manifest: %q %v", raw, err)
	}
}

func TestLoadoutCaseAliasRegistrationPreservesLinkAndAbsentInputRules(t *testing.T) {
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	loadoutCaseAliasingSupported(t, root)
	source := filepath.Join(root, "real", "source")
	if err := os.MkdirAll(source, 0o700); err != nil {
		t.Fatal(err)
	}
	manifest := "[[source]]\nname = 'local'\npath = '.'\n[claude]\n[codex]\n"
	if err := os.WriteFile(filepath.Join(source, "loadout.toml"), []byte(manifest), 0o600); err != nil {
		t.Fatal(err)
	}
	alias := filepath.Join(root, "alias")
	if err := os.Symlink(filepath.Join(root, "real"), alias); err != nil {
		t.Fatal(err)
	}
	loadoutFixtureFile(t, root, "home/.config/loadout/config.toml",
		"source = '"+filepath.Join(alias, "Source")+"'\n")
	state, err := store.NewDirectoryStore(t.Context(), filepath.Join(root, "state"))
	if err != nil {
		t.Fatal(err)
	}
	found, err := DiscoverLoadout(filepath.Join(root, "home"), "", nil)
	if err != nil || found.Setup == nil {
		t.Fatalf("discover: %+v %v", found, err)
	}
	if found.Setup.Root() != source {
		t.Fatalf("setup root %q, want %q", found.Setup.Root(), source)
	}
	selected, err := found.Setup.Select("local", []Agent{AgentClaude, AgentCodex}, false)
	if err != nil {
		t.Fatal(err)
	}
	command, err := NewCommand([]CommandArgument{ArgText("review")}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	mcp, err := NewMCPArtifact("server", "review", command)
	if err != nil {
		t.Fatal(err)
	}
	identity, err := NewBundleIdentity("toolbox", "1")
	if err != nil {
		t.Fatal(err)
	}
	bundle, err := NewBundle(identity, []Artifact{mcp}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	plan, err := PreviewLoadout(t.Context(), bundle, selected, state, LoadoutOptions{Platform: PlatformLinux})
	if err != nil {
		t.Fatal(err)
	}
	if !plan.Applicable() {
		t.Fatalf("preview: %+v", plan.Diagnostic())
	}
	if result := ApplyLoadout(t.Context(), plan, LockOptions{}); result.Lifecycle.Status != StatusApplied {
		t.Fatalf("apply: %+v", result.Lifecycle)
	}
	definitions, err := os.ReadFile(filepath.Join(source, "mcp.toml"))
	if err != nil || !strings.Contains(string(definitions), `command = "review"`) {
		t.Fatalf("mcp definitions: %s %v", definitions, err)
	}
	if err := os.Symlink(filepath.Join(source, "not-there.toml"), filepath.Join(source, "work.toml")); err != nil {
		t.Fatal(err)
	}
	loadoutFixtureFile(t, root, "home/.config/loadout/config.toml",
		"source = '"+filepath.Join(alias, "Source")+"'\nprofile = 'work'\n")
	broken, err := DiscoverLoadout(filepath.Join(root, "home"), "", nil)
	if err != nil {
		t.Fatal(err)
	}
	if broken.Status != LoadoutInvalid || broken.Diagnostic == nil || broken.Diagnostic.Code != "invalid-profile" {
		t.Fatalf("broken discovery: %+v %v", broken, err)
	}
}

func TestLoadoutCaseAliasSliceDestinationsRejected(t *testing.T) {
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	loadoutCaseAliasingSupported(t, root)
	source := filepath.Join(root, "source")
	if err := os.MkdirAll(filepath.Join(source, "Skills"), 0o700); err != nil {
		t.Fatal(err)
	}
	manifest := "[[source]]\nname = 'local'\npath = '.'\n[claude]\n[codex]\n"
	if err := os.WriteFile(filepath.Join(source, "loadout.toml"), []byte(manifest), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(source, "Mcp.toml"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	loadoutFixtureFile(t, root, "home/.config/loadout/config.toml", "source = '"+source+"'\n")
	state, err := store.NewDirectoryStore(t.Context(), filepath.Join(root, "state"))
	if err != nil {
		t.Fatal(err)
	}
	found, err := DiscoverLoadout(filepath.Join(root, "home"), "", nil)
	if err != nil || found.Setup == nil {
		t.Fatalf("discover: %+v %v", found, err)
	}
	selected, err := found.Setup.Select("local", []Agent{AgentClaude, AgentCodex}, false)
	if err != nil {
		t.Fatal(err)
	}
	command, err := NewCommand([]CommandArgument{ArgText("review")}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	mcp, err := NewMCPArtifact("server", "review", command)
	if err != nil {
		t.Fatal(err)
	}
	identity, err := NewBundleIdentity("toolbox", "1")
	if err != nil {
		t.Fatal(err)
	}
	mcpBundle, err := NewBundle(identity, []Artifact{mcp}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	mcpPlan, err := PreviewLoadout(t.Context(), mcpBundle, selected, state, LoadoutOptions{Platform: PlatformMacOS})
	if err != nil {
		t.Fatal(err)
	}
	if mcpPlan.Applicable() || mcpPlan.Diagnostic() == nil || mcpPlan.Diagnostic().Code != "escaped-path" {
		t.Fatalf("mcp slice alias preview: %+v", mcpPlan.Diagnostic())
	}
	skillPlan, err := PreviewLoadout(t.Context(), loadoutCaseAliasSkill(t, "1"), selected, state, LoadoutOptions{Platform: PlatformMacOS})
	if err != nil {
		t.Fatal(err)
	}
	if skillPlan.Applicable() || skillPlan.Diagnostic() == nil || skillPlan.Diagnostic().Code != "escaped-path" {
		t.Fatalf("skill slice alias preview: %+v", skillPlan.Diagnostic())
	}
}

func TestLoadoutDanglingRegistryParentSymlinkReportsInvalidRegistry(t *testing.T) {
	root := t.TempDir()
	configParent := filepath.Join(root, "home", ".config")
	if err := os.MkdirAll(configParent, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(root, "missing-registry"), filepath.Join(configParent, "loadout")); err != nil {
		t.Fatal(err)
	}
	found, err := DiscoverLoadout(filepath.Join(root, "home"), "", nil)
	if err != nil {
		t.Fatal(err)
	}
	if found.Status != LoadoutInvalid || found.Diagnostic == nil || found.Diagnostic.Code != "invalid-registry" {
		t.Fatalf("dangling registry discovery: %+v", found)
	}
}

func TestLoadoutSharedSkillRemovalGuards(t *testing.T) {
	type guardRetained struct {
		Skill           string
		Manifest        string
		Profile         string
		ProfileManifest string `json:"profile_manifest"`
		SourceName      string `json:"source_name"`
		SkillPath       string `json:"skill_path"`
	}
	type guardMutations struct {
		Delete  []string
		Move    []struct{ From, To string }
		Write   map[string]string
		Symlink map[string]string
	}
	var vectors struct {
		Guards []struct {
			Name            string
			Files           map[string]string
			Source          string
			Harnesses       []Agent
			AfterInstall    guardMutations `json:"after_install"`
			ReplaceModified bool           `json:"replace_modified"`
			Code            *string
			Retained        []guardRetained
			PolicyKept      bool   `json:"policy_kept"`
			PolicyManifest  string `json:"policy_manifest"`
		} `json:"skill_removal_guards"`
	}
	if err := json.Unmarshal(fixture(t, "loadout.json"), &vectors); err != nil {
		t.Fatal(err)
	}
	for _, vector := range vectors.Guards {
		t.Run(vector.Name, func(t *testing.T) {
			root, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			for path, data := range vector.Files {
				loadoutFixtureFile(t, root, path, data)
			}
			home := filepath.Join(root, "home")
			state, err := store.NewDirectoryStore(t.Context(), filepath.Join(root, "state"))
			if err != nil {
				t.Fatal(err)
			}
			found, err := DiscoverLoadout(home, "", nil)
			if err != nil || found.Setup == nil {
				t.Fatalf("discover: %+v %v", found, err)
			}
			selected, err := found.Setup.Select(vector.Source, vector.Harnesses, false)
			if err != nil {
				t.Fatal(err)
			}
			first, err := PreviewLoadout(t.Context(), loadoutCaseAliasSkill(t, "1"), selected, state, LoadoutOptions{Platform: PlatformMacOS})
			if err != nil {
				t.Fatal(err)
			}
			if result := ApplyLoadout(t.Context(), first, LockOptions{}); result.Lifecycle.Status != StatusApplied {
				t.Fatalf("install failed: %+v", result.Lifecycle.Err)
			}
			for _, rel := range vector.AfterInstall.Delete {
				if err := os.RemoveAll(filepath.Join(root, rel)); err != nil {
					t.Fatal(err)
				}
			}
			for _, move := range vector.AfterInstall.Move {
				to := filepath.Join(root, move.To)
				if err := os.MkdirAll(filepath.Dir(to), 0o700); err != nil {
					t.Fatal(err)
				}
				if err := os.Rename(filepath.Join(root, move.From), to); err != nil {
					t.Fatal(err)
				}
			}
			for rel, content := range vector.AfterInstall.Write {
				loadoutFixtureFile(t, root, rel, content)
			}
			for rel, target := range vector.AfterInstall.Symlink {
				link := filepath.Join(root, rel)
				if err := os.MkdirAll(filepath.Dir(link), 0o700); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(filepath.Join(root, target), link); err != nil {
					t.Fatal(err)
				}
			}
			inspection, err := InspectLoadoutRemoval(t.Context(), "toolbox", first.Location(), state, home)
			if err != nil {
				t.Fatal(err)
			}
			if len(inspection.RetainedPolicies) != len(vector.Retained) {
				t.Fatalf("retained count: got %+v, want %+v", inspection.RetainedPolicies, vector.Retained)
			}
			for i, want := range vector.Retained {
				got := inspection.RetainedPolicies[i]
				wantManifest, err := filepath.EvalSymlinks(filepath.Join(root, want.Manifest))
				if err != nil {
					t.Fatal(err)
				}
				wantProfileManifest, err := filepath.EvalSymlinks(filepath.Join(root, want.ProfileManifest))
				if err != nil {
					t.Fatal(err)
				}
				wantPath, err := filepath.EvalSymlinks(filepath.Join(root, want.SkillPath))
				if err != nil {
					t.Fatal(err)
				}
				if got.Skill != want.Skill || got.Manifest != wantManifest || got.Profile != want.Profile ||
					got.ProfileManifest != wantProfileManifest || got.SourceName != want.SourceName || got.SkillPath != wantPath {
					t.Fatalf("retained[%d]: got %+v, want %+v", i, got, want)
				}
			}
			var wantCode string
			if vector.Code != nil {
				wantCode = *vector.Code
			}
			wantInspectionCode := wantCode
			if wantCode == "skill-policy-retained" {
				wantInspectionCode = ""
			}
			gotInspectionCode := ""
			if inspection.Diagnostic != nil {
				gotInspectionCode = inspection.Diagnostic.Code
			}
			if gotInspectionCode != wantInspectionCode {
				t.Fatalf("inspection diagnostic: got %+v, want %q", inspection.Diagnostic, wantInspectionCode)
			}
			plan, err := PreviewLoadoutGuardedRemoval(t.Context(), "toolbox", first.Location(), state, home, vector.ReplaceModified)
			if err != nil {
				t.Fatal(err)
			}
			gotPlanCode := ""
			if plan.Diagnostic() != nil {
				gotPlanCode = plan.Diagnostic().Code
			}
			if gotPlanCode != wantCode {
				t.Fatalf("plan diagnostic: got %+v, want %q", plan.Diagnostic(), wantCode)
			}
			policyRel := vector.PolicyManifest
			if policyRel == "" {
				policyRel = "setup/loadout.toml"
			}
			if wantCode != "" {
				if plan.Applicable() || ApplyLoadout(t.Context(), plan, LockOptions{}).Lifecycle.Status != StatusFailed {
					t.Fatalf("expected guarded removal to fail")
				}
				if plan.Lifecycle().Err() == nil {
					t.Fatalf("expected lifecycle error")
				}
				if wantCode == "skill-policy-retained" {
					firstWant := vector.Retained[0]
					wantMsg := fmt.Sprintf("Skill policy for '%s' is still used by source '%s' in profile '%s'", firstWant.Skill, firstWant.SourceName, firstWant.Profile)
					wantPath, err := filepath.EvalSymlinks(filepath.Join(root, firstWant.SkillPath))
					if err != nil {
						t.Fatal(err)
					}
					if plan.Diagnostic().Message != wantMsg || plan.Diagnostic().Path != wantPath || plan.Lifecycle().Err().Code != CodeConflict {
						t.Fatalf("unexpected retained diagnostic: %+v err=%+v", plan.Diagnostic(), plan.Lifecycle().Err())
					}
				} else {
					wantErrCode := CodeUnsupported
					if wantCode == "concurrent-change" {
						wantErrCode = CodeConcurrentChange
					}
					if plan.Lifecycle().Err().Code != wantErrCode {
						t.Fatalf("unexpected error code: got %s want %s", plan.Lifecycle().Err().Code, wantErrCode)
					}
				}
			} else {
				if !plan.Applicable() || ApplyLoadout(t.Context(), plan, LockOptions{}).Lifecycle.Status != StatusApplied {
					t.Fatalf("expected guarded removal to succeed")
				}
				if _, err := os.Stat(filepath.Join(first.Location().SourcePath(), "skills", "review", "SKILL.md")); !os.IsNotExist(err) {
					t.Fatalf("expected owned skill tree removed, stat err=%v", err)
				}
			}
			manifest, err := os.ReadFile(filepath.Join(root, policyRel))
			if err != nil {
				t.Fatal(err)
			}
			if strings.Contains(string(manifest), "skills.review") != vector.PolicyKept {
				t.Fatalf("policy kept mismatch: %s", manifest)
			}
		})
	}
}

func TestLoadoutGuardedRemovalDetectsConcurrentChanges(t *testing.T) {
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	home := filepath.Join(root, "home")
	source := filepath.Join(root, "setup")
	loadoutFixtureFile(t, root, "home/.config/loadout/config.toml", "source = '{root}/setup'\n")
	loadoutFixtureFile(t, root, "setup/loadout.toml", "[[source]]\nname = 'local'\npath = '.'\n[[source]]\nname = 'shared'\npath = '../shared'\n[claude]\n")
	if err := os.MkdirAll(filepath.Join(root, "shared"), 0o700); err != nil {
		t.Fatal(err)
	}
	state, err := store.NewDirectoryStore(t.Context(), filepath.Join(root, "state"))
	if err != nil {
		t.Fatal(err)
	}
	found, err := DiscoverLoadout(home, "", nil)
	if err != nil || found.Setup == nil {
		t.Fatalf("discover: %+v %v", found, err)
	}
	selected, err := found.Setup.Select("local", []Agent{AgentClaude}, false)
	if err != nil {
		t.Fatal(err)
	}
	first, err := PreviewLoadout(t.Context(), loadoutCaseAliasSkill(t, "1"), selected, state, LoadoutOptions{Platform: PlatformMacOS})
	if err != nil {
		t.Fatal(err)
	}
	if result := ApplyLoadout(t.Context(), first, LockOptions{}); result.Lifecycle.Status != StatusApplied {
		t.Fatalf("install failed: %+v", result.Lifecycle.Err)
	}

	planProfile, err := PreviewLoadoutGuardedRemoval(t.Context(), "toolbox", first.Location(), state, home, false)
	if err != nil || !planProfile.Applicable() {
		t.Fatalf("profile plan: %+v %v", planProfile, err)
	}
	loadoutFixtureFile(t, root, "work-ext/skills/review/SKILL.md", "# review\n")
	loadoutFixtureFile(t, root, "setup/work.toml", "extends = 'default'\n[[source]]\nname = 'work-ext'\npath = '../work-ext'\n")
	resProfile := ApplyLoadout(t.Context(), planProfile, LockOptions{}).Lifecycle
	if resProfile.Status != StatusFailed || resProfile.Err == nil || resProfile.Err.Code != CodeConcurrentChange {
		t.Fatalf("expected concurrent change for profile: %+v", resProfile)
	}
	if data, err := os.ReadFile(filepath.Join(source, "loadout.toml")); err != nil || !strings.Contains(string(data), "skills.review") {
		t.Fatalf("policy missing after failed profile race: %s %v", data, err)
	}

	if err := os.Remove(filepath.Join(source, "work.toml")); err != nil {
		t.Fatal(err)
	}
	planSkill, err := PreviewLoadoutGuardedRemoval(t.Context(), "toolbox", first.Location(), state, home, false)
	if err != nil || !planSkill.Applicable() {
		t.Fatalf("skill plan: %+v %v", planSkill, err)
	}
	loadoutFixtureFile(t, root, "shared/skills/review/SKILL.md", "# review\n")
	resSkill := ApplyLoadout(t.Context(), planSkill, LockOptions{}).Lifecycle
	if resSkill.Status != StatusFailed || resSkill.Err == nil || resSkill.Err.Code != CodeConcurrentChange {
		t.Fatalf("expected concurrent change for skill: %+v", resSkill)
	}
	if data, err := os.ReadFile(filepath.Join(source, "loadout.toml")); err != nil || !strings.Contains(string(data), "skills.review") {
		t.Fatalf("policy missing after failed skill race: %s %v", data, err)
	}
}
