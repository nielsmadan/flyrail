mod activation;
mod manifest;
mod render;
pub(crate) mod state;

use crate::authority::{ClaimSelector, Ownership};
use crate::configuration::{
    InstallationObservation, InstallationResult, InstallationTarget, LifecyclePreview,
};
use crate::content::SelectorPart;
use crate::observations::{ErrorCode, TargetError};
use crate::resource_models::{IndexRecord, Receipt, ResourceKind};
use crate::state::{read_record, resource_key, store_lock};
use crate::validation::validate_identifier;
use crate::{
    Acquisition, Agent, Bundle, HookRuntime, Notice, NoticeKind, OperationStatus, Platform,
    RenderedBundle, StateStore, ValueError,
};
pub(crate) use manifest::ReadPrecondition;
use manifest::{
    Inputs, Manifest, absolute, load, parse_agent, profile_file, source_path, strings, text,
};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

pub(crate) use activation::ActivationPolicy;
pub use activation::{
    LoadoutActivationObservation, LoadoutActivationToken, LoadoutConfirmationPreview,
    LoadoutConfirmationResult, apply_loadout_confirmation, inspect_loadout_activation,
    preview_loadout_confirmation,
};
pub(crate) use state::ScopeIndexes;

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutDiagnostic {
    code: &'static str,
    message: String,
    path: PathBuf,
}

impl LoadoutDiagnostic {
    fn at(code: &'static str, message: impl Into<String>, path: &Path) -> Self {
        Self {
            code,
            message: message.into(),
            path: path.to_owned(),
        }
    }
    fn changed(error: &TargetError, registry: &Path) -> Self {
        Self::at(
            "concurrent-change",
            error.message(),
            error.path().unwrap_or(registry),
        )
    }
    pub const fn code(&self) -> &'static str {
        self.code
    }
    pub fn message(&self) -> &str {
        &self.message
    }
    pub fn path(&self) -> &Path {
        &self.path
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutSource {
    name: String,
    path: PathBuf,
    uses: BTreeSet<String>,
    declared_in: PathBuf,
    overrides: BTreeMap<String, BTreeSet<String>>,
}

impl LoadoutSource {
    pub fn name(&self) -> &str {
        &self.name
    }
    pub fn path(&self) -> &Path {
        &self.path
    }
    pub const fn uses(&self) -> &BTreeSet<String> {
        &self.uses
    }
    pub fn declared_in(&self) -> &Path {
        &self.declared_in
    }
    pub const fn overrides(&self) -> &BTreeMap<String, BTreeSet<String>> {
        &self.overrides
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutHarness {
    agent: Agent,
    slices: BTreeSet<String>,
}

impl LoadoutHarness {
    pub const fn agent(&self) -> Agent {
        self.agent
    }
    pub const fn slices(&self) -> &BTreeSet<String> {
        &self.slices
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutSelector {
    agent: Agent,
    category: &'static str,
    manifest: PathBuf,
    key: Vec<String>,
    entries: Vec<String>,
    swaps: BTreeMap<String, String>,
    array: bool,
    destinations: usize,
    all_profiles: bool,
}

impl LoadoutSelector {
    pub const fn agent(&self) -> Agent {
        self.agent
    }
    pub const fn category(&self) -> &'static str {
        self.category
    }
    pub fn manifest(&self) -> &Path {
        &self.manifest
    }
    pub fn key(&self) -> &[String] {
        &self.key
    }
    pub fn entries(&self) -> &[String] {
        &self.entries
    }
    pub const fn substitutions(&self) -> &BTreeMap<String, String> {
        &self.swaps
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutLocation {
    root: PathBuf,
    profile: String,
    source_name: String,
    source_path: PathBuf,
}

impl LoadoutLocation {
    pub fn new(
        root: PathBuf,
        profile: String,
        source_name: String,
        source_path: PathBuf,
    ) -> Result<Self, ValueError> {
        absolute(&root)?;
        absolute(&source_path)?;
        profile_file(&root, &profile).map_err(|issue| ValueError::new(issue.message))?;
        if source_name.is_empty() || source_name.contains(['/', '\\', '\0']) {
            return Err(ValueError::new("Select one Loadout source name"));
        }
        Ok(Self {
            root,
            profile,
            source_name,
            source_path,
        })
    }
    pub fn root(&self) -> &Path {
        &self.root
    }
    pub fn profile(&self) -> &str {
        &self.profile
    }
    pub fn source_name(&self) -> &str {
        &self.source_name
    }
    pub fn source_path(&self) -> &Path {
        &self.source_path
    }
    pub fn installation(
        &self,
        store: Arc<dyn StateStore>,
    ) -> Result<InstallationTarget, ValueError> {
        InstallationTarget::new(
            store,
            [
                ("destination".into(), "loadout".into()),
                ("root".into(), self.root.display().to_string()),
                ("profile".into(), self.profile.clone()),
                ("source-name".into(), self.source_name.clone()),
                ("source-path".into(), self.source_path.display().to_string()),
            ],
            [],
        )
    }
}

#[derive(Debug)]
pub struct LoadoutSetup {
    registry: PathBuf,
    home: PathBuf,
    root: PathBuf,
    profile: String,
    manifest: Manifest,
    conditions: Vec<ReadPrecondition>,
}

impl LoadoutSetup {
    pub fn registry(&self) -> &Path {
        &self.registry
    }
    pub fn root(&self) -> &Path {
        &self.root
    }
    pub fn profile(&self) -> &str {
        &self.profile
    }
    pub fn profile_chain(&self) -> &[PathBuf] {
        &self.manifest.chain
    }
    pub fn sources(&self) -> &[LoadoutSource] {
        &self.manifest.sources
    }
    pub fn harnesses(&self) -> &[LoadoutHarness] {
        &self.manifest.harnesses
    }
    pub fn selectors(&self) -> &[LoadoutSelector] {
        &self.manifest.selectors
    }

    pub fn eligible_sources(&self, bundle: &Bundle, harnesses: &[Agent]) -> Vec<&LoadoutSource> {
        if harnesses.is_empty() || !render::hooks_supported(bundle, harnesses) {
            return Vec::new();
        }
        let required = render::required_slices(bundle, harnesses);
        if required.iter().any(|(agent, category)| {
            !harnesses.contains(agent)
                || self
                    .manifest
                    .custom_routes
                    .contains(&(*agent, (*category).to_owned()))
                || !self
                    .harnesses()
                    .iter()
                    .any(|harness| harness.agent == *agent && harness.slices.contains(*category))
        }) {
            return Vec::new();
        }
        self.sources()
            .iter()
            .filter(|source| required.iter().all(|(_, name)| source.uses.contains(*name)))
            .collect()
    }

    pub fn select(
        &self,
        name: &str,
        agents: &[Agent],
        accept_shared_scope: bool,
    ) -> Result<LoadoutDestination<'_>, ValueError> {
        let source = self
            .sources()
            .iter()
            .find(|source| source.name == name)
            .ok_or_else(|| {
                ValueError::new(format!(
                    "Select a declared Loadout source, found no source {name:?}"
                ))
            })?;
        let mut selected = agents.to_vec();
        selected.sort_by_key(|agent| agent.as_str());
        selected.dedup();
        if selected.is_empty() || selected.len() != agents.len() {
            return Err(ValueError::new(
                "Select one or more distinct Loadout harnesses",
            ));
        }
        Ok(LoadoutDestination {
            setup: self,
            source,
            agents: selected,
            accept_shared_scope,
        })
    }
}

#[derive(Debug)]
pub enum LoadoutDiscovery {
    Absent {
        registry: PathBuf,
    },
    Available(Box<LoadoutSetup>),
    Invalid {
        registry: PathBuf,
        diagnostic: LoadoutDiagnostic,
    },
}

#[derive(Debug)]
pub struct LoadoutDestination<'a> {
    setup: &'a LoadoutSetup,
    source: &'a LoadoutSource,
    agents: Vec<Agent>,
    accept_shared_scope: bool,
}

impl LoadoutDestination<'_> {
    pub fn location(&self) -> LoadoutLocation {
        LoadoutLocation {
            root: self.setup.root.clone(),
            profile: self.setup.profile.clone(),
            source_name: self.source.name.clone(),
            source_path: self.source.path.clone(),
        }
    }
    pub const fn source(&self) -> &LoadoutSource {
        self.source
    }
    pub fn harnesses(&self) -> &[Agent] {
        &self.agents
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutImpact {
    category: &'static str,
    path: PathBuf,
    harnesses: Vec<Agent>,
    shared: bool,
}

impl LoadoutImpact {
    pub const fn category(&self) -> &'static str {
        self.category
    }
    pub fn path(&self) -> &Path {
        &self.path
    }
    pub fn harnesses(&self) -> &[Agent] {
        &self.harnesses
    }
    pub const fn shared(&self) -> bool {
        self.shared
    }
}

#[derive(Clone, Copy, Debug)]
pub struct LoadoutOptions<'a> {
    pub platform: Platform,
    pub hook_runtime: Option<&'a HookRuntime>,
    pub execution_root: Option<&'a Path>,
    pub replace_modified: bool,
}

impl LoadoutOptions<'_> {
    pub const fn new(platform: Platform) -> Self {
        Self {
            platform,
            hook_runtime: None,
            execution_root: None,
            replace_modified: false,
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutPreview {
    location: LoadoutLocation,
    lifecycle: LifecyclePreview,
    impact: Vec<LoadoutImpact>,
    diagnostic: Option<LoadoutDiagnostic>,
}

impl LoadoutPreview {
    pub const fn location(&self) -> &LoadoutLocation {
        &self.location
    }
    pub const fn lifecycle(&self) -> &LifecyclePreview {
        &self.lifecycle
    }
    pub fn impact(&self) -> &[LoadoutImpact] {
        &self.impact
    }
    pub const fn diagnostic(&self) -> Option<&LoadoutDiagnostic> {
        self.diagnostic.as_ref()
    }
    pub fn applicable(&self) -> bool {
        self.lifecycle.applicable()
    }
    pub const fn scope_notice(&self) -> &'static str {
        "Other profiles and projects using this source may also receive its content."
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutResult {
    location: LoadoutLocation,
    lifecycle: InstallationResult,
}

impl LoadoutResult {
    pub const fn location(&self) -> &LoadoutLocation {
        &self.location
    }
    pub const fn lifecycle(&self) -> &InstallationResult {
        &self.lifecycle
    }
    pub const fn sync_required(&self) -> bool {
        !matches!(self.lifecycle.status(), OperationStatus::Failed)
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutRetainedSkillPolicy {
    manifest: PathBuf,
    skill: String,
    profile: String,
    profile_manifest: PathBuf,
    source_name: String,
    skill_path: PathBuf,
}

type PolicySortKey<'a> = (&'a [u8], &'a [u8], &'a [u8], &'a [u8], &'a [u8], &'a [u8]);

impl LoadoutRetainedSkillPolicy {
    fn sort_key(&self) -> PolicySortKey<'_> {
        (
            self.manifest.as_os_str().as_encoded_bytes(),
            self.skill.as_bytes(),
            self.profile.as_bytes(),
            self.profile_manifest.as_os_str().as_encoded_bytes(),
            self.source_name.as_bytes(),
            self.skill_path.as_os_str().as_encoded_bytes(),
        )
    }
    pub fn skill(&self) -> &str {
        &self.skill
    }
    pub fn manifest(&self) -> &Path {
        &self.manifest
    }
    pub fn profile(&self) -> &str {
        &self.profile
    }
    pub fn profile_manifest(&self) -> &Path {
        &self.profile_manifest
    }
    pub fn source_name(&self) -> &str {
        &self.source_name
    }
    pub fn skill_path(&self) -> &Path {
        &self.skill_path
    }
}

impl Ord for LoadoutRetainedSkillPolicy {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        self.sort_key().cmp(&other.sort_key())
    }
}

impl PartialOrd for LoadoutRetainedSkillPolicy {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutRemovalInspection {
    location: LoadoutLocation,
    retained_policies: Vec<LoadoutRetainedSkillPolicy>,
    diagnostic: Option<LoadoutDiagnostic>,
}

impl LoadoutRemovalInspection {
    pub const fn location(&self) -> &LoadoutLocation {
        &self.location
    }
    pub fn retained_policies(&self) -> &[LoadoutRetainedSkillPolicy] {
        &self.retained_policies
    }
    pub const fn diagnostic(&self) -> Option<&LoadoutDiagnostic> {
        self.diagnostic.as_ref()
    }
}

pub fn discover_loadout(
    home: &Path,
    config_home: Option<&Path>,
    env: &BTreeMap<String, String>,
) -> Result<LoadoutDiscovery, ValueError> {
    absolute(home)?;
    let config = config_home
        .map(Path::to_owned)
        .or_else(|| {
            env.get("XDG_CONFIG_HOME")
                .filter(|item| !item.is_empty())
                .map(PathBuf::from)
        })
        .unwrap_or_else(|| home.join(".config"));
    absolute(&config)?;
    let registry = config.join("loadout/config.toml");
    Ok(match read_setup(home, &registry) {
        Ok(None) => LoadoutDiscovery::Absent { registry },
        Ok(Some(setup)) => LoadoutDiscovery::Available(Box::new(setup)),
        Err(diagnostic) => LoadoutDiscovery::Invalid {
            registry,
            diagnostic,
        },
    })
}

fn read_setup(home: &Path, registry: &Path) -> Result<Option<LoadoutSetup>, LoadoutDiagnostic> {
    let mut inputs = Inputs::default();
    let Some(data) = inputs.table(registry, "invalid-registry", None)? else {
        return Ok(None);
    };
    let invalid = |message| LoadoutDiagnostic::at("invalid-registry", message, registry);
    if data
        .keys()
        .any(|name| !["source", "profile", "harnesses"].contains(&name.as_str()))
    {
        return Err(invalid("Loadout registration has unknown keys"));
    }
    let path = text(data.get("source"))
        .filter(|item| !item.is_empty())
        .ok_or_else(|| invalid("Registration requires source"))?;
    let profile = if let Some(value) = data.get("profile") {
        text(Some(value))
            .filter(|item| !item.is_empty())
            .ok_or_else(|| invalid("Profile must be a nonempty string"))?
    } else {
        "default"
    };
    if data.contains_key("harnesses") {
        let names = strings(
            data.get("harnesses"),
            registry,
            "harnesses",
            "invalid-registry",
        )?;
        if names.is_empty()
            || names.iter().collect::<BTreeSet<_>>().len() != names.len()
            || names.iter().any(|name| parse_agent(name).is_none())
        {
            return Err(invalid(
                "Registration harnesses must be unique known harness names",
            ));
        }
    }
    let logical = source_path(path, home, None)
        .map_err(|error| LoadoutDiagnostic::at("invalid-registry", error.message(), registry))?;
    let root = inputs.directory(&logical)?;
    let manifest = load(&root, profile, home, &mut inputs)?;
    let conditions = inputs.conditions();
    for condition in &conditions {
        condition
            .require()
            .map_err(|error| LoadoutDiagnostic::changed(&error, registry))?;
    }
    Ok(Some(LoadoutSetup {
        registry: registry.to_owned(),
        home: home.to_owned(),
        root,
        profile: profile.to_owned(),
        manifest,
        conditions,
    }))
}

fn sync_notice(bundle_id: &str) -> Result<Notice, ValueError> {
    Notice::with_code(
        bundle_id,
        NoticeKind::Activation,
        "Run Loadout sync to reflect these source changes. Confirm activation once all \
         affected consumers have stopped using superseded runtime assets.",
        "loadout-sync-required",
    )
}

pub fn preview_loadout(
    bundle: &Bundle,
    destination: &LoadoutDestination<'_>,
    store: Arc<dyn StateStore>,
    options: LoadoutOptions<'_>,
) -> Result<LoadoutPreview, ValueError> {
    let location = destination.location();
    let target = location.installation(store)?;
    let prefix = scope_prefix(&target);
    let mut impact = Vec::new();
    let mut conditions = destination.setup.conditions.clone();
    let mut observed = Inputs::default();
    let require = |condition: &ReadPrecondition| {
        condition
            .require()
            .map_err(|error| LoadoutDiagnostic::changed(&error, &destination.setup.registry))
    };
    let output = conditions.iter().try_for_each(require).and_then(|()| {
        render::render(
            bundle,
            destination,
            options,
            &mut observed,
            &mut impact,
            &prefix,
        )
    });
    conditions.extend(observed.conditions());
    let output = output.and_then(|rendered| {
        conditions.iter().try_for_each(require)?;
        Ok(rendered)
    });
    let (lifecycle, diagnostic) = match output {
        Ok(rendered) => {
            let lifecycle = crate::lifecycle_impl::preview_loadout_source(
                bundle.id(),
                Some(bundle),
                &rendered,
                &target,
                options.replace_modified,
            )?
            .with_read_preconditions(conditions);
            let diagnostic = source_diagnostic(&lifecycle);
            (lifecycle, diagnostic)
        }
        Err(issue) => {
            let code = if issue.code == "concurrent-change" {
                ErrorCode::ConcurrentChange
            } else {
                ErrorCode::Unsupported
            };
            let error = TargetError::new(code, &issue.message, Some(issue.path.clone()), None);
            let mut lifecycle = LifecyclePreview::new(
                bundle.id().to_owned(),
                Some(bundle.clone()),
                RenderedBundle::empty(),
                target,
                Acquisition::Conflict,
                options.replace_modified,
                None,
                None,
                Vec::new(),
                Some(error),
            );
            lifecycle.loadout_policy = Some(ActivationPolicy::Source(Vec::new()));
            (lifecycle, Some(issue))
        }
    };
    Ok(LoadoutPreview {
        location,
        lifecycle,
        impact,
        diagnostic,
    })
}

fn scope_prefix(target: &InstallationTarget) -> String {
    state::scope_prefix(&target.context_digest())
}

fn source_diagnostic(lifecycle: &LifecyclePreview) -> Option<LoadoutDiagnostic> {
    let error = lifecycle.error()?;
    let code = match error.message() {
        state::SCOPE_OWNERSHIP => "source-ownership",
        state::MUTABLE_REQUIREMENT => "mutable-runtime-dependency",
        _ => return None,
    };
    error
        .path()
        .map(|path| LoadoutDiagnostic::at(code, error.message(), path))
}

pub fn preview_loadout_removal(
    bundle_id: &str,
    location: &LoadoutLocation,
    store: Arc<dyn StateStore>,
    replace_modified: bool,
) -> Result<LoadoutPreview, ValueError> {
    let target = location.installation(store)?;
    let rendered = RenderedBundle::with_notices([], [], [sync_notice(bundle_id)?], [])?;
    let lifecycle = crate::lifecycle_impl::preview_loadout_source(
        bundle_id,
        None,
        &rendered,
        &target,
        replace_modified,
    )?;
    let diagnostic = source_diagnostic(&lifecycle);
    Ok(LoadoutPreview {
        location: location.clone(),
        lifecycle,
        impact: Vec::new(),
        diagnostic,
    })
}

const NON_PROFILE_TOML: &[&str] = &["mcp.toml", "permissions.toml", "mcp-permissions.toml"];

const fn is_blocking_code(code: ErrorCode) -> bool {
    matches!(
        code,
        ErrorCode::RecoveryNeeded | ErrorCode::InvalidState | ErrorCode::IoError | ErrorCode::Busy
    )
}

fn has_lifecycle_block(lifecycle: &LifecyclePreview) -> bool {
    lifecycle
        .error()
        .is_some_and(|error| is_blocking_code(error.code()))
        || lifecycle.resources().iter().any(|item| {
            !item.recovery_paths().is_empty()
                || item
                    .error()
                    .is_some_and(|error| is_blocking_code(error.code()))
        })
}

fn canonical_safe(path: &Path) -> PathBuf {
    manifest::resolved(path).unwrap_or_else(|_| path.to_owned())
}

enum PolicyCollectionError {
    Diagnostic(LoadoutDiagnostic),
    Store(TargetError),
}

type RetiringPolicies = (BTreeSet<(PathBuf, String)>, BTreeSet<PathBuf>);

#[allow(clippy::too_many_lines)]
fn collect_retiring_policies(
    bundle_id: &str,
    location: &LoadoutLocation,
    target: &InstallationTarget,
) -> Result<RetiringPolicies, PolicyCollectionError> {
    let store = target.store().as_ref();
    let canonical_root = canonical_safe(&location.root);
    let _index_guard = store_lock(
        store,
        &crate::lifecycle_impl::installation_key(bundle_id, target),
        Duration::ZERO,
    )
    .map_err(PolicyCollectionError::Store)?;
    let Some(record) = crate::lifecycle_impl::installation_index(bundle_id, target)
        .map_err(PolicyCollectionError::Store)?
    else {
        return Ok((BTreeSet::new(), BTreeSet::new()));
    };
    let refs = crate::lifecycle_impl::recorded_references(Some(&record), target)
        .map_err(PolicyCollectionError::Store)?;
    let _resource_guards =
        crate::resource_transaction::lock_resources(store, &refs, Duration::ZERO)
            .map_err(PolicyCollectionError::Store)?;
    let (index, retained): (
        &crate::resource_models::Index,
        &[(crate::resource_models::ResourceRef, Vec<String>)],
    ) = match &record {
        IndexRecord::Source(index) => (index, &[]),
        IndexRecord::Loadout(envelope) => (envelope.index(), envelope.retained()),
    };
    let mut retiring = BTreeSet::new();
    let mut owned_dirs = BTreeSet::new();
    for reference in &refs {
        let Some(receipt): Option<Receipt> = read_record(
            store,
            &resource_key(reference.destination(), "receipt"),
            "Receipt",
        )
        .map_err(PolicyCollectionError::Store)?
        else {
            continue;
        };
        if receipt.resource() != reference {
            return Err(PolicyCollectionError::Store(TargetError::new(
                ErrorCode::InvalidState,
                "Receipt does not match recorded resource authority",
                Some(reference.destination().to_path_buf()),
                None,
            )));
        }
        let owned: Vec<_> = state::recorded_claims(index, &receipt, retained).collect();
        if owned.is_empty() {
            continue;
        }
        match reference.kind() {
            ResourceKind::Document => {
                let is_root_toml = reference
                    .destination()
                    .parent()
                    .is_some_and(|parent| canonical_safe(parent) == canonical_root)
                    && reference
                        .destination()
                        .extension()
                        .is_some_and(|ext| ext.eq_ignore_ascii_case("toml"));
                if !is_root_toml {
                    continue;
                }
                let canonical_dest = canonical_safe(reference.destination());
                if canonical_dest.parent() != Some(canonical_root.as_path()) {
                    return Err(PolicyCollectionError::Diagnostic(LoadoutDiagnostic::at(
                        "escaped-path",
                        "Policy manifest escapes global Loadout root",
                        reference.destination(),
                    )));
                }
                for item in owned {
                    if item.claim().kind() == Ownership::Structured
                        && let ClaimSelector::Structured(selector) = item.claim().selector()
                        && let [SelectorPart::Key(first), SelectorPart::Key(second)] =
                            selector.parts()
                        && first.name() == "skills"
                    {
                        retiring.insert((canonical_dest.clone(), second.name().to_owned()));
                    }
                }
            }
            ResourceKind::SkillContainer => {
                for item in owned {
                    if item.claim().kind() == Ownership::Subtree
                        && let ClaimSelector::Subtree(name) = item.claim().selector()
                    {
                        owned_dirs.insert(canonical_safe(&reference.destination().join(name)));
                    }
                }
            }
            ResourceKind::Tree => {
                owned_dirs.insert(canonical_safe(reference.destination()));
            }
        }
    }
    Ok((retiring, owned_dirs))
}

#[allow(clippy::too_many_lines)]
fn scan_retained_policies(
    location: &LoadoutLocation,
    home: &Path,
    retiring: &BTreeSet<(PathBuf, String)>,
    owned_dirs: &BTreeSet<PathBuf>,
) -> Result<(Vec<LoadoutRetainedSkillPolicy>, Vec<ReadPrecondition>), LoadoutDiagnostic> {
    let mut inputs = Inputs::default();
    let root = inputs.directory(&location.root)?;
    let policy_manifests: BTreeSet<&Path> =
        retiring.iter().map(|(path, _)| path.as_path()).collect();
    let policy_names: BTreeSet<&str> = policy_manifests
        .iter()
        .filter_map(|path| path.file_name().and_then(|name| name.to_str()))
        .collect();
    let ignore: BTreeSet<String> = NON_PROFILE_TOML
        .iter()
        .copied()
        .filter(|name| !policy_names.contains(name))
        .map(str::to_owned)
        .collect();
    let names = inputs.listing(&root, &ignore)?;
    for manifest_path in &policy_manifests {
        let missing = manifest_path
            .file_name()
            .and_then(|name| name.to_str())
            .is_none_or(|name| !names.iter().any(|entry| entry == name));
        if missing {
            return Err(LoadoutDiagnostic::at(
                "invalid-manifest",
                format!("Missing policy manifest {}", manifest_path.display()),
                manifest_path,
            ));
        }
    }
    let default_file = canonical_safe(&root.join("loadout.toml"));
    let non_profile_files: BTreeSet<PathBuf> = ignore
        .iter()
        .map(|name| canonical_safe(&root.join(name)))
        .collect();
    if let Ok(entries) = std::fs::read_dir(&root) {
        let mut dir_children = Vec::new();
        for entry in entries.flatten() {
            let path = entry.path();
            let raw_name = entry.file_name();
            let Some(name) = raw_name.to_str() else {
                continue;
            };
            if !name.starts_with('.')
                && Path::new(name)
                    .extension()
                    .is_some_and(|ext| ext.eq_ignore_ascii_case("toml"))
                && entry.file_type().is_ok_and(|kind| kind.is_dir())
            {
                dir_children.push(path);
            }
        }
        dir_children.sort();
        for child in dir_children {
            let _ = inputs.read(&child, "invalid-profile", Some(&root))?;
        }
    }
    let mut found = BTreeSet::new();
    for name in &names {
        let entry = root.join(name);
        let code = if name == "loadout.toml" {
            "invalid-manifest"
        } else {
            "invalid-profile"
        };
        let table = inputs.table(&entry, code, Some(&root))?.ok_or_else(|| {
            LoadoutDiagnostic::at(
                "concurrent-change",
                "Profile disappeared during scan",
                &entry,
            )
        })?;
        let physical_entry = inputs.physical(&entry).ok_or_else(|| {
            LoadoutDiagnostic::at(code, "Profile provenance was not captured", &entry)
        })?;
        if physical_entry.parent() != Some(root.as_path()) {
            return Err(LoadoutDiagnostic::at(
                "escaped-path",
                "Profile manifest must be a sibling of loadout.toml",
                &entry,
            ));
        }
        let is_default = physical_entry == default_file.as_path();
        if non_profile_files.contains(physical_entry) && !policy_manifests.contains(physical_entry)
        {
            continue;
        }
        if !is_default
            && !table.contains_key("extends")
            && !policy_manifests.contains(physical_entry)
        {
            continue;
        }
        let profile_name = if is_default {
            "default"
        } else {
            Path::new(name)
                .file_stem()
                .and_then(|stem| stem.to_str())
                .unwrap_or(name)
        };
        if !is_default
            && profile_file(&root, profile_name)
                .is_ok_and(|expected| canonical_safe(&expected) != physical_entry)
        {
            continue;
        }
        let manifest = manifest::load(&root, profile_name, home, &mut inputs)?;
        let active_skills = manifest
            .harnesses
            .iter()
            .any(|harness| harness.slices.contains("skills"));
        if !active_skills {
            continue;
        }
        let participating: Vec<_> = manifest
            .sources
            .iter()
            .filter(|source| source.uses.contains("skills"))
            .collect();
        let Some(profile_manifest) = manifest.chain.first() else {
            continue;
        };
        for (policy_manifest, skill) in retiring {
            if !manifest.chain.contains(policy_manifest) {
                continue;
            }
            let Some(declarations) = manifest.skill_policies.get(skill) else {
                continue;
            };
            if !declarations.contains(policy_manifest) {
                continue;
            }
            for source in &participating {
                for relative in [
                    format!("skills/{skill}/SKILL.md"),
                    format!("skills/{skill}.local/SKILL.md"),
                ] {
                    let candidate = source.path.join(&relative);
                    let physical_candidate = manifest::resolved(&candidate).map_err(|error| {
                        LoadoutDiagnostic::at("invalid-source", error.to_string(), &candidate)
                    })?;
                    if owned_dirs
                        .iter()
                        .any(|owned| physical_candidate.starts_with(owned))
                    {
                        continue;
                    }
                    let (seen, data) = inputs.read(&candidate, "invalid-source", None)?;
                    if data.is_none() {
                        if seen.exists() {
                            return Err(LoadoutDiagnostic::at(
                                "invalid-source",
                                format!("Expected a source file at {}", candidate.display()),
                                &candidate,
                            ));
                        }
                        continue;
                    }
                    found.insert(LoadoutRetainedSkillPolicy {
                        manifest: policy_manifest.clone(),
                        skill: skill.clone(),
                        profile: profile_name.to_owned(),
                        profile_manifest: profile_manifest.clone(),
                        source_name: source.name.clone(),
                        skill_path: seen.physical().to_owned(),
                    });
                }
            }
        }
    }
    let conditions = inputs.conditions();
    for condition in &conditions {
        condition
            .require()
            .map_err(|error| LoadoutDiagnostic::changed(&error, &location.root))?;
    }
    let preconditions = conditions
        .into_iter()
        .filter(|condition| {
            !owned_dirs
                .iter()
                .any(|owned| condition.physical().starts_with(owned))
        })
        .collect();
    Ok((found.into_iter().collect(), preconditions))
}

fn removal_guard_state(
    bundle_id: &str,
    location: &LoadoutLocation,
    store: Arc<dyn StateStore>,
    home: &Path,
) -> Result<
    (
        LoadoutRemovalInspection,
        Vec<ReadPrecondition>,
        Option<TargetError>,
    ),
    ValueError,
> {
    validate_identifier(bundle_id, "bundle id")?;
    absolute(home)?;
    let target = location.installation(store)?;
    let (retiring, owned_dirs) = match collect_retiring_policies(bundle_id, location, &target) {
        Ok(result) => result,
        Err(PolicyCollectionError::Diagnostic(diagnostic)) => {
            return Ok((
                LoadoutRemovalInspection {
                    location: location.clone(),
                    retained_policies: Vec::new(),
                    diagnostic: Some(diagnostic),
                },
                Vec::new(),
                None,
            ));
        }
        Err(PolicyCollectionError::Store(error)) => {
            let path = error.path().unwrap_or(&location.root).to_owned();
            let diagnostic = LoadoutDiagnostic::at("invalid-state", error.message(), &path);
            return Ok((
                LoadoutRemovalInspection {
                    location: location.clone(),
                    retained_policies: Vec::new(),
                    diagnostic: Some(diagnostic),
                },
                Vec::new(),
                Some(error),
            ));
        }
    };
    if retiring.is_empty() {
        return Ok((
            LoadoutRemovalInspection {
                location: location.clone(),
                retained_policies: Vec::new(),
                diagnostic: None,
            },
            Vec::new(),
            None,
        ));
    }
    match scan_retained_policies(location, home, &retiring, &owned_dirs) {
        Ok((retained_policies, preconditions)) => Ok((
            LoadoutRemovalInspection {
                location: location.clone(),
                retained_policies,
                diagnostic: None,
            },
            preconditions,
            None,
        )),
        Err(diagnostic) => Ok((
            LoadoutRemovalInspection {
                location: location.clone(),
                retained_policies: Vec::new(),
                diagnostic: Some(diagnostic),
            },
            Vec::new(),
            None,
        )),
    }
}

pub fn inspect_loadout_removal(
    bundle_id: &str,
    location: &LoadoutLocation,
    store: Arc<dyn StateStore>,
    home: &Path,
) -> Result<LoadoutRemovalInspection, ValueError> {
    let (inspection, _, _) = removal_guard_state(bundle_id, location, store, home)?;
    Ok(inspection)
}

fn blocked_removal_preview(
    bundle_id: &str,
    location: &LoadoutLocation,
    target: InstallationTarget,
    replace_modified: bool,
    error: TargetError,
    diagnostic: LoadoutDiagnostic,
) -> LoadoutPreview {
    let mut lifecycle = LifecyclePreview::new(
        bundle_id.to_owned(),
        None,
        RenderedBundle::empty(),
        target,
        Acquisition::Conflict,
        replace_modified,
        None,
        None,
        Vec::new(),
        Some(error),
    );
    lifecycle.loadout_policy = Some(ActivationPolicy::Source(Vec::new()));
    LoadoutPreview {
        location: location.clone(),
        lifecycle,
        impact: Vec::new(),
        diagnostic: Some(diagnostic),
    }
}

pub fn preview_loadout_guarded_removal(
    bundle_id: &str,
    location: &LoadoutLocation,
    store: Arc<dyn StateStore>,
    home: &Path,
    replace_modified: bool,
) -> Result<LoadoutPreview, ValueError> {
    validate_identifier(bundle_id, "bundle id")?;
    absolute(home)?;
    let target = location.installation(store.clone())?;
    let rendered = RenderedBundle::with_notices([], [], [sync_notice(bundle_id)?], [])?;
    let lifecycle = crate::lifecycle_impl::preview_loadout_source(
        bundle_id,
        None,
        &rendered,
        &target,
        replace_modified,
    )?;
    if has_lifecycle_block(&lifecycle) {
        let diagnostic = source_diagnostic(&lifecycle);
        return Ok(LoadoutPreview {
            location: location.clone(),
            lifecycle,
            impact: Vec::new(),
            diagnostic,
        });
    }
    let (inspection, preconditions, store_err) =
        removal_guard_state(bundle_id, location, store, home)?;
    if let Some(error) = store_err {
        let path = error.path().unwrap_or(&location.root).to_owned();
        let diagnostic = LoadoutDiagnostic::at("invalid-state", error.message(), &path);
        return Ok(blocked_removal_preview(
            bundle_id,
            location,
            target,
            replace_modified,
            error,
            diagnostic,
        ));
    }
    if let Some(first) = inspection.retained_policies.first() {
        let message = format!(
            "Skill policy for '{}' is still used by source '{}' in profile '{}'",
            first.skill, first.source_name, first.profile
        );
        let diagnostic =
            LoadoutDiagnostic::at("skill-policy-retained", &message, &first.skill_path);
        let error = TargetError::new(
            ErrorCode::Conflict,
            &message,
            Some(first.skill_path.clone()),
            None,
        );
        return Ok(blocked_removal_preview(
            bundle_id,
            location,
            target,
            replace_modified,
            error,
            diagnostic,
        ));
    }
    if let Some(diagnostic) = inspection.diagnostic {
        let code = if diagnostic.code == "concurrent-change" {
            ErrorCode::ConcurrentChange
        } else {
            ErrorCode::Unsupported
        };
        let error = TargetError::new(
            code,
            &diagnostic.message,
            Some(diagnostic.path.clone()),
            None,
        );
        return Ok(blocked_removal_preview(
            bundle_id,
            location,
            target,
            replace_modified,
            error,
            diagnostic,
        ));
    }
    let lifecycle = lifecycle.with_read_preconditions(preconditions);
    let diagnostic = source_diagnostic(&lifecycle);
    Ok(LoadoutPreview {
        location: location.clone(),
        lifecycle,
        impact: Vec::new(),
        diagnostic,
    })
}

pub fn apply_loadout(plan: &LoadoutPreview, lock_timeout: Duration) -> LoadoutResult {
    let lifecycle = if plan.applicable() {
        crate::lifecycle_impl::apply_loadout_source(&plan.lifecycle, lock_timeout)
    } else {
        InstallationResult::new(
            OperationStatus::Failed,
            crate::lifecycle_impl::inspect(plan.lifecycle.bundle_id(), plan.lifecycle.target()),
            Vec::new(),
            plan.lifecycle
                .error()
                .cloned()
                .or_else(|| {
                    plan.lifecycle
                        .resources()
                        .iter()
                        .find_map(|item| item.error().cloned())
                })
                .or_else(|| {
                    Some(TargetError::new(
                        ErrorCode::RecoveryNeeded,
                        "Recover the Loadout source installation and preview again",
                        None,
                        None,
                    ))
                }),
            Vec::new(),
        )
    };
    LoadoutResult {
        location: plan.location.clone(),
        lifecycle,
    }
}

pub fn inspect_loadout(
    bundle_id: &str,
    location: &LoadoutLocation,
    store: Arc<dyn StateStore>,
) -> Result<InstallationObservation, ValueError> {
    crate::inspect_installation(bundle_id, &location.installation(store)?)
}

pub fn recover_loadout(
    bundle_id: &str,
    location: &LoadoutLocation,
    store: Arc<dyn StateStore>,
    lock_timeout: Duration,
) -> Result<LoadoutResult, ValueError> {
    Ok(LoadoutResult {
        location: location.clone(),
        lifecycle: crate::recover_installation(
            bundle_id,
            &location.installation(store)?,
            lock_timeout,
        )?,
    })
}
