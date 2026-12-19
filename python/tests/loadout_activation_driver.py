import json
import sys
from dataclasses import asdict
from pathlib import Path
from typing import TypedDict

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from flyrail import (
    Agent,
    Bundle,
    DirectoryStore,
    InstallationResult,
    LoadoutActivationObservation,
    LoadoutActivationToken,
    LoadoutLocation,
    Platform,
    TargetError,
    apply_loadout,
    apply_loadout_confirmation,
    discover_loadout,
    inspect_loadout,
    inspect_loadout_activation,
    preview_loadout,
    preview_loadout_confirmation,
    preview_loadout_removal,
    recover_loadout,
)


class LocationInput(TypedDict):
    root: str
    profile: str
    source_name: str
    source_path: str


class TokenInput(TypedDict):
    bundle_id: str
    context_digest: str
    activation_id: str


class Request(TypedDict):
    action: str
    bundle_id: str
    location: LocationInput
    store: str
    home: str
    bundle: str | None
    token: TokenInput | None
    fault: str | None


class ActivationFaultStore(DirectoryStore):
    def __init__(self, path: Path, fault: str | None) -> None:
        super().__init__(path)
        self.fault = fault
        self.retirements = 0

    def write(self, key: str, value: bytes, *, expected: bytes | None) -> bool:
        if self.fault == "final-index" and key.startswith("index/"):
            fields = json.loads(value)["fields"]
            index = fields["index"]["fields"]
            if not (index["pending"] or index["previous"] or index["residual"]) and (
                fields["phase"]["value"] in {"pending", "confirmed"}
            ):
                return False
        if self.fault == "second-retirement" and key.endswith("/preparation"):
            self.retirements += 1
            if self.retirements == 2:
                return False
        return super().write(key, value, expected=expected)


def _error(error: TargetError | None) -> dict[str, object] | None:
    if error is None:
        return None
    return {
        "code": error.code,
        "message": error.message,
        "path": None if error.path is None else error.path.as_posix(),
        "errno": error.errno,
    }


def run(request: Request) -> dict[str, object]:
    requested = request["location"]
    location = LoadoutLocation(
        Path(requested["root"]),
        requested["profile"],
        requested["source_name"],
        Path(requested["source_path"]),
    )
    bundle_id = request["bundle_id"]
    store = ActivationFaultStore(Path(request["store"]), request["fault"])
    action = request["action"]
    result: InstallationResult | None = None
    activation: LoadoutActivationObservation | None = None
    if action == "apply":
        bundle_path = request["bundle"]
        assert bundle_path is not None
        bundle = Bundle.from_directory(bundle_path)
        assert bundle.id == bundle_id
        discovered = discover_loadout(Path(request["home"]), env={})
        assert discovered.setup is not None, discovered.diagnostic
        destination = discovered.setup.select(location.source_name, (Agent.CLAUDE,))
        assert destination.location == location
        platform = {"darwin": Platform.MACOS, "linux": Platform.LINUX, "win32": Platform.WINDOWS}
        plan = preview_loadout(bundle, destination, store, platform=platform[sys.platform])
        result = apply_loadout(plan).lifecycle
    elif action == "remove":
        result = apply_loadout(preview_loadout_removal(bundle_id, location, store)).lifecycle
    elif action == "recover":
        result = recover_loadout(bundle_id, location, store).lifecycle
    elif action == "confirm":
        token_input = request["token"]
        assert token_input is not None
        token = LoadoutActivationToken(**token_input)
        confirmation = apply_loadout_confirmation(
            preview_loadout_confirmation(token, location, store)
        )
        result, activation = confirmation.lifecycle, confirmation.activation
    else:
        assert action == "inspect"
    source = inspect_loadout(bundle_id, location, store) if result is None else result.observation
    if activation is None:
        activation = inspect_loadout_activation(bundle_id, location, store)
    return {
        "status": None if result is None else result.status,
        "error": None if result is None else _error(result.error),
        "source": {
            "current": source.is_current,
            "pending": source.pending,
            "version": source.version,
        },
        "activation": {
            "phase": activation.phase,
            "token": None if activation.token is None else asdict(activation.token),
            "retained_assets": [path.as_posix() for path in activation.retained_assets],
            "error": _error(activation.error),
        },
    }


if __name__ == "__main__":
    json.dump(run(json.load(sys.stdin)), sys.stdout)
    sys.stdout.write("\n")
