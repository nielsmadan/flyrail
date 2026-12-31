#![allow(clippy::redundant_pub_crate)]

use crate::authority::{management_name, physical_location};
use crate::bundle::Bundle;
use crate::codec::encode;
use crate::configuration::{
    ClaimObservation, InstallationObservation, InstallationResult, InstallationTarget,
    LifecyclePreview, ResourceObservation, ResourcePlan, ResourceResult,
};
use crate::editors::{Acquisition, EditStatus};
use crate::loadout::ActivationPolicy;
use crate::loadout::state::{
    self as activation, DIRECT_MUTATION, RECOVER_ACTIVATION, generation_members,
    has_resource_recovery, protect_scopes, require_authority, scope_indexes,
};
use crate::models::OperationStatus;
use crate::observation::failure;
use crate::observations::{ErrorCode, TargetError};
use crate::rendered::{DependencyMode, RenderedArtifact, RenderedBundle};
use crate::resource_io::{error_detail, require_resource};
use crate::resource_models::{
    Ancestor, Generation, Index, IndexRecord, LoadoutActivationPhase, LoadoutIndex, Preparation,
    Receipt, ResourceRef,
};
use crate::resource_plan::{
    ClaimChanges, Selectors, artifact_claim, expects_receipt, missing_receipt, pending_index,
    plan_resource, resource, stored_receipt, summary, transaction_id,
};
use crate::resource_transaction::{
    Admission, SubtreeSelection, TransactionLocks, execute_transaction, index_completion,
    pending_recovery, plan_ancestors, recover,
};
use crate::state::{
    index_key, read_index, read_record, require_index, resource_key, store_failure, write_record,
};
use crate::stores::StateStore;
use crate::validation::portable_path_key;
use crate::values::ValueError;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::Duration;

enum BuildError {
    Invalid(ValueError),
    StoreOverlap(ValueError),
    Target(TargetError),
}

impl BuildError {
    fn into_value_error(self) -> Result<ValueError, TargetError> {
        match self {
            Self::Invalid(error) | Self::StoreOverlap(error) => Ok(error),
            Self::Target(error) => Err(error),
        }
    }
}

impl From<ValueError> for BuildError {
    fn from(error: ValueError) -> Self {
        Self::Invalid(error)
    }
}

impl From<TargetError> for BuildError {
    fn from(error: TargetError) -> Self {
        Self::Target(error)
    }
}

fn index_failure(target: &InstallationTarget, code: ErrorCode, message: &str) -> TargetError {
    TargetError::new(
        code,
        message,
        target.store().location().map(Path::to_path_buf),
        None,
    )
}

fn invalid_state(error: &ValueError) -> TargetError {
    TargetError::new(ErrorCode::InvalidState, error.message(), None, None)
}

pub(crate) fn installation_key(identifier: &str, target: &InstallationTarget) -> String {
    index_key(identifier, &target.context_digest())
}

pub(crate) fn installation_index(
    identifier: &str,
    target: &InstallationTarget,
) -> Result<Option<IndexRecord>, TargetError> {
    read_index(
        target.store().as_ref(),
        &installation_key(identifier, target),
        activation::is_loadout(target),
    )
}

fn check_receipt(
    store: &dyn StateStore,
    index: Option<&IndexRecord>,
    reference: &ResourceRef,
) -> Result<(), TargetError> {
    if (expects_receipt(index.map(IndexRecord::index), reference)
        || index
            .and_then(IndexRecord::loadout)
            .is_some_and(|record| record.retained().iter().any(|(held, _)| held == reference)))
        && read_record::<Receipt>(
            store,
            &resource_key(reference.destination(), "receipt"),
            "Receipt",
        )?
        .is_none()
    {
        return Err(missing_receipt(reference));
    }
    Ok(())
}

fn portable_parts(path: &Path) -> Vec<String> {
    path.components()
        .map(|part| portable_path_key(&part.as_os_str().to_string_lossy()))
        .collect()
}

fn overlaps_management(path: &Path, destination: &Path) -> bool {
    let parent = portable_parts(destination.parent().unwrap_or(destination));
    let selected = portable_parts(path);
    if selected.len() <= parent.len() {
        return parent.starts_with(&selected);
    }
    selected.starts_with(&parent)
        && path
            .components()
            .nth(parent.len())
            .is_some_and(|part| management_name(&part.as_os_str().to_string_lossy()))
}

fn store_paths(target: &InstallationTarget) -> Result<Vec<PathBuf>, TargetError> {
    let store = target.store();
    store
        .location()
        .map(Path::to_path_buf)
        .into_iter()
        .chain(store.staging_directory())
        .map(|path| physical_location(&path).map_err(error_detail))
        .collect()
}

fn path_overlap(left: &Path, right: &Path) -> bool {
    let first = left
        .components()
        .map(|part| portable_path_key(&part.as_os_str().to_string_lossy()))
        .collect::<Vec<_>>();
    let second = right
        .components()
        .map(|part| portable_path_key(&part.as_os_str().to_string_lossy()))
        .collect::<Vec<_>>();
    first.iter().zip(&second).all(|(left, right)| left == right)
}

fn references(
    rendered: &RenderedBundle,
    index: Option<&IndexRecord>,
    target: &InstallationTarget,
    bundle: Option<&Bundle>,
    resolved: Option<&HashMap<String, ResourceRef>>,
) -> Result<Vec<ResourceRef>, BuildError> {
    let stores = store_paths(target)?;
    for source in bundle.into_iter().flat_map(Bundle::source_roots) {
        if stores.iter().any(|store| path_overlap(source, store)) {
            return Err(ValueError::new("state store overlaps bundle source").into());
        }
    }
    let owned;
    let resolved = if let Some(resolved) = resolved {
        resolved
    } else {
        owned = resolve_artifacts(rendered)?;
        &owned
    };
    let mut outputs: HashMap<ResourceRef, Vec<PathBuf>> = HashMap::new();
    for artifact in rendered.artifacts() {
        let reference = resolved
            .get(artifact.id())
            .ok_or_else(|| ValueError::new("rendered artifact reference is missing"))?;
        outputs
            .entry(reference.clone())
            .or_default()
            .push(artifact.subtree().map_or_else(
                || reference.destination().to_path_buf(),
                |subtree| reference.destination().join(subtree),
            ));
    }
    let mut refs = resolved.values().cloned().collect::<Vec<_>>();
    refs.extend(index.into_iter().flat_map(IndexRecord::resources).cloned());
    crate::resource_plan::destination_order(&mut refs);
    refs.dedup();
    let mut destinations = HashSet::with_capacity(refs.len());
    if !refs
        .iter()
        .all(|reference| destinations.insert(reference.destination()))
    {
        return Err(ValueError::new("resource kinds disagree at the same destination").into());
    }
    for reference in &refs {
        if stores.iter().any(|store| {
            path_overlap(reference.destination(), store)
                || overlaps_management(store, reference.destination())
        }) {
            return Err(BuildError::StoreOverlap(ValueError::new(
                "state store overlaps a resource or authority",
            )));
        }
        for source in bundle.into_iter().flat_map(Bundle::source_roots) {
            if overlaps_management(source, reference.destination()) {
                return Err(ValueError::new("resource authority overlaps bundle source").into());
            }
            if outputs
                .get(reference)
                .into_iter()
                .flatten()
                .any(|output| path_overlap(source, output))
            {
                return Err(ValueError::new("resource output overlaps bundle source").into());
            }
        }
    }
    Ok(refs)
}

fn resolve_artifacts(
    rendered: &RenderedBundle,
) -> Result<HashMap<String, ResourceRef>, TargetError> {
    rendered
        .artifacts()
        .iter()
        .map(|artifact| resource(artifact).map(|reference| (artifact.id().to_owned(), reference)))
        .collect()
}

fn desired_subtrees(
    rendered: &RenderedBundle,
    resolved: &HashMap<String, ResourceRef>,
) -> Selectors {
    let mut selectors = Selectors::new();
    for artifact in rendered.artifacts() {
        if let (Some(subtree), Some(reference)) = (artifact.subtree(), resolved.get(artifact.id()))
        {
            selectors
                .entry(reference.clone())
                .or_default()
                .push(subtree.to_owned());
        }
    }
    selectors
}

#[allow(clippy::too_many_lines)]
pub(crate) fn order_plans(
    plans: Vec<ResourcePlan>,
    rendered: &RenderedBundle,
    by_id: &HashMap<String, ResourceRef>,
) -> Result<Vec<ResourcePlan>, ValueError> {
    let refs = plans
        .iter()
        .map(|plan| {
            (
                plan.resource().destination().to_path_buf(),
                plan.resource().clone(),
            )
        })
        .collect::<HashMap<_, _>>();
    let mut edges = HashSet::new();
    for edge in rendered.dependencies() {
        let dependent = by_id
            .get(edge.dependent())
            .ok_or_else(|| ValueError::new("planned artifact reference is missing"))?;
        let required = by_id
            .get(edge.required())
            .ok_or_else(|| ValueError::new("planned artifact reference is missing"))?;
        if dependent != required {
            edges.insert((dependent.clone(), required.clone()));
        }
    }
    for plan in &plans {
        for old in plan.previous().into_iter().flat_map(Receipt::claims) {
            let new = plan
                .receipt()
                .claims()
                .iter()
                .find(|item| item.claim_id() == old.claim_id());
            for (path, claim_id) in old.requirements() {
                let Some(required) = refs.get(path) else {
                    continue;
                };
                if required == plan.resource() {
                    continue;
                }
                let required_plan = plans
                    .iter()
                    .find(|item| item.resource() == required)
                    .ok_or_else(|| ValueError::new("planned dependency resource is missing"))?;
                let old_asset = required_plan
                    .previous()
                    .into_iter()
                    .flat_map(Receipt::claims)
                    .find(|item| item.claim_id() == claim_id);
                let new_asset = required_plan
                    .receipt()
                    .claims()
                    .iter()
                    .find(|item| item.claim_id() == claim_id);
                if old_asset.is_some()
                    && new_asset.is_some()
                    && old_asset.and_then(crate::resource_models::OwnedClaim::installed)
                        != new_asset.and_then(crate::resource_models::OwnedClaim::installed)
                    && !old
                        .stable_requirements()
                        .contains(&(path.clone(), claim_id.clone()))
                {
                    return Err(ValueError::new(
                        "referenced asset changes require a distinct revision destination",
                    ));
                }
                if old_asset.is_some() && new_asset.is_none() {
                    if new.is_some_and(|item| {
                        item.requirements()
                            .contains(&(path.clone(), claim_id.clone()))
                    }) {
                        return Err(ValueError::new(
                            "cannot retire an asset with an active reference",
                        ));
                    }
                    edges.insert((required.clone(), plan.resource().clone()));
                }
            }
        }
    }
    let mut pending = plans
        .into_iter()
        .map(|plan| (plan.resource().clone(), plan))
        .collect::<HashMap<_, _>>();
    let mut ordered = Vec::with_capacity(pending.len());
    while !pending.is_empty() {
        let mut ready = pending
            .keys()
            .filter(|reference| {
                !edges
                    .iter()
                    .any(|(left, right)| left == *reference && pending.contains_key(right))
            })
            .cloned()
            .collect::<Vec<_>>();
        crate::resource_plan::destination_order(&mut ready);
        if ready.is_empty() {
            return Err(ValueError::new("cyclic resource dependencies"));
        }
        for reference in ready {
            if let Some(plan) = pending.remove(&reference) {
                ordered.push(plan);
            }
        }
    }
    Ok(ordered)
}

#[allow(clippy::too_many_lines)]
fn build_preview(
    identifier: &str,
    bundle: Option<&Bundle>,
    rendered: &RenderedBundle,
    target: &InstallationTarget,
    acquisition: Acquisition,
    replace_modified: bool,
    loadout: bool,
) -> Result<LifecyclePreview, BuildError> {
    let index = installation_index(identifier, target)?;
    let wrapper = index.as_ref().and_then(IndexRecord::loadout);
    if wrapper.is_some() && !loadout {
        return Err(index_failure(target, ErrorCode::Conflict, DIRECT_MUTATION).into());
    }
    let resolved = resolve_artifacts(rendered)?;
    let refs = references(rendered, index.as_ref(), target, bundle, Some(&resolved))?;
    let by_artifact = rendered
        .artifacts()
        .iter()
        .map(|artifact| (artifact.id(), artifact))
        .collect::<HashMap<_, _>>();
    let mut requirements = rendered
        .artifacts()
        .iter()
        .map(|artifact| (artifact.id().to_owned(), HashSet::new()))
        .collect::<HashMap<_, HashSet<(PathBuf, String)>>>();
    let mut stable = requirements.clone();
    for edge in rendered.dependencies() {
        let required = resolved
            .get(edge.required())
            .ok_or_else(|| ValueError::new("planned dependency reference is missing"))?;
        let artifact = by_artifact
            .get(edge.required())
            .ok_or_else(|| ValueError::new("planned dependency artifact is missing"))?;
        let claim_id = artifact_claim(artifact)?.identity(&required.recorded_authority())?;
        let pair = (required.destination().to_path_buf(), claim_id);
        requirements
            .get_mut(edge.dependent())
            .ok_or_else(|| ValueError::new("planned artifact requirements are missing"))?
            .insert(pair.clone());
        if edge.mode() == DependencyMode::StableReference {
            stable
                .get_mut(edge.dependent())
                .ok_or_else(|| ValueError::new("planned artifact requirements are missing"))?
                .insert(pair);
        }
    }
    let mut grouped: HashMap<(ResourceRef, crate::authority::Claim), RenderedArtifact> =
        HashMap::new();
    for artifact in rendered.artifacts() {
        let reference = resolved
            .get(artifact.id())
            .ok_or_else(|| ValueError::new("planned artifact reference is missing"))?;
        let claim = artifact_claim(artifact)?;
        let key = (reference.clone(), claim);
        if let Some(previous) = grouped.get(&key) {
            if previous.content() != artifact.content()
                || previous.family() != artifact.family()
                || previous.schema_requirements() != artifact.schema_requirements()
            {
                return Err(
                    ValueError::new("physical aliases have incompatible desired content").into(),
                );
            }
            if stable.get(previous.id()) != stable.get(artifact.id()) {
                return Err(ValueError::new(
                    "physical aliases have incompatible stable-reference requirements",
                )
                .into());
            }
            let aliases = requirements
                .get(artifact.id())
                .cloned()
                .ok_or_else(|| ValueError::new("planned artifact requirements are missing"))?;
            requirements
                .get_mut(previous.id())
                .ok_or_else(|| ValueError::new("planned artifact requirements are missing"))?
                .extend(aliases);
            if artifact.require_existing() && !previous.require_existing() {
                grouped.insert(
                    key,
                    RenderedArtifact::new(
                        previous.id(),
                        previous.family(),
                        previous.destination().to_path_buf(),
                        previous.content().clone(),
                        previous.subtree().map(str::to_owned),
                        true,
                        previous.schema_requirements().to_vec(),
                    )?,
                );
            }
        } else {
            grouped.insert(key, artifact.clone());
        }
    }
    let mut selected: HashMap<ResourceRef, Vec<RenderedArtifact>> = HashMap::new();
    for ((reference, _), artifact) in grouped {
        selected.entry(reference).or_default().push(artifact);
    }
    for artifacts in selected.values_mut() {
        artifacts.sort_by(|left, right| left.id().cmp(right.id()));
    }
    let normalized = requirements
        .into_iter()
        .map(|(key, values)| {
            let mut values = values.into_iter().collect::<Vec<_>>();
            values.sort();
            (key, values)
        })
        .collect::<HashMap<_, _>>();
    let stable = stable
        .into_iter()
        .map(|(key, values)| {
            let mut values = values.into_iter().collect::<Vec<_>>();
            values.sort();
            (key, values)
        })
        .collect::<HashMap<_, _>>();
    let store = target.store().as_ref();
    let provenance = scope_indexes(store, identifier, &target.context_digest(), &refs)?;
    let cleanup = wrapper.filter(|record| record.phase() == LoadoutActivationPhase::CleanupPending);
    if cleanup.is_some() && has_resource_recovery(store, &refs)? {
        return Err(
            TargetError::new(ErrorCode::RecoveryNeeded, RECOVER_ACTIVATION, None, None).into(),
        );
    }
    let (mut remaining, completed) = match cleanup {
        Some(record) => activation::retained_state(record, target, &selected.keys().collect())?,
        None => (Vec::new(), Vec::new()),
    };
    let snapshots = activation::snapshots(
        store,
        identifier,
        &refs,
        &completed,
        &desired_subtrees(rendered, &resolved),
    )?;
    if !loadout {
        protect_scopes(
            store,
            &provenance,
            snapshots
                .iter()
                .filter_map(|(_, state)| state.receipt.as_ref().map(|receipt| (receipt, None))),
        )?;
    }
    let recovery = loadout
        && snapshots
            .iter()
            .any(|(_, state)| !state.recovery_paths.is_empty());
    if cleanup.is_none()
        && !recovery
        && let Some(record) = wrapper
    {
        (remaining, _) = activation::retained_state(record, target, &HashSet::new())?;
    }
    let source = if loadout && !recovery {
        let desired = selected
            .iter()
            .flat_map(|(reference, artifacts)| {
                artifacts.iter().map(|artifact| {
                    artifact_claim(artifact)
                        .and_then(|claim| claim.identity(&reference.recorded_authority()))
                        .map(|id| ((reference.destination().to_path_buf(), id), artifact))
                })
            })
            .collect::<Result<BTreeMap<_, _>, _>>()?;
        activation::source_claims(
            identifier,
            target,
            index.as_ref(),
            &snapshots,
            &desired,
            &normalized,
            &stable,
            replace_modified,
            &remaining,
        )?
    } else {
        activation::SourceClaims::default()
    };
    let retirements = source
        .retirements
        .iter()
        .map(|(reference, ids)| (reference, ids.as_slice()))
        .collect::<HashMap<_, _>>();
    let mut plans = snapshots
        .into_iter()
        .map(|(reference, snapshot)| {
            plan_resource(
                store,
                &reference,
                identifier,
                bundle,
                rendered,
                selected.get(&reference).map_or(&[], Vec::as_slice),
                acquisition,
                replace_modified,
                &normalized,
                &stable,
                snapshot,
                if loadout {
                    ClaimChanges::Exact(retirements.get(&reference).copied().unwrap_or(&[]))
                } else {
                    ClaimChanges::Direct
                },
            )
            .map(|plan| {
                if plan.previous().is_none()
                    && expects_receipt(index.as_ref().map(IndexRecord::index), &reference)
                {
                    plan.with_error(missing_receipt(&reference))
                } else {
                    plan
                }
            })
        })
        .collect::<Result<Vec<_>, _>>()?;
    if loadout && !provenance.is_empty() {
        protect_scopes(
            store,
            &provenance,
            plans.iter().filter_map(|plan| {
                plan.previous()
                    .map(|receipt| (receipt, Some(plan.receipt())))
            }),
        )?;
    }
    if loadout && !recovery {
        activation::protect_requirements(&source, &plans)?;
    }
    if !recovery && !plans.iter().any(|plan| plan.error().is_some()) {
        plans = order_plans(plans, rendered, &resolved)?;
    }
    let generation = if let Some(bundle) = bundle {
        let mut membership = Vec::new();
        for reference in &refs {
            if let Some(artifacts) = selected.get(reference) {
                let mut claims = artifacts
                    .iter()
                    .map(|artifact| {
                        artifact_claim(artifact)
                            .and_then(|claim| claim.identity(&reference.recorded_authority()))
                    })
                    .collect::<Result<Vec<_>, _>>()?;
                claims.sort();
                membership.push((reference.clone(), claims));
            }
        }
        Some(Generation::new(
            bundle.version().to_owned(),
            bundle.content_digest().to_owned(),
            rendered.content_digest().to_owned(),
            membership,
        )?)
    } else {
        None
    };
    let error = if recovery {
        Some(TargetError::new(
            ErrorCode::RecoveryNeeded,
            RECOVER_ACTIVATION,
            None,
            None,
        ))
    } else {
        (!rendered.supported()).then(|| {
            TargetError::new(
                ErrorCode::Unsupported,
                "rendered target has unsupported requirements",
                None,
                None,
            )
        })
    };
    let mut plan = LifecyclePreview::new(
        identifier.to_owned(),
        bundle.cloned(),
        rendered.clone(),
        target.clone(),
        acquisition,
        replace_modified,
        index,
        generation,
        plans,
        error,
    );
    if loadout {
        plan.loadout_policy = Some(ActivationPolicy::Source(source.retained));
    }
    plan.scope_indexes = provenance;
    plan.completed_retirements = completed;
    Ok(plan)
}

pub(crate) fn public_preview(
    identifier: &str,
    bundle: Option<&Bundle>,
    rendered: &RenderedBundle,
    target: &InstallationTarget,
    acquisition: Acquisition,
    replace_modified: bool,
) -> Result<LifecyclePreview, ValueError> {
    preview_with_policy(
        identifier,
        bundle,
        rendered,
        target,
        acquisition,
        replace_modified,
        false,
    )
}

pub(crate) fn preview_loadout_source(
    identifier: &str,
    bundle: Option<&Bundle>,
    rendered: &RenderedBundle,
    target: &InstallationTarget,
    replace_modified: bool,
) -> Result<LifecyclePreview, ValueError> {
    preview_with_policy(
        identifier,
        bundle,
        rendered,
        target,
        Acquisition::Conflict,
        replace_modified,
        true,
    )
}

fn preview_with_policy(
    identifier: &str,
    bundle: Option<&Bundle>,
    rendered: &RenderedBundle,
    target: &InstallationTarget,
    acquisition: Acquisition,
    replace_modified: bool,
    loadout: bool,
) -> Result<LifecyclePreview, ValueError> {
    match build_preview(
        identifier,
        bundle,
        rendered,
        target,
        acquisition,
        replace_modified,
        loadout,
    ) {
        Ok(preview) => Ok(preview),
        Err(error) => match error.into_value_error() {
            Ok(error) => Err(error),
            Err(error) => {
                let mut plan = LifecyclePreview::new(
                    identifier.to_owned(),
                    bundle.cloned(),
                    rendered.clone(),
                    target.clone(),
                    acquisition,
                    replace_modified,
                    None,
                    None,
                    Vec::new(),
                    Some(error),
                );
                if loadout {
                    plan.loadout_policy = Some(ActivationPolicy::Source(Vec::new()));
                }
                Ok(plan)
            }
        },
    }
}

fn public_summary(
    store: &dyn StateStore,
    reference: &ResourceRef,
    bundle_id: &str,
) -> Result<ResourceObservation, TargetError> {
    let observed = summary(store, reference, bundle_id)?;
    Ok(ResourceObservation::observed(
        observed.destination().to_path_buf(),
        observed
            .claims()
            .iter()
            .map(|claim| {
                ClaimObservation::new(
                    claim.claim_id().to_owned(),
                    claim.bundle_id().to_owned(),
                    claim.artifact_id().to_owned(),
                    claim.version().to_owned(),
                    claim.bundle_digest().to_owned(),
                    claim.render_digest().to_owned(),
                    claim.status(),
                )
            })
            .collect(),
        observed.content_digest().to_owned(),
        observed.recovery_paths().to_vec(),
    ))
}

pub(crate) fn inspect(bundle_id: &str, target: &InstallationTarget) -> InstallationObservation {
    match installation_index(bundle_id, target) {
        Ok(record) => inspect_record(bundle_id, target, record.as_ref()),
        Err(error) => failed_observation(bundle_id, target, error),
    }
}

pub(crate) fn failed_observation(
    bundle_id: &str,
    target: &InstallationTarget,
    error: TargetError,
) -> InstallationObservation {
    InstallationObservation::new(
        bundle_id.to_owned(),
        target.clone(),
        Vec::new(),
        false,
        false,
        None,
        None,
        None,
        Some(error),
    )
}

pub(crate) fn inspect_record(
    bundle_id: &str,
    target: &InstallationTarget,
    record: Option<&IndexRecord>,
) -> InstallationObservation {
    let index = record.map(IndexRecord::index);
    let current = index.and_then(Index::current);
    let pending = index.is_some_and(Index::incomplete);
    let expected = generation_members(current);
    let wrapper = record.and_then(IndexRecord::loadout);
    let active_refs = wrapper
        .and(current)
        .into_iter()
        .flat_map(Generation::membership)
        .map(|(reference, _)| reference)
        .collect::<HashSet<_>>();
    let mut retained = HashMap::<PathBuf, HashSet<String>>::new();
    if let Some(wrapper) = wrapper {
        for (path, id) in activation::members(wrapper.retained()).difference(&expected) {
            retained.entry(path.clone()).or_default().insert(id.clone());
        }
    }
    let resources = index
        .into_iter()
        .flat_map(Index::resources)
        .map(|reference| {
            let store = target.store().as_ref();
            let item = (|| {
                check_receipt(store, record, reference)?;
                if active_refs.contains(reference) {
                    require_authority(store, reference)?;
                }
                public_summary(store, reference, bundle_id)
            })();
            match item {
                Ok(item) => match retained.get(reference.destination()) {
                    Some(ids) => item.without_retained(bundle_id, ids),
                    None => item,
                },
                Err(error) => ResourceObservation::failed(reference, error),
            }
        })
        .collect::<Vec<_>>();
    let actual = resources
        .iter()
        .flat_map(|resource| {
            resource
                .claims()
                .iter()
                .filter(|claim| claim.bundle_id() == bundle_id)
                .map(|claim| {
                    (
                        resource.destination().to_path_buf(),
                        claim.claim_id().to_owned(),
                    )
                })
        })
        .collect::<std::collections::BTreeSet<_>>();
    let prefix = wrapper.map(|wrapper| activation::scope_prefix(wrapper.index().context_digest()));
    let intact = resources.iter().all(|resource| {
        resource.error().is_none()
            && resource.recovery_paths().is_empty()
            && resource
                .claims()
                .iter()
                .filter(|claim| claim.bundle_id() == bundle_id)
                .all(|claim| {
                    current.is_some_and(|generation| {
                        claim.version() == generation.version()
                            && claim.bundle_digest() == generation.bundle_digest()
                            && claim.render_digest() == generation.render_digest()
                            && claim.status() == EditStatus::Current
                            && prefix
                                .as_ref()
                                .is_none_or(|prefix| claim.artifact_id().starts_with(prefix))
                    })
                })
    });
    InstallationObservation::new(
        bundle_id.to_owned(),
        target.clone(),
        resources,
        current.is_some() && !pending && intact && actual == expected,
        pending,
        current.map(|value| value.version().to_owned()),
        current.map(|value| value.bundle_digest().to_owned()),
        current.map(|value| value.render_digest().to_owned()),
        None,
    )
}

pub(crate) fn recorded_references(
    record: Option<&IndexRecord>,
    target: &InstallationTarget,
) -> Result<Vec<ResourceRef>, TargetError> {
    references(&RenderedBundle::empty(), record, target, None, None).map_err(build_failure)
}

fn preview_references(preview: &LifecyclePreview) -> Vec<ResourceRef> {
    preview
        .resources()
        .iter()
        .map(ResourcePlan::resource)
        .chain(preview.completed_retirements.iter().map(Receipt::resource))
        .cloned()
        .collect()
}

fn require_preconditions(preview: &LifecyclePreview) -> Result<(), TargetError> {
    let target = preview.target();
    let store = target.store().as_ref();
    require_index(
        store,
        &installation_key(preview.bundle_id(), target),
        preview.index_record(),
    )?;
    let refs = preview_references(preview);
    let indexes = scope_indexes(store, preview.bundle_id(), &target.context_digest(), &refs)?;
    if indexes != preview.scope_indexes {
        return Err(index_failure(
            target,
            ErrorCode::ConcurrentChange,
            "preview Loadout ownership changed",
        ));
    }
    if !indexes.is_empty() && !matches!(&preview.loadout_policy, Some(ActivationPolicy::Confirm(_)))
    {
        let source = matches!(&preview.loadout_policy, Some(ActivationPolicy::Source(_)));
        protect_scopes(
            store,
            &indexes,
            preview.resources().iter().filter_map(|plan| {
                plan.previous()
                    .map(|receipt| (receipt, source.then(|| plan.receipt())))
            }),
        )?;
    }
    if preview.loadout_policy.is_some()
        && let Some(record) = preview.index_record()
    {
        let recorded = record.resources().into_iter().collect::<HashSet<_>>();
        for plan in preview.resources() {
            if plan.previous().is_some() && recorded.contains(plan.resource()) {
                require_authority(store, plan.resource())?;
            }
        }
    }
    for receipt in &preview.completed_retirements {
        let reference = receipt.resource();
        let stored = store
            .read(&resource_key(reference.destination(), "receipt"))
            .map_err(store_failure)?;
        if stored != Some(encode(receipt))
            || has_resource_recovery(store, std::slice::from_ref(reference))?
        {
            return Err(failure(
                ErrorCode::ConcurrentChange,
                "preview retirement evidence changed",
                reference.destination(),
            ));
        }
        require_authority(store, reference)?;
    }
    Ok(())
}

fn fresh(
    preview: &LifecyclePreview,
    created: &[Ancestor],
) -> Result<LifecyclePreview, TargetError> {
    for condition in &preview.read_preconditions {
        condition.require()?;
    }
    require_preconditions(preview)?;
    let target = preview.target();
    let store = target.store().as_ref();
    let resources = preview
        .resources()
        .iter()
        .map(|plan| {
            let destination = plan.resource().destination();
            require_resource(plan.resource(), plan.selectors(), plan.before())?;
            let stored = store
                .read(&resource_key(destination, "receipt"))
                .map_err(store_failure)?;
            if stored != plan.previous().map(encode) {
                return Err(failure(
                    ErrorCode::ConcurrentChange,
                    "preview receipt changed",
                    destination,
                ));
            }
            let mut recorded = false;
            for record in ["preparation", "journal"] {
                recorded |= store
                    .read(&resource_key(destination, record))
                    .map_err(store_failure)?
                    .is_some();
            }
            if recorded == plan.recovery_paths().is_empty() {
                return Err(failure(
                    ErrorCode::ConcurrentChange,
                    "preview recovery changed",
                    destination,
                ));
            }
            let staging = plan.transaction_directory().join("staging");
            let current = plan_ancestors(plan)?;
            let mut approved = plan.ancestors().to_vec();
            approved.extend(
                created
                    .iter()
                    .filter(|item| {
                        (destination.starts_with(item.path()) || staging.starts_with(item.path()))
                            && !plan.ancestors().contains(item)
                    })
                    .cloned(),
            );
            let same = current.iter().all(|item| approved.contains(item))
                && approved.iter().all(|item| current.contains(item));
            if !same {
                return Err(failure(
                    ErrorCode::ConcurrentChange,
                    "preview ancestor changed",
                    &staging,
                ));
            }
            Ok(plan.with_ancestors(current))
        })
        .collect::<Result<Vec<_>, TargetError>>()?;
    Ok(preview.with_resources(resources))
}

fn failed_result(
    identifier: &str,
    target: &InstallationTarget,
    error: TargetError,
    notices: Vec<crate::rendered::Notice>,
) -> InstallationResult {
    InstallationResult::new(
        OperationStatus::Failed,
        inspect(identifier, target),
        Vec::new(),
        Some(error),
        notices,
    )
}

fn recovery_paths(
    store: &dyn StateStore,
    reference: &ResourceRef,
    directory: Option<&Path>,
) -> Vec<PathBuf> {
    match pending_recovery(store, reference) {
        Ok(paths) => return paths,
        Err(_) if directory.is_none() => return Vec::new(),
        Err(_) => {}
    }
    let preparation = read_record::<Preparation>(
        store,
        &resource_key(reference.destination(), "preparation"),
        "Preparation",
    );
    match (preparation, directory) {
        (Ok(Some(preparation)), Some(directory)) if preparation.directory() == directory => {
            vec![directory.to_path_buf()]
        }
        _ => Vec::new(),
    }
}

#[allow(clippy::too_many_arguments)]
fn acquire_transaction_locks<'a>(
    identifier: &str,
    target: &'a InstallationTarget,
    references: &[ResourceRef],
    desired: &Selectors,
    admission: Admission<'_>,
    timeout: Duration,
    validate_index: impl FnOnce() -> Result<(), TargetError>,
    validate_resources: impl FnOnce() -> Result<(), TargetError>,
) -> Result<TransactionLocks<'a>, TargetError> {
    TransactionLocks::acquire_checked(
        target.store().as_ref(),
        &installation_key(identifier, target),
        references,
        SubtreeSelection {
            identifier,
            desired,
        },
        admission,
        timeout,
        validate_index,
        validate_resources,
    )
}

fn require_locked_index(
    identifier: &str,
    target: &InstallationTarget,
    expected: Option<&IndexRecord>,
) -> Result<Option<IndexRecord>, TargetError> {
    let observed = installation_index(identifier, target)?;
    if observed.as_ref() != expected {
        return Err(index_failure(
            target,
            ErrorCode::ConcurrentChange,
            "index changed while acquiring locks",
        ));
    }
    Ok(observed)
}

pub(crate) fn lock_preview<'a>(
    preview: &'a LifecyclePreview,
    timeout: Duration,
    observed_index: &mut Option<IndexRecord>,
) -> Result<TransactionLocks<'a>, TargetError> {
    fresh(preview, &[])?;
    let completed = preview
        .completed_retirements
        .iter()
        .map(|receipt| receipt.resource().clone())
        .collect::<Vec<_>>();
    let admission = if preview.loadout_policy.is_some() || !preview.scope_indexes.is_empty() {
        Admission::Checked(&completed)
    } else {
        Admission::Incremental
    };
    let selectors = preview
        .resources()
        .iter()
        .map(|plan| (plan.resource().clone(), plan.selectors().to_vec()))
        .collect();
    acquire_transaction_locks(
        preview.bundle_id(),
        preview.target(),
        &preview_references(preview),
        &selectors,
        admission,
        timeout,
        || {
            *observed_index = require_locked_index(
                preview.bundle_id(),
                preview.target(),
                preview.index_record(),
            )?;
            Ok(())
        },
        || require_preconditions(preview),
    )
}

fn pending_source_index(
    preview: &LifecyclePreview,
    refs: Vec<ResourceRef>,
    loadout: bool,
) -> Result<Index, ValueError> {
    let index = preview.index();
    let context_digest = preview.target().context_digest();
    if let Some(index) = index.filter(|_| loadout) {
        return Index::new(
            preview.bundle_id().to_owned(),
            context_digest,
            index.current().cloned(),
            preview.generation().cloned(),
            activation::admission_previous(index, preview.resources())?,
            refs,
            2,
        );
    }
    pending_index(
        preview.bundle_id(),
        &context_digest,
        index,
        preview.generation().cloned(),
        refs,
    )
}

fn transition(
    preview: &LifecyclePreview,
) -> Result<Option<(IndexRecord, IndexRecord)>, TargetError> {
    let target = preview.target();
    let record = preview.index_record();
    let wrapper = record.and_then(IndexRecord::loadout);
    let invalid =
        |error: ValueError| index_failure(target, ErrorCode::InvalidState, error.message());
    if let Some(ActivationPolicy::Confirm(token)) = &preview.loadout_policy {
        let held = wrapper
            .filter(|record| token.matches_record(record))
            .ok_or_else(|| index_failure(target, ErrorCode::Conflict, DIRECT_MUTATION))?;
        if held.phase() == LoadoutActivationPhase::Confirmed {
            return Ok(None);
        }
        let pending = IndexRecord::Loadout(
            LoadoutIndex::new(
                held.index().clone(),
                held.activation_id().to_owned(),
                LoadoutActivationPhase::CleanupPending,
                held.retained().to_vec(),
                1,
            )
            .map_err(invalid)?,
        );
        let completed = index_completion(&pending).map_err(invalid)?;
        return Ok(Some((pending, completed)));
    }
    let retention = match &preview.loadout_policy {
        Some(ActivationPolicy::Source(retained)) => Some(retained),
        _ if wrapper.is_some() => {
            return Err(index_failure(target, ErrorCode::Conflict, DIRECT_MUTATION));
        }
        _ => None,
    };
    let migrating = retention.is_some() && matches!(record, Some(IndexRecord::Source(_)));
    let unchanged = preview.resources().iter().all(unchanged_plan);
    if unchanged
        && (preview.index().is_some_and(|index| {
            index.current() == preview.generation() && !index.incomplete() && !migrating
        }) || (record.is_none() && preview.bundle().is_none()))
    {
        return Ok(None);
    }
    let sources = wrapper.map(|record| {
        record
            .index()
            .resources()
            .into_iter()
            .chain(
                preview
                    .generation()
                    .into_iter()
                    .flat_map(Generation::membership)
                    .map(|(reference, _)| reference),
            )
            .collect::<HashSet<_>>()
    });
    let refs = preview
        .resources()
        .iter()
        .filter(|plan| {
            sources
                .as_ref()
                .is_none_or(|sources| sources.contains(plan.resource()) || !unchanged_plan(plan))
        })
        .map(|plan| plan.resource().clone())
        .collect();
    let nested = pending_source_index(preview, refs, retention.is_some()).map_err(invalid)?;
    let pending = match retention {
        Some(retained) => {
            let nonce = transaction_id().map_err(|error| {
                index_failure(target, ErrorCode::InvalidState, &error.to_string())
            })?;
            IndexRecord::Loadout(
                LoadoutIndex::new(
                    nested,
                    nonce,
                    LoadoutActivationPhase::Pending,
                    retained.clone(),
                    1,
                )
                .map_err(invalid)?,
            )
        }
        None => IndexRecord::Source(nested),
    };
    let completed = index_completion(&pending).map_err(invalid)?;
    Ok(Some((pending, completed)))
}

fn unchanged_plan(plan: &ResourcePlan) -> bool {
    plan.before() == plan.after() && plan.previous() == Some(plan.receipt())
}

#[allow(clippy::too_many_lines)]
pub(crate) fn run_locked(
    preview: &LifecyclePreview,
    locks: &TransactionLocks<'_>,
) -> InstallationResult {
    let identifier = preview.bundle_id();
    let target = preview.target();
    let initial_error = preview.error().cloned().or_else(|| {
        preview
            .resources()
            .iter()
            .find_map(|plan| plan.error().cloned())
    });
    if let Some(error) = initial_error {
        return failed_result(identifier, target, error, Vec::new());
    }
    if preview
        .resources()
        .iter()
        .any(|plan| !plan.recovery_paths().is_empty())
    {
        return failed_result(
            identifier,
            target,
            TargetError::new(
                ErrorCode::RecoveryNeeded,
                "preview requires recovery and re-observation",
                None,
                None,
            ),
            Vec::new(),
        );
    }
    let refreshed = match fresh(preview, locks.created()) {
        Ok(value) => value,
        Err(error) => {
            return failed_result(identifier, target, error, Vec::new());
        }
    };
    let (pending, completed) = match transition(&refreshed) {
        Ok(Some(records)) => records,
        Ok(None) => {
            return InstallationResult::new(
                OperationStatus::Unchanged,
                inspect(identifier, target),
                Vec::new(),
                None,
                refreshed.rendered().notices().to_vec(),
            );
        }
        Err(error) => return failed_result(identifier, target, error, Vec::new()),
    };
    if !crate::cancellation::begin_commit() {
        return cancelled_result(identifier, target);
    }
    let outcome = match execute_transaction(
        locks,
        refreshed.resources(),
        refreshed.index_record(),
        &pending,
        &completed,
        &refreshed.read_preconditions,
    ) {
        Ok(value) => value,
        Err(error) => {
            return failed_result(identifier, target, error, Vec::new());
        }
    };
    let completed_refs = outcome.completed().iter().cloned().collect::<HashSet<_>>();
    let unchanged_refs = outcome.unchanged().iter().cloned().collect::<HashSet<_>>();
    let mut results = Vec::new();
    for plan in refreshed.resources() {
        if outcome.failed() == Some(plan.resource()) {
            let paths = recovery_paths(
                target.store().as_ref(),
                plan.resource(),
                Some(plan.transaction_directory()),
            );
            let committed = completed_refs.contains(plan.resource());
            results.push(ResourceResult::new(
                plan.resource().clone(),
                if committed {
                    OperationStatus::Applied
                } else if paths.is_empty() {
                    OperationStatus::Failed
                } else {
                    OperationStatus::Incomplete
                },
                outcome.error().cloned(),
                paths,
            ));
            break;
        } else if completed_refs.contains(plan.resource()) {
            results.push(ResourceResult::new(
                plan.resource().clone(),
                OperationStatus::Applied,
                None,
                Vec::new(),
            ));
        } else if unchanged_refs.contains(plan.resource()) {
            results.push(ResourceResult::new(
                plan.resource().clone(),
                OperationStatus::Unchanged,
                None,
                Vec::new(),
            ));
        }
    }
    let status = if outcome.error().is_none() {
        OperationStatus::Applied
    } else if !completed_refs.is_empty() {
        OperationStatus::Partial
    } else if results
        .iter()
        .any(|result| result.status() == OperationStatus::Incomplete)
    {
        OperationStatus::Incomplete
    } else {
        OperationStatus::Failed
    };
    InstallationResult::new(
        status,
        inspect(identifier, target),
        results,
        outcome.error().cloned(),
        refreshed.rendered().notices().to_vec(),
    )
}

pub(crate) fn apply(preview: &LifecyclePreview, timeout: Duration) -> InstallationResult {
    if preview.loadout_policy.is_some()
        || preview
            .index_record()
            .and_then(IndexRecord::loadout)
            .is_some()
    {
        return rejected_preview(
            preview,
            index_failure(preview.target(), ErrorCode::Conflict, DIRECT_MUTATION),
        );
    }
    apply_authorized(preview, timeout)
}

pub(crate) fn apply_loadout_source(
    preview: &LifecyclePreview,
    timeout: Duration,
) -> InstallationResult {
    if !matches!(&preview.loadout_policy, Some(ActivationPolicy::Source(_))) {
        return rejected_preview(
            preview,
            index_failure(preview.target(), ErrorCode::Conflict, DIRECT_MUTATION),
        );
    }
    apply_authorized(preview, timeout)
}

pub(crate) fn rejected_preview(
    preview: &LifecyclePreview,
    error: TargetError,
) -> InstallationResult {
    InstallationResult::new(
        OperationStatus::Failed,
        failed_observation(preview.bundle_id(), preview.target(), error.clone()),
        Vec::new(),
        Some(error),
        Vec::new(),
    )
}

fn apply_authorized(preview: &LifecyclePreview, timeout: Duration) -> InstallationResult {
    if let Some(error) = preview.error() {
        return failed_result(
            preview.bundle_id(),
            preview.target(),
            error.clone(),
            preview.rendered().notices().to_vec(),
        );
    }
    if !preview.rendered().supported() {
        return unsupported_result(preview.bundle_id(), preview.rendered(), preview.target());
    }
    match lock_preview(preview, timeout, &mut None) {
        Ok(locks) => run_locked(preview, &locks),
        Err(error) => failed_result(preview.bundle_id(), preview.target(), error, Vec::new()),
    }
}

fn cancelled_result(identifier: &str, target: &InstallationTarget) -> InstallationResult {
    failed_result(
        identifier,
        target,
        TargetError::new(
            ErrorCode::Busy,
            crate::cancellation::Cancelled.to_string(),
            None,
            None,
        ),
        Vec::new(),
    )
}

fn unsupported_result(
    identifier: &str,
    rendered: &RenderedBundle,
    target: &InstallationTarget,
) -> InstallationResult {
    failed_result(
        identifier,
        target,
        TargetError::new(
            ErrorCode::Unsupported,
            "rendered target has unsupported requirements",
            None,
            None,
        ),
        rendered.notices().to_vec(),
    )
}

fn recover_locked(
    identifier: &str,
    target: &InstallationTarget,
    index: Option<&IndexRecord>,
    references: &[ResourceRef],
    locks: &TransactionLocks<'_>,
) -> InstallationResult {
    match installation_index(identifier, target) {
        Ok(current) if current.as_ref() == index => {}
        Ok(_) => {
            return failed_result(
                identifier,
                target,
                index_failure(
                    target,
                    ErrorCode::ConcurrentChange,
                    "index changed while acquiring locks",
                ),
                Vec::new(),
            );
        }
        Err(error) => return failed_result(identifier, target, error, Vec::new()),
    }
    let store = target.store().as_ref();
    for reference in references {
        if let Err(error) = check_receipt(store, index, reference) {
            return failed_result(identifier, target, error, Vec::new());
        }
    }
    let mut results = Vec::new();
    for guard in locks.resources() {
        let outcome = pending_recovery(store, guard.reference())
            .map(|paths| !paths.is_empty())
            .and_then(|pending| recover(store, guard).map(|()| pending));
        let pending = match outcome {
            Ok(pending) => pending,
            Err(error) => {
                let paths = recovery_paths(store, guard.reference(), None);
                results.push(ResourceResult::new(
                    guard.reference().clone(),
                    OperationStatus::Incomplete,
                    Some(error.clone()),
                    paths,
                ));
                return InstallationResult::new(
                    OperationStatus::Incomplete,
                    inspect(identifier, target),
                    results,
                    Some(error),
                    Vec::new(),
                );
            }
        };
        results.push(ResourceResult::new(
            guard.reference().clone(),
            if pending {
                OperationStatus::Applied
            } else {
                OperationStatus::Unchanged
            },
            None,
            Vec::new(),
        ));
    }
    let mut changed = results
        .iter()
        .any(|result| result.status() == OperationStatus::Applied);
    if let Some(record) = index.and_then(IndexRecord::loadout)
        && record.phase() == LoadoutActivationPhase::CleanupPending
    {
        match reconcile_cleanup(target, record, references) {
            Ok(reconciled) => changed |= reconciled,
            Err(error) => {
                return InstallationResult::new(
                    if changed {
                        OperationStatus::Partial
                    } else {
                        OperationStatus::Failed
                    },
                    inspect(identifier, target),
                    results,
                    Some(error),
                    Vec::new(),
                );
            }
        }
    }
    InstallationResult::new(
        if changed {
            OperationStatus::Applied
        } else {
            OperationStatus::Unchanged
        },
        inspect(identifier, target),
        results,
        None,
        Vec::new(),
    )
}

fn reconcile_cleanup(
    target: &InstallationTarget,
    record: &LoadoutIndex,
    references: &[ResourceRef],
) -> Result<bool, TargetError> {
    let store = target.store().as_ref();
    let (mut retained, completed) = activation::retained_state(record, target, &HashSet::new())?;
    for reference in references {
        if !completed
            .iter()
            .any(|receipt| receipt.resource() == reference)
        {
            crate::resource_io::validate_kind(reference)?;
        }
    }
    let snapshots = activation::snapshots(
        store,
        record.index().bundle_id(),
        references,
        &completed,
        &Selectors::new(),
    )?;
    let retireable =
        activation::settled_claims(record.index(), target, &snapshots, &retained, true)?;
    let phase = if retireable.is_empty() {
        retained.clear();
        LoadoutActivationPhase::Confirmed
    } else {
        LoadoutActivationPhase::CleanupPending
    };
    if phase == record.phase() && retained == record.retained() {
        return Ok(false);
    }
    let reconciled = LoadoutIndex::new(
        record.index().clone(),
        record.activation_id().to_owned(),
        phase,
        retained,
        1,
    )
    .map_err(|error| invalid_state(&error))?;
    if !crate::cancellation::begin_commit() {
        return Err(TargetError::new(
            ErrorCode::Busy,
            crate::cancellation::Cancelled.to_string(),
            None,
            None,
        ));
    }
    crate::cancellation::mark_committed();
    write_record(
        store,
        &installation_key(record.index().bundle_id(), target),
        &reconciled,
        Some(record),
    )?;
    Ok(true)
}

pub(crate) fn recover_installation(
    identifier: &str,
    target: &InstallationTarget,
    timeout: Duration,
) -> InstallationResult {
    let index = match installation_index(identifier, target) {
        Ok(value) => value,
        Err(error) => return failed_result(identifier, target, error, Vec::new()),
    };
    let Some(index_value) = index.as_ref() else {
        return InstallationResult::new(
            OperationStatus::Unchanged,
            inspect(identifier, target),
            Vec::new(),
            None,
            Vec::new(),
        );
    };
    let references = match recorded_references(Some(index_value), target) {
        Ok(value) => value,
        Err(error) => return failed_result(identifier, target, error, Vec::new()),
    };
    let wrapper = index_value.loadout();
    let cleanup =
        wrapper.is_some_and(|record| record.phase() == LoadoutActivationPhase::CleanupPending);
    let admission = if cleanup {
        Admission::Checked(&references)
    } else if wrapper.is_some() {
        Admission::Checked(&[])
    } else {
        Admission::Incremental
    };
    let store = target.store().as_ref();
    let check = || {
        if let Some(wrapper) = wrapper {
            if !cleanup {
                activation::retained_state(wrapper, target, &HashSet::new())?;
            }
            for reference in &references {
                check_receipt(store, index.as_ref(), reference)?;
                if stored_receipt(store, reference)?.is_some() {
                    require_authority(store, reference)?;
                }
            }
        }
        Ok(())
    };
    match acquire_transaction_locks(
        identifier,
        target,
        &references,
        &Selectors::new(),
        admission,
        timeout,
        || require_locked_index(identifier, target, index.as_ref()).map(drop),
        check,
    ) {
        Ok(locks) => {
            if !crate::cancellation::begin_commit() {
                return cancelled_result(identifier, target);
            }
            recover_locked(identifier, target, index.as_ref(), &references, &locks)
        }
        Err(error) => failed_result(identifier, target, error, Vec::new()),
    }
}

pub(crate) fn synchronize(
    identifier: &str,
    bundle: Option<&Bundle>,
    rendered: &RenderedBundle,
    target: &InstallationTarget,
    acquisition: Acquisition,
    replace_modified: bool,
    timeout: Duration,
) -> InstallationResult {
    if !rendered.supported() {
        return unsupported_result(identifier, rendered, target);
    }
    let index = match installation_index(identifier, target) {
        Ok(value) => value,
        Err(error) => return failed_result(identifier, target, error, Vec::new()),
    };
    if index.as_ref().and_then(IndexRecord::loadout).is_some() {
        return failed_result(
            identifier,
            target,
            index_failure(target, ErrorCode::Conflict, DIRECT_MUTATION),
            Vec::new(),
        );
    }
    let resolved = match resolve_artifacts(rendered) {
        Ok(value) => value,
        Err(error) => return failed_result(identifier, target, error, Vec::new()),
    };
    let refs = match references(rendered, index.as_ref(), target, bundle, Some(&resolved)) {
        Ok(value) => value,
        Err(error) => return failed_result(identifier, target, build_failure(error), Vec::new()),
    };
    let store = target.store().as_ref();
    let digest = target.context_digest();
    let provenance = match scope_indexes(store, identifier, &digest, &refs) {
        Ok(value) => value,
        Err(error) => return failed_result(identifier, target, error, Vec::new()),
    };
    let check = || {
        if scope_indexes(store, identifier, &digest, &refs)? != provenance {
            return Err(index_failure(
                target,
                ErrorCode::ConcurrentChange,
                "preview Loadout ownership changed",
            ));
        }
        if !provenance.is_empty() {
            let receipts = refs
                .iter()
                .map(|reference| stored_receipt(store, reference))
                .collect::<Result<Vec<_>, _>>()?;
            protect_scopes(
                store,
                &provenance,
                receipts.iter().flatten().map(|receipt| (receipt, None)),
            )?;
        }
        Ok(())
    };
    let admission = if provenance.is_empty() {
        Admission::Incremental
    } else {
        Admission::Checked(&[])
    };
    let locks = match acquire_transaction_locks(
        identifier,
        target,
        &refs,
        &desired_subtrees(rendered, &resolved),
        admission,
        timeout,
        || require_locked_index(identifier, target, index.as_ref()).map(drop),
        check,
    ) {
        Ok(value) => value,
        Err(error) => return failed_result(identifier, target, error, Vec::new()),
    };
    if !crate::cancellation::begin_commit() {
        return cancelled_result(identifier, target);
    }
    let recovered = recover_locked(identifier, target, index.as_ref(), &refs, &locks);
    if recovered.error().is_some() {
        return recovered;
    }
    let preview = match build_preview(
        identifier,
        bundle,
        rendered,
        target,
        acquisition,
        replace_modified,
        false,
    ) {
        Ok(value) => value,
        Err(error) => return failed_result(identifier, target, build_failure(error), Vec::new()),
    };
    run_locked(&preview, &locks)
}

pub(crate) fn validate_reference_request(
    rendered: &RenderedBundle,
    target: &InstallationTarget,
    bundle: &Bundle,
) -> Result<Option<TargetError>, ValueError> {
    match references(rendered, None, target, Some(bundle), None) {
        Ok(_) => Ok(None),
        Err(BuildError::Invalid(error) | BuildError::StoreOverlap(error)) => Err(error),
        Err(BuildError::Target(error)) => Ok(Some(error)),
    }
}

pub(crate) fn validate_skill_references(
    rendered: &RenderedBundle,
    target: &InstallationTarget,
    bundle: &Bundle,
) -> Result<Option<TargetError>, ValueError> {
    match references(rendered, None, target, Some(bundle), None) {
        Ok(_) => Ok(None),
        Err(BuildError::Invalid(error)) => Err(error),
        Err(BuildError::StoreOverlap(error)) => Ok(Some(invalid_state(&error))),
        Err(BuildError::Target(error)) => Ok(Some(error)),
    }
}

fn build_failure(error: BuildError) -> TargetError {
    match error.into_value_error() {
        Ok(error) => invalid_state(&error),
        Err(error) => error,
    }
}
