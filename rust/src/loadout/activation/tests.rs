#![allow(clippy::expect_used)]

use super::*;
use crate::loadout::{
    LoadoutDiscovery, LoadoutOptions, LoadoutPreview,
    state::{MUTABLE_REQUIREMENT, SCOPE_OWNERSHIP},
};
use crate::resource_transaction::{set_fault, set_fault_after};
use crate::state::resource_key;
use crate::test_support::{TempRoot, checkout_temp_dir, write};
use crate::{
    Agent, Artifact, AssetRef, Bundle, BundleEntry, BundleIdentity, Command, CommandArgument,
    Dependency, DependencyMode, DirectoryStore, Family, Generation, Index, InstructionArtifact,
    McpArtifact, McpTransport, Platform, SkillArtifact, StoreError, StoreLock, SupportAsset,
    TreeContent, apply_loadout, apply_preview, decode, discover_loadout, encode,
    inspect_installation, inspect_loadout, preview, preview_loadout, preview_loadout_removal,
    recover_loadout, remove, sync,
};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::os::unix::fs::PermissionsExt as _;
use std::path::Path;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::Relaxed};

const ID: &str = "activation";
const SLICES: &str = "[claude]\ninstructions=[]\n";
const FOREIGN_MCP: &[u8] = b"[user]\ntransport = 'stdio'\ncommand = 'foreign'\n";

fn store_bytes(store: &dyn StateStore) -> BTreeMap<String, Option<Vec<u8>>> {
    store
        .keys("")
        .expect("list all records")
        .into_iter()
        .map(|key| {
            let bytes = store.read(&key).expect("read record");
            (key, bytes)
        })
        .collect()
}

struct TestStore {
    inner: DirectoryStore,
    access: AtomicUsize,
    fail_confirmation: AtomicBool,
    on_index_lock: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    on_index_unlock: Mutex<Option<Box<dyn FnOnce() + Send>>>,
}

impl StateStore for TestStore {
    fn location(&self) -> Option<&Path> {
        self.inner.location()
    }

    fn staging_directory(&self) -> Option<PathBuf> {
        self.inner.staging_directory()
    }

    fn read(&self, key: &str) -> Result<Option<Vec<u8>>, StoreError> {
        self.access.fetch_add(1, Relaxed);
        self.inner.read(key)
    }

    fn write(&self, key: &str, value: &[u8], expected: Option<&[u8]>) -> Result<bool, StoreError> {
        if self.fail_confirmation.load(Relaxed)
            && key.starts_with("index/")
            && decode::<LoadoutIndex>(value)
                .is_ok_and(|record| record.phase() == LoadoutActivationPhase::Confirmed)
        {
            return Ok(false);
        }
        self.inner.write(key, value, expected)
    }

    fn delete(&self, key: &str, expected: &[u8]) -> Result<bool, StoreError> {
        self.inner.delete(key, expected)
    }

    fn keys(&self, prefix: &str) -> Result<Vec<String>, StoreError> {
        self.access.fetch_add(1, Relaxed);
        self.inner.keys(prefix)
    }

    fn lock(&self, name: &str, timeout: Duration) -> Result<StoreLock<'_>, StoreError> {
        self.access.fetch_add(1, Relaxed);
        if name.starts_with("index/") {
            let callback = self.on_index_lock.lock().expect("scripted lock").take();
            if let Some(callback) = callback {
                callback();
            }
        }
        let guard = self.inner.lock(name, timeout)?;
        if name.starts_with("index/") {
            let callback = self.on_index_unlock.lock().expect("scripted unlock").take();
            if let Some(callback) = callback {
                return Ok(StoreLock::new(move || {
                    drop(guard);
                    callback();
                }));
            }
        }
        Ok(guard)
    }
}

struct Fixture {
    root: TempRoot,
    source: PathBuf,
    home: PathBuf,
    store: Arc<TestStore>,
}

impl Fixture {
    fn new(name: &str, slices: &str) -> Self {
        let root = checkout_temp_dir(name);
        let source = root.join("source");
        let home = root.join("home");
        write(
            &home.join(".config/loadout/config.toml"),
            format!("source='{}'\n", source.display()).as_bytes(),
        );
        write(
            &source.join("loadout.toml"),
            format!("[[source]]\nname='local'\npath='.'\n{slices}").as_bytes(),
        );
        let store = Arc::new(TestStore {
            inner: DirectoryStore::new(root.join("state")).expect("state"),
            access: AtomicUsize::new(0),
            fail_confirmation: AtomicBool::new(false),
            on_index_lock: Mutex::new(None),
            on_index_unlock: Mutex::new(None),
        });
        Self {
            root,
            source,
            home,
            store,
        }
    }

    fn plan(&self, bundle: &Bundle) -> LoadoutPreview {
        let discovered = discover_loadout(&self.home, None, &BTreeMap::new()).expect("discover");
        let LoadoutDiscovery::Available(setup) = discovered else {
            unreachable!("fixture setup {discovered:?}");
        };
        let destination = setup
            .select("local", &[Agent::Claude], false)
            .expect("source");
        preview_loadout(
            bundle,
            &destination,
            self.store.clone(),
            LoadoutOptions::new(Platform::Linux),
        )
        .expect("preview")
    }

    fn observe(&self, location: &LoadoutLocation) -> LoadoutActivationObservation {
        inspect_loadout_activation(ID, location, self.store.clone()).expect("activation")
    }

    fn confirm(
        &self,
        location: &LoadoutLocation,
        token: &LoadoutActivationToken,
    ) -> LoadoutConfirmationPreview {
        preview_loadout_confirmation(token, location, self.store.clone())
            .expect("confirmation preview")
    }

    fn interrupted_cleanup(&self) -> (LoadoutPreview, LoadoutActivationToken, PathBuf) {
        let first = self.plan(&bundle("A", "A", None));
        publish(&first);
        let update = self.plan(&bundle("B", "B", None));
        publish(&update);
        let token = self.observe(update.location()).token.expect("token");
        let preview = self.confirm(update.location(), &token);
        self.store.fail_confirmation.store(true, Relaxed);
        let result = apply_loadout_confirmation(&preview, Duration::ZERO);
        self.store.fail_confirmation.store(false, Relaxed);
        assert_eq!(
            result.lifecycle().status(),
            OperationStatus::Partial,
            "{result:?}"
        );
        let retired = asset(&first, "server");
        assert_eq!(
            result.activation().retained_assets(),
            [asset(&first, "common")]
        );
        (first, token, retired)
    }
}

fn bundle(
    version: &str,
    runtime: &str,
    settings: Option<(&str, Option<DependencyMode>)>,
) -> Bundle {
    let server = McpArtifact::new(
        "review",
        "fixture-review",
        McpTransport::Command(
            Command::new(
                [
                    CommandArgument::from("fixture"),
                    AssetRef::with_path("server", "server.txt")
                        .expect("asset path")
                        .into(),
                ],
                std::iter::empty::<(&str, &str)>(),
                None,
            )
            .expect("command"),
        ),
    )
    .expect("server");
    let mut artifacts = vec![Artifact::Mcp(server)];
    let mut dependencies = vec![
        Dependency::new("review", "server").expect("requires server"),
        Dependency::new("server", "common").expect("requires common"),
    ];
    if let Some((text, mode)) = settings {
        artifacts.push(Artifact::Instruction(
            InstructionArtifact::new("settings", text).expect("settings"),
        ));
        if let Some(mode) = mode {
            dependencies.push(
                Dependency::with_mode("common", "settings", mode).expect("requires settings"),
            );
        }
    }
    let assets = [
        ("server", "server.txt", runtime),
        ("common", "common.txt", "common"),
    ]
    .map(|(id, path, bytes)| {
        let entry = BundleEntry::file(path, bytes.as_bytes().to_vec()).expect("asset entry");
        SupportAsset::new(
            id,
            Family::Mcp,
            TreeContent::new([entry]).expect("asset tree"),
        )
        .expect("asset")
    });
    Bundle::from_artifacts(
        BundleIdentity::new(ID, version).expect("identity"),
        artifacts,
        assets,
        dependencies,
    )
    .expect("bundle")
}

fn publish(preview: &LoadoutPreview) {
    let result = apply_loadout(preview, Duration::ZERO);
    assert_eq!(
        result.lifecycle().status(),
        OperationStatus::Applied,
        "{result:?}"
    );
}

fn asset(plan: &LoadoutPreview, name: &str) -> PathBuf {
    plan.lifecycle()
        .rendered()
        .artifacts()
        .iter()
        .find(|artifact| {
            artifact
                .destination()
                .parent()
                .and_then(Path::file_name)
                .is_some_and(|part| part == name)
        })
        .expect("asset destination")
        .destination()
        .to_path_buf()
}

#[test]
fn wrong_context_and_generic_failed_render_are_rejected_before_store_access() {
    let fixture = Fixture::new(
        "activation-rejected-plans",
        "[claude]\ninstructions=false\n",
    );
    let disabled = fixture.plan(&bundle("A", "A", Some(("settings", None))));
    assert_eq!(
        disabled.diagnostic().map(crate::LoadoutDiagnostic::code),
        Some("disabled-slice")
    );
    let accesses = fixture.store.access.load(Relaxed);
    let result = apply_preview(disabled.lifecycle(), Duration::ZERO);
    assert_eq!(
        result.error().expect("generic apply conflict").message(),
        DIRECT_MUTATION
    );
    assert_eq!(fixture.store.access.load(Relaxed), accesses);
    assert_eq!(
        apply_loadout(&disabled, Duration::ZERO).lifecycle().error(),
        disabled.lifecycle().error()
    );

    let first = fixture.plan(&bundle("A", "A", None));
    publish(&first);
    publish(&fixture.plan(&bundle("B", "B", None)));
    let original = fixture.observe(first.location()).token.expect("token");
    let mut plan = fixture.confirm(first.location(), &original);
    let wrong =
        LoadoutActivationToken::new(ID, "0".repeat(64), original.activation_id()).expect("token");
    let accesses = fixture.store.access.load(Relaxed);
    let scope_error = fixture
        .confirm(first.location(), &wrong)
        .lifecycle()
        .error()
        .cloned()
        .expect("scope error");
    plan.token = wrong;
    let result = apply_loadout_confirmation(&plan, Duration::ZERO);
    assert_eq!(result.lifecycle().error(), Some(&scope_error));
    assert_eq!(result.activation().error(), Some(&scope_error));
    assert_eq!(result.activation().token(), None);
    assert_eq!(
        scope_error.message(),
        "Loadout activation token belongs to another installation scope"
    );
    assert_eq!(fixture.store.access.load(Relaxed), accesses);
    assert_eq!(fixture.observe(first.location()).token(), Some(&original));
    assert_eq!(
        fs::read(asset(&first, "server").join("server.txt")).expect("asset"),
        b"A"
    );
}

#[test]
fn stale_confirmation_observes_both_results_under_the_same_locks() {
    let fixture = Fixture::new("activation-coherent-failure", SLICES);
    let first = fixture.plan(&bundle("A", "A", None));
    publish(&first);
    let token = fixture
        .observe(first.location())
        .token
        .expect("original token");
    let stale = fixture.confirm(first.location(), &token);
    publish(&fixture.plan(&bundle("B", "B", None)));
    let third = fixture.plan(&bundle("C", "C", None));
    *fixture.store.on_index_lock.lock().expect("scripted lock") =
        Some(Box::new(move || publish(&third)));
    let result = apply_loadout_confirmation(&stale, Duration::ZERO);
    assert_eq!(
        result.lifecycle().error().map(TargetError::code),
        Some(ErrorCode::ConcurrentChange)
    );
    assert_eq!(result.lifecycle().observation().version(), Some("C"));
    let observation = fixture.observe(first.location());
    assert!(observation.token().is_some());
    assert_eq!(result.activation(), &observation);
}

#[test]
fn stale_confirmation_remains_coherent_when_a_writer_runs_at_unlock() {
    let fixture = Fixture::new("activation-coherent-unlock", SLICES);
    let first = fixture.plan(&bundle("A", "A", None));
    publish(&first);
    let token = fixture
        .observe(first.location())
        .token
        .expect("first token");
    let stale = fixture.confirm(first.location(), &token);
    publish(&fixture.plan(&bundle("B", "B", None)));
    let second = fixture
        .observe(first.location())
        .token
        .expect("second token");
    let third = fixture.plan(&bundle("C", "C", None));
    *fixture
        .store
        .on_index_unlock
        .lock()
        .expect("scripted unlock") = Some(Box::new(move || publish(&third)));

    let result = apply_loadout_confirmation(&stale, Duration::ZERO);

    assert_eq!(
        result.lifecycle().error().map(TargetError::code),
        Some(ErrorCode::ConcurrentChange)
    );
    assert_eq!(result.lifecycle().observation().version(), Some("B"));
    assert_eq!(result.activation().token(), Some(&second));
    let current =
        inspect_loadout(ID, first.location(), fixture.store.clone()).expect("current source");
    assert_eq!(current.version(), Some("C"));
    assert_ne!(
        fixture
            .observe(first.location())
            .token()
            .expect("third token"),
        &second
    );
}

#[test]
fn pending_confirmation_reports_resource_contention_from_the_locked_index() {
    let fixture = Fixture::new("activation-pending-resource-contention", SLICES);
    let first = fixture.plan(&bundle("A", "A", None));
    publish(&first);
    publish(&fixture.plan(&bundle("B", "B", None)));
    let token = fixture.observe(first.location()).token.expect("token");
    let plan = fixture.confirm(first.location(), &token);
    let asset = asset(&first, "server");
    let before = store_bytes(fixture.store.as_ref());
    let hold = fixture
        .store
        .lock(
            &format!("resource/{}", crate::state::destination_key(&asset)),
            Duration::ZERO,
        )
        .expect("resource lock");

    let busy = apply_loadout_confirmation(&plan, Duration::ZERO);
    drop(hold);

    assert_eq!(
        busy.lifecycle().error().map(TargetError::code),
        Some(ErrorCode::Busy)
    );
    assert_eq!(busy.activation().error(), busy.lifecycle().error());
    assert_eq!(busy.activation().phase(), LoadoutActivationPhase::Pending);
    assert_eq!(busy.activation().token(), None);
    assert!(busy.activation().retained_assets().contains(&asset));
    assert_eq!(store_bytes(fixture.store.as_ref()), before);
}

#[test]
fn completed_retirements_leave_foreign_replacements_alone() {
    for (operation, link) in [("confirm", false), ("recover", true), ("update", true)] {
        let fixture = Fixture::new("activation-foreign-replacement", SLICES);
        let (first, token, retired) = fixture.interrupted_cleanup();
        let replacement = if link {
            fixture.root.join("foreign")
        } else {
            retired.clone()
        };
        write(&replacement, b"foreign replacement");
        if link {
            std::os::unix::fs::symlink(&replacement, &retired).expect("foreign symlink");
        }
        let observed = fixture.observe(first.location());
        assert_eq!(observed.token(), Some(&token));
        assert_eq!(observed.phase(), LoadoutActivationPhase::CleanupPending);
        let key = resource_key(&retired, "receipt");
        let receipt = fixture.store.read(&key).expect("receipt");
        let result = match operation {
            "confirm" => {
                let plan = fixture.confirm(first.location(), &token);
                let hold = fixture
                    .store
                    .lock(
                        &format!("resource/{}", crate::state::destination_key(&retired)),
                        Duration::ZERO,
                    )
                    .expect("retired metadata lock");
                let busy = apply_loadout_confirmation(&plan, Duration::ZERO);
                assert_eq!(
                    busy.lifecycle().error().map(TargetError::code),
                    Some(ErrorCode::Busy)
                );
                assert_eq!(busy.activation().token(), None);
                assert_eq!(
                    busy.activation().phase(),
                    LoadoutActivationPhase::CleanupPending
                );
                assert_eq!(busy.activation().error(), busy.lifecycle().error());
                drop(hold);
                apply_loadout_confirmation(&plan, Duration::ZERO)
                    .lifecycle()
                    .clone()
            }
            "recover" => {
                recover_loadout(ID, first.location(), fixture.store.clone(), Duration::ZERO)
                    .expect("recover")
                    .lifecycle()
                    .clone()
            }
            _ => apply_loadout(&fixture.plan(&bundle("C", "C", None)), Duration::ZERO)
                .lifecycle()
                .clone(),
        };
        assert_eq!(result.status(), OperationStatus::Applied, "{result:?}");
        assert_eq!(
            fs::read(&retired).expect("foreign bytes"),
            b"foreign replacement"
        );
        assert_eq!(retired.is_symlink(), link);
        assert_eq!(fixture.store.read(&key).expect("retired receipt"), receipt);
        let after = fixture.observe(first.location());
        if operation == "update" {
            assert_eq!(after.phase(), LoadoutActivationPhase::Pending);
            assert_ne!(after.token().expect("new token"), &token);
            assert_eq!(result.observation().version(), Some("C"));
        } else {
            assert_eq!(after.phase(), LoadoutActivationPhase::Confirmed);
            assert_eq!(after.token(), Some(&token));
        }
    }
}

#[test]
fn cleanup_observation_omits_completed_retirements_when_a_remaining_path_is_unsafe() {
    let fixture = Fixture::new("activation-unsafe-outstanding", SLICES);
    let (first, token, _) = fixture.interrupted_cleanup();
    let common = asset(&first, "common");
    let target = first
        .location()
        .installation(fixture.store.clone())
        .expect("target");
    let key = installation_key(ID, &target);
    let admission = fixture.store.read(&key).expect("admitted index");
    assert_eq!(fixture.observe(first.location()).token(), Some(&token));
    fs::remove_dir_all(&common).expect("remove retained tree");
    std::os::unix::fs::symlink(&fixture.home, &common).expect("unsafe retained symlink");
    let observed = fixture.observe(first.location());
    assert_eq!(observed.retained_assets(), std::slice::from_ref(&common));
    assert_eq!(observed.phase(), LoadoutActivationPhase::CleanupPending);
    assert_eq!(observed.token(), None);
    let error = observed.error().expect("unsafe payload error");
    assert_eq!(
        (error.code(), error.path()),
        (ErrorCode::UnsafePath, Some(common.as_path()))
    );
    assert_eq!(
        fixture.store.read(&key).expect("index after observation"),
        admission
    );
}

#[test]
fn confirmation_preserves_created_skill_container_evidence_and_checks_its_preimage() {
    let fixture = Fixture::new("activation-preserve-skill", SLICES);
    let entry = BundleEntry::file(
        "SKILL.md",
        b"---\nname: review\ndescription: Review the change\n---\nReview.\n".to_vec(),
    )
    .expect("skill entry");
    let skill = SkillArtifact::new("review", "review", TreeContent::new([entry]).expect("tree"))
        .expect("skill");
    let bundle = Bundle::from_artifacts(
        BundleIdentity::new(ID, "A").expect("identity"),
        [Artifact::Skill(skill)],
        [],
        [],
    )
    .expect("bundle");
    let first = fixture.plan(&bundle);
    publish(&first);
    let skills = fixture.source.join("skills");
    let key = resource_key(&skills, "receipt");
    let receipt = fixture
        .store
        .read(&key)
        .expect("read receipt")
        .expect("receipt");
    let original = decode::<Receipt>(&receipt).expect("decode receipt");
    assert_eq!(original.created_directories().len(), 1);
    let mode = fs::metadata(&skills)
        .expect("skill container")
        .permissions();
    fs::set_permissions(&skills, fs::Permissions::from_mode(0o700)).expect("change mode");
    let token = fixture.observe(first.location()).token.expect("token");
    let stale = fixture.confirm(first.location(), &token);
    assert!(stale.applicable());
    fs::set_permissions(&skills, fs::Permissions::from_mode(0o750)).expect("change mode again");
    let result = apply_loadout_confirmation(&stale, Duration::ZERO);
    let error = result.lifecycle().error().expect("changed preimage error");
    assert_eq!(
        (error.code(), error.path()),
        (ErrorCode::ConcurrentChange, Some(skills.as_path()))
    );
    let plan = fixture.confirm(first.location(), &token);
    let result = apply_loadout_confirmation(&plan, Duration::ZERO);
    assert_eq!(
        result.lifecycle().status(),
        OperationStatus::Applied,
        "{result:?}"
    );
    assert_eq!(
        result.activation().phase(),
        LoadoutActivationPhase::Confirmed
    );
    assert_eq!(
        fixture.store.read(&key).expect("preserved receipt"),
        Some(receipt)
    );
    fs::set_permissions(&skills, mode).expect("restore original mode");
    let removal = preview_loadout_removal(ID, first.location(), fixture.store, false)
        .expect("preview removal");
    publish(&removal);
    assert!(
        !skills.exists(),
        "removal prunes the originally created container"
    );
}

#[test]
fn changed_completed_retirement_evidence_stales_confirmation() {
    for evidence in ["receipt", "preparation", "authority"] {
        let fixture = Fixture::new("activation-retirement-evidence", SLICES);
        let (first, token, retired) = fixture.interrupted_cleanup();
        let plan = fixture.confirm(first.location(), &token);
        let receipt_key = resource_key(&retired, "receipt");
        let bytes = fixture
            .store
            .read(&receipt_key)
            .expect("read receipt")
            .expect("receipt");
        let receipt = decode::<Receipt>(&bytes).expect("decode receipt");
        let transaction = "f".repeat(32);
        let code = match evidence {
            "receipt" => {
                let text = String::from_utf8(bytes.clone()).expect("state UTF-8");
                let changed = text.replace(receipt.transaction_id(), &transaction);
                assert!(
                    fixture
                        .store
                        .write(&receipt_key, changed.as_bytes(), Some(&bytes))
                        .expect("change receipt")
                );
                ErrorCode::ConcurrentChange
            }
            "preparation" => {
                let preparation = crate::Preparation::new(
                    receipt.resource().clone(),
                    transaction.clone(),
                    crate::authority::transaction_path(&retired, &transaction)
                        .expect("transaction path"),
                )
                .expect("preparation");
                assert!(
                    fixture
                        .store
                        .write(
                            &resource_key(&retired, "preparation"),
                            &encode(&preparation),
                            None
                        )
                        .expect("write preparation")
                );
                ErrorCode::ConcurrentChange
            }
            _ => {
                let key = resource_key(&retired, "authority");
                let authority = fixture
                    .store
                    .read(&key)
                    .expect("read authority")
                    .expect("authority");
                assert!(
                    fixture
                        .store
                        .delete(&key, &authority)
                        .expect("remove authority")
                );
                ErrorCode::InvalidState
            }
        };
        let result = apply_loadout_confirmation(&plan, Duration::ZERO);
        let error = result.lifecycle().error().expect("stale evidence");
        assert_eq!(
            (error.code(), error.path()),
            (code, Some(retired.as_path()))
        );
        assert_eq!(
            result.activation().phase(),
            LoadoutActivationPhase::CleanupPending
        );
    }
}

#[test]
fn source_observation_requires_scope_attribution_on_active_and_held_claims() {
    for held in [false, true] {
        let fixture = Fixture::new("activation-scope-attribution", SLICES);
        let first = fixture.plan(&bundle("A", "A", None));
        publish(&first);
        if held {
            publish(&fixture.plan(&bundle("B", "B", None)));
        }
        let common = asset(&first, "common");
        let key = resource_key(&common, "receipt");
        let bytes = fixture
            .store
            .read(&key)
            .expect("read receipt")
            .expect("receipt");
        let receipt = decode::<Receipt>(&bytes).expect("decode receipt");
        let claim = receipt.claims().first().expect("claim");
        let text = String::from_utf8(bytes.clone()).expect("state UTF-8");
        let changed = text.replace(claim.artifact_id(), "other-claim");
        assert!(
            fixture
                .store
                .write(&key, changed.as_bytes(), Some(&bytes))
                .expect("edit attribution")
        );
        let source = inspect_loadout(ID, first.location(), fixture.store.clone()).expect("inspect");
        assert_eq!(
            (source.is_current(), source.version()),
            (false, Some(if held { "B" } else { "A" }))
        );
        let activation = fixture.observe(first.location());
        let error = activation.error().expect("ownership error");
        assert_eq!(
            (error.code(), error.path()),
            (ErrorCode::InvalidState, Some(common.as_path()))
        );
    }
}

#[test]
fn source_observation_rejects_missing_active_authority() {
    let fixture = Fixture::new("activation-source-authority", SLICES);
    let first = fixture.plan(&bundle("A", "A", None));
    publish(&first);
    let path = fixture.source.join("mcp.toml");
    let key = resource_key(&path, "authority");
    let authority = fixture
        .store
        .read(&key)
        .expect("read authority")
        .expect("authority");
    assert!(
        fixture
            .store
            .delete(&key, &authority)
            .expect("delete authority")
    );
    let source = inspect_loadout(ID, first.location(), fixture.store.clone()).expect("inspect");
    assert_eq!((source.is_current(), source.version()), (false, Some("A")));
    let resource = source
        .resources()
        .iter()
        .find(|item| item.destination() == path)
        .expect("source resource");
    let error = resource.error().expect("authority error");
    assert_eq!(
        (error.code(), error.path()),
        (ErrorCode::InvalidState, Some(path.as_path()))
    );
    let activation = fixture.observe(first.location());
    assert_eq!(activation.error(), Some(error));
    assert_eq!(activation.token(), None);
}

#[test]
fn scope_scan_reads_only_index_keys_with_a_context_digest() {
    let fixture = Fixture::new("activation-non-index-key", SLICES);
    let bundle = bundle("A", "A", None);
    for suffix in [
        "custom".to_owned(),
        "g".repeat(64),
        format!("{}/custom", "a".repeat(64)),
    ] {
        assert!(
            fixture
                .store
                .write(&format!("index/{ID}/{suffix}"), b"host data", None)
                .expect("write host key")
        );
    }
    let first = fixture.plan(&bundle);
    publish(&first);
    let token = fixture.observe(first.location()).token.expect("token");
    assert!(fixture.confirm(first.location(), &token).applicable());
    let malformed_index = format!("index/{ID}/{}", "a".repeat(64));
    assert!(
        fixture
            .store
            .write(&malformed_index, b"invalid", None)
            .expect("write corrupt index")
    );
    let blocked = fixture.confirm(first.location(), &token);
    assert_eq!(
        blocked.lifecycle().error().map(TargetError::code),
        Some(ErrorCode::InvalidState)
    );
}

fn mcp_bundle(version: &str) -> Bundle {
    let server = McpArtifact::new(
        "server",
        format!("server-{version}"),
        McpTransport::Command(
            Command::new(
                [CommandArgument::from("fixture")],
                std::iter::empty::<(&str, &str)>(),
                None,
            )
            .expect("command"),
        ),
    )
    .expect("MCP server");
    Bundle::from_artifacts(
        BundleIdentity::new(ID, version).expect("identity"),
        [Artifact::Mcp(server)],
        [],
        [],
    )
    .expect("bundle")
}

fn interrupt_source(plan: &LoadoutPreview, boundary: &'static str, after: usize) {
    set_fault_after(boundary, after);
    let result = apply_loadout(plan, Duration::ZERO);
    set_fault(None);
    let result = result.lifecycle();
    let status = if boundary == "index-completion" || after > 0 {
        OperationStatus::Partial
    } else {
        OperationStatus::Failed
    };
    assert_eq!(result.status(), status, "{result:?}");
    assert_eq!(
        result.error().map(TargetError::message),
        Some(format!("injected {boundary} fault").as_str())
    );
}

fn recorded_source(plan: &LoadoutPreview) -> LoadoutIndex {
    let target = plan.lifecycle().target();
    let bytes = target
        .store()
        .read(&installation_key(ID, target))
        .expect("read index")
        .expect("index exists");
    decode(&bytes).expect("decode index")
}

fn assert_direct_mutation_refused(
    bundle: &Bundle,
    rendered: &RenderedBundle,
    target: &InstallationTarget,
    path: &Path,
) {
    let plan =
        preview(bundle, rendered, target, Acquisition::Conflict, false).expect("direct preview");
    for result in [
        apply_preview(&plan, Duration::ZERO),
        sync(
            bundle,
            rendered,
            target,
            Acquisition::Conflict,
            false,
            Duration::ZERO,
        )
        .expect("direct mutation"),
    ] {
        let error = result.error().expect("scope conflict");
        assert_eq!(result.status(), OperationStatus::Failed);
        assert_eq!(
            (error.code(), error.path(), error.message()),
            (ErrorCode::Conflict, Some(path), SCOPE_OWNERSHIP)
        );
    }
}

#[test]
fn repeated_interrupted_admissions_protect_the_published_source_claim() {
    for retry in [false, true] {
        let fixture = Fixture::new("activation-repeated-admission", SLICES);
        let path = fixture.source.join("mcp.toml");
        write(&path, FOREIGN_MCP);
        let first = fixture.plan(&mcp_bundle("a"));
        publish(&first);
        let second = fixture.plan(&mcp_bundle("b"));
        interrupt_source(&second, "index-completion", 0);
        let published = recorded_source(&first);
        let current = published.index().current().expect("completed generation");
        let pending = published.index().pending().expect("interrupted generation");
        let third = fixture.plan(&mcp_bundle("c"));
        interrupt_source(&third, "resource-precondition", 0);
        let fourth_bundle = mcp_bundle("d");
        let fourth = fixture.plan(&fourth_bundle);
        interrupt_source(&fourth, "resource-precondition", 0);

        let admitted = recorded_source(&first);
        let previous = admitted.index().previous().expect("carried claims");
        let (reference, current_ids) = current.membership().first().expect("current MCP");
        let (_, pending_ids) = pending.membership().first().expect("published MCP");
        let ids = current_ids
            .iter()
            .chain(pending_ids)
            .cloned()
            .collect::<BTreeSet<_>>();
        assert_eq!(
            previous.membership(),
            [(reference.clone(), ids.into_iter().collect())]
        );
        assert_eq!(previous.version(), current.version());
        assert_eq!(admitted.index().current(), Some(current));
        assert_eq!(
            admitted.index().pending().map(crate::Generation::version),
            Some("d")
        );

        let wrapper_key = installation_key(ID, first.lifecycle().target());
        let receipt_key = resource_key(&path, "receipt");
        let wrapper = fixture.store.read(&wrapper_key).expect("index bytes");
        let receipt = fixture.store.read(&receipt_key).expect("receipt bytes");
        let payload = fs::read_to_string(&path).expect("MCP contents");
        assert!(payload.contains("[server-b]"));
        assert_eq!(
            recover_loadout(ID, first.location(), fixture.store.clone(), Duration::ZERO)
                .expect("recover source")
                .lifecycle()
                .status(),
            OperationStatus::Unchanged
        );
        let direct = InstallationTarget::without_context(fixture.store.clone()).expect("direct");
        for candidate in [&second, &third] {
            assert_direct_mutation_refused(
                &fourth_bundle,
                candidate.lifecycle().rendered(),
                &direct,
                &path,
            );
        }
        assert_eq!(fs::read_to_string(&path).expect("MCP contents"), payload);
        assert_eq!(
            fixture.store.read(&wrapper_key).expect("index bytes"),
            wrapper
        );
        assert_eq!(
            fixture.store.read(&receipt_key).expect("receipt bytes"),
            receipt
        );
        if retry {
            publish(&fixture.plan(&fourth_bundle));
            let settled = recorded_source(&first);
            assert_eq!(
                settled.index().current().map(crate::Generation::version),
                Some("d")
            );
            assert!(!settled.index().incomplete());
            assert!(
                fs::read_to_string(&path)
                    .expect("MCP contents")
                    .contains("[server-d]")
            );
        }
        let removal = preview_loadout_removal(ID, first.location(), fixture.store.clone(), false)
            .expect("source-free removal");
        publish(&removal);
        assert_eq!(fs::read(&path).expect("foreign MCP content"), FOREIGN_MCP);
    }
}

#[test]
fn first_install_carries_a_published_claim_with_no_completed_generation() {
    let fixture = Fixture::new("activation-first-install-admission", SLICES);
    let first = fixture.plan(&bundle("A", "A", None));
    let common = asset(&first, "common");
    interrupt_source(&first, "resource-precondition", 1);
    let admitted = recorded_source(&first);
    let pending = admitted
        .index()
        .pending()
        .expect("initial desired generation");
    let (published, uncommitted): (Vec<_>, Vec<_>) = pending
        .membership()
        .iter()
        .cloned()
        .partition(|(reference, _)| reference.destination() == common);
    assert!(admitted.index().current().is_none());
    assert_eq!(
        fs::read(common.join("common.txt")).expect("published asset"),
        b"common"
    );
    assert!(!published.is_empty() && !uncommitted.is_empty());
    for (reference, _) in &uncommitted {
        assert_eq!(
            fixture
                .store
                .read(&resource_key(reference.destination(), "receipt"))
                .expect("receipt"),
            None
        );
    }

    let second = fixture.plan(&bundle("B", "B", None));
    let authority_key = resource_key(&common, "authority");
    let authority = fixture
        .store
        .read(&authority_key)
        .expect("authority")
        .expect("recorded authority");
    assert!(
        fixture
            .store
            .delete(&authority_key, &authority)
            .expect("delete authority")
    );
    let refused = apply_loadout(&second, Duration::ZERO);
    let error = refused.lifecycle().error().expect("missing authority");
    assert_eq!(
        (error.code(), error.path()),
        (ErrorCode::InvalidState, Some(common.as_path()))
    );
    assert_eq!(fixture.store.read(&authority_key).expect("authority"), None);
    assert_eq!(recorded_source(&first), admitted);
    assert!(
        fixture
            .store
            .write(&authority_key, &authority, None)
            .expect("restore authority")
    );

    interrupt_source(
        &fixture.plan(&bundle("B", "B", None)),
        "resource-precondition",
        0,
    );
    interrupt_source(
        &fixture.plan(&bundle("C", "C", None)),
        "resource-precondition",
        0,
    );
    let superseded = recorded_source(&first);
    let previous = superseded.index().previous().expect("previous generation");
    assert_eq!(previous.version(), pending.version());
    assert_eq!(previous.membership(), published);
    assert!(superseded.index().current().is_none());
    for (reference, _) in &uncommitted {
        assert!(superseded.index().residual().contains(reference));
    }
    let location = first.location();
    assert_eq!(
        recover_loadout(ID, location, fixture.store.clone(), Duration::ZERO)
            .expect("recover source")
            .lifecycle()
            .status(),
        OperationStatus::Unchanged
    );
    let removal = preview_loadout_removal(ID, location, fixture.store.clone(), false)
        .expect("source-free removal");
    publish(&removal);
    let activation = fixture.observe(location);
    assert_eq!(activation.retained_assets(), std::slice::from_ref(&common));
    let token = activation.token().expect("removal token");
    assert_eq!(
        apply_loadout_confirmation(&fixture.confirm(location, token), Duration::ZERO)
            .lifecycle()
            .status(),
        OperationStatus::Applied
    );
    assert!(!common.exists());
}

#[test]
fn loadout_source_rejects_unmatched_desired_claims_and_leaves_direct_removal_available() {
    for (shared_selector, superseded) in
        [(false, false), (false, true), (true, false), (true, true)]
    {
        let fixture = Fixture::new("activation-pending-direct-claim", SLICES);
        let path = fixture.source.join("mcp.toml");
        write(&path, FOREIGN_MCP);
        let wanted = mcp_bundle("pending");
        let initial = fixture.plan(&wanted);
        let target = initial.lifecycle().target();
        let direct = InstallationTarget::without_context(fixture.store.clone()).expect("direct");
        let direct_bundle = if shared_selector {
            wanted.clone()
        } else {
            mcp_bundle("direct")
        };
        let direct_source = fixture.plan(&direct_bundle);
        let source = direct_source.lifecycle().rendered();
        let mut artifact = source.artifacts().first().expect("MCP artifact").clone();
        if shared_selector {
            artifact = artifact.with_id(format!("{}direct", super::super::scope_prefix(target)));
        }
        let rendered = RenderedBundle::new([artifact], [], []).expect("direct rendering");
        interrupt_source(&initial, "resource-precondition", 0);
        assert_eq!(
            sync(
                &direct_bundle,
                &rendered,
                &direct,
                Acquisition::Conflict,
                false,
                Duration::ZERO
            )
            .expect("install direct claim")
            .status(),
            OperationStatus::Applied
        );
        let before = store_bytes(fixture.store.as_ref());
        let payload = fs::read(&path).expect("direct payload");
        let conflicting = fixture.plan(&wanted);
        let diagnostic = conflicting.diagnostic().expect("source ownership");
        assert_eq!(
            (diagnostic.code(), diagnostic.path()),
            ("source-ownership", path.as_path())
        );
        let rejected = apply_loadout(&conflicting, Duration::ZERO);
        assert_eq!(rejected.lifecycle().status(), OperationStatus::Failed);
        let error = rejected.lifecycle().error().expect("source conflict");
        assert_eq!(
            (error.code(), error.path()),
            (ErrorCode::Conflict, Some(path.as_path()))
        );
        assert_eq!(store_bytes(fixture.store.as_ref()), before);
        assert_eq!(fs::read(&path).expect("direct payload"), payload);
        if superseded {
            interrupt_source(&fixture.plan(&elsewhere()), "resource-precondition", 0);
            let admitted = recorded_source(&initial);
            let index = admitted.index();
            assert!(index.previous().is_none());
            assert!(
                index
                    .residual()
                    .iter()
                    .any(|reference| reference.destination() == path)
            );
            assert!(
                index
                    .pending()
                    .expect("desired source")
                    .membership()
                    .iter()
                    .all(|(reference, _)| reference.destination() != path)
            );
        }
        let wrapper = recorded_source(&initial);
        let result = remove(ID, &direct, false, Duration::ZERO).expect("remove direct claim");
        assert_eq!(
            (result.status(), result.error()),
            (OperationStatus::Applied, None)
        );
        assert_eq!(fs::read(&path).expect("foreign MCP content"), FOREIGN_MCP);
        assert_eq!(recorded_source(&initial), wrapper);
    }
}

fn elsewhere() -> Bundle {
    Bundle::from_artifacts(
        BundleIdentity::new(ID, "elsewhere").expect("identity"),
        [Artifact::Instruction(
            InstructionArtifact::new("note", "A note.").expect("note"),
        )],
        [],
        [],
    )
    .expect("new source bundle")
}

#[test]
fn loadout_source_mutations_preserve_residual_direct_mcp_claims() {
    for update in [false, true] {
        let fixture = Fixture::new("activation-residual-direct-claim", SLICES);
        let path = fixture.source.join("mcp.toml");
        write(&path, FOREIGN_MCP);
        let bundle = mcp_bundle("direct");
        let direct_plan = fixture.plan(&bundle);
        let artifact = direct_plan
            .lifecycle()
            .rendered()
            .artifacts()
            .first()
            .expect("MCP artifact")
            .clone()
            .with_id("direct".to_owned());
        let rendering = RenderedBundle::new([artifact], [], []).expect("direct rendering");
        let initial = fixture.plan(&mcp_bundle("pending"));
        interrupt_source(&initial, "resource-precondition", 0);
        let direct = InstallationTarget::without_context(fixture.store.clone()).expect("direct");
        let installed = sync(
            &bundle,
            &rendering,
            &direct,
            Acquisition::Conflict,
            false,
            Duration::ZERO,
        )
        .expect("install direct claim");
        assert_eq!(installed.status(), OperationStatus::Applied);
        let elsewhere = elsewhere();
        interrupt_source(&fixture.plan(&elsewhere), "resource-precondition", 0);
        let record = recorded_source(&initial);
        let index = record.index();
        assert!(index.current().is_none() && index.previous().is_none());
        assert!(
            index
                .residual()
                .iter()
                .any(|reference| reference.destination() == path)
        );
        assert!(
            index
                .pending()
                .expect("pending")
                .membership()
                .iter()
                .all(|(reference, _)| reference.destination() != path)
        );
        let payload = fs::read(&path).expect("direct payload");
        let key = resource_key(&path, "receipt");
        let receipt = fixture.store.read(&key).expect("direct receipt");
        let direct_key = installation_key(ID, &direct);
        let index_bytes = fixture.store.read(&direct_key).expect("direct index");
        let source = if update {
            fixture.plan(&elsewhere)
        } else {
            preview_loadout_removal(ID, initial.location(), fixture.store.clone(), false)
                .expect("source removal")
        };
        publish(&source);
        let observed = inspect_loadout(ID, initial.location(), fixture.store.clone())
            .expect("source observation");
        assert!(!observed.pending());
        assert_eq!(observed.is_current(), update);
        assert_eq!(fs::read(&path).expect("direct payload"), payload);
        assert_eq!(fixture.store.read(&key).expect("direct receipt"), receipt);
        assert_eq!(
            fixture.store.read(&direct_key).expect("direct index"),
            index_bytes
        );
        assert!(
            inspect_installation(ID, &direct)
                .expect("direct observation")
                .matches(&bundle, &rendering)
        );
        let removed = remove(ID, &direct, false, Duration::ZERO).expect("direct removal");
        assert_eq!(removed.status(), OperationStatus::Applied);
        assert_eq!(fs::read(&path).expect("foreign MCP payload"), FOREIGN_MCP);
    }
}

#[test]
fn source_removal_preserves_a_sibling_profiles_published_claim() {
    let fixture = Fixture::new("activation-sibling-profile", SLICES);
    let path = fixture.source.join("mcp.toml");
    write(&path, FOREIGN_MCP);
    let wanted = mcp_bundle("default");
    let first = fixture.plan(&wanted);
    interrupt_source(&first, "resource-precondition", 0);
    let removal = || {
        preview_loadout_removal(ID, first.location(), fixture.store.clone(), false)
            .expect("source removal")
    };
    let stale_removal = removal();
    assert!(stale_removal.lifecycle().applicable());

    write(&fixture.source.join("team.toml"), b"extends = 'default'\n");
    write(
        &fixture.home.join(".config/loadout/config.toml"),
        format!("source='{}'\nprofile='team'\n", fixture.source.display()).as_bytes(),
    );
    let sibling = fixture.plan(&mcp_bundle("team"));
    let competing = sibling.clone();
    *fixture.store.on_index_lock.lock().expect("scripted lock") =
        Some(Box::new(move || publish(&competing)));
    let stale = apply_loadout(&stale_removal, Duration::ZERO);
    let error = stale.lifecycle().error().expect("stale provenance");
    assert_eq!(error.code(), ErrorCode::ConcurrentChange);
    assert_eq!(error.message(), "preview Loadout ownership changed");

    let receipt_key = resource_key(&path, "receipt");
    let receipt = fixture.store.read(&receipt_key).expect("sibling receipt");
    assert!(receipt.is_some());
    let payload = fs::read(&path).expect("sibling MCP");
    let sibling_activation = fixture.observe(sibling.location());

    publish(&removal());

    assert_eq!(
        fixture.store.read(&receipt_key).expect("sibling receipt"),
        receipt
    );
    assert_eq!(fs::read(&path).expect("sibling MCP"), payload);
    assert_eq!(fixture.observe(sibling.location()), sibling_activation);
    assert!(
        !inspect_loadout(ID, first.location(), fixture.store.clone())
            .expect("source")
            .pending()
    );
}

#[test]
fn loadout_removal_preserves_pending_runtime_with_a_different_render_digest() {
    let fixture = Fixture::new("activation-pending-runtime-attribution", SLICES);
    let wanted = bundle("wanted", "wanted", None);
    let initial = fixture.plan(&wanted);
    let common = asset(&initial, "common");
    let artifact = initial
        .lifecycle()
        .rendered()
        .artifacts()
        .iter()
        .find(|item| item.destination() == common)
        .expect("common asset")
        .clone();
    let rendered = RenderedBundle::new([artifact], [], []).expect("direct rendering");
    interrupt_source(&initial, "resource-precondition", 0);
    let direct = InstallationTarget::without_context(fixture.store.clone()).expect("direct");
    let result = sync(
        &wanted,
        &rendered,
        &direct,
        Acquisition::Conflict,
        false,
        Duration::ZERO,
    )
    .expect("install direct runtime");
    assert_eq!(result.status(), OperationStatus::Applied);
    let record = recorded_source(&initial);
    let pending = record.index().pending().expect("pending generation");
    let key = installation_key(ID, &direct);
    let bytes = fixture
        .store
        .read(&key)
        .expect("direct index")
        .expect("index bytes");
    let direct_index: Index = decode(&bytes).expect("direct index record");
    let current = direct_index.current().expect("direct generation");
    assert_eq!(
        (current.version(), current.bundle_digest()),
        (pending.version(), pending.bundle_digest())
    );
    assert_ne!(current.render_digest(), pending.render_digest());
    assert!(
        current
            .membership()
            .iter()
            .all(|member| pending.membership().contains(member))
    );
    let receipt_key = resource_key(&common, "receipt");
    let receipt = fixture.store.read(&receipt_key).expect("direct receipt");

    let removal = preview_loadout_removal(ID, initial.location(), fixture.store.clone(), false)
        .expect("source removal");
    publish(&removal);
    let observed = fixture.observe(initial.location());
    assert_eq!(observed.retained_assets(), &[] as &[PathBuf]);
    let token = observed.token().expect("removal token");
    let confirmed =
        apply_loadout_confirmation(&fixture.confirm(initial.location(), token), Duration::ZERO);
    assert_eq!(confirmed.lifecycle().status(), OperationStatus::Applied);
    assert_eq!(
        fs::read(common.join("common.txt")).expect("direct runtime"),
        b"common"
    );
    assert_eq!(
        fixture.store.read(&receipt_key).expect("direct receipt"),
        receipt
    );
    assert!(
        inspect_installation(ID, &direct)
            .expect("direct observation")
            .matches(&wanted, &rendered)
    );
    assert_eq!(
        remove(ID, &direct, false, Duration::ZERO)
            .expect("direct removal")
            .status(),
        OperationStatus::Applied
    );
    assert!(!common.exists());
}

fn dependent_mcp_bundle() -> Bundle {
    let servers = [
        ("dependent", "dependent-server"),
        ("required", "required-server"),
    ]
    .map(|(id, name)| {
        let command =
            Command::new(["fixture"], std::iter::empty::<(&str, &str)>(), None).expect("command");
        Artifact::Mcp(
            McpArtifact::new(id, name, McpTransport::Command(command)).expect("MCP server"),
        )
    });
    Bundle::from_artifacts(
        BundleIdentity::new(ID, "legacy").expect("identity"),
        servers,
        [],
        [Dependency::new("dependent", "required").expect("dependency")],
    )
    .expect("bundle")
}

#[test]
fn legacy_source_removal_cannot_strand_an_unmatched_claim() {
    for runtime in [false, true] {
        let fixture = Fixture::new("activation-preserved-dependent", SLICES);
        let bundle = if runtime {
            bundle("legacy", "legacy", None)
        } else {
            dependent_mcp_bundle()
        };
        let initial = fixture.plan(&bundle);
        let rendered = initial.lifecycle().rendered();
        let direct = InstallationTarget::without_context(fixture.store.clone()).expect("direct");
        let result = sync(
            &bundle,
            rendered,
            &direct,
            Acquisition::Conflict,
            false,
            Duration::ZERO,
        )
        .expect("install direct dependency");
        assert_eq!(result.status(), OperationStatus::Applied);
        let current = initial
            .lifecycle()
            .generation()
            .expect("planned generation");
        let path = if runtime {
            asset(&initial, "common")
        } else {
            fixture.source.join("mcp.toml")
        };
        let (reference, ids) = current
            .membership()
            .iter()
            .find(|(reference, _)| reference.destination() == path)
            .expect("required resource");
        let receipt = crate::resource_plan::stored_receipt(fixture.store.as_ref(), reference)
            .expect("read receipt")
            .expect("receipt");
        let required = receipt
            .claims()
            .iter()
            .filter(|claim| claim.requirements().is_empty())
            .map(|claim| claim.claim_id().to_owned())
            .collect::<Vec<_>>();
        assert_eq!(required.len(), 1);
        assert!(required.iter().all(|id| ids.contains(id)));
        let target = initial.lifecycle().target();
        let legacy = Index::new(
            ID.to_owned(),
            target.context_digest(),
            Some(
                Generation::new(
                    current.version().to_owned(),
                    current.bundle_digest().to_owned(),
                    current.render_digest().to_owned(),
                    vec![(reference.clone(), required)],
                )
                .expect("surviving generation evidence"),
            ),
            None,
            None,
            current
                .membership()
                .iter()
                .map(|(reference, _)| reference.clone())
                .collect(),
            2,
        )
        .expect("legacy index with partial membership");
        assert!(
            fixture
                .store
                .write(&installation_key(ID, target), &encode(&legacy), None)
                .expect("write legacy index")
        );
        let before = store_bytes(fixture.store.as_ref());
        let removal = preview_loadout_removal(ID, initial.location(), fixture.store.clone(), false)
            .expect("source removal");
        let rejected = apply_loadout(&removal, Duration::ZERO);
        assert_eq!(rejected.lifecycle().status(), OperationStatus::Failed);
        let error = rejected
            .lifecycle()
            .error()
            .expect("active dependency conflict");
        assert_eq!(
            (error.code(), error.path(), error.message()),
            (
                ErrorCode::Conflict,
                Some(path.as_path()),
                "cannot retire an asset with an active reference"
            )
        );
        assert_eq!(store_bytes(fixture.store.as_ref()), before);
        assert!(
            inspect_installation(ID, &direct)
                .expect("direct observation")
                .matches(&bundle, rendered)
        );
    }
}

#[test]
fn malformed_owned_source_reports_modified_at_its_destination() {
    let fixture = Fixture::new("activation-modified-source", SLICES);
    let first = fixture.plan(&bundle("A", "A", None));
    publish(&first);
    let token = fixture.observe(first.location()).token.expect("token");
    let path = fixture.source.join("mcp.toml");
    write(&path, b"[not-valid");
    let activation = fixture.observe(first.location());
    let confirmation = fixture.confirm(first.location(), &token);
    assert_eq!(activation.phase(), LoadoutActivationPhase::Pending);
    assert_eq!(activation.error(), confirmation.lifecycle().error());
    assert_eq!(activation.token(), None);
    let error = activation.error().expect("modified error");
    assert_eq!(
        (error.code(), error.message(), error.path()),
        (
            ErrorCode::Modified,
            "Loadout activation requires intact owned content",
            Some(path.as_path())
        )
    );
}

#[test]
fn source_mutations_preserve_retained_mutable_requirements() {
    let fixture = Fixture::new("activation-mutable-requirements", SLICES);
    let revision = Some(DependencyMode::Revision);
    let first = fixture.plan(&bundle("A", "A", Some(("original", revision))));
    publish(&first);
    let source = first
        .lifecycle()
        .rendered()
        .artifacts()
        .iter()
        .find(|artifact| {
            artifact.destination().parent() == Some(fixture.source.join("instructions").as_path())
        })
        .expect("instruction")
        .destination()
        .to_owned();
    let assert_protected = |plan: LoadoutPreview| {
        let diagnostic = plan.diagnostic().expect("mutable dependency diagnostic");
        assert_eq!(
            (diagnostic.code(), diagnostic.path()),
            ("mutable-runtime-dependency", source.as_path())
        );
        let result = apply_loadout(&plan, Duration::ZERO);
        let error = result.lifecycle().error().expect("protected requirement");
        assert_eq!(
            (error.code(), error.message()),
            (ErrorCode::Unsupported, MUTABLE_REQUIREMENT)
        );
        assert_eq!(
            fs::read_to_string(&source).expect("intact settings"),
            "original"
        );
    };
    assert_protected(fixture.plan(&bundle("A", "A", Some(("changed", revision)))));

    let second = fixture.plan(&bundle("B", "B", Some(("original", revision))));
    publish(&second);
    let pending = fixture.observe(first.location());
    assert!(
        pending
            .retained_assets()
            .contains(&asset(&second, "common"))
    );
    for (text, mode) in [
        ("original", None),
        ("changed", revision),
        ("original", Some(DependencyMode::StableReference)),
    ] {
        assert_protected(fixture.plan(&bundle("C", "C", Some((text, mode)))));
        assert_eq!(fixture.observe(first.location()), pending);
    }
}

#[test]
fn an_unheld_runtime_allows_an_unchanged_stable_edge_to_update_its_route() {
    let fixture = Fixture::new("activation-stable-route", SLICES);
    let stable = Some(DependencyMode::StableReference);
    let first = fixture.plan(&bundle("A", "A", Some(("original", stable))));
    publish(&first);
    let second = fixture.plan(&bundle("B", "A", Some(("rerouted", stable))));
    publish(&second);
    assert_eq!(
        fixture.observe(first.location()).retained_assets(),
        [] as [PathBuf; 0],
    );
    publish(&fixture.plan(&bundle("C", "C", Some(("rerouted", stable)))));
    let blocked = fixture.plan(&bundle("D", "C", Some(("changed again", stable))));
    assert_eq!(
        blocked.diagnostic().map(crate::LoadoutDiagnostic::code),
        Some("mutable-runtime-dependency")
    );
}

#[test]
fn cleanup_recovers_a_committed_journal_before_retiring_other_claims() {
    let fixture = Fixture::new("activation-cleanup-crash", SLICES);
    let first = fixture.plan(&bundle("A", "A", None));
    publish(&first);
    let removal = preview_loadout_removal(ID, first.location(), fixture.store.clone(), false)
        .expect("remove");
    publish(&removal);
    let token = fixture
        .observe(first.location())
        .token
        .expect("removal token");
    let prepared = fixture.confirm(first.location(), &token);
    crate::resource_transaction::set_crash(Some("receipt-committed"));
    let crash = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        apply_loadout_confirmation(&prepared, Duration::ZERO)
    }));
    crate::resource_transaction::set_crash(None);
    assert!(crash.is_err());
    let interrupted = fixture.observe(first.location());
    assert_eq!(interrupted.phase(), LoadoutActivationPhase::CleanupPending);
    assert_eq!(
        interrupted.error().map(TargetError::code),
        Some(ErrorCode::RecoveryNeeded)
    );
    assert_eq!(interrupted.token(), None);
    let recovered = recover_loadout(ID, first.location(), fixture.store.clone(), Duration::ZERO)
        .expect("recover");
    assert_eq!(
        recovered.lifecycle().status(),
        OperationStatus::Applied,
        "{recovered:?}"
    );
    let observed = fixture.observe(first.location());
    let common = asset(&first, "common");
    assert_eq!(observed.retained_assets(), std::slice::from_ref(&common));
    assert_eq!(observed.token(), Some(&token));
    assert_eq!(
        fs::read(common.join("common.txt")).expect("remaining asset"),
        b"common"
    );
    let result =
        apply_loadout_confirmation(&fixture.confirm(first.location(), &token), Duration::ZERO);
    assert_eq!(
        result.activation().phase(),
        LoadoutActivationPhase::Confirmed
    );
    assert_eq!(result.activation().token(), Some(&token));
    assert!(!common.exists());
}
