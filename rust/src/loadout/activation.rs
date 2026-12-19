use super::LoadoutLocation;
use super::state::{
    DIRECT_MUTATION, RECOVER_ACTIVATION, Snapshots, has_resource_recovery, missing_receipt,
    retained_state, scope_indexes, settled_claims, snapshots,
};
use crate::configuration::{
    InstallationObservation, InstallationResult, InstallationTarget, LifecyclePreview, ResourcePlan,
};
use crate::editors::Acquisition;
use crate::lifecycle_impl::{
    inspect_record, installation_index, installation_key, lock_preview, order_plans,
    recorded_references, rejected_preview, run_locked,
};
use crate::models::OperationStatus;
use crate::observations::{ErrorCode, TargetError};
use crate::rendered::RenderedBundle;
use crate::resource_models::{
    IndexRecord, LoadoutActivationPhase, LoadoutIndex, Membership, Receipt, ResourceRef,
    hexadecimal,
};
use crate::resource_plan::{ClaimChanges, plan_resource, preserve_resource};
use crate::resource_transaction::lock_resources;
use crate::state::store_lock;
use crate::stores::StateStore;
use crate::validation::validate_identifier;
use crate::values::ValueError;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

#[cfg(test)]
mod tests;

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum ActivationPolicy {
    Source(Membership),
    Confirm(LoadoutActivationToken),
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutActivationToken {
    bundle_id: String,
    context_digest: String,
    activation_id: String,
}

impl LoadoutActivationToken {
    pub fn new(
        bundle_id: impl Into<String>,
        context_digest: impl Into<String>,
        activation_id: impl Into<String>,
    ) -> Result<Self, ValueError> {
        let bundle_id = bundle_id.into();
        let context_digest = context_digest.into();
        let activation_id = activation_id.into();
        validate_identifier(&bundle_id, "bundle id")?;
        hexadecimal(&context_digest, 64)?;
        hexadecimal(&activation_id, 32)?;
        Ok(Self {
            bundle_id,
            context_digest,
            activation_id,
        })
    }

    pub fn bundle_id(&self) -> &str {
        &self.bundle_id
    }

    pub fn context_digest(&self) -> &str {
        &self.context_digest
    }

    pub fn activation_id(&self) -> &str {
        &self.activation_id
    }

    pub(crate) fn matches_record(&self, record: &LoadoutIndex) -> bool {
        self.bundle_id == record.index().bundle_id()
            && self.context_digest == record.index().context_digest()
            && self.activation_id == record.activation_id()
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutActivationObservation {
    phase: LoadoutActivationPhase,
    token: Option<LoadoutActivationToken>,
    retained_assets: Vec<PathBuf>,
    error: Option<TargetError>,
}

impl LoadoutActivationObservation {
    pub const fn phase(&self) -> LoadoutActivationPhase {
        self.phase
    }

    pub const fn token(&self) -> Option<&LoadoutActivationToken> {
        self.token.as_ref()
    }

    pub fn retained_assets(&self) -> &[PathBuf] {
        &self.retained_assets
    }

    pub const fn error(&self) -> Option<&TargetError> {
        self.error.as_ref()
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutConfirmationPreview {
    location: LoadoutLocation,
    token: LoadoutActivationToken,
    lifecycle: LifecyclePreview,
}

impl LoadoutConfirmationPreview {
    pub const fn location(&self) -> &LoadoutLocation {
        &self.location
    }

    pub const fn token(&self) -> &LoadoutActivationToken {
        &self.token
    }

    pub const fn lifecycle(&self) -> &LifecyclePreview {
        &self.lifecycle
    }

    pub fn applicable(&self) -> bool {
        self.lifecycle.applicable()
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LoadoutConfirmationResult {
    location: LoadoutLocation,
    lifecycle: InstallationResult,
    activation: LoadoutActivationObservation,
}

impl LoadoutConfirmationResult {
    pub const fn location(&self) -> &LoadoutLocation {
        &self.location
    }

    pub const fn lifecycle(&self) -> &InstallationResult {
        &self.lifecycle
    }

    pub const fn activation(&self) -> &LoadoutActivationObservation {
        &self.activation
    }
}

fn settled_retention(
    record: &IndexRecord,
    target: &InstallationTarget,
    refs: &[ResourceRef],
) -> Result<(Membership, Vec<Receipt>), TargetError> {
    let store = target.store().as_ref();
    if record.index().incomplete() || has_resource_recovery(store, refs)? {
        return Err(TargetError::new(
            ErrorCode::RecoveryNeeded,
            RECOVER_ACTIVATION,
            None,
            None,
        ));
    }
    record.loadout().map_or_else(
        || Ok((Vec::new(), Vec::new())),
        |wrapper| retained_state(wrapper, target, &HashSet::new()),
    )
}

fn activation_observation(
    record: Option<&IndexRecord>,
    error: Option<TargetError>,
) -> LoadoutActivationObservation {
    let wrapper = record.and_then(IndexRecord::loadout);
    LoadoutActivationObservation {
        phase: wrapper.map_or(LoadoutActivationPhase::Untracked, LoadoutIndex::phase),
        token: None,
        retained_assets: wrapper.map_or_else(Vec::new, |record| retained_paths(record.retained())),
        error,
    }
}

fn retained_paths(retained: &[(ResourceRef, Vec<String>)]) -> Vec<PathBuf> {
    retained
        .iter()
        .map(|(reference, _)| reference.destination().to_path_buf())
        .collect()
}

fn observe(
    target: &InstallationTarget,
    record: Option<&IndexRecord>,
    refs: &[ResourceRef],
) -> LoadoutActivationObservation {
    let mut observation = activation_observation(record, None);
    if let Some(record) = record {
        let settled = settled_retention(record, target, refs).and_then(|(retained, completed)| {
            observation.retained_assets = retained_paths(&retained);
            let snapshots = snapshots(target.store().as_ref(), refs, &completed)?;
            settled_claims(record.index(), target, &snapshots, &retained, true)
        });
        match settled {
            Ok(_) => {
                observation.token = record.loadout().map(|wrapper| LoadoutActivationToken {
                    bundle_id: wrapper.index().bundle_id().to_owned(),
                    context_digest: wrapper.index().context_digest().to_owned(),
                    activation_id: wrapper.activation_id().to_owned(),
                });
            }
            Err(error) => observation.error = Some(error),
        }
    }
    observation
}

pub fn inspect_loadout_activation(
    bundle_id: &str,
    location: &LoadoutLocation,
    store: Arc<dyn StateStore>,
) -> Result<LoadoutActivationObservation, ValueError> {
    validate_identifier(bundle_id, "bundle id")?;
    let target = location.installation(store)?;
    let store = target.store().as_ref();
    let mut record = None;
    let observed = (|| {
        let _index = store_lock(store, &installation_key(bundle_id, &target), Duration::ZERO)?;
        record = installation_index(bundle_id, &target)?;
        let refs = recorded_references(record.as_ref(), &target)?;
        let _resources = lock_resources(store, &refs, Duration::ZERO)?;
        Ok(observe(&target, record.as_ref(), &refs))
    })();
    Ok(observed.unwrap_or_else(|error| activation_observation(record.as_ref(), Some(error))))
}

fn token_scope_error() -> TargetError {
    TargetError::new(
        ErrorCode::Conflict,
        "Loadout activation token belongs to another installation scope",
        None,
        None,
    )
}

fn matches_scope(token: &LoadoutActivationToken, target: &InstallationTarget) -> bool {
    token.context_digest == target.context_digest()
}

fn retirement_plans(
    entry: &IndexRecord,
    target: &InstallationTarget,
    rendered: &RenderedBundle,
    snapshots: Snapshots,
    retained: &Membership,
) -> Result<Vec<ResourcePlan>, TargetError> {
    let mut retirement = HashMap::<PathBuf, Vec<String>>::new();
    for (path, id) in settled_claims(entry.index(), target, &snapshots, retained, true)? {
        retirement.entry(path).or_default().push(id);
    }
    let store = target.store().as_ref();
    let plans = snapshots
        .into_iter()
        .map(|(reference, snapshot)| {
            let Some(ids) = retirement.remove(reference.destination()) else {
                let receipt = snapshot
                    .receipt
                    .ok_or_else(|| missing_receipt(&reference))?;
                return preserve_resource(
                    store,
                    &reference,
                    snapshot.revision,
                    receipt,
                    snapshot.recovery_paths,
                );
            };
            plan_resource(
                store,
                &reference,
                entry.index().bundle_id(),
                None,
                rendered,
                &[],
                Acquisition::Conflict,
                false,
                &HashMap::new(),
                &HashMap::new(),
                snapshot,
                ClaimChanges::Exact(&ids),
            )
        })
        .collect::<Result<Vec<_>, _>>()?;
    order_plans(plans, rendered, &HashMap::new())
        .map_err(|error| TargetError::new(ErrorCode::InvalidState, error.message(), None, None))
}

fn confirmation_plan(
    token: &LoadoutActivationToken,
    target: InstallationTarget,
) -> LifecyclePreview {
    let rendered = RenderedBundle::empty();
    let mut record = None;
    let planned = (|| {
        if !matches_scope(token, &target) {
            return Err(token_scope_error());
        }
        let store = target.store().as_ref();
        let _index = store_lock(
            store,
            &installation_key(&token.bundle_id, &target),
            Duration::ZERO,
        )?;
        record = installation_index(&token.bundle_id, &target)?;
        let entry = record
            .as_ref()
            .filter(|record| record.loadout().is_some())
            .ok_or_else(|| {
                TargetError::new(
                    ErrorCode::Conflict,
                    "Loadout activation is untracked",
                    None,
                    None,
                )
            })?;
        if !entry
            .loadout()
            .is_some_and(|wrapper| token.matches_record(wrapper))
        {
            return Err(TargetError::new(
                ErrorCode::ConcurrentChange,
                "Loadout activation token is stale",
                None,
                None,
            ));
        }
        let refs = recorded_references(Some(entry), &target)?;
        let _resources = lock_resources(store, &refs, Duration::ZERO)?;
        let (retained, completed) = settled_retention(entry, &target, &refs)?;
        let snapshots = snapshots(store, &refs, &completed)?;
        let plans = retirement_plans(entry, &target, &rendered, snapshots, &retained)?;
        let provenance = scope_indexes(store, &token.bundle_id, &token.context_digest, &refs)?;
        Ok((
            entry.index().current().cloned(),
            plans,
            provenance,
            completed,
        ))
    })();
    let (generation, resources, provenance, completed, error) = match planned {
        Ok((generation, plans, provenance, completed)) => {
            (generation, plans, provenance, completed, None)
        }
        Err(error) => (None, Vec::new(), Vec::new(), Vec::new(), Some(error)),
    };
    let mut plan = LifecyclePreview::new(
        token.bundle_id.clone(),
        None,
        rendered,
        target,
        Acquisition::Conflict,
        false,
        record,
        generation,
        resources,
        error,
    );
    plan.loadout_policy = Some(ActivationPolicy::Confirm(token.clone()));
    plan.scope_indexes = provenance;
    plan.completed_retirements = completed;
    plan
}

fn observe_installation(
    bundle_id: &str,
    target: &InstallationTarget,
    lock_timeout: Duration,
) -> (InstallationObservation, LoadoutActivationObservation) {
    let store = target.store().as_ref();
    let mut record = None;
    let observed = (|| {
        let _index = store_lock(store, &installation_key(bundle_id, target), lock_timeout)?;
        record = installation_index(bundle_id, target)?;
        let refs = recorded_references(record.as_ref(), target)?;
        let _resources = lock_resources(store, &refs, lock_timeout)?;
        Ok((
            inspect_record(bundle_id, target, record.as_ref()),
            observe(target, record.as_ref(), &refs),
        ))
    })();
    observed.unwrap_or_else(|detail: TargetError| {
        (
            crate::lifecycle_impl::failed_observation(bundle_id, target, detail.clone()),
            activation_observation(record.as_ref(), Some(detail)),
        )
    })
}

pub fn preview_loadout_confirmation(
    token: &LoadoutActivationToken,
    location: &LoadoutLocation,
    store: Arc<dyn StateStore>,
) -> Result<LoadoutConfirmationPreview, ValueError> {
    Ok(LoadoutConfirmationPreview {
        location: location.clone(),
        token: token.clone(),
        lifecycle: confirmation_plan(token, location.installation(store)?),
    })
}

pub fn apply_loadout_confirmation(
    plan: &LoadoutConfirmationPreview,
    lock_timeout: Duration,
) -> LoadoutConfirmationResult {
    let token = &plan.token;
    let preview = &plan.lifecycle;
    let target = preview.target();
    let location = plan.location.clone();
    let result = |lifecycle, activation| LoadoutConfirmationResult {
        location: location.clone(),
        lifecycle,
        activation,
    };
    let rejected = |error: TargetError| {
        result(
            rejected_preview(preview, error.clone()),
            activation_observation(None, Some(error)),
        )
    };
    if !matches_scope(token, target) {
        return rejected(token_scope_error());
    }
    let conflict = || {
        TargetError::new(
            ErrorCode::Conflict,
            DIRECT_MUTATION,
            target.store().location().map(Into::into),
            None,
        )
    };
    if !matches!(&preview.loadout_policy, Some(ActivationPolicy::Confirm(bound)) if bound == token)
        || preview.bundle_id() != token.bundle_id
        || plan
            .location
            .installation(Arc::clone(target.store()))
            .as_ref()
            != Ok(target)
    {
        return rejected(conflict());
    }
    let error = preview.error().cloned().or_else(|| {
        preview
            .resources()
            .iter()
            .find_map(|resource| resource.error().cloned())
    });
    let error = if let Some(error) = error {
        error
    } else {
        if !preview
            .index_record()
            .and_then(IndexRecord::loadout)
            .is_some_and(|record| token.matches_record(record))
        {
            return rejected(conflict());
        }
        let mut observed_index = None;
        match lock_preview(preview, lock_timeout, &mut observed_index) {
            Ok(locks) => {
                let lifecycle = run_locked(preview, &locks);
                let activation = match installation_index(&token.bundle_id, target) {
                    Ok(record) => match recorded_references(record.as_ref(), target) {
                        Ok(refs) => observe(target, record.as_ref(), &refs),
                        Err(error) => activation_observation(record.as_ref(), Some(error)),
                    },
                    Err(error) => activation_observation(None, Some(error)),
                };
                return result(lifecycle, activation);
            }
            Err(error) if error.code() == ErrorCode::Busy => {
                return result(
                    rejected_preview(preview, error.clone()),
                    activation_observation(observed_index.as_ref(), Some(error)),
                );
            }
            Err(error) => error,
        }
    };
    let (installation, activation) = observe_installation(&token.bundle_id, target, lock_timeout);
    result(
        InstallationResult::new(
            OperationStatus::Failed,
            installation,
            Vec::new(),
            Some(error),
            Vec::new(),
        ),
        activation,
    )
}
