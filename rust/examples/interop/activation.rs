use super::{MAX_PAYLOAD_SIZE, error_value};
use flyrail::{
    Agent, Bundle, DirectoryStore, LoadoutActivationToken, LoadoutDiscovery, LoadoutLocation,
    LoadoutOptions, Platform, StateStore, TargetError, apply_loadout, apply_loadout_confirmation,
    discover_loadout, inspect_loadout, inspect_loadout_activation, preview_loadout,
    preview_loadout_confirmation, preview_loadout_removal, recover_loadout,
    set_interop_test_cas_fault,
};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::io::{self, Read as _};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

fn field<'a>(input: &'a Value, key: &str) -> Result<&'a str, String> {
    input
        .get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| format!("missing {key}"))
}

fn location(input: &Value) -> Result<LoadoutLocation, String> {
    LoadoutLocation::new(
        PathBuf::from(field(input, "root")?),
        field(input, "profile")?.to_owned(),
        field(input, "source_name")?.to_owned(),
        PathBuf::from(field(input, "source_path")?),
    )
    .map_err(|error| error.to_string())
}

fn token(input: &Value) -> Result<LoadoutActivationToken, String> {
    LoadoutActivationToken::new(
        field(input, "bundle_id")?,
        field(input, "context_digest")?,
        field(input, "activation_id")?,
    )
    .map_err(|error| error.to_string())
}

fn diagnostic(error: Option<&TargetError>) -> Value {
    let mut value = error_value(error);
    if let Some(fields) = value.as_object_mut() {
        fields.insert(
            "errno".to_owned(),
            json!(error.and_then(TargetError::errno)),
        );
    }
    value
}

fn execute(input: &Value) -> Result<Value, String> {
    let id = field(input, "bundle_id")?;
    let selected = location(input.get("location").ok_or("missing location")?)?;
    let store: Arc<dyn StateStore> =
        Arc::new(DirectoryStore::new(field(input, "store")?).map_err(|error| error.to_string())?);
    match input.get("fault").and_then(Value::as_str) {
        Some("final-index") => {
            set_interop_test_cas_fault(String::from("index/"), String::new(), 1)?;
        }
        Some("second-retirement") => {
            set_interop_test_cas_fault(String::from("resource/"), String::from("/preparation"), 1)?;
        }
        None => {}
        Some(fault) => return Err(format!("unknown activation fault {fault}")),
    }
    let mut observation = None;
    let result = match field(input, "action")? {
        "apply" => {
            let bundle = Bundle::from_directory(field(input, "bundle")?)
                .map_err(|error| error.to_string())?;
            let LoadoutDiscovery::Available(setup) =
                discover_loadout(Path::new(field(input, "home")?), None, &BTreeMap::new())
                    .map_err(|error| error.to_string())?
            else {
                return Err(String::from("Loadout fixture discovery failed"));
            };
            let destination = setup
                .select(selected.source_name(), &[Agent::Claude], false)
                .map_err(|error| error.to_string())?;
            if destination.location() != selected || bundle.id() != id {
                return Err(String::from(
                    "Loadout fixture identity disagrees with request",
                ));
            }
            let platform = if cfg!(target_os = "macos") {
                Platform::Macos
            } else {
                Platform::Linux
            };
            let plan = preview_loadout(
                &bundle,
                &destination,
                Arc::clone(&store),
                LoadoutOptions::new(platform),
            )
            .map_err(|error| error.to_string())?;
            Some(apply_loadout(&plan, Duration::ZERO).lifecycle().clone())
        }
        "remove" => {
            let plan = preview_loadout_removal(id, &selected, Arc::clone(&store), false)
                .map_err(|error| error.to_string())?;
            Some(apply_loadout(&plan, Duration::ZERO).lifecycle().clone())
        }
        "recover" => Some(
            recover_loadout(id, &selected, Arc::clone(&store), Duration::ZERO)
                .map_err(|error| error.to_string())?
                .lifecycle()
                .clone(),
        ),
        "confirm" => {
            let token = token(input.get("token").ok_or("missing token")?)?;
            let plan = preview_loadout_confirmation(&token, &selected, Arc::clone(&store))
                .map_err(|error| error.to_string())?;
            let result = apply_loadout_confirmation(&plan, Duration::ZERO);
            observation = Some(result.activation().clone());
            Some(result.lifecycle().clone())
        }
        "inspect" => None,
        action => return Err(format!("unknown activation action {action}")),
    };
    let source = match &result {
        Some(result) => result.observation().clone(),
        None => {
            inspect_loadout(id, &selected, Arc::clone(&store)).map_err(|error| error.to_string())?
        }
    };
    let activation = match observation {
        Some(observation) => observation,
        None => {
            inspect_loadout_activation(id, &selected, store).map_err(|error| error.to_string())?
        }
    };
    let token = activation.token().map(|token| {
        json!({
            "bundle_id": token.bundle_id(),
            "context_digest": token.context_digest(),
            "activation_id": token.activation_id(),
        })
    });
    Ok(json!({
        "status": result.as_ref().map(|result| result.status().as_str()),
        "error": diagnostic(result.as_ref().and_then(|result| result.error())),
        "source": { "current": source.is_current(), "pending": source.pending(), "version": source.version() },
        "activation": {
            "phase": activation.phase().as_str(),
            "token": token,
            "retained_assets": activation.retained_assets(),
            "error": diagnostic(activation.error()),
        },
    }))
}

pub fn run() -> Result<(), String> {
    let mut input = Vec::new();
    io::stdin()
        .take(MAX_PAYLOAD_SIZE)
        .read_to_end(&mut input)
        .map_err(|error| error.to_string())?;
    let input = serde_json::from_slice(&input).map_err(|error| error.to_string())?;
    println!("{}", execute(&input)?);
    Ok(())
}
