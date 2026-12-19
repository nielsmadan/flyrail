use crate::authority::{Claim, ClaimSelector, Ownership};
use crate::codec::posix_path;
use crate::configuration::{InstallationTarget, ResourcePlan};
use crate::content::Content;
use crate::editors::EditStatus;
use crate::observation::failure;
use crate::observations::{ErrorCode, TargetError};
use crate::rendered::RenderedArtifact;
use crate::resource_models::{
    Generation, Index, IndexRecord, LoadoutActivationPhase, LoadoutIndex, Membership, OwnedClaim,
    Receipt, ResourceKind, ResourceRef, hexadecimal,
};
use crate::resource_plan::{
    ResourceSnapshot, claim_observations, desired_revision, intact, stored_receipt,
};
use crate::state::{index_key, read_index, read_record, resource_key, store_failure};
use crate::stores::StateStore;
use crate::values::ValueError;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::{Path, PathBuf};

pub const RECOVER_ACTIVATION: &str =
    "Recover the Loadout installation and observe activation again";
pub const DIRECT_MUTATION: &str = "Use the Loadout lifecycle to mutate this installation";
pub const SCOPE_OWNERSHIP: &str =
    "This bundle already owns the resource through another installation scope";
pub const MUTABLE_REQUIREMENT: &str =
    "A retained Loadout runtime depends on a mutable source claim";
const IMMUTABLE_RUNTIME: &str = "Loadout retained runtime assets are immutable";

pub type ClaimKey = (PathBuf, String);
pub type Snapshots = Vec<(ResourceRef, ResourceSnapshot)>;
pub type ScopeIndexes = Vec<(String, LoadoutIndex)>;
type ClaimMap<'a> = BTreeMap<ClaimKey, &'a OwnedClaim>;

pub fn scope_prefix(context_digest: &str) -> String {
    context_digest.chars().take(32).collect::<String>() + "-"
}

pub fn members(membership: &[(ResourceRef, Vec<String>)]) -> BTreeSet<ClaimKey> {
    membership
        .iter()
        .flat_map(|(reference, ids)| {
            ids.iter()
                .map(|id| (reference.destination().to_path_buf(), id.clone()))
        })
        .collect()
}

pub fn generation_members(generation: Option<&Generation>) -> BTreeSet<ClaimKey> {
    members(generation.map_or(&[], Generation::membership))
}

fn in_scope(claim: &OwnedClaim, index: &Index) -> bool {
    claim.bundle_id() == index.bundle_id()
        && claim
            .artifact_id()
            .starts_with(&scope_prefix(index.context_digest()))
}

fn matches_generation(claim: &OwnedClaim, generation: &Generation) -> bool {
    claim.version() == generation.version()
        && claim.bundle_digest() == generation.bundle_digest()
        && claim.render_digest() == generation.render_digest()
}

fn member_ids<'a>(
    membership: &'a [(ResourceRef, Vec<String>)],
    reference: &ResourceRef,
) -> &'a [String] {
    membership
        .iter()
        .find(|(member, _)| member == reference)
        .map_or(&[], |(_, ids)| ids.as_slice())
}

fn recorded_claims<'a>(
    index: &'a Index,
    receipt: &'a Receipt,
    retained: &'a [(ResourceRef, Vec<String>)],
) -> impl Iterator<Item = &'a OwnedClaim> + 'a {
    let reference = receipt.resource();
    let committed = [index.current(), index.previous()]
        .into_iter()
        .flatten()
        .flat_map(|generation| member_ids(generation.membership(), reference))
        .chain(member_ids(retained, reference))
        .map(String::as_str)
        .collect::<HashSet<_>>();
    let pending = index.pending();
    let prospective = pending
        .into_iter()
        .flat_map(|generation| member_ids(generation.membership(), reference))
        .map(String::as_str)
        .collect::<HashSet<_>>();
    receipt.claims().iter().filter(move |claim| {
        in_scope(claim, index)
            && (committed.contains(claim.claim_id())
                || (prospective.contains(claim.claim_id())
                    && pending.is_some_and(|pending| matches_generation(claim, pending))))
    })
}

pub fn admission_previous(
    index: &Index,
    plans: &[ResourcePlan],
) -> Result<Option<Generation>, ValueError> {
    let current = index.current();
    let Some(descriptor) = current
        .or_else(|| index.previous())
        .or_else(|| index.pending())
    else {
        return Ok(None);
    };
    let mut membership = current
        .into_iter()
        .flat_map(Generation::membership)
        .map(|(reference, ids)| (reference, ids.iter().map(String::as_str).collect()))
        .collect::<HashMap<_, BTreeSet<_>>>();
    let mut added = false;
    for receipt in plans.iter().filter_map(ResourcePlan::previous) {
        for claim in recorded_claims(index, receipt, &[]) {
            added |= membership
                .entry(receipt.resource())
                .or_default()
                .insert(claim.claim_id());
        }
    }
    if !added {
        return Ok(current.cloned());
    }
    let mut membership = membership
        .into_iter()
        .map(|(reference, ids)| {
            (
                reference.clone(),
                ids.into_iter().map(str::to_owned).collect(),
            )
        })
        .collect::<Membership>();
    membership.sort_by_cached_key(|(reference, _)| posix_path(reference.destination()));
    Generation::new(
        descriptor.version().to_owned(),
        descriptor.bundle_digest().to_owned(),
        descriptor.render_digest().to_owned(),
        membership,
    )
    .map(Some)
}

pub fn scope_indexes(
    store: &dyn StateStore,
    bundle_id: &str,
    context_digest: &str,
    refs: &[ResourceRef],
) -> Result<ScopeIndexes, TargetError> {
    if refs.is_empty() {
        return Ok(Vec::new());
    }
    let own_key = index_key(bundle_id, context_digest);
    let prefix = format!("index/{bundle_id}/");
    let destinations = refs
        .iter()
        .map(ResourceRef::destination)
        .collect::<HashSet<_>>();
    let mut records = Vec::new();
    for key in store.keys(&prefix).map_err(store_failure)? {
        if key != own_key
            && key
                .strip_prefix(&prefix)
                .is_some_and(|suffix| hexadecimal(suffix, 64).is_ok())
            && let Some(IndexRecord::Loadout(record)) = read_index(store, &key, false)?
            && record
                .resources()
                .iter()
                .any(|reference| destinations.contains(reference.destination()))
        {
            records.push((key, record));
        }
    }
    records.sort_by(|left, right| left.0.cmp(&right.0));
    Ok(records)
}

pub fn protect_scopes<'a>(
    store: &dyn StateStore,
    indexes: &ScopeIndexes,
    receipts: impl IntoIterator<Item = (&'a Receipt, Option<&'a Receipt>)>,
) -> Result<(), TargetError> {
    for (receipt, planned) in receipts {
        for (_, record) in indexes {
            let reference = receipt.resource();
            let mut matched =
                recorded_claims(record.index(), receipt, record.retained()).peekable();
            if matched.peek().is_some() {
                require_authority(store, reference)?;
                if matched.any(|claim| planned.is_none_or(|after| !after.claims().contains(claim)))
                {
                    return Err(failure(
                        ErrorCode::Conflict,
                        SCOPE_OWNERSHIP,
                        reference.destination(),
                    ));
                }
            }
        }
    }
    Ok(())
}

pub fn is_loadout(target: &InstallationTarget) -> bool {
    target
        .context()
        .iter()
        .any(|(key, value)| key == "destination" && value == "loadout")
}

fn runtime_source(target: &InstallationTarget) -> Option<PathBuf> {
    is_loadout(target)
        .then(|| {
            target
                .context()
                .iter()
                .find(|(key, _)| key == "source-path")
                .map(|(_, value)| Path::new(value).join(".flyrail-assets"))
        })
        .flatten()
}

fn under_runtime_root(root: Option<&Path>, destination: &Path) -> bool {
    root.is_some_and(|root| destination != root && destination.starts_with(root))
}

fn is_runtime(root: Option<&Path>, path: &Path, claim: &OwnedClaim) -> bool {
    under_runtime_root(root, path)
        && matches!(claim.claim().kind(), Ownership::File | Ownership::Tree)
}

pub fn missing_receipt(reference: &ResourceRef) -> TargetError {
    failure(
        ErrorCode::InvalidState,
        "recorded ownership receipt is missing; restore metadata before retrying",
        reference.destination(),
    )
}

fn invalid_claim(path: &Path) -> TargetError {
    failure(
        ErrorCode::InvalidState,
        "Loadout activation claim disagrees with recorded ownership",
        path,
    )
}

pub fn require_authority(
    store: &dyn StateStore,
    reference: &ResourceRef,
) -> Result<(), TargetError> {
    let authority = read_record::<ResourceRef>(
        store,
        &resource_key(reference.destination(), "authority"),
        "ResourceRef",
    )?;
    if authority.as_ref() != Some(reference) {
        return Err(invalid_claim(reference.destination()));
    }
    Ok(())
}

fn require_receipt(
    store: &dyn StateStore,
    reference: &ResourceRef,
    receipt: Option<&Receipt>,
) -> Result<(), TargetError> {
    if receipt.is_none() {
        return Err(missing_receipt(reference));
    }
    require_authority(store, reference)
}

pub fn retained_state(
    record: &LoadoutIndex,
    target: &InstallationTarget,
    acquired: &HashSet<&ResourceRef>,
) -> Result<(Membership, Vec<Receipt>), TargetError> {
    let root = runtime_source(target);
    let source = record
        .index()
        .resources()
        .into_iter()
        .collect::<HashSet<_>>();
    let current = generation_members(record.index().current());
    let mut retained = Vec::new();
    let mut completed = Vec::new();
    for (reference, ids) in record.retained() {
        let path = reference.destination();
        let kind = match reference.kind() {
            ResourceKind::Document => Ownership::File,
            ResourceKind::Tree => Ownership::Tree,
            ResourceKind::SkillContainer => return Err(invalid_claim(path)),
        };
        if !under_runtime_root(root.as_deref(), path) {
            return Err(invalid_claim(path));
        }
        let id = Claim::new(kind, ClaimSelector::Whole)
            .and_then(|claim| claim.identity(&reference.recorded_authority()))
            .map_err(|_| invalid_claim(path))?;
        if ids.as_slice() != [id.as_str()] {
            return Err(invalid_claim(path));
        }
        let store = target.store().as_ref();
        let receipt =
            stored_receipt(store, reference)?.ok_or_else(|| missing_receipt(reference))?;
        require_authority(store, reference)?;
        match receipt.claims().iter().find(|claim| claim.claim_id() == id) {
            None if record.phase() == LoadoutActivationPhase::CleanupPending
                && !current.contains(&(path.to_path_buf(), id)) =>
            {
                if !source.contains(reference) && !acquired.contains(reference) {
                    completed.push(receipt);
                }
            }
            Some(claim)
                if in_scope(claim, record.index()) && is_runtime(root.as_deref(), path, claim) =>
            {
                retained.push((reference.clone(), ids.clone()));
            }
            _ => return Err(invalid_claim(path)),
        }
    }
    Ok((retained, completed))
}

pub fn has_resource_recovery(
    store: &dyn StateStore,
    refs: &[ResourceRef],
) -> Result<bool, TargetError> {
    for reference in refs {
        for tag in ["preparation", "journal"] {
            if store
                .read(&resource_key(reference.destination(), tag))
                .map_err(store_failure)?
                .is_some()
            {
                return Ok(true);
            }
        }
    }
    Ok(false)
}

pub fn snapshots(
    store: &dyn StateStore,
    refs: &[ResourceRef],
    completed: &[Receipt],
) -> Result<Snapshots, TargetError> {
    let completed = completed
        .iter()
        .map(Receipt::resource)
        .collect::<HashSet<_>>();
    refs.iter()
        .filter(|reference| !completed.contains(reference))
        .map(|reference| {
            ResourceSnapshot::read(store, reference).map(|state| (reference.clone(), state))
        })
        .collect()
}

fn claim_key(reference: &ResourceRef, claim: &OwnedClaim) -> ClaimKey {
    (
        reference.destination().to_path_buf(),
        claim.claim_id().to_owned(),
    )
}

fn claims(snapshots: &Snapshots) -> ClaimMap<'_> {
    snapshots
        .iter()
        .flat_map(|(reference, state)| {
            state
                .receipt
                .iter()
                .flat_map(Receipt::claims)
                .map(|claim| (claim_key(reference, claim), claim))
        })
        .collect()
}

fn closure(
    roots: &BTreeSet<ClaimKey>,
    claims: &ClaimMap<'_>,
    revision_only: bool,
) -> Result<BTreeSet<ClaimKey>, TargetError> {
    let mut reached = roots.clone();
    let mut pending = roots.iter().rev().cloned().collect::<Vec<_>>();
    while let Some(key) = pending.pop() {
        let claim = claims.get(&key).ok_or_else(|| invalid_claim(&key.0))?;
        pending.extend(
            claim
                .requirements()
                .iter()
                .rev()
                .filter(|required| {
                    (!revision_only || !claim.stable_requirements().contains(required))
                        && reached.insert((*required).clone())
                })
                .cloned(),
        );
    }
    Ok(reached)
}

fn intact_claims(snapshots: &Snapshots, expected: &BTreeSet<ClaimKey>) -> Result<(), TargetError> {
    let mut by_path = HashMap::<&Path, HashSet<&str>>::new();
    for (path, id) in expected {
        by_path.entry(path).or_default().insert(id);
    }
    for (reference, state) in snapshots {
        let path = reference.destination();
        if let Some(ids) = by_path.get(path)
            && let Some(receipt) = &state.receipt
            && claim_observations(receipt, &state.revision).map_or(true, |items| {
                items.iter().any(|claim| {
                    ids.contains(claim.claim_id()) && claim.status() != EditStatus::Current
                })
            })
        {
            return Err(failure(
                ErrorCode::Modified,
                "Loadout activation requires intact owned content",
                path,
            ));
        }
    }
    Ok(())
}

pub fn settled_claims(
    index: &Index,
    target: &InstallationTarget,
    snapshots: &Snapshots,
    remaining: &[(ResourceRef, Vec<String>)],
    check_settled_state: bool,
) -> Result<BTreeSet<ClaimKey>, TargetError> {
    let active = generation_members(index.current());
    let held = members(remaining);
    let all = active.union(&held).cloned().collect::<BTreeSet<_>>();
    let by_key = claims(snapshots);
    let receipts = snapshots
        .iter()
        .map(|(reference, state)| (reference, state.receipt.as_ref()))
        .collect::<HashMap<_, _>>();
    if let Some(current) = index.current() {
        for (reference, ids) in current.membership() {
            let path = reference.destination();
            let receipt = receipts.get(reference).copied().flatten();
            require_receipt(target.store().as_ref(), reference, receipt)?;
            for id in ids {
                if by_key
                    .get(&(path.to_path_buf(), id.clone()))
                    .is_none_or(|claim| {
                        !in_scope(claim, index) || !matches_generation(claim, current)
                    })
                {
                    return Err(invalid_claim(path));
                }
            }
            if check_settled_state
                && receipt.into_iter().flat_map(Receipt::claims).any(|claim| {
                    claim.bundle_id() == index.bundle_id()
                        && !all.contains(&claim_key(reference, claim))
                })
            {
                return Err(invalid_claim(path));
            }
        }
    }
    if check_settled_state {
        intact_claims(snapshots, &all)?;
    }
    let live = closure(&active, &by_key, false)?;
    if let Some((path, _)) = live.difference(&active).next() {
        return Err(invalid_claim(path));
    }
    let dependencies = closure(&held, &by_key, false)?;
    if let Some((path, _)) = dependencies.difference(&all).next() {
        return Err(invalid_claim(path));
    }
    Ok(held.difference(&live).cloned().collect())
}

#[derive(Default)]
pub struct SourceClaims {
    pub(crate) retained: Membership,
    pub(crate) retirements: Membership,
    mutable_requirements: BTreeSet<ClaimKey>,
}

fn membership(keys: &BTreeSet<ClaimKey>, snapshots: &Snapshots) -> Membership {
    let mut ids = HashMap::<&Path, Vec<String>>::new();
    for (path, id) in keys {
        ids.entry(path).or_default().push(id.clone());
    }
    snapshots
        .iter()
        .filter_map(|(reference, _)| {
            ids.remove(reference.destination())
                .map(|ids| (reference.clone(), ids))
        })
        .collect()
}

fn scoped_claims<'a>(
    target: &InstallationTarget,
    record: Option<&'a IndexRecord>,
    snapshots: &'a Snapshots,
) -> Result<ClaimMap<'a>, TargetError> {
    let Some(record) = record else {
        return Ok(BTreeMap::new());
    };
    let refs = record.resources().into_iter().collect::<HashSet<_>>();
    let retained = record.loadout().map_or(&[][..], LoadoutIndex::retained);
    let mut recorded = BTreeMap::new();
    for (reference, state) in snapshots {
        if !refs.contains(reference) {
            continue;
        }
        if let Some(receipt) = &state.receipt {
            let mut owned = recorded_claims(record.index(), receipt, retained).peekable();
            if owned.peek().is_some() {
                require_authority(target.store().as_ref(), reference)?;
                recorded.extend(owned.map(|claim| (claim_key(reference, claim), claim)));
            }
        }
    }
    Ok(recorded)
}

fn source_retirements(
    identifier: &str,
    snapshots: &Snapshots,
    recorded: &ClaimMap<'_>,
    desired: &BTreeMap<ClaimKey, &RenderedArtifact>,
) -> Result<BTreeSet<ClaimKey>, TargetError> {
    let claims = claims(snapshots);
    let unmatched = claims
        .iter()
        .filter(|(key, _)| !recorded.contains_key(*key));
    let desired_paths = desired.keys().map(|(path, _)| path).collect::<HashSet<_>>();
    if let Some(((path, _), _)) = unmatched
        .clone()
        .find(|((path, _), claim)| desired_paths.contains(path) && claim.bundle_id() == identifier)
    {
        return Err(failure(ErrorCode::Conflict, SCOPE_OWNERSHIP, path));
    }
    let retirement_candidates = recorded
        .keys()
        .filter(|key| !desired.contains_key(*key))
        .cloned()
        .collect::<BTreeSet<_>>();
    if let Some((path, _)) = unmatched
        .flat_map(|(_, claim)| claim.requirements())
        .filter(|key| retirement_candidates.contains(*key))
        .min()
    {
        return Err(failure(
            ErrorCode::Conflict,
            "cannot retire an asset with an active reference",
            path,
        ));
    }
    Ok(retirement_candidates)
}

#[allow(clippy::too_many_arguments)]
pub fn source_claims(
    identifier: &str,
    target: &InstallationTarget,
    record: Option<&IndexRecord>,
    snapshots: &Snapshots,
    desired: &BTreeMap<ClaimKey, &RenderedArtifact>,
    requirements: &HashMap<String, Vec<ClaimKey>>,
    stable_requirements: &HashMap<String, Vec<ClaimKey>>,
    replace_modified: bool,
    previous: &[(ResourceRef, Vec<String>)],
) -> Result<SourceClaims, TargetError> {
    let recorded = scoped_claims(target, record, snapshots)?;
    let retirement_candidates = source_retirements(identifier, snapshots, &recorded, desired)?;
    let Some(record) = record else {
        return Ok(SourceClaims::default());
    };
    if record.loadout().is_some() && !record.index().incomplete() {
        settled_claims(record.index(), target, snapshots, previous, false)?;
    }
    let root = runtime_source(target);
    let runtime = recorded
        .iter()
        .filter(|(key, claim)| is_runtime(root.as_deref(), &key.0, claim))
        .map(|(key, _)| key.clone())
        .collect::<BTreeSet<_>>();
    let superseded = runtime
        .iter()
        .filter_map(|key| {
            let old = recorded.get(key)?;
            let artifact = desired.get(key)?;
            let next = requirements.get(artifact.id());
            let stable = stable_requirements.get(artifact.id());
            let removed = old
                .requirements()
                .iter()
                .filter(|edge| {
                    !next.is_some_and(|next| next.contains(edge))
                        || old.stable_requirements().contains(edge)
                            != stable.is_some_and(|stable| stable.contains(edge))
                })
                .cloned()
                .collect::<BTreeSet<_>>();
            Some((key, removed))
        })
        .collect::<BTreeMap<_, _>>();
    let mut held = members(previous);
    held.extend(
        runtime
            .iter()
            .filter(|key| !desired.contains_key(*key))
            .cloned(),
    );
    held.extend(
        superseded
            .iter()
            .filter(|(_, edges)| !edges.is_empty())
            .map(|(&key, _)| key.clone()),
    );
    let held_closure = closure(&held, &recorded, false)?;
    held = held_closure.intersection(&runtime).cloned().collect();
    let unheld = runtime.difference(&held).cloned().collect();
    let active_requirements = closure(&unheld, &recorded, true)?;
    let mutable = held_closure
        .union(&active_requirements)
        .filter(|key| !runtime.contains(*key))
        .cloned()
        .collect::<BTreeSet<_>>();
    let observed = snapshots
        .iter()
        .map(|(reference, state)| (reference.destination(), &state.revision))
        .collect::<HashMap<_, _>>();
    for key in &held {
        let Some(artifact) = desired.get(key) else {
            continue;
        };
        let path = &key.0;
        let installed = recorded.get(key).and_then(|old| old.installed());
        if !installed.is_some_and(|installed| {
            matches!(artifact.content(), Content::File(_) | Content::Tree(_))
                && desired_revision(artifact.content())
                    .is_ok_and(|desired| intact(&desired, installed))
                && (!replace_modified
                    || observed
                        .get(path.as_path())
                        .is_some_and(|actual| intact(actual, installed)))
        }) {
            return Err(failure(ErrorCode::Conflict, IMMUTABLE_RUNTIME, path));
        }
        if let Some((required, _)) = superseded
            .get(key)
            .and_then(|edges| edges.intersection(&mutable).next())
        {
            return Err(failure(
                ErrorCode::Unsupported,
                MUTABLE_REQUIREMENT,
                required,
            ));
        }
    }
    intact_claims(snapshots, &held)?;
    if let Some((path, _)) = mutable.iter().find(|key| !desired.contains_key(*key)) {
        return Err(failure(ErrorCode::Unsupported, MUTABLE_REQUIREMENT, path));
    }
    Ok(SourceClaims {
        retained: membership(&held, snapshots),
        retirements: membership(&(&retirement_candidates - &held), snapshots),
        mutable_requirements: mutable,
    })
}

fn same_required_payload(before: &OwnedClaim, after: &OwnedClaim) -> bool {
    before.installed() == after.installed()
        && before
            .selection()
            .map(crate::editors::OwnedSelection::installed)
            == after
                .selection()
                .map(crate::editors::OwnedSelection::installed)
        && before.requirements() == after.requirements()
        && before.stable_requirements() == after.stable_requirements()
        && before.schema_requirements() == after.schema_requirements()
}

pub fn protect_requirements(
    retention: &SourceClaims,
    plans: &[ResourcePlan],
) -> Result<(), TargetError> {
    for plan in plans {
        let Some(previous) = plan.previous() else {
            continue;
        };
        let reference = plan.resource();
        let required = previous
            .claims()
            .iter()
            .filter(|claim| {
                retention
                    .mutable_requirements
                    .contains(&claim_key(reference, claim))
            })
            .collect::<Vec<_>>();
        if required.is_empty() {
            continue;
        }
        if required.iter().any(|old| {
            plan.receipt()
                .claims()
                .iter()
                .find(|claim| claim.claim_id() == old.claim_id())
                .is_none_or(|new| !same_required_payload(old, new))
        }) || claim_observations(previous, plan.before()).map_or(true, |observations| {
            observations.iter().any(|item| {
                required
                    .iter()
                    .any(|claim| claim.claim_id() == item.claim_id())
                    && item.status() != EditStatus::Current
            })
        }) {
            return Err(failure(
                ErrorCode::Unsupported,
                MUTABLE_REQUIREMENT,
                reference.destination(),
            ));
        }
    }
    Ok(())
}
