import argparse
import hashlib
import json
import os
import platform
import re
import shutil
import stat
import subprocess
import tempfile
import tomllib
import unicodedata
from pathlib import Path

HARNESSES = ("claude", "codex", "cursor", "opencode", "pi")
SKILL = b"---\r\nname: review\r\ndescription: Check fixture\r\n---\r\n\r\nKeep {{literal}}.\r\n"
SKILL_ASSET = b"\x00\xff\x80\n"
MANIFEST = """# Owned by the fixture user
[[source]]
name = "local"
path = "."
use = ["instructions", "mcp", "skills", "hooks", "module-config"]

[claude]
instructions = ["local/welcome"]
hooks = ["local/welcome"]

[codex]
instructions = ["local/welcome"]
hooks = []

[cursor]
instructions = ["local/welcome"]
hooks = []

[opencode]
instructions = ["local/welcome"]

[pi]
instructions = ["local/welcome"]
"""
USER_HOOK = {
    "SessionStart": [
        {"hooks": [{"type": "command", "command": "echo fixture-user-hook"}]}
    ]
}
MCP = """# Owned by the fixture user
[user-local]
transport = "stdio"
command = "user-command"
"""
REGISTRY = "home/.config/loadout/config.toml"
SOURCE = "source space ü"
ZERO_TRANSACTION = "0" * 32
TRANSACTION_DIRECTORY = re.compile(
    r"((?:^|/)state/staging/[0-9a-f]{64}-)[0-9a-f]{32}(?=/|$)"
    r"|((?:^|/)\.flyrail-[0-9a-f]{64}-)[0-9a-f]{32}(?=\.txn(?:/|$))"
)
TOKEN = "FLYRAIL_INTEROP_TEST_TOKEN"
URL = "https://example.test/mcp"
LABEL = "Review changes with flyrail."
NATIVE = b"export default async function fixture() { return {}; }\n"
HANDLER = """import { readFileSync, writeFileSync } from 'node:fs';
const input = JSON.parse(readFileSync(0, 'utf8'));
writeFileSync(process.argv[2], JSON.stringify(input));
const response = input.event === 'before-tool'
  ? { version: 1, outcome: 'block', reason: 'review required' }
  : { version: 1, outcome: 'continue' };
process.stdout.write(JSON.stringify(response));
"""
SERVER = """import { readFileSync } from 'node:fs';
const request = JSON.parse(readFileSync(0, 'utf8'));
process.stdout.write(JSON.stringify({
  jsonrpc: '2.0', id: request.id, result: {
    protocolVersion: '2025-11-25', capabilities: {},
    serverInfo: { name: process.env.FLYRAIL_INTEROP_MCP_NAME, version: '1' }
  }
}) + String.fromCharCode(10));
"""
SKILL_LOCATIONS = (
    ".claude/skills",
    ".codex/skills",
    ".cursor/skills",
    ".config/opencode/skills",
    ".pi/agent/skills",
    ".agents/skills",
)
INSTRUCTIONS = (
    ".claude/CLAUDE.md",
    ".codex/AGENTS.md",
    ".cursor/rules/loadout.mdc",
    ".config/opencode/AGENTS.md",
    ".pi/agent/AGENTS.md",
)


def write(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    if isinstance(content, str):
        path.write_text(content, encoding="utf-8")
    else:
        path.write_bytes(content)


def dump(path, value):
    write(path, json.dumps(value, indent=2, ensure_ascii=False) + "\n")


def fixture(root):
    source = root / SOURCE
    write(root / REGISTRY, f"source = '{source}'\n")
    write(source / "loadout.toml", MANIFEST)
    write(source / "instructions/welcome.md", "Existing fixture instructions.\n")
    dump(source / "hooks/welcome.json", USER_HOOK)
    write(source / "mcp.toml", MCP)


def command_capture(command, request, cwd, name, evidence, env=None):
    dump(evidence / f"{name}.request.json", request)
    result = subprocess.run(
        command,
        input=json.dumps(request) + "\n",
        text=True,
        encoding="utf-8",
        capture_output=True,
        timeout=20,
        cwd=cwd,
        env=env,
        check=False,
    )
    write(evidence / f"{name}.stdout", result.stdout)
    write(evidence / f"{name}.stderr", result.stderr)
    write(evidence / f"{name}.status", f"{result.returncode}\n")
    assert result.returncode == 0, (name, result.returncode, result.stderr)
    assert result.stderr == "", (name, result.stderr)
    return json.loads(result.stdout)


def bundle_fixtures(root, node):
    def hook(event):
        return {
            "kind": "hook",
            "id": event,
            "event": event,
            "protocol_version": 1,
            "command": {
                "argv": [
                    node,
                    {"asset": "handler", "path": "handler.mjs"},
                    str(root / "canonical.json"),
                ]
            },
            "outcomes": ["block" if event == "before-tool" else "continue"],
        }

    def native(agent, destination):
        return {
            "kind": "native",
            "id": f"native-{agent}",
            "family": "hooks",
            "audience": {"agent": agent, "scope": "user"},
            "destination": destination,
            "content": {"kind": "file", "path": "native-fixture.mjs"},
        }

    handler = {"id": "handler", "family": "hooks", "path": "handler"}
    for bundle_id, events in (
        ("interop", ("before-tool", "session-start", "after-tool")),
        ("extra", ("prompt", "stop")),
    ):
        bundle = root / bundle_id
        assets = [handler]
        dependencies = [{"dependent": event, "required": "handler"} for event in events]
        artifacts = [hook(event) for event in events]
        write(bundle / "handler/handler.mjs", HANDLER)
        if bundle_id == "interop":
            artifacts += [
                {"kind": "instruction", "id": "guide", "text": LABEL},
                {"kind": "skill", "id": "skill", "name": "review", "path": "review"},
                {
                    "kind": "mcp",
                    "id": "stdio",
                    "name": "review-local",
                    "transport": {
                        "kind": "stdio",
                        "command": {
                            "argv": [
                                node,
                                {"asset": "server", "path": "server.mjs"},
                                "--fixture stdio",
                            ],
                            "env": {"FLYRAIL_INTEROP_MCP_NAME": "interop fixture"},
                        },
                    },
                },
                {
                    "kind": "mcp",
                    "id": "http",
                    "name": "review-http",
                    "transport": {
                        "kind": "http",
                        "url": URL,
                        "bearer_token_env": TOKEN,
                    },
                },
                native("opencode", ".config/opencode/plugins/native-fixture.mjs"),
                native("pi", ".pi/agent/extensions/native-fixture.mjs"),
            ]
            assets.append({"id": "server", "family": "mcp", "path": "server"})
            dependencies.append({"dependent": "stdio", "required": "server"})
            write(bundle / "review/SKILL.md", SKILL)
            write(bundle / "review/assets/sample.bin", SKILL_ASSET)
            write(bundle / "server/server.mjs", SERVER)
            write(bundle / "native-fixture.mjs", NATIVE)
        dump(
            bundle / "flyrail.json",
            {
                "schema_version": 2,
                "id": bundle_id,
                "version": "1",
                "artifacts": artifacts,
                "assets": assets,
                "dependencies": dependencies,
            },
        )


def flyrail_phase(mode, root, node):
    from flyrail import (
        Agent,
        Bundle,
        DirectoryStore,
        HookRuntime,
        HookShell,
        LoadoutLocation,
        OperationStatus,
        Platform,
        apply_loadout,
        discover_loadout,
        inspect_loadout,
        preview_loadout,
        preview_loadout_removal,
    )

    source = root / SOURCE
    store = DirectoryStore(root / "state")
    if mode == "remove":
        location = LoadoutLocation(source, "default", "local", source)
        for bundle_id in ("extra", "interop"):
            assert inspect_loadout(bundle_id, location, store).is_current
            removal = preview_loadout_removal(bundle_id, location, store)
            assert removal.applicable, removal.lifecycle
            result = apply_loadout(removal)
            assert (
                result.lifecycle.status is OperationStatus.APPLIED
                and result.sync_required
            ), result
        return

    settings = {
        "platform": Platform.MACOS if platform.system() == "Darwin" else Platform.LINUX,
        "hook_runtime": HookRuntime(node=Path(node), shell=HookShell.POSIX),
        "execution_root": root,
    }
    bundle_ids = ("interop",) if mode == "install-interop" else ("interop", "extra")
    for bundle_id in bundle_ids:
        bundle = Bundle.from_directory(root / bundle_id)
        agents = [
            Agent(agent)
            for agent in HARNESSES
            if bundle_id == "interop" or agent != "opencode"
        ]
        original = (source / "loadout.toml").read_bytes()
        for expected in (OperationStatus.APPLIED, OperationStatus.UNCHANGED):
            setup = discover_loadout(root / "home", env={}).setup
            assert setup is not None
            preview = preview_loadout(
                bundle, setup.select("local", agents), store, **settings
            )
            assert preview.applicable, (preview.diagnostic, preview.lifecycle.error)
            assert (source / "loadout.toml").read_bytes() == original
            result = apply_loadout(preview)
            assert result.lifecycle.status is expected, result
            if expected is OperationStatus.APPLIED:
                assert result.sync_required
                assert inspect_loadout(bundle.id, preview.location, store).is_current
                original = (source / "loadout.toml").read_bytes()


def loadout_phase(root, snapshot):
    from loadout import __version__
    from loadout.destinations import resolve_destination
    from loadout.emit import RenderContext, render_global
    from loadout.machine import registered_at
    from loadout.output import Copied, FrozenFile, Merged

    assert __version__ == "0.15.0", __version__
    home = root / "home"
    source = root / SOURCE

    def destination(template, label):
        path = resolve_destination(template, label, {"HOME": str(home)})
        assert path.resolve().is_relative_to(home), path
        return path

    def no_upstream(name):
        raise AssertionError(f"Fixture unexpectedly requested an upstream kit: {name}")

    context = RenderContext(
        destination=destination,
        upstream=no_upstream,
        registration=registered_at(source),
    )
    for path, output in render_global(source, context=context).items():
        relative = path.relative_to(home)
        if isinstance(output, Merged):
            content = output.document
        elif isinstance(output, Copied):
            content = output.read_bytes()
        elif isinstance(output, FrozenFile):
            content = output.content
        else:
            assert isinstance(output, str), output
            content = output
        write(snapshot / relative, content)
    print(
        "render_global outputs",
        *(
            sorted(
                str(x.relative_to(snapshot)) for x in snapshot.rglob("*") if x.is_file()
            )
        ),
        sep="\n",
    )


def verify_baseline(snapshot, *, installed):
    for path in INSTRUCTIONS:
        instructions = (snapshot / path).read_text()
        assert "Existing fixture instructions." in instructions, path
        if installed:
            assert instructions.count(LABEL) == 1 and instructions.index(
                LABEL
            ) > instructions.index("Existing fixture instructions."), path
    claude = json.loads((snapshot / ".claude/settings.json").read_text())
    assert claude["hooks"]["SessionStart"][0] == USER_HOOK["SessionStart"][0]


def verify_skills(snapshot):
    installed = {
        path for path in SKILL_LOCATIONS if (snapshot / path / "review").is_dir()
    }
    assert installed == set(SKILL_LOCATIONS) - {".agents/skills"}, installed
    for relative in installed:
        assert (snapshot / relative / "review/SKILL.md").read_bytes() == SKILL, relative
        assert (
            snapshot / relative / "review/assets/sample.bin"
        ).read_bytes() == SKILL_ASSET, relative


def verify_mcp(snapshot, node, root, evidence):
    claude = json.loads((snapshot / ".claude.json").read_text())["mcpServers"]
    codex = tomllib.loads((snapshot / ".codex/config.toml").read_text())["mcp_servers"]
    cursor = json.loads((snapshot / ".cursor/mcp.json").read_text())["mcpServers"]
    opencode = json.loads((snapshot / ".config/opencode/opencode.json").read_text())[
        "mcp"
    ]
    pi = json.loads((snapshot / ".pi/agent/mcp.json").read_text())["mcpServers"]
    for name, servers, header in (
        ("claude", claude, f"Bearer ${{{TOKEN}}}"),
        ("codex", codex, None),
        ("cursor", cursor, f"Bearer ${{env:{TOKEN}}}"),
        ("opencode", opencode, f"Bearer {{env:{TOKEN}}}"),
        ("pi", pi, f"Bearer ${{{TOKEN}}}"),
    ):
        assert set(servers) == {"user-local", "review-local", "review-http"}, name
        local, http = servers["review-local"], servers["review-http"]
        if name == "opencode":
            assert local["type"] == "local"
            argv = local["command"]
            environment = local["environment"]
        else:
            argv = [local["command"], *local["args"]]
            environment = local["env"]
        assert argv[0] == node and argv[2:] == ["--fixture stdio"], (name, argv)
        assert Path(argv[1]).read_bytes() == SERVER.encode(), (name, argv)
        assert environment == {"FLYRAIL_INTEROP_MCP_NAME": "interop fixture"}, name
        assert http["url"] == URL, name
        if header is None:
            assert http["bearer_token_env_var"] == TOKEN, name
        else:
            assert http["headers"] == {"Authorization": header}, name
    result = command_capture(
        [claude["review-local"]["command"], *claude["review-local"]["args"]],
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
        root,
        "mcp-initialize",
        evidence,
        env={"PATH": os.environ["PATH"], **claude["review-local"]["env"]},
    )
    assert result == {
        "jsonrpc": "2.0",
        "id": 1,
        "result": {
            "protocolVersion": "2025-11-25",
            "capabilities": {},
            "serverInfo": {"name": "interop fixture", "version": "1"},
        },
    }


def verify_hooks(snapshot, node, bun, root, evidence, repository, hook_tools):
    cases = json.loads((repository / "spec/fixtures/hooks.json").read_text())["cases"]
    configuration = {
        "claude": ".claude/settings.json",
        "codex": ".codex/hooks.json",
        "cursor": ".cursor/hooks.json",
        "opencode": ".config/opencode/plugins",
        "pi": ".pi/agent/extensions",
    }
    for agent in ("opencode", "pi"):
        assert (
            snapshot / configuration[agent] / "native-fixture.mjs"
        ).read_bytes() == NATIVE
    selected = [
        case
        for case in cases
        if case["host"] in HARNESSES
        and (
            case["event"] == "before-tool"
            and case["response"]["outcome"] == "block"
            or case["event"] != "before-tool"
            and case["response"]["outcome"] == "continue"
        )
    ]
    assert len(selected) == 23
    for case in selected:
        agent = case["host"]
        payload = case["native_input"]
        expected = case["expected"]
        event = case["native_event"]
        target = snapshot / configuration[agent]
        capture = root / "canonical.json"
        capture.unlink(missing_ok=True)
        env = {"PATH": os.environ["PATH"], "FLYRAIL_HOOK_TOOLS": str(hook_tools)}
        if agent in {"opencode", "pi"}:
            bundle_id = "extra" if case["event"] in {"prompt", "stop"} else "interop"
            [entry] = [
                module
                for module in target.glob("flyrail-*.ts")
                if f"/.flyrail-assets/{bundle_id}/" in module.read_text()
            ]
            output = case["native_output"]
            request = {
                "host": agent,
                "entry": str(entry),
                "event": event,
                "input": payload,
                "output": output,
                "context": {"cwd": str(root), "mode": "print", "hasUI": False},
            }
            command = [
                node if agent == "pi" else bun,
                str(repository / "python/tests/hook_host.mjs"),
            ]
        else:
            entries = json.loads(target.read_text())["hooks"][event]
            [registration] = [
                entry for entry in entries if ".flyrail-assets" in json.dumps(entry)
            ]
            if agent == "cursor":
                assert registration["type"] == "command", registration
                command = ["/bin/sh", "-c", registration["command"]]
            else:
                [registration] = registration["hooks"]
                assert registration["type"] == "command", registration
                command = (
                    [registration["command"], *registration["args"]]
                    if agent == "claude"
                    else ["/bin/sh", "-c", registration["command"]]
                )
            request = payload

        name = case["name"]
        actual = command_capture(command, request, root, name, evidence, env=env)
        if agent in {"pi", "opencode"}:
            assert event in actual["registered"], (agent, actual)
            actual = {key: actual[key] for key in expected}
        assert actual == expected, (agent, actual, expected)
        packet = json.loads(capture.read_text())
        assert packet["version"] == 1 and packet["event"] == case["event"], (
            agent,
            packet,
        )
        assert {key: packet.get(key) for key in case["canonical"]} == case[
            "canonical"
        ], (
            name,
            packet,
        )
        context = dict(case["context"])
        if agent in {"pi", "opencode"}:
            context["cwd"] = str(root)
        if agent == "pi":
            context.update(execution_mode="print", has_ui=False)
        assert packet["context"] == context, (name, packet)
        write(evidence / f"{name}.canonical.json", capture.read_bytes())
        print(
            f"{name}: rendered registration ran handler and returned expected native response"
        )


def verify_removal(baseline, after):
    before_paths = {
        path.relative_to(baseline) for path in baseline.rglob("*") if path.is_file()
    }
    after_paths = {
        path.relative_to(after) for path in after.rglob("*") if path.is_file()
    }
    assert before_paths == after_paths, (before_paths, after_paths)
    for relative in before_paths:
        assert (baseline / relative).read_bytes() == (after / relative).read_bytes(), (
            relative
        )


def producer_command(producer, repository, root):
    test = "TestLoadoutInteropProducer"
    if producer == "go":
        return [
            "just",
            "--command",
            "go",
            "test",
            "./flyrail",
            "-run",
            f"^{test}$",
            "-count=1",
            "-v",
        ], repository / "go"
    if producer == "rust":
        return [
            "just",
            "--command",
            "cargo",
            "test",
            "--test",
            "loadout_interop",
            "--",
            "--ignored",
            "--nocapture",
        ], repository / "rust"
    swift = ["swift", "test"]
    if os.environ.get("FLYRAIL_SWIFT_DISABLE_SANDBOX") == "1":
        swift.append("--disable-sandbox")
    for flag, name in (
        ("--scratch-path", "swift-build"),
        ("--cache-path", "swift-cache"),
        ("--config-path", "swift-config"),
        ("--security-path", "swift-security"),
    ):
        swift.extend([flag, str(root / name)])
    return [
        *swift,
        "-Xswiftc",
        "-warnings-as-errors",
        "--filter",
        "loadoutInteropProducer",
    ], repository


def run_producer(producer, args, repository, loadout, evidence, node, bun):
    evidence.mkdir(parents=True, exist_ok=False)
    flyrail_python = args.flyrail_python or repository / "python/.venv/bin/python"
    loadout_python = args.loadout_python or loadout / ".venv/bin/python"
    hook_tools = args.hook_tools or repository / ".cache/hook-tooling"

    with tempfile.TemporaryDirectory(prefix="fixture-", dir=evidence) as workspace:
        root = Path(workspace).resolve()
        fixture(root)
        bundle_fixtures(root, node)

        def phase(mode, label, producer=producer, flyrail=repository):
            consumer = mode == "render"
            env = {
                "PATH": os.environ["PATH"],
                "PYTHONPATH": str(
                    loadout / "src" if consumer else flyrail / "python/src"
                ),
                "PYTHONDONTWRITEBYTECODE": "1",
            }
            cwd = root
            timeout = 120
            if consumer or producer == "python":
                command = [
                    str(loadout_python if consumer else flyrail_python),
                    str(Path(__file__).resolve()),
                    "--repository",
                    str(repository),
                    "--loadout",
                    str(loadout),
                    "--evidence",
                    str(evidence),
                    "--phase",
                    mode,
                    "--root",
                    str(root),
                    "--snapshot",
                    str(evidence / label),
                ]
            else:
                command, cwd = producer_command(producer, repository, root)
                command = ["timeout", "600", *command]
                timeout = 615
                temporary = root / "tmp"
                temporary.mkdir(exist_ok=True)
                env = {
                    **os.environ,
                    "TMPDIR": str(temporary),
                    "FLYRAIL_LOADOUT_INTEROP_ROOT": str(root),
                    "FLYRAIL_LOADOUT_INTEROP_NODE": node,
                    "FLYRAIL_LOADOUT_INTEROP_PHASE": mode,
                    "FLYRAIL_LOADOUT_INTEROP_SOURCE": str(root / SOURCE),
                }
            outcome = subprocess.run(
                command,
                env=env,
                text=True,
                encoding="utf-8",
                capture_output=True,
                timeout=timeout,
                cwd=cwd,
                check=False,
            )
            write(evidence / f"{label}.stdout", outcome.stdout)
            write(evidence / f"{label}.stderr", outcome.stderr)
            write(evidence / f"{label}.status", f"{outcome.returncode}\n")
            assert outcome.returncode == 0, (
                producer,
                mode,
                outcome.stdout,
                outcome.stderr,
            )
            print(outcome.stdout, end="", flush=True)

        phase("render", "baseline")
        verify_baseline(evidence / "baseline", installed=False)
        if args.upgrade_from:
            legacy = args.upgrade_from.resolve()
            phase("install", "legacy-removable", "python", legacy)
            phase("remove", "legacy-remove")
            assert (root / SOURCE / "loadout.toml").read_text() == MANIFEST
            phase("install-interop", "legacy-install", "python", legacy)
            policy = tomllib.loads((root / SOURCE / "loadout.toml").read_text())
            assert "agents" in policy["skills"]["review"], policy
        phase("install", "install")
        phase("render", "installed")
        installed = evidence / "installed"
        verify_baseline(installed, installed=True)
        verify_skills(installed)
        verify_mcp(installed, node, root, evidence)
        verify_hooks(
            installed, node, bun, root, evidence, repository, hook_tools.resolve()
        )
        registration = root / REGISTRY
        write(registration, "source = '~/absent'\n")
        shutil.rmtree(root / "interop")
        shutil.rmtree(root / "extra")
        phase("remove", "remove")
        source = root / SOURCE
        assert (source / "loadout.toml").read_text() == MANIFEST
        assert (source / "mcp.toml").read_text() == MCP
        phase("render", "removed")
        verify_removal(evidence / "baseline", evidence / "removed")
        print(
            f"{producer}: source removal restored every rendered destination and byte to baseline"
        )

    assert not root.exists(), root


def canonical_state(value):
    return (
        json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
        + "\n"
    ).encode()


def activation_key(bundle_id, location):
    pairs = sorted(
        {
            "destination": "loadout",
            "root": location["root"],
            "profile": location["profile"],
            "source-name": location["source_name"],
            "source-path": location["source_path"],
        }.items()
    )
    return f"index/{bundle_id}/{hashlib.sha256(canonical_state(pairs)).hexdigest()}"


def activation_fixture(repository):
    path = repository / "spec/fixtures/loadout-activation.json"
    fixture = json.loads(path.read_bytes())
    assert fixture["schema_version"] == 1, path
    records = fixture["records"]
    assert len({vector["name"] for vector in records}) == len(records), path
    for vector in records:
        if vector["decode"] is not None:
            raw = vector["utf8"].encode()
            record = json.loads(raw)
            assert (
                raw == canonical_state(record) and record["type"] == vector["decode"]
            ), vector
            index = record if record["type"] == "Index" else record["fields"]["index"]
            fields = index["fields"]
            matches = (
                vector["key"]
                == f"index/{fields['bundle_id']}/{fields['context_digest']}"
            )
            assert matches == (vector["error"] is None), vector
        if vector["error"] is not None:
            assert vector["error"] in fixture["diagnostics"], vector
    scenarios = fixture["scenarios"]
    assert len({case["name"] for case in scenarios}) == len(scenarios), path
    fault_actions = {
        "final-index": {"apply", "confirm"},
        "second-retirement": {"apply", "confirm"},
    }
    for case in scenarios:
        tokens = set()
        generations = set()
        server_names = case.get("server_names", {})
        assert server_names.keys() <= fixture["bundle_versions"].keys(), case["name"]
        assert len(set(server_names.values())) == len(server_names), case["name"]
        for step in case["steps"]:
            if "token" in step:
                assert step["token"] in tokens, (case["name"], step)
            if "bundle" in step:
                assert step["bundle"] in fixture["bundle_versions"], step
            if "asset" in step:
                assert step["asset"] in fixture["assets"], step
            fault = step.get("fault")
            if fault is not None:
                assert step["action"] in fault_actions.get(fault, ()), step
            assert step.get("same") in (None, "all", "resources", "mcp"), step
            if "expect" in step:
                expect = step["expect"]
                retained = set(expect["retained"])
                retired = set(expect.get("retired", []))
                stored_retained = set(expect.get("stored_retained", expect["retained"]))
                assert not retained & retired, step
                assert retained <= stored_retained <= retained | retired, step
                if expect["phase"] != "cleanup-pending":
                    assert stored_retained == retained, step
                assert (
                    stored_retained | retired | set(expect["assets"])
                    <= fixture["assets"].keys()
                ), step
                if expect["source"] == "incomplete":
                    assert expect["phase"] == "pending", step
                    pending = expect["pending"]
                    assert pending in fixture["bundle_versions"], step
                    current = expect.get("current")
                    assert current is None or current in generations, step
                    previous = expect.get("previous", [])
                    assert set(previous) <= generations, step
                    assert current is None or (previous and current == previous[0]), (
                        step
                    )
                    assert set(expect.get("residual", [])) <= fixture[
                        "assets"
                    ].keys() | {"source"}, step
                    assert set(expect.get("unpublished", [])) < {
                        pending,
                        "common",
                        "source",
                    }, step
                    assert (
                        "published" not in expect or expect["published"] in generations
                    ), step
                    generations.add(pending)
                else:
                    assert not expect.keys() & {
                        "current",
                        "previous",
                        "pending",
                        "residual",
                        "unpublished",
                        "published",
                    }, step
                    if expect["source"] is not None:
                        assert expect["source"] in fixture["bundle_versions"], step
                        generations.add(expect["source"])
                if expect["phase"] != "untracked":
                    assert expect.get("nonce", expect["token"]), step
                for error in (expect["error"], expect["activation_error"]):
                    label = error[0] if isinstance(error, list) else error
                    assert label is None or label in fixture["diagnostics"], step
                if expect["token"] is not None:
                    tokens.add(expect["token"])
    return fixture


def activation_driver(argument):
    name, separator, encoded = argument.partition("=")
    try:
        command = json.loads(encoded)
    except ValueError:
        command = None
    if (
        not separator
        or not re.fullmatch(r"[a-z][a-z0-9-]*", name)
        or not isinstance(command, list)
        or not command
        or not all(isinstance(item, str) and item for item in command)
    ):
        raise argparse.ArgumentTypeError(
            "expected NAME=JSON_ARGV with a nonempty command"
        )
    return name, command


def activation_server_name(fixture, version):
    return fixture.get("server_names", {}).get(
        version, fixture["bundle_manifest"]["artifacts"][0]["name"]
    )


def seed_activation(root, fixture):
    for relative, content in fixture["files"].items():
        write(root / relative, content)
    for version, files in fixture["bundle_versions"].items():
        bundle = root / "bundles" / version
        manifest = fixture["bundle_manifest"]
        [server] = manifest["artifacts"]
        dump(
            bundle / "flyrail.json",
            {
                **manifest,
                "version": version,
                "artifacts": [
                    {**server, "name": activation_server_name(fixture, version)}
                ],
            },
        )
        for relative, text in files.items():
            write(bundle / relative, text)
    for asset in fixture["assets"].values():
        path = root / asset["path"]
        if "file" not in asset and path.is_file():
            path.chmod(asset["mode"])


def activation_state(root):
    return {
        path.name.replace("~", "/"): path.read_bytes()
        for path in sorted((root / "state/records").glob("*"))
        if not path.name.startswith(".")
    }


def arrange_activation(step, root, fixture, index_key, altered):
    action = step["action"]
    if action == "legacy-index":
        path = root / "state/records" / index_key.replace("/", "~")
        wrapper = json.loads(path.read_bytes())
        assert wrapper["type"] == "LoadoutIndex" and not wrapper["fields"]["retained"]
        write(path, canonical_state(wrapper["fields"]["index"]))
    elif action == "remove-inputs":
        (root / REGISTRY).unlink()
        shutil.rmtree(root / "bundles")
    else:
        name = step["asset"]
        asset = fixture["assets"][name]
        directory = root / asset["path"]
        file = directory / asset["file"] if "file" in asset else directory
        if action == "modify-asset":
            altered[name] = step["text"]
            write(file, altered[name])
        elif action == "restore-asset":
            write(file, asset["text"])
            del altered[name]
        else:
            assert action == "remove-receipt", step
            [key] = [
                key
                for key, value in activation_state(root).items()
                if key.endswith("/receipt")
                and json.loads(value)["fields"]["resource"]["fields"]["destination"][
                    "path"
                ]
                == directory.as_posix()
            ]
            (root / "state/records" / key.replace("/", "~")).unlink()


def activation_error(value, fixture, root, key):
    if value is None:
        return None
    name, asset = value if isinstance(value, list) else (value, None)
    error = fixture["diagnostics"][name].copy()
    destination = root / fixture["assets"][asset]["path"] if asset else None
    preparation_key = (
        activation_resource_key(destination, "preparation") if destination else None
    )
    error["message"] = error["message"].format(
        index_key=key, preparation_key=preparation_key
    )
    if error["path"] == "{store}":
        error["path"] = (root / "state").as_posix()
    elif error["path"] == "{asset}":
        error["path"] = destination.as_posix()
    return error


def activation_resource_key(path, record):
    portable = unicodedata.normalize("NFC", path.as_posix().casefold())
    return f"resource/{hashlib.sha256(portable.encode()).hexdigest()}/{record}"


def activation_claim(path, server_name):
    selector = [
        "array",
        [["array", [["string", "key"], ["string", server_name]]]],
    ]
    semantic = [
        "array",
        [
            ["string", path.as_posix()],
            ["string", "structured" if server_name is not None else "tree"],
            selector if server_name is not None else ["null"],
        ],
    ]
    claim_id = hashlib.sha256(
        b"flyrail-claim-v1\0" + canonical_state(semantic)[:-1]
    ).hexdigest()
    ref = {
        "type": "ResourceRef",
        "fields": {
            "destination": {"path": path.as_posix()},
            "kind": {
                "enum": "ResourceKind",
                "value": "document" if server_name is not None else "tree",
            },
            "schema_version": 2,
        },
    }
    return [ref, [claim_id]]


def activation_receipt(path, pair, state):
    authority = state[activation_resource_key(path, "authority")]
    assert authority == canonical_state(pair[0]), (path, authority)
    raw = state.get(activation_resource_key(path, "receipt"))
    if raw is None:
        return None
    receipt = json.loads(raw)
    assert canonical_state(receipt) == raw and receipt["type"] == "Receipt", receipt
    assert receipt["fields"]["resource"] == pair[0], receipt
    return receipt["fields"]["claims"]


def member_destination(pair):
    return pair[0]["fields"]["destination"]["path"].encode()


def verify_activation_index(
    expect, state, root, fixture, key, admission_ids, generations
):
    raw = state.get(key)
    if raw is None:
        assert expect["phase"] == "untracked" and expect["source"] is None, expect
        return None
    record = json.loads(raw)
    assert canonical_state(record) == raw, record
    _, bundle_id, context = key.split("/")
    alias = expect.get("nonce", expect["token"])
    if expect["phase"] == "untracked":
        assert record["type"] == "Index", record
        index = record
    else:
        fields = record["fields"]
        nonce = fields["activation_id"]
        assert re.fullmatch(r"[0-9a-f]{32}", nonce), record
        if alias not in admission_ids:
            assert nonce not in admission_ids.values(), (alias, nonce)
            admission_ids[alias] = nonce
        assert admission_ids[alias] == nonce, (alias, nonce)
        index = fields["index"]
        assert record == {
            "type": "LoadoutIndex",
            "fields": {
                "index": index,
                "activation_id": nonce,
                "phase": {"enum": "LoadoutActivationPhase", "value": expect["phase"]},
                "retained": fields["retained"],
                "schema_version": 1,
            },
        }, record

    paths = {name: root / asset["path"] for name, asset in fixture["assets"].items()}
    paths["source"] = root / fixture["location"]["source_path"] / "mcp.toml"

    def member(name, version=None):
        server = activation_server_name(fixture, version) if name == "source" else None
        return activation_claim(paths[name], server)

    def ownership(pair, claims):
        if claims:
            [owned] = claims
            assert owned["type"] == "OwnedClaim", owned
            claim = owned["fields"]
            assert claim["claim_id"] in pair[1] and claim["bundle_id"] == bundle_id, (
                owned
            )
            assert claim["artifact_id"].startswith(context[:32] + "-"), owned
            return claim
        return None

    def attribution(claim):
        return tuple(
            claim[field] for field in ("version", "bundle_digest", "render_digest")
        )

    def generation(version, unpublished=(), published=None):
        if version is None:
            return None
        members = []
        digests = set()
        for name in (version, "common", "source"):
            pair = member(name, version)
            members.append(pair)
            if name in unpublished:
                if name == "source" and published is not None:
                    existing = member(name, published)
                    claim = ownership(
                        existing, activation_receipt(paths[name], existing, state)
                    )
                    assert claim is not None, (version, name)
                    assert attribution(claim) == attribution(
                        generations[published]["fields"]
                    ), claim
                else:
                    assert activation_receipt(paths[name], pair, state) is None, (
                        version,
                        name,
                    )
                continue
            claim = ownership(pair, activation_receipt(paths[name], pair, state))
            assert claim is not None and claim["version"] == version, (
                version,
                name,
                claim,
            )
            digests.add(attribution(claim)[1:])
        [(bundle_digest, render_digest)] = digests
        assert all(
            re.fullmatch(r"[0-9a-f]{64}", digest)
            for digest in (bundle_digest, render_digest)
        ), digests
        observed = {
            "type": "Generation",
            "fields": {
                "version": version,
                "bundle_digest": bundle_digest,
                "render_digest": render_digest,
                "membership": sorted(members, key=member_destination),
            },
        }
        assert generations.setdefault(version, observed) == observed, observed
        return observed

    def carry_forward(versions):
        if not versions:
            return None
        anchor = generations[versions[0]]["fields"]
        members = {
            ref["fields"]["destination"]["path"]: (ref, set(ids))
            for ref, ids in anchor["membership"]
        }
        for path, (ref, ids) in members.items():
            assert activation_receipt(Path(path), (ref, ids), state) is not None, ref
        for version in versions[1:]:
            carried = generations[version]["fields"]
            for pair in carried["membership"]:
                path = pair[0]["fields"]["destination"]["path"]
                ref, ids = members.setdefault(path, (pair[0], set()))
                assert ref == pair[0], pair
                added = set(pair[1]) - ids
                if added:
                    claim = ownership(pair, activation_receipt(Path(path), pair, state))
                    assert claim is not None and {claim["claim_id"]} == added, pair
                    assert attribution(claim) == attribution(carried), claim
                    ids.update(added)
        return {
            "type": "Generation",
            "fields": {
                **anchor,
                "membership": [
                    [ref, sorted(ids)] for _, (ref, ids) in sorted(members.items())
                ],
            },
        }

    version = expect["source"]
    current_version = expect.get("current")
    current = (
        generations[current_version]
        if current_version is not None
        else generation(None if version == "incomplete" else version)
    )
    pending = generation(
        expect.get("pending"), expect.get("unpublished", ()), expect.get("published")
    )
    previous = carry_forward(expect.get("previous", ()))
    if "residual" in expect:
        residual = [member(name)[0] for name in expect["residual"]]
    else:
        residual = (
            []
            if pending is None
            else [pair[0] for pair in pending["fields"]["membership"]]
        )
    expected_fields = {
        "bundle_id": bundle_id,
        "context_digest": context,
        "current": current,
        "pending": pending,
        "previous": previous,
        "residual": residual,
        "schema_version": 2,
    }
    assert index.keys() == {"type", "fields"} and index["type"] == "Index", index
    assert index["fields"].keys() == expected_fields.keys(), index
    for field, value in expected_fields.items():
        assert index["fields"][field] == value, (field, index["fields"][field], value)
    if alias is None:
        return None

    retained = []
    retired = expect.get("retired", [])
    stored_retained = expect.get("stored_retained", expect["retained"])
    for name in expect["retained"] + retired:
        pair = member(name)
        claims = activation_receipt(paths[name], pair, state)
        owned = ownership(pair, claims)
        if name in retired:
            assert claims == [], (name, claims)
        elif expect["activation_error"] == ["missing-receipt", name]:
            assert claims is None, (name, claims)
        else:
            assert owned is not None, (name, claims)
        if name in stored_retained:
            retained.append(pair)
    assert fields["retained"] == sorted(retained, key=member_destination), record
    if expect["token"] is None:
        return None
    assert expect["token"] == alias, expect
    return {
        "bundle_id": bundle_id,
        "context_digest": context,
        "activation_id": admission_ids[alias],
    }


def verify_activation(
    step, result, state, root, fixture, key, tokens, admission_ids, altered, generations
):
    expect = step["expect"]
    assert result.keys() == {"status", "error", "source", "activation"}, result
    assert result["status"] == expect["status"], (step, result)
    assert result["error"] == activation_error(expect["error"], fixture, root, key), (
        step,
        result,
    )
    version = expect["source"]
    assert result["source"] == {
        "current": version not in (None, "incomplete"),
        "pending": version == "incomplete",
        "version": expect.get("current") if version == "incomplete" else version,
    }, (step, result)

    actual = result["activation"]
    assert actual.keys() == {"phase", "token", "retained_assets", "error"}, actual
    assert actual["phase"] == expect["phase"], (step, result)
    assert actual["error"] == activation_error(
        expect["activation_error"], fixture, root, key
    ), (step, result)
    retained = sorted(
        (root / fixture["assets"][item]["path"]).as_posix()
        for item in expect["retained"]
    )
    assert actual["retained_assets"] == retained, (step, result)
    token = verify_activation_index(
        expect, state, root, fixture, key, admission_ids, generations
    )
    assert actual["token"] == token, (step, result)
    if token is not None:
        tokens[expect["token"]] = actual["token"]

    files = {}
    for name, asset in fixture["assets"].items():
        path = root / asset["path"]
        if name not in expect["assets"]:
            assert not path.exists(), (name, path)
            continue
        file = path / asset["file"] if "file" in asset else path
        mode = stat.S_IMODE(file.stat().st_mode)
        expected = altered.get(name, asset["text"]).encode()
        assert file.read_bytes() == expected and mode == asset["mode"], (
            name,
            file,
            mode,
        )
        files[name] = (mode, expected.hex())

    source = root / fixture["location"]["source_path"] / "mcp.toml"
    baseline = fixture["files"][source.relative_to(root).as_posix()]
    mcp = source.read_text(encoding="utf-8")
    published = (
        expect.get("published", expect.get("pending"))
        if version == "incomplete"
        else version
    )
    if published is None:
        assert mcp == baseline, mcp
    else:
        servers = tomllib.loads(mcp)
        server_name = activation_server_name(fixture, published)
        assert servers.keys() == {"user", server_name}, mcp
        assert servers["user"] == tomllib.loads(baseline)["user"], mcp
        server = fixture["assets"][published]
        assert servers[server_name]["args"] == [
            (root / server["path"] / server["file"]).as_posix()
        ], mcp
    return {"files": files, "mcp": mcp}


def comparable_activation_state(state, nonces):
    normalized = {}
    for key, data in state.items():
        value = json.loads(data)
        assert canonical_state(value) == data, key
        pending = [value]
        while pending:
            item = pending.pop()
            if isinstance(item, list):
                pending.extend(item)
            if not isinstance(item, dict):
                continue
            if item.keys() == {"path"}:
                item["path"] = TRANSACTION_DIRECTORY.sub(
                    rf"\g<1>\g<2>{ZERO_TRANSACTION}", item["path"]
                )
            if item.get("type") == "LoadoutIndex":
                fields = item["fields"]
                nonce = fields["activation_id"]
                fields["activation_id"] = nonces.setdefault(
                    nonce, f"{len(nonces):032x}"
                )
            if item.get("type") in {"Node", "Ancestor"}:
                item["fields"].update(
                    device=0, inode=0, uid=0, gid=0, security={"bytes": ""}
                )
            if item.get("type") in {"Receipt", "Preparation"}:
                item["fields"]["transaction_id"] = ZERO_TRANSACTION
            pending.extend(item.values())
        normalized[key] = canonical_state(value).decode()
    return normalized


def run_activation_case(case, fixture, root, output, repository, drivers, *, compare):
    fixture = {**fixture, "server_names": case.get("server_names", {})}
    seed_activation(root, fixture)
    location = {
        **fixture["location"],
        **{
            name: (root / fixture["location"][name]).as_posix()
            for name in ("root", "source_path")
        },
    }
    bundle_id = fixture["bundle_manifest"]["id"]
    key = activation_key(bundle_id, location)
    mcp = Path(location["source_path"]) / "mcp.toml"
    temporary = root / "tmp"
    temporary.mkdir()
    env = {
        **os.environ,
        "PYTHONDONTWRITEBYTECODE": "1",
        "TMPDIR": str(temporary),
        "TMP": str(temporary),
        "TEMP": str(temporary),
    }
    tokens, admission_ids, altered, nonces, generations = {}, {}, {}, {}, {}
    driver_index = 0
    output.mkdir(parents=True)
    records = []
    for number, step in enumerate(case["steps"], start=1):
        if "expect" not in step:
            arrange_activation(step, root, fixture, key, altered)
            continue
        name, command = drivers[driver_index % len(drivers)]
        driver_index += 1
        label = f"{number:02d}-{name}-{step['action']}"
        request = {
            "action": step["action"],
            "bundle_id": bundle_id,
            "location": location,
            "store": (root / "state").as_posix(),
            "home": (root / "home").as_posix(),
            "bundle": (root / "bundles" / step["bundle"]).as_posix()
            if "bundle" in step
            else None,
            "token": tokens[step["token"]] if "token" in step else None,
            "fault": step.get("fault"),
        }
        dump(output / f"{label}.request.json", request)
        state_before = activation_state(root)
        mcp_before = mcp.read_bytes()
        outcome = subprocess.run(
            command,
            input=canonical_state(request),
            capture_output=True,
            cwd=repository,
            env=env,
            timeout=60,
            check=False,
        )
        write(output / f"{label}.stderr", outcome.stderr)
        write(output / f"{label}.response.json", outcome.stdout)
        assert outcome.returncode == 0, (label, outcome.returncode, outcome.stderr)
        assert outcome.stdout.endswith(b"\n") and outcome.stdout.count(b"\n") == 1, (
            label
        )
        result = json.loads(outcome.stdout)
        state = activation_state(root)
        dump(
            output / f"{label}.state.json",
            {key: data.hex() for key, data in state.items()},
        )
        same = step.get("same")
        if same == "all":
            assert state == state_before, label
        elif same == "resources":
            assert {k: v for k, v in state.items() if not k.startswith("index/")} == {
                k: v for k, v in state_before.items() if not k.startswith("index/")
            }, label
        if same is not None:
            assert mcp.read_bytes() == mcp_before, label
        files = verify_activation(
            step,
            result,
            state,
            root,
            fixture,
            key,
            tokens,
            admission_ids,
            altered,
            generations,
        )
        if compare:
            records.append((files, comparable_activation_state(state, nonces)))
    print(
        f"{case['name']}: {driver_index} operations passed ({', '.join(name for name, _ in drivers)})"
    )
    return records


def run_activation(args, repository, fixture):
    evidence = args.evidence.resolve()
    evidence.mkdir(parents=True, exist_ok=False)
    cases = [
        case
        for case in fixture["scenarios"]
        if not args.activation_case or case["name"] in args.activation_case
    ]
    if args.activation_case and {case["name"] for case in cases} != set(
        args.activation_case
    ):
        raise SystemExit("unknown activation scenario")
    drivers = args.activation_driver
    compare = args.activation_mode == "compare"
    lanes = (
        [(name, [(name, command)]) for name, command in drivers]
        if compare
        else [("handoff", drivers)]
    )
    with tempfile.TemporaryDirectory(prefix="workspace-", dir=evidence) as workspace:
        root = Path(workspace).resolve() / "fixture"
        for case in cases:
            results = []
            for name, lane in lanes:
                root.mkdir()
                results.append(
                    run_activation_case(
                        case,
                        fixture,
                        root,
                        evidence / case["name"] / name,
                        repository,
                        lane,
                        compare=compare,
                    )
                )
                shutil.rmtree(root)
            if compare:
                assert all(record == results[0] for record in results), (
                    case["name"],
                    "state differs",
                )
    if compare:
        print(
            f"Normalized state and payload bytes agree across {len(drivers)} driver(s)"
        )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--repository", type=Path, default=Path(__file__).resolve().parents[1]
    )
    parser.add_argument("--loadout", type=Path)
    parser.add_argument("--evidence", type=Path)
    parser.add_argument(
        "--producer",
        action="append",
        choices=["python", "go", "rust", "swift"],
        help="Flyrail producer to verify. Repeat for multiple producers. Defaults to Python.",
    )
    parser.add_argument("--phase", choices=["install", "install-interop", "render", "remove"])
    parser.add_argument("--root", type=Path)
    parser.add_argument("--snapshot", type=Path)
    parser.add_argument("--flyrail-python", type=Path)
    parser.add_argument("--loadout-python", type=Path)
    parser.add_argument("--hook-tools", type=Path)
    parser.add_argument(
        "--upgrade-from",
        type=Path,
        help="Older Flyrail checkout whose Python producer installs first.",
    )
    parser.add_argument("--check-activation-fixture", action="store_true")
    parser.add_argument("--activation-driver", type=activation_driver, action="append")
    parser.add_argument("--activation-case", action="append")
    parser.add_argument(
        "--activation-mode", choices=["handoff", "compare"], default="handoff"
    )
    args = parser.parse_args()
    repository = args.repository.resolve()
    if args.check_activation_fixture or args.activation_driver:
        vectors = activation_fixture(repository)
        if args.check_activation_fixture:
            print(
                f"Checked {len(vectors['records'])} activation state vectors and {len(vectors['scenarios'])} scenarios"
            )
        if args.activation_driver:
            if not args.evidence:
                parser.error("--activation-driver requires --evidence")
            names = [name for name, _ in args.activation_driver]
            if len(names) != len(set(names)):
                parser.error("provide each activation driver once")
            run_activation(args, repository, vectors)
        return
    if not args.loadout or not args.evidence:
        parser.error("the renderer check requires --loadout and --evidence")
    loadout = args.loadout.resolve()
    evidence = args.evidence.resolve()
    node = shutil.which("node")
    bun = shutil.which("bun")
    assert node and bun
    if args.phase == "render":
        loadout_phase(args.root, args.snapshot)
        return
    if args.phase:
        flyrail_phase(args.phase, args.root, node)
        return

    producers = args.producer or ["python"]
    if len(producers) > 1:
        evidence.mkdir(parents=True, exist_ok=False)
    for producer in producers:
        print(f"Run pinned Loadout interoperability checks with {producer}", flush=True)
        output = evidence if len(producers) == 1 else evidence / producer
        run_producer(producer, args, repository, loadout, output, node, bun)


if __name__ == "__main__":
    main()
