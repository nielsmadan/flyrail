#![allow(clippy::expect_used)]

use flyrail::{
    Agent, Artifact, Bundle, BundleEntry, BundleIdentity, Command, DirectoryStore, EnvRef,
    ErrorCode, HttpTransport, InstructionArtifact, LoadoutDiscovery, LoadoutOptions, LoadoutSource,
    McpArtifact, McpTransport, OperationStatus, Platform, SkillArtifact, TreeContent,
    apply_loadout, discover_loadout, inspect_loadout, inspect_loadout_removal, preview_loadout,
    preview_loadout_guarded_removal, preview_loadout_removal,
};
use serde_json::Value;
use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::{MetadataExt as _, symlink};
use std::path::{Path, PathBuf};
use std::str::FromStr as _;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

struct Root(PathBuf);
impl Root {
    fn new(tag: &str) -> Self {
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock")
            .as_nanos();
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../.cache/loadout-tests")
            .join(format!("{}-{tag}-{unique}", std::process::id()));
        fs::create_dir_all(&path).expect("test root");
        Self(path.canonicalize().expect("physical test root"))
    }
    fn write(&self, relative: &str, contents: &str) {
        let path = self.0.join(relative);
        fs::create_dir_all(path.parent().expect("parent")).expect("test parent");
        fs::write(
            path,
            contents.replace("{root}", &self.0.display().to_string()),
        )
        .expect("test input");
    }
}
impl Drop for Root {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn strings(test: &Value, key: &str) -> Vec<String> {
    test.get(key)
        .and_then(Value::as_array)
        .expect(key)
        .iter()
        .map(|item| item.as_str().expect("string").to_owned())
        .collect()
}

fn shared_vectors() -> Option<Value> {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("../spec/fixtures/loadout.json");
    let read = fs::read(fixture);
    if read
        .as_ref()
        .is_err_and(|error| error.kind() == std::io::ErrorKind::NotFound)
        && !Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../spec")
            .exists()
    {
        eprintln!("Shared Loadout vectors require a Flyrail checkout");
        return None;
    }
    let bytes = read.expect("read shared Loadout fixture");
    Some(serde_json::from_slice(&bytes).expect("Loadout test vectors"))
}

fn check_source_paths(setup: &flyrail::LoadoutSetup, example: &Value, root: &Path) {
    if example.get("source_paths").is_some() {
        let paths = setup
            .sources()
            .iter()
            .map(|source| {
                source
                    .path()
                    .strip_prefix(root)
                    .expect("source within fixture")
                    .display()
                    .to_string()
            })
            .collect::<Vec<_>>();
        assert_eq!(paths, strings(example, "source_paths"));
    }
}

#[test]
fn discovery_uses_shared_loadout_vectors() {
    let Some(vectors) = shared_vectors() else {
        return;
    };
    for example in vectors
        .get("discovery")
        .and_then(Value::as_array)
        .expect("discovery vectors")
    {
        let root = Root::new("discovery");
        for (name, text) in example
            .get("files")
            .and_then(Value::as_object)
            .expect("files")
        {
            root.write(name, text.as_str().expect("file content"));
        }
        let env: BTreeMap<String, String> = example
            .get("env")
            .and_then(Value::as_object)
            .into_iter()
            .flatten()
            .map(|(key, value)| {
                (
                    key.clone(),
                    value
                        .as_str()
                        .expect("environment value")
                        .replace("{root}", &root.0.display().to_string()),
                )
            })
            .collect();
        let result = discover_loadout(&root.0.join("home"), None, &env).expect("explicit context");
        let expected = example
            .get("status")
            .and_then(Value::as_str)
            .expect("status");
        match result {
            LoadoutDiscovery::Absent { .. } => assert_eq!(expected, "absent", "{example}"),
            LoadoutDiscovery::Invalid { diagnostic, .. } => {
                assert_eq!(expected, "invalid", "{example}: {diagnostic:?}");
                assert_eq!(
                    Some(diagnostic.code()),
                    example.get("code").and_then(Value::as_str),
                    "{example}"
                );
            }
            LoadoutDiscovery::Available(setup) => {
                assert_eq!(expected, "available", "{example}");
                assert_eq!(
                    Some(setup.profile()),
                    example.get("profile").and_then(Value::as_str)
                );
                let chain = setup
                    .profile_chain()
                    .iter()
                    .map(|path| {
                        path.strip_prefix(&root.0)
                            .expect("under fixture")
                            .display()
                            .to_string()
                    })
                    .collect::<Vec<_>>();
                assert_eq!(chain, strings(example, "chain"));
                assert_eq!(
                    setup
                        .sources()
                        .iter()
                        .map(LoadoutSource::name)
                        .collect::<Vec<_>>(),
                    strings(example, "sources")
                );
                check_source_paths(&setup, example, &root.0);
                assert_eq!(
                    setup
                        .harnesses()
                        .iter()
                        .map(|item| item.agent().as_str())
                        .collect::<Vec<_>>(),
                    strings(example, "harnesses")
                );
                if let Some(path) = example.get("instruction_path").and_then(Value::as_str) {
                    let [selector] = setup.selectors() else {
                        unreachable!("expected one selector")
                    };
                    assert_eq!(selector.manifest(), root.0.join(path));
                    assert_eq!(selector.key(), strings(example, "instruction_key"));
                }
            }
        }
    }
}

#[test]
fn previews_use_shared_mcp_vectors() {
    let Some(vectors) = shared_vectors() else {
        return;
    };
    for example in vectors
        .get("mcp_previews")
        .and_then(Value::as_array)
        .expect("MCP preview vectors")
    {
        let root = Root::new("preview");
        for (path, contents) in example["files"].as_object().expect("fixture files") {
            root.write(path, contents.as_str().expect("file contents"));
        }
        let LoadoutDiscovery::Available(setup) =
            discover_loadout(&root.0.join("home"), None, &BTreeMap::new()).expect("context")
        else {
            unreachable!("fixture setup")
        };
        let agents = strings(example, "harnesses")
            .iter()
            .map(|value| Agent::from_str(value).expect("agent"))
            .collect::<Vec<_>>();
        let selected = setup
            .select("local", &agents, false)
            .expect("selected destination");
        let store = Arc::new(DirectoryStore::new(root.0.join("state")).expect("state store"));
        let environment = (example["env_reference"].as_bool() == Some(true))
            .then(|| ("TOKEN", EnvRef::new("REVIEW_TOKEN").expect("reference")));
        let command = Command::new(["review"], environment, None).expect("command");
        let artifact = McpArtifact::new("server", "review", McpTransport::Command(command))
            .expect("MCP server");
        let bundle = Bundle::from_artifacts(
            BundleIdentity::new("toolbox", "1").expect("bundle id"),
            [Artifact::Mcp(artifact)],
            [],
            [],
        )
        .expect("bundle");
        let plan = preview_loadout(
            &bundle,
            &selected,
            store,
            LoadoutOptions::new(Platform::Macos),
        )
        .expect("preview");
        assert_eq!(
            plan.diagnostic().map(flyrail::LoadoutDiagnostic::code),
            example["code"].as_str(),
            "{example}"
        );
        assert_eq!(plan.applicable(), example["code"].is_null(), "{plan:?}");
    }
}

#[test]
fn skill_lifecycles_use_shared_vectors() {
    let Some(vectors) = shared_vectors() else {
        return;
    };
    let document = BundleEntry::file(
        "SKILL.md",
        b"---\nname: review\ndescription: Review\n---\n".to_vec(),
    )
    .expect("document");
    let tree = TreeContent::new([document]).expect("tree");
    let skill = SkillArtifact::new("skill", "review", tree).expect("skill");
    let bundle = Bundle::from_artifacts(
        BundleIdentity::new("toolbox", "1").expect("bundle id"),
        [Artifact::Skill(skill)],
        [],
        [],
    )
    .expect("bundle");
    for example in vectors
        .get("skill_lifecycles")
        .and_then(Value::as_array)
        .expect("skill lifecycle vectors")
    {
        let root = Root::new("skill-lifecycle");
        for (path, contents) in example["files"].as_object().expect("fixture files") {
            root.write(path, contents.as_str().expect("file contents"));
        }
        let store = Arc::new(DirectoryStore::new(root.0.join("state")).expect("state store"));
        let plan = |key: &str| {
            let LoadoutDiscovery::Available(setup) =
                discover_loadout(&root.0.join("home"), None, &BTreeMap::new()).expect("context")
            else {
                unreachable!("fixture setup")
            };
            let agents = strings(example, key)
                .iter()
                .map(|value| Agent::from_str(value).expect("agent"))
                .collect::<Vec<_>>();
            let selected = setup.select("local", &agents, false).expect("destination");
            let options = LoadoutOptions::new(Platform::Macos);
            preview_loadout(&bundle, &selected, store.clone(), options).expect("preview")
        };
        let apply = |plan: &flyrail::LoadoutPreview, expected: &Value| {
            let result = apply_loadout(plan, Duration::ZERO);
            assert_eq!(
                result.lifecycle().status(),
                OperationStatus::Applied,
                "{result:?}"
            );
            let manifest = fs::read_to_string(root.0.join("setup/loadout.toml")).expect("manifest");
            assert_eq!(Some(manifest.as_str()), expected.as_str(), "{example}");
        };
        let first = plan("harnesses");
        assert_eq!(
            first.diagnostic().map(flyrail::LoadoutDiagnostic::code),
            example["code"].as_str(),
            "{example}"
        );
        if !example["code"].is_null() {
            continue;
        }
        apply(&first, &example["installed"]);
        apply(&plan("updated_harnesses"), &example["updated"]);
        let removal = preview_loadout_removal(bundle.id(), first.location(), store.clone(), false)
            .expect("removal");
        let original = example
            .pointer("/files/setup~1loadout.toml")
            .expect("manifest");
        apply(&removal, original);
    }
}

#[allow(clippy::literal_string_with_formatting_args)]
fn apply_guard_mutations(root: &Path, mutations: &Value) {
    if let Some(deletes) = mutations.get("delete").and_then(Value::as_array) {
        for item in deletes {
            let target = root.join(item.as_str().expect("delete path"));
            if let Ok(meta) = fs::symlink_metadata(&target) {
                if !meta.file_type().is_symlink() && meta.is_dir() {
                    fs::remove_dir_all(&target).expect("remove dir");
                } else {
                    fs::remove_file(&target).expect("remove file");
                }
            }
        }
    }
    if let Some(moves) = mutations.get("move").and_then(Value::as_array) {
        for item in moves {
            let from = root.join(item["from"].as_str().expect("from"));
            let to = root.join(item["to"].as_str().expect("to"));
            if let Some(parent) = to.parent() {
                fs::create_dir_all(parent).expect("create move parent");
            }
            fs::rename(from, to).expect("move path");
        }
    }
    if let Some(writes) = mutations.get("write").and_then(Value::as_object) {
        for (path, text) in writes {
            let target = root.join(path);
            if let Some(parent) = target.parent() {
                fs::create_dir_all(parent).expect("create write parent");
            }
            let rendered = text
                .as_str()
                .expect("write text")
                .replace("{root}", &root.to_string_lossy());
            fs::write(target, rendered).expect("write file");
        }
    }
    if let Some(links) = mutations.get("symlink").and_then(Value::as_object) {
        for (path, target) in links {
            let link = root.join(path);
            if let Some(parent) = link.parent() {
                fs::create_dir_all(parent).expect("create link parent");
            }
            symlink(root.join(target.as_str().expect("symlink target")), link)
                .expect("create symlink");
        }
    }
}

#[allow(clippy::too_many_lines)]
#[test]
fn skill_removal_guards_use_shared_vectors() {
    let Some(vectors) = shared_vectors() else {
        return;
    };
    let document = BundleEntry::file(
        "SKILL.md",
        b"---\nname: review\ndescription: Review\n---\n".to_vec(),
    )
    .expect("document");
    let tree = TreeContent::new([document]).expect("tree");
    let skill = SkillArtifact::new("skill", "review", tree).expect("skill");
    let bundle = Bundle::from_artifacts(
        BundleIdentity::new("toolbox", "1").expect("bundle id"),
        [Artifact::Skill(skill)],
        [],
        [],
    )
    .expect("bundle");
    for example in vectors
        .get("skill_removal_guards")
        .and_then(Value::as_array)
        .expect("skill removal guard vectors")
    {
        let root = Root::new("skill-removal-guard");
        for (path, contents) in example["files"].as_object().expect("fixture files") {
            root.write(path, contents.as_str().expect("file contents"));
        }
        let home = root.0.join("home");
        let store = Arc::new(DirectoryStore::new(root.0.join("state")).expect("state store"));
        let LoadoutDiscovery::Available(setup) =
            discover_loadout(&home, None, &BTreeMap::new()).expect("context")
        else {
            unreachable!("fixture setup")
        };
        let agents = strings(example, "harnesses")
            .iter()
            .map(|value| Agent::from_str(value).expect("agent"))
            .collect::<Vec<_>>();
        let source_name = example["source"].as_str().expect("source");
        let selected = setup
            .select(source_name, &agents, false)
            .expect("destination");
        let first = preview_loadout(
            &bundle,
            &selected,
            store.clone(),
            LoadoutOptions::new(Platform::Linux),
        )
        .expect("preview");
        assert_eq!(
            apply_loadout(&first, Duration::ZERO).lifecycle().status(),
            OperationStatus::Applied,
            "{example}"
        );
        if let Some(mutations) = example.get("after_install") {
            apply_guard_mutations(&root.0, mutations);
        }
        let inspection =
            inspect_loadout_removal(bundle.id(), first.location(), store.clone(), &home)
                .expect("inspection");
        let expected_retained: Vec<_> = example["retained"]
            .as_array()
            .expect("retained")
            .iter()
            .map(|item| {
                (
                    item["skill"].as_str().expect("skill").to_owned(),
                    root.0
                        .join(item["manifest"].as_str().expect("manifest"))
                        .canonicalize()
                        .expect("canonical manifest"),
                    item["profile"].as_str().expect("profile").to_owned(),
                    root.0
                        .join(item["profile_manifest"].as_str().expect("profile_manifest"))
                        .canonicalize()
                        .expect("canonical profile manifest"),
                    item["source_name"]
                        .as_str()
                        .expect("source_name")
                        .to_owned(),
                    root.0
                        .join(item["skill_path"].as_str().expect("skill_path"))
                        .canonicalize()
                        .expect("canonical skill path"),
                )
            })
            .collect();
        let actual_retained: Vec<_> = inspection
            .retained_policies()
            .iter()
            .map(|item| {
                (
                    item.skill().to_owned(),
                    item.manifest().to_path_buf(),
                    item.profile().to_owned(),
                    item.profile_manifest().to_path_buf(),
                    item.source_name().to_owned(),
                    item.skill_path().to_path_buf(),
                )
            })
            .collect();
        assert_eq!(actual_retained, expected_retained, "{example}");
        let expected_code = example["code"].as_str();
        if expected_code == Some("skill-policy-retained") {
            assert_eq!(inspection.diagnostic(), None, "{example}");
        } else {
            assert_eq!(
                inspection
                    .diagnostic()
                    .map(flyrail::LoadoutDiagnostic::code),
                expected_code,
                "{example}"
            );
        }
        let replace_modified = example["replace_modified"].as_bool().expect("replace");
        let plan = preview_loadout_guarded_removal(
            bundle.id(),
            first.location(),
            store,
            &home,
            replace_modified,
        )
        .expect("guarded preview");
        assert_eq!(
            plan.diagnostic().map(flyrail::LoadoutDiagnostic::code),
            expected_code,
            "{example}"
        );
        let policy_kept = example["policy_kept"].as_bool().expect("policy_kept");
        let policy_file = root.0.join(
            example
                .get("policy_manifest")
                .and_then(Value::as_str)
                .unwrap_or("setup/loadout.toml"),
        );
        if let Some(code) = expected_code {
            assert!(!plan.applicable(), "{example}");
            let diag = plan.diagnostic().expect("diagnostic");
            let err = plan.lifecycle().error().expect("lifecycle error");
            if code == "skill-policy-retained" {
                let first_retained = expected_retained.first().expect("first retained policy");
                assert_eq!(
                    diag.message(),
                    format!(
                        "Skill policy for '{}' is still used by source '{}' in profile '{}'",
                        first_retained.0, first_retained.4, first_retained.2
                    ),
                    "{example}"
                );
                assert_eq!(diag.path(), first_retained.5.as_path(), "{example}");
                assert_eq!(err.code(), flyrail::ErrorCode::Conflict, "{example}");
            } else {
                let want_err = if code == "concurrent-change" {
                    flyrail::ErrorCode::ConcurrentChange
                } else {
                    flyrail::ErrorCode::Unsupported
                };
                assert_eq!(err.code(), want_err, "{example}");
            }
            assert_eq!(
                apply_loadout(&plan, Duration::ZERO).lifecycle().status(),
                OperationStatus::Failed,
                "{example}"
            );
        } else {
            assert!(plan.applicable(), "{example}");
            assert_eq!(
                apply_loadout(&plan, Duration::ZERO).lifecycle().status(),
                OperationStatus::Applied,
                "{example}"
            );
            assert!(
                !first
                    .location()
                    .source_path()
                    .join("skills/review/SKILL.md")
                    .exists(),
                "{example}"
            );
        }
        let manifest_text = fs::read_to_string(&policy_file).expect("manifest");
        assert_eq!(
            manifest_text.contains("skills.review"),
            policy_kept,
            "{example}: {manifest_text}"
        );
    }
}

#[test]
fn guarded_removal_detects_concurrent_profile_and_skill_changes() {
    let root = Root::new("guarded-concurrent");
    let home = root.0.join("home");
    let source = root.0.join("setup");
    root.write(
        "home/.config/loadout/config.toml",
        &format!("source = '{}'\n", source.display()),
    );
    root.write(
        "setup/loadout.toml",
        "[[source]]\nname = 'local'\npath = '.'\n[[source]]\nname = 'shared'\npath = '../shared'\n[claude]\n",
    );
    fs::create_dir_all(root.0.join("shared")).expect("shared dir");
    let document = BundleEntry::file(
        "SKILL.md",
        b"---\nname: review\ndescription: Review\n---\n".to_vec(),
    )
    .expect("document");
    let bundle = Bundle::from_artifacts(
        BundleIdentity::new("toolbox", "1").expect("bundle id"),
        [Artifact::Skill(
            SkillArtifact::new(
                "skill",
                "review",
                TreeContent::new([document]).expect("tree"),
            )
            .expect("skill"),
        )],
        [],
        [],
    )
    .expect("bundle");
    let store = Arc::new(DirectoryStore::new(root.0.join("state")).expect("state store"));
    let LoadoutDiscovery::Available(setup) =
        discover_loadout(&home, None, &BTreeMap::new()).expect("setup")
    else {
        unreachable!("setup")
    };
    let selected = setup
        .select("local", &[Agent::Claude], false)
        .expect("select");
    let first = preview_loadout(
        &bundle,
        &selected,
        store.clone(),
        LoadoutOptions::new(Platform::Linux),
    )
    .expect("preview");
    assert_eq!(
        apply_loadout(&first, Duration::ZERO).lifecycle().status(),
        OperationStatus::Applied
    );

    let plan_profile =
        preview_loadout_guarded_removal("toolbox", first.location(), store.clone(), &home, false)
            .expect("profile plan");
    assert!(plan_profile.applicable());
    root.write("work-ext/skills/review/SKILL.md", "# review\n");
    root.write(
        "setup/work.toml",
        "extends = 'default'\n[[source]]\nname = 'work-ext'\npath = '../work-ext'\n",
    );
    let result_profile = apply_loadout(&plan_profile, Duration::ZERO);
    assert_eq!(result_profile.lifecycle().status(), OperationStatus::Failed);
    assert_eq!(
        result_profile
            .lifecycle()
            .error()
            .map(flyrail::TargetError::code),
        Some(flyrail::ErrorCode::ConcurrentChange)
    );
    assert!(
        fs::read_to_string(source.join("loadout.toml"))
            .expect("manifest")
            .contains("skills.review")
    );

    fs::remove_file(source.join("work.toml")).expect("remove work profile");
    let plan_skill =
        preview_loadout_guarded_removal("toolbox", first.location(), store, &home, false)
            .expect("skill plan");
    assert!(plan_skill.applicable());
    root.write("shared/skills/review/SKILL.md", "# review\n");
    let result_skill = apply_loadout(&plan_skill, Duration::ZERO);
    assert_eq!(result_skill.lifecycle().status(), OperationStatus::Failed);
    assert_eq!(
        result_skill
            .lifecycle()
            .error()
            .map(flyrail::TargetError::code),
        Some(flyrail::ErrorCode::ConcurrentChange)
    );
    assert!(
        fs::read_to_string(source.join("loadout.toml"))
            .expect("manifest")
            .contains("skills.review")
    );
}

#[test]
fn guarded_removal_with_owned_mcp_toml_succeeds() {
    let root = Root::new("guarded-owned-mcp");
    let home = root.0.join("home");
    let source = root.0.join("setup");
    root.write(
        "home/.config/loadout/config.toml",
        &format!("source = '{}'\n", source.display()),
    );
    root.write(
        "setup/loadout.toml",
        "[[source]]\nname = 'local'\npath = '.'\n[claude]\n",
    );
    let doc = BundleEntry::file(
        "SKILL.md",
        b"---\nname: review\ndescription: Review\n---\n".to_vec(),
    )
    .expect("document");
    let command = Command::new(["review-server"], None::<(&str, EnvRef)>, None).expect("command");
    let bundle = Bundle::from_artifacts(
        BundleIdentity::new("combo", "1").expect("bundle id"),
        [
            Artifact::Skill(
                SkillArtifact::new("skill", "review", TreeContent::new([doc]).expect("tree"))
                    .expect("skill"),
            ),
            Artifact::Mcp(
                McpArtifact::new("server", "review-server", McpTransport::Command(command))
                    .expect("mcp"),
            ),
        ],
        [],
        [],
    )
    .expect("bundle");
    let store = Arc::new(DirectoryStore::new(root.0.join("state")).expect("state store"));
    let LoadoutDiscovery::Available(setup) =
        discover_loadout(&home, None, &BTreeMap::new()).expect("setup")
    else {
        unreachable!("setup")
    };
    let selected = setup
        .select("local", &[Agent::Claude], false)
        .expect("select");
    let first = preview_loadout(
        &bundle,
        &selected,
        store.clone(),
        LoadoutOptions::new(Platform::Linux),
    )
    .expect("preview");
    assert_eq!(
        apply_loadout(&first, Duration::ZERO).lifecycle().status(),
        OperationStatus::Applied
    );
    assert!(source.join("mcp.toml").exists());
    let plan = preview_loadout_guarded_removal("combo", first.location(), store, &home, false)
        .expect("guarded removal");
    assert!(plan.applicable(), "{:?}", plan.diagnostic());
    assert_eq!(
        apply_loadout(&plan, Duration::ZERO).lifecycle().status(),
        OperationStatus::Applied
    );
    assert!(!source.join("mcp.toml").exists());
    assert!(
        !fs::read_to_string(source.join("loadout.toml"))
            .expect("manifest")
            .contains("skills.review")
    );
}

#[test]
fn guarded_removal_rejects_dir_policy_manifest_and_dir_to_file_swap() {
    let root = Root::new("guarded-dir-toml");
    let home = root.0.join("home");
    let source = root.0.join("setup");
    root.write(
        "home/.config/loadout/config.toml",
        &format!("source = '{}'\n", source.display()),
    );
    root.write(
        "setup/loadout.toml",
        "[[source]]\nname = 'local'\npath = '.'\n[claude]\n",
    );
    let doc = BundleEntry::file(
        "SKILL.md",
        b"---\nname: review\ndescription: Review\n---\n".to_vec(),
    )
    .expect("document");
    let bundle = Bundle::from_artifacts(
        BundleIdentity::new("toolbox", "1").expect("bundle id"),
        [Artifact::Skill(
            SkillArtifact::new("skill", "review", TreeContent::new([doc]).expect("tree"))
                .expect("skill"),
        )],
        [],
        [],
    )
    .expect("bundle");
    let store = Arc::new(DirectoryStore::new(root.0.join("state")).expect("state store"));
    let LoadoutDiscovery::Available(setup) =
        discover_loadout(&home, None, &BTreeMap::new()).expect("setup")
    else {
        unreachable!("setup")
    };
    let selected = setup
        .select("local", &[Agent::Claude], false)
        .expect("select");
    let first = preview_loadout(
        &bundle,
        &selected,
        store.clone(),
        LoadoutOptions::new(Platform::Linux),
    )
    .expect("preview");
    assert_eq!(
        apply_loadout(&first, Duration::ZERO).lifecycle().status(),
        OperationStatus::Applied
    );

    let dir_profile = source.join("work.toml");
    fs::create_dir(&dir_profile).expect("dir profile");
    let plan =
        preview_loadout_guarded_removal("toolbox", first.location(), store.clone(), &home, false)
            .expect("plan");
    assert!(plan.applicable());
    fs::remove_dir(&dir_profile).expect("remove dir");
    root.write("work-ext/skills/review/SKILL.md", "# review\n");
    root.write(
        "setup/work.toml",
        "extends = 'default'\n[[source]]\nname = 'work-ext'\npath = '../work-ext'\n",
    );
    let swapped = apply_loadout(&plan, Duration::ZERO);
    assert_eq!(swapped.lifecycle().status(), OperationStatus::Failed);
    assert_eq!(
        swapped.lifecycle().error().map(flyrail::TargetError::code),
        Some(flyrail::ErrorCode::ConcurrentChange)
    );

    fs::remove_file(source.join("loadout.toml")).expect("rm loadout.toml");
    fs::create_dir(source.join("loadout.toml")).expect("mkdir loadout.toml");
    let inspection =
        inspect_loadout_removal("toolbox", first.location(), store, &home).expect("inspection");
    assert_eq!(
        inspection
            .diagnostic()
            .map(flyrail::LoadoutDiagnostic::code),
        Some("invalid-manifest")
    );
}

fn desired(version: &str, instruction: &str) -> Bundle {
    Bundle::from_artifacts(
        BundleIdentity::new("loadout-probe", version).expect("bundle identity"),
        [
            Artifact::Instruction(
                InstructionArtifact::new("guide", instruction).expect("instruction"),
            ),
            Artifact::Mcp(
                McpArtifact::new(
                    "server",
                    "review-http",
                    McpTransport::Http(
                        HttpTransport::new(
                            "https://example.test/mcp",
                            Some(EnvRef::new("REVIEW_TOKEN").expect("token")),
                        )
                        .expect("transport"),
                    ),
                )
                .expect("MCP"),
            ),
            Artifact::Skill(
                SkillArtifact::new(
                    "skill",
                    "review",
                    TreeContent::new([
                        BundleEntry::file(
                            "SKILL.md",
                            b"---\nname: review\ndescription: Review\n---\n".to_vec(),
                        )
                        .expect("document"),
                        BundleEntry::file("assets/input.bin", vec![0, 255]).expect("asset"),
                    ])
                    .expect("tree"),
                )
                .expect("skill"),
            ),
        ],
        [],
        [],
    )
    .expect("bundle")
}

#[test]
fn loadout_source_lifecycle() {
    let root = Root::new("lifecycle");
    let registration = "home/.config/loadout/config.toml";
    let valid = format!("source = '{}'\n", root.0.join("source").display());
    let manifest = "# keep me\n[[source]]\nname='local'\npath='.'\n[claude]\ninstructions=[]\n[codex]\ninstructions=[]\n";
    root.write(registration, &valid);
    root.write("source/loadout.toml", manifest);
    let store = Arc::new(DirectoryStore::new(root.0.join("state")).expect("state store"));
    let options = LoadoutOptions::new(Platform::Macos);
    let preview = |bundle: &Bundle, agents: &[Agent]| {
        let LoadoutDiscovery::Available(setup) =
            discover_loadout(&root.0.join("home"), None, &BTreeMap::new()).expect("context")
        else {
            unreachable!("fixture setup")
        };
        let destination = setup
            .select("local", agents, false)
            .expect("explicit selection");
        preview_loadout(bundle, &destination, store.clone(), options).expect("preview")
    };
    let first = desired("1", "Read the diff.");
    let denied = preview(&first, &[Agent::Claude]);
    assert_eq!(
        denied.diagnostic().map(flyrail::LoadoutDiagnostic::code),
        Some("shared-scope")
    );
    let agents = &[Agent::Claude, Agent::Codex];
    let stale = preview(&first, agents);
    root.write(registration, &format!("{valid}# changed\n"));
    let stale = apply_loadout(&stale, Duration::ZERO);
    assert_eq!(
        stale.lifecycle().error().map(flyrail::TargetError::code),
        Some(ErrorCode::ConcurrentChange)
    );
    let plan = preview(&first, agents);
    let applied = apply_loadout(&plan, Duration::ZERO);
    assert!(applied.sync_required(), "{applied:?}");
    assert_eq!(
        applied.lifecycle().status(),
        OperationStatus::Applied,
        "{applied:?}"
    );
    assert_eq!(
        fs::read(root.0.join("source/skills/review/assets/input.bin")).expect("skill binary asset"),
        [0, 255]
    );
    let mcp = fs::read_to_string(root.0.join("source/mcp.toml")).expect("MCP file");
    assert!(mcp.contains("auth_env_var = \"REVIEW_TOKEN\""), "{mcp}");
    let repeated = apply_loadout(&preview(&first, agents), Duration::ZERO);
    assert_eq!(repeated.lifecycle().status(), OperationStatus::Unchanged);
    let upgraded = apply_loadout(
        &preview(&desired("2", "Review the patch."), agents),
        Duration::ZERO,
    );
    assert_eq!(
        upgraded.lifecycle().status(),
        OperationStatus::Applied,
        "{upgraded:?}"
    );
    root.write(registration, "source = '~/missing'\n");
    assert!(
        inspect_loadout(first.id(), plan.location(), store.clone())
            .expect("inspect by locator")
            .is_current()
    );
    let removal =
        preview_loadout_removal(first.id(), plan.location(), store, false).expect("removal");
    let removed = apply_loadout(&removal, Duration::ZERO);
    assert!(removed.sync_required());
    assert_eq!(
        removed.lifecycle().status(),
        OperationStatus::Applied,
        "{removed:?}"
    );
    assert_eq!(
        fs::read_to_string(root.0.join("source/loadout.toml")).expect("restored manifest"),
        manifest
    );
}

#[derive(Debug, Eq, PartialEq)]
struct Evidence {
    inode: u64,
    modified: (i64, i64),
    mode: u32,
    content: Option<Vec<u8>>,
}

fn evidence(root: &Path) -> BTreeMap<PathBuf, Evidence> {
    let mut found = BTreeMap::new();
    let mut pending = vec![root.to_path_buf()];
    while let Some(directory) = pending.pop() {
        for entry in fs::read_dir(directory).expect("listing") {
            let path = entry.expect("entry").path();
            let metadata = fs::symlink_metadata(&path).expect("metadata");
            let content = if metadata.is_symlink() {
                let target = fs::read_link(&path).expect("link target");
                Some(target.into_os_string().into_encoded_bytes())
            } else if metadata.is_file() {
                Some(fs::read(&path).expect("content"))
            } else {
                pending.push(path.clone());
                None
            };
            found.insert(
                path,
                Evidence {
                    inode: metadata.ino(),
                    modified: (metadata.mtime(), metadata.mtime_nsec()),
                    mode: metadata.mode(),
                    content,
                },
            );
        }
    }
    found
}

struct Neighborhood {
    root: Root,
    skills: PathBuf,
    store: Arc<DirectoryStore>,
}

impl Neighborhood {
    fn new(tag: &str) -> Self {
        let root = Root::new(tag);
        let registration = format!("source = '{}'\n", root.0.join("source").display());
        root.write("home/.config/loadout/config.toml", &registration);
        root.write(
            "source/loadout.toml",
            "[[source]]\nname='local'\npath='.'\n[claude]\ninstructions=[]\n",
        );
        root.write("source/skills/neighbor/SKILL.md", &skill_document("1"));
        let skills = root.0.join("source/skills");
        symlink("missing", skills.join("neighbor/dangling")).expect("sibling link");
        symlink("missing", skills.join("dangling")).expect("root link");
        let store = Arc::new(DirectoryStore::new(root.0.join("state")).expect("state store"));
        Self {
            root,
            skills,
            store,
        }
    }

    fn plan(&self, version: &str) -> flyrail::LoadoutPreview {
        let document =
            BundleEntry::file("SKILL.md", skill_document(version).into_bytes()).expect("document");
        let tree = TreeContent::new([document]).expect("tree");
        let bundle = Bundle::from_artifacts(
            BundleIdentity::new("toolbox", version).expect("bundle id"),
            [Artifact::Skill(
                SkillArtifact::new("probe", "probe", tree).expect("skill"),
            )],
            [],
            [],
        )
        .expect("bundle");
        let LoadoutDiscovery::Available(setup) =
            discover_loadout(&self.root.0.join("home"), None, &BTreeMap::new()).expect("context")
        else {
            unreachable!("fixture setup")
        };
        let destination = setup
            .select("local", &[Agent::Claude], false)
            .expect("destination");
        let options = LoadoutOptions::new(Platform::Linux);
        preview_loadout(&bundle, &destination, self.store.clone(), options).expect("preview")
    }
}

fn skill_document(version: &str) -> String {
    format!("---\nname: probe\ndescription: Version {version}\n---\n")
}

#[test]
fn loadout_lifecycle_leaves_neighboring_skills_and_links_alone() {
    let space = Neighborhood::new("neighbors");
    let before = evidence(&space.skills);
    let container = fs::metadata(&space.skills).expect("container").ino();
    let probe = space.skills.join("probe");
    for version in ["1", "2"] {
        let result = apply_loadout(&space.plan(version), Duration::ZERO);
        assert_eq!(
            result.lifecycle().status(),
            OperationStatus::Applied,
            "{result:?}"
        );
        assert_eq!(
            fs::read_to_string(probe.join("SKILL.md")).expect("skill"),
            skill_document(version)
        );
        let mut neighbors = evidence(&space.skills);
        neighbors.retain(|path, _| !path.starts_with(&probe));
        assert_eq!(neighbors, before);
    }
    let plan = space.plan("2");
    let removal = preview_loadout_removal("toolbox", plan.location(), space.store.clone(), false)
        .expect("removal");
    let removed = apply_loadout(&removal, Duration::ZERO);
    assert_eq!(
        removed.lifecycle().status(),
        OperationStatus::Applied,
        "{removed:?}"
    );
    assert_eq!(evidence(&space.skills), before);
    assert_eq!(
        fs::metadata(&space.skills).expect("container").ino(),
        container
    );
}

#[test]
fn loadout_refuses_a_link_at_the_selected_skill_without_following_it() {
    let space = Neighborhood::new("selected-link");
    let probe = space.skills.join("probe");
    symlink("neighbor", &probe).expect("selected link");
    let source = space.root.0.join("source");
    let before = evidence(&source);
    let plan = space.plan("1");
    assert!(!plan.applicable());
    let result = apply_loadout(&plan, Duration::ZERO);
    let error = result.lifecycle().error().expect("refusal");
    assert_eq!(
        (error.code(), error.path()),
        (ErrorCode::UnsafePath, Some(probe.as_path()))
    );
    assert_eq!(evidence(&source), before);
}

fn case_aliasing_supported(root: &Path) -> bool {
    fs::write(root.join("flyrail-case-probe"), b"probe").expect("case probe");
    let supported = root.join("FLYRAIL-CASE-PROBE").exists();
    let _ = fs::remove_file(root.join("flyrail-case-probe"));
    supported
}

fn case_alias_skill(version: &str) -> Bundle {
    let document = BundleEntry::file(
        "SKILL.md",
        b"---\nname: review\ndescription: Review\n---\n".to_vec(),
    )
    .expect("skill document");
    let tree = TreeContent::new([document]).expect("skill tree");
    let skill = SkillArtifact::new("skill", "review", tree).expect("skill");
    Bundle::from_artifacts(
        BundleIdentity::new("toolbox", version).expect("bundle id"),
        [Artifact::Skill(skill)],
        [],
        [],
    )
    .expect("bundle")
}

#[test]
fn case_alias_registration_applies_updates_and_removes_in_one_pass() {
    let root = Root::new("case-alias");
    if !case_aliasing_supported(&root.0) {
        eprintln!("Case-alias routing requires a case-insensitive filesystem; skipping");
        return;
    }
    let source = root.0.join("source");
    fs::create_dir_all(source.join("extra")).expect("nested source");
    let manifest = "[[source]]\nname='local'\npath='.'\n\
[[source]]\nname='spare'\npath='./Extra'\n[claude]\n[codex]\n";
    fs::write(source.join("loadout.toml"), manifest).expect("manifest");
    root.write(
        "home/.config/loadout/config.toml",
        &format!("source = '{}'\n", root.0.join("Source").display()),
    );
    let store = Arc::new(DirectoryStore::new(root.0.join("state")).expect("state store"));
    let options = LoadoutOptions::new(Platform::Macos);
    let preview = |bundle: &Bundle| {
        let LoadoutDiscovery::Available(setup) =
            discover_loadout(&root.0.join("home"), None, &BTreeMap::new()).expect("context")
        else {
            unreachable!("case-alias setup")
        };
        assert_eq!(setup.root(), &source, "canonical setup root");
        let paths = setup
            .sources()
            .iter()
            .map(|item| item.path().to_path_buf())
            .collect::<Vec<_>>();
        assert_eq!(paths, vec![source.clone(), source.join("extra")]);
        let destination = setup
            .select("local", &[Agent::Claude, Agent::Codex], false)
            .expect("selection");
        assert_eq!(destination.location().root(), &source);
        assert_eq!(destination.location().source_path(), &source);
        preview_loadout(bundle, &destination, store.clone(), options).expect("preview")
    };
    let installed = format!(
        "{manifest}[skills]\n[skills.review]\nharnesses = [\"claude\", \"codex\"]\nrender = false\n"
    );
    let first = preview(&case_alias_skill("1"));
    assert!(first.applicable(), "{:?}", first.diagnostic());
    let applied = apply_loadout(&first, Duration::ZERO);
    assert_eq!(
        applied.lifecycle().status(),
        OperationStatus::Applied,
        "{applied:?}"
    );
    assert_eq!(
        fs::read_to_string(source.join("loadout.toml")).expect("installed manifest"),
        installed
    );
    assert!(source.join("skills/review/SKILL.md").is_file());
    let upgraded = apply_loadout(&preview(&case_alias_skill("2")), Duration::ZERO);
    assert_eq!(
        upgraded.lifecycle().status(),
        OperationStatus::Applied,
        "{upgraded:?}"
    );
    let removal =
        preview_loadout_removal("toolbox", first.location(), store, false).expect("removal");
    let removed = apply_loadout(&removal, Duration::ZERO);
    assert_eq!(
        removed.lifecycle().status(),
        OperationStatus::Applied,
        "{removed:?}"
    );
    assert_eq!(
        fs::read_to_string(source.join("loadout.toml")).expect("restored manifest"),
        manifest
    );
    assert!(!source.join("skills/review/SKILL.md").exists());
}

#[test]
fn case_alias_manifest_file_name_applies_in_one_pass() {
    let root = Root::new("case-alias-leaf");
    if !case_aliasing_supported(&root.0) {
        eprintln!("Case-alias routing requires a case-insensitive filesystem; skipping");
        return;
    }
    let source = root.0.join("source");
    fs::create_dir_all(&source).expect("source directory");
    let manifest = "[[source]]\nname='local'\npath='.'\n[claude]\n[codex]\n";
    fs::write(source.join("Loadout.toml"), manifest).expect("manifest");
    root.write(
        "home/.config/loadout/config.toml",
        &format!("source = '{}'\n", source.display()),
    );
    let store = Arc::new(DirectoryStore::new(root.0.join("state")).expect("state store"));
    let LoadoutDiscovery::Available(setup) =
        discover_loadout(&root.0.join("home"), None, &BTreeMap::new()).expect("context")
    else {
        unreachable!("case-alias setup")
    };
    assert_eq!(setup.profile_chain(), [source.join("Loadout.toml")]);
    let destination = setup
        .select("local", &[Agent::Claude, Agent::Codex], false)
        .expect("selection");
    let first = preview_loadout(
        &case_alias_skill("1"),
        &destination,
        store.clone(),
        LoadoutOptions::new(Platform::Macos),
    )
    .expect("preview");
    assert!(first.applicable(), "{:?}", first.diagnostic());
    let applied = apply_loadout(&first, Duration::ZERO);
    assert_eq!(
        applied.lifecycle().status(),
        OperationStatus::Applied,
        "{applied:?}"
    );
    let installed = fs::read_to_string(source.join("Loadout.toml")).expect("installed manifest");
    assert!(installed.contains("[skills.review]"), "{installed}");
    let removal =
        preview_loadout_removal("toolbox", first.location(), store, false).expect("removal");
    let removed = apply_loadout(&removal, Duration::ZERO);
    assert_eq!(
        removed.lifecycle().status(),
        OperationStatus::Applied,
        "{removed:?}"
    );
    assert_eq!(
        fs::read_to_string(source.join("Loadout.toml")).expect("restored manifest"),
        manifest
    );
}

#[test]
fn case_alias_registration_preserves_link_and_absent_input_rules() {
    let root = Root::new("case-alias-links");
    if !case_aliasing_supported(&root.0) {
        eprintln!("Case-alias routing requires a case-insensitive filesystem; skipping");
        return;
    }
    let source = root.0.join("real/source");
    fs::create_dir_all(&source).expect("source directory");
    let manifest = "[[source]]\nname='local'\npath='.'\n[claude]\n[codex]\n";
    fs::write(source.join("loadout.toml"), manifest).expect("manifest");
    symlink(root.0.join("real"), root.0.join("alias")).expect("alias link");
    root.write(
        "home/.config/loadout/config.toml",
        &format!("source = '{}'\n", root.0.join("alias/Source").display()),
    );
    let store = Arc::new(DirectoryStore::new(root.0.join("state")).expect("state store"));
    let LoadoutDiscovery::Available(setup) =
        discover_loadout(&root.0.join("home"), None, &BTreeMap::new()).expect("context")
    else {
        unreachable!("case-alias setup")
    };
    assert_eq!(setup.root(), &source, "resolved and case-canonical root");
    let destination = setup
        .select("local", &[Agent::Claude, Agent::Codex], false)
        .expect("selection");
    let command = Command::new(["review"], None::<(&str, EnvRef)>, None).expect("command");
    let artifact =
        McpArtifact::new("server", "review", McpTransport::Command(command)).expect("MCP server");
    let bundle = Bundle::from_artifacts(
        BundleIdentity::new("toolbox", "1").expect("bundle id"),
        [Artifact::Mcp(artifact)],
        [],
        [],
    )
    .expect("bundle");
    let plan = preview_loadout(
        &bundle,
        &destination,
        store,
        LoadoutOptions::new(Platform::Linux),
    )
    .expect("preview");
    assert!(plan.applicable(), "{:?}", plan.diagnostic());
    let applied = apply_loadout(&plan, Duration::ZERO);
    assert_eq!(
        applied.lifecycle().status(),
        OperationStatus::Applied,
        "{applied:?}"
    );
    let definitions = fs::read_to_string(source.join("mcp.toml")).expect("MCP file");
    assert!(
        definitions.contains("command = \"review\""),
        "{definitions}"
    );

    symlink(source.join("not-there.toml"), source.join("work.toml")).expect("dangling profile");
    root.write(
        "home/.config/loadout/config.toml",
        &format!(
            "source = '{}'\nprofile = 'work'\n",
            root.0.join("alias/Source").display()
        ),
    );
    match discover_loadout(&root.0.join("home"), None, &BTreeMap::new()).expect("context") {
        LoadoutDiscovery::Invalid { diagnostic, .. } => {
            assert_eq!(diagnostic.code(), "invalid-profile", "{diagnostic:?}");
        }
        other => unreachable!("expected an invalid setup, found {other:?}"),
    }
}

#[test]
fn case_alias_slice_destinations_are_rejected() {
    let root = Root::new("case-alias-slice-destinations");
    if !case_aliasing_supported(&root.0) {
        eprintln!("Case-alias routing requires a case-insensitive filesystem; skipping");
        return;
    }
    let source = root.0.join("source");
    fs::create_dir_all(source.join("Skills")).expect("skills alias dir");
    let manifest = "[[source]]\nname='local'\npath='.'\n[claude]\n[codex]\n";
    fs::write(source.join("loadout.toml"), manifest).expect("manifest");
    fs::write(source.join("Mcp.toml"), "").expect("mcp alias file");
    root.write(
        "home/.config/loadout/config.toml",
        &format!("source = '{}'\n", source.display()),
    );
    let store: Arc<dyn flyrail::StateStore> =
        Arc::new(DirectoryStore::new(root.0.join("state")).expect("state store"));
    let LoadoutDiscovery::Available(setup) =
        discover_loadout(&root.0.join("home"), None, &BTreeMap::new()).expect("context")
    else {
        unreachable!("case-alias setup")
    };
    let destination = setup
        .select("local", &[Agent::Claude, Agent::Codex], false)
        .expect("selection");
    let command = Command::new(["review"], None::<(&str, EnvRef)>, None).expect("command");
    let artifact =
        McpArtifact::new("server", "review", McpTransport::Command(command)).expect("MCP server");
    let mcp_bundle = Bundle::from_artifacts(
        BundleIdentity::new("toolbox", "1").expect("bundle id"),
        [Artifact::Mcp(artifact)],
        [],
        [],
    )
    .expect("mcp bundle");
    let mcp_plan = preview_loadout(
        &mcp_bundle,
        &destination,
        Arc::clone(&store),
        LoadoutOptions::new(Platform::Macos),
    )
    .expect("mcp preview");
    assert!(!mcp_plan.applicable());
    assert_eq!(
        mcp_plan.diagnostic().map(flyrail::LoadoutDiagnostic::code),
        Some("escaped-path")
    );
    let skill_plan = preview_loadout(
        &case_alias_skill("1"),
        &destination,
        store,
        LoadoutOptions::new(Platform::Macos),
    )
    .expect("skill preview");
    assert!(!skill_plan.applicable());
    assert_eq!(
        skill_plan
            .diagnostic()
            .map(flyrail::LoadoutDiagnostic::code),
        Some("escaped-path")
    );
}

#[test]
fn dangling_registry_parent_symlink_reports_invalid_registry() {
    let root = Root::new("dangling-registry-parent");
    let config_parent = root.0.join("home/.config");
    fs::create_dir_all(&config_parent).expect("config parent");
    symlink(
        root.0.join("missing-registry"),
        config_parent.join("loadout"),
    )
    .expect("dangling registry dir");
    match discover_loadout(&root.0.join("home"), None, &BTreeMap::new()).expect("context") {
        LoadoutDiscovery::Invalid { diagnostic, .. } => {
            assert_eq!(diagnostic.code(), "invalid-registry", "{diagnostic:?}");
        }
        other => unreachable!("expected an invalid registry, found {other:?}"),
    }
}
