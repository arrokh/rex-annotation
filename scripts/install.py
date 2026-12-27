#!/usr/bin/env python3
"""Install Rex Annotation and automatically configure detected agent integrations."""
import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
from pathlib import Path

sys.dont_write_bytecode = True
_DEFAULT_ROOT = Path(__file__).resolve().parent.parent
_CONFIGURED_ROOT = Path(os.environ.get("REX_ANNOTATION_ROOT", "")).expanduser() if os.environ.get("REX_ANNOTATION_ROOT") else None
ROOT = (_CONFIGURED_ROOT if _CONFIGURED_ROOT and _CONFIGURED_ROOT.is_dir()
        and (_CONFIGURED_ROOT / "rex/annotate.lua").is_file() else _DEFAULT_ROOT)
CANONICAL_REQUIRE = 'require("rex-annotation")'
OLD_REQUIRE = re.compile(r"^\s*require\s*\(\s*(['\"])rex_annotation\1\s*\)\s*(?:--.*)?$")
ANNOTATE_REQUIRE = re.compile(r"^\s*require\s*\(\s*(['\"])annotate\1\s*\)\s*(?:--.*)?$")
CONFIGURED_REQUIRE_RE = re.compile(r"^\s*require\s*\(\s*(['\"])rex-annotation\1\s*\)\s*\.\s*setup\b")
CANONICAL_REQUIRE_RE = re.compile(r"^\s*require\s*\(\s*(['\"])rex-annotation\1\s*\)\s*(?:--.*)?$")
VERSION_COMMENT = "-- rex-annotation setup version: "


def lua_string(value):
    delimiter = ""
    while "]" + delimiter + "]" in value:
        delimiter += "="
    return "[" + delimiter + "[" + value + "]" + delimiter + "]"


def lua_code(text):
    """The text without whole-line comments."""
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("--"))


def loader_needs_setup(loader_text, init_text):
    """A loader that passes "module" registers nothing until something calls setup."""
    code = lua_code(loader_text)
    return bool(re.search(r"\)\s*\(\s*(['\"])module\1\s*\)", code)
                and not re.search(r"\bsetup\b", code + "\n" + lua_code(init_text)))


def _owned_loader(path):
    if not path.exists() or path.is_symlink():
        return False
    try:
        text = path.read_text()
    except (OSError, UnicodeError):
        return False
    return (text.startswith("-- Installed by rex-annotation; only the repository path lives here.\n")
            and "return dofile(" in text and "/rex/annotate.lua" in text)


def _consumer_points_here(consumer, home):
    if not consumer.is_file():
        return False
    try:
        text = consumer.read_text()
    except (OSError, UnicodeError):
        return False
    if "rex-annotation" not in text or "rex/annotate.lua" not in text:
        return False
    code = lua_code(text)
    if str(ROOT / "rex/annotate.lua") in code and re.search(r"\b(?:dofile|loadfile)\b", code):
        return True
    if ('os.getenv("REX_ANNOTATION_HOME")' not in text and "os.getenv('REX_ANNOTATION_HOME')" not in text) or '/work/personal/rex-annotation' not in text:
        return False
    configured = Path(os.environ.get("REX_ANNOTATION_HOME", str(home / "work/personal/rex-annotation"))).expanduser()
    return configured.resolve() == ROOT.resolve()


def with_version_comment(text):
    """Record the installed version in init.lua, once.

    Rex apps keep their stored shortcuts until the config hash changes. That hash covers init.lua
    but not the files it loads, so a plugin upgrade alone never shows them a new shortcut.
    """
    try:
        version = json.loads((ROOT / "package.json").read_text())["version"]
    except (OSError, ValueError, KeyError, TypeError):
        return text
    comment = VERSION_COMMENT + str(version)
    lines = []
    for line in text.splitlines():
        if not line.startswith(VERSION_COMMENT):
            lines.append(line)
        elif comment not in lines:
            lines.append(comment)
    if comment not in lines:
        lines.append(comment)
    return "\n".join(lines) + "\n"


def plan_rex(home):
    config = Path(os.environ.get("XDG_CONFIG_HOME", str(home / ".config"))).expanduser() / "rex"
    init = config / "init.lua"
    text = init.read_text() if init.is_file() else ""
    canonical = config / "rex-annotation.lua"
    legacy = config / "rex_annotation.lua"
    consumer = config / "annotate.lua"
    content = ("-- Installed by rex-annotation; only the repository path lives here.\n"
               "return dofile(" + lua_string(str(ROOT / "rex/annotate.lua")) + ").setup()\n")
    # Keep the user's own loader, linked or not, when it already loads this checkout.
    custom = canonical.is_symlink() or (canonical.exists() and not _owned_loader(canonical))
    if custom and not _consumer_points_here(canonical, home):
        if canonical.is_symlink():
            raise ValueError(f"Refusing to overwrite unrelated symlink {canonical}; no files changed")
        raise ValueError(f"Refusing to overwrite {canonical}; move it yourself or load the project manually")
    needs_setup = custom and loader_needs_setup(canonical.read_text(), text)
    if legacy.exists() and not _owned_loader(legacy):
        if any(OLD_REQUIRE.match(line) for line in text.splitlines()):
            raise ValueError(f"Refusing to migrate unknown legacy loader {legacy}; no files changed")
    annotate_references = [line for line in text.splitlines() if ANNOTATE_REQUIRE.match(line)]
    migrate_consumer = bool(annotate_references)
    if migrate_consumer and not _consumer_points_here(consumer, home):
        raise ValueError(f"Consumer-managed loader {consumer} does not point at this checkout. "
                         f"Set REX_ANNOTATION_HOME={ROOT} to migrate its init reference; no files changed")

    reference = CANONICAL_REQUIRE + (".setup()" if needs_setup else "") + " -- rex-annotation"
    lines = text.splitlines()
    updated_lines = []
    inserted = False
    for line in lines:
        if OLD_REQUIRE.match(line) or (migrate_consumer and ANNOTATE_REQUIRE.match(line)):
            if not inserted:
                updated_lines.append(reference)
                inserted = True
            continue
        if CONFIGURED_REQUIRE_RE.match(line):  # The user's own options; this already loads the module.
            updated_lines.append(line)
            inserted = True
            continue
        if CANONICAL_REQUIRE_RE.match(line):
            if not inserted:
                updated_lines.append(reference if needs_setup else line)
                inserted = True
            continue
        updated_lines.append(line)
    if not inserted:
        updated_lines.append(reference)
    updated = "\n".join(updated_lines).rstrip() + "\n"
    if updated == text and not os.access(init, os.W_OK):
        # Everything needed is there already, so a read-only init.lua must not stop setup.
        print(f"{init} is read-only, so the plugin version was not recorded in it. "
              "If a new shortcut does nothing, change any comment in that file, then run: rex config reload")
    else:
        updated = with_version_comment(updated)
    plan = []
    if not canonical.exists() or (not custom and canonical.read_text() != content):
        plan.append(("file", canonical, content))
    if not init.exists() or init.read_text() != updated:
        plan.append(("file", init, updated))
    return plan


def _is_managed_codex_handler(handler):
    command = handler.get("command") if isinstance(handler, dict) and handler.get("type") == "command" else None
    if not isinstance(command, str):
        return False
    try:
        parts = shlex.split(command)
    except ValueError:
        return False
    return len(parts) == 2 and Path(parts[0]).name.startswith("python3") and parts[1].replace("\\", "/").endswith("/integrations/codex/hooks/register.py")


def _is_managed_claude_handler(handler):
    command = handler.get("command") if isinstance(handler, dict) and handler.get("type") == "command" else None
    if not isinstance(command, str):
        return False
    try:
        parts = shlex.split(command)
    except ValueError:
        return False
    return (len(parts) == 2 and re.fullmatch(r"python3(?:\.\d+)?", Path(parts[0]).name)
            and parts[1].replace("\\", "/").endswith("/integrations/claude/hooks/register.py"))


def plan_claude(home):
    config_dir = Path(os.environ.get("CLAUDE_CONFIG_DIR") or str(home / ".claude")).expanduser()
    settings_file = config_dir / "settings.json"
    try:
        config = json.loads(settings_file.read_text()) if settings_file.exists() else {}
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise ValueError(f"Invalid Claude settings file {settings_file}: {error}; no files changed")
    if not isinstance(config, dict):
        raise ValueError(f"Invalid Claude settings object in {settings_file}; no files changed")
    for policy in ("disableAllHooks", "allowManagedHooksOnly"):
        if policy in config and not isinstance(config[policy], bool):
            raise ValueError(f"Invalid {policy} setting in {settings_file}; no files changed")
        if config.get(policy):
            raise ValueError(f"Claude/CUX setup is blocked by {policy}=true in {settings_file}; "
                             "this hook policy is preserved and no files changed")
    hooks = config.get("hooks", {})
    if not isinstance(hooks, dict):
        raise ValueError(f"Invalid hooks object in {settings_file}; no files changed")
    for event, groups in hooks.items():
        if not isinstance(event, str) or not isinstance(groups, list):
            raise ValueError(f"Invalid hooks list for {event!r} in {settings_file}; no files changed")
        for group in groups:
            if not isinstance(group, dict) or not isinstance(group.get("hooks", []), list):
                raise ValueError(f"Invalid hook group for {event} in {settings_file}; no files changed")
            if any(not isinstance(handler, dict) for handler in group.get("hooks", [])):
                raise ValueError(f"Invalid hook handler for {event} in {settings_file}; no files changed")

    try:
        bundled = json.loads((ROOT / "hooks/hooks.json").read_text())["hooks"]
    except (OSError, UnicodeError, json.JSONDecodeError, KeyError, TypeError) as error:
        raise ValueError(f"Invalid bundled Claude hook template: {error}")
    if not isinstance(bundled, dict):
        raise ValueError("Invalid bundled Claude hook template: hooks must be an object")

    command = "python3 " + shlex.quote(str(ROOT / "integrations/claude/hooks/register.py"))
    hooks = config.setdefault("hooks", {})
    for event, groups in list(hooks.items()):
        kept = []
        for original in groups:
            handlers = original.get("hooks", [])
            remaining = [handler for handler in handlers if not _is_managed_claude_handler(handler)]
            if len(remaining) != len(handlers):
                if not remaining:
                    continue
                original = dict(original, hooks=remaining)
            kept.append(original)
        hooks[event] = kept
    for event, groups in bundled.items():
        if not isinstance(event, str) or not isinstance(groups, list):
            raise ValueError("Invalid bundled Claude hook template: malformed event groups")
        existing = hooks.setdefault(event, [])
        for original in groups:
            group = json.loads(json.dumps(original))
            for handler in group["hooks"]:
                handler["command"] = command
            existing.append(group)
    content = json.dumps(config, indent=2) + "\n"
    if settings_file.exists() and settings_file.read_text() == content:
        return []
    return [("file", settings_file, content)]


def plan_codex(home):
    skills = list((ROOT / "integrations/codex").glob("**/SKILL.md"))
    if len(skills) != 1:
        raise ValueError("Expected one bundled Codex skill")
    source = skills[0].parent
    link = home / ".agents/skills/rex-annotation"
    plan = []
    if not (link.is_symlink() and link.resolve() == source.resolve()):
        if link.exists() or link.is_symlink():
            raise ValueError(f"Refusing to overwrite {link}; remove or move it yourself first")
        plan.append(("link", link, source))

    hook_file = Path(os.environ.get("CODEX_HOME", str(home / ".codex"))).expanduser() / "hooks.json"
    try:
        config = json.loads(hook_file.read_text()) if hook_file.exists() else {}
    except (OSError, json.JSONDecodeError) as error:
        raise ValueError(f"Invalid hooks file {hook_file}: {error}; no files changed")
    if not isinstance(config, dict) or not isinstance(config.get("hooks", {}), dict):
        raise ValueError(f"Invalid hooks object in {hook_file}; no files changed")
    hooks = config.setdefault("hooks", {})
    for event, groups in hooks.items():
        if not isinstance(event, str) or not isinstance(groups, list):
            raise ValueError(f"Invalid hooks list for {event!r} in {hook_file}; no files changed")
        for group in groups:
            if not isinstance(group, dict) or not isinstance(group.get("hooks", []), list):
                raise ValueError(f"Invalid hook group for {event} in {hook_file}; no files changed")
            if any(not isinstance(handler, dict) for handler in group.get("hooks", [])):
                raise ValueError(f"Invalid hook handler for {event} in {hook_file}; no files changed")

    bundled = json.loads((ROOT / "integrations/codex/hooks/hooks.json").read_text())["hooks"]
    command = "python3 " + shlex.quote(str(ROOT / "integrations/codex/hooks/register.py"))
    # Remove only handlers owned by this integration, including obsolete checkout paths.
    for event, groups in list(hooks.items()):
        kept_groups = []
        for group in groups:
            group = dict(group)
            remaining = [handler for handler in group.get("hooks", []) if not _is_managed_codex_handler(handler)]
            if remaining:
                group["hooks"] = remaining
                kept_groups.append(group)
        hooks[event] = kept_groups
    for event, groups in bundled.items():
        existing = hooks.setdefault(event, [])
        for original in groups:
            group = json.loads(json.dumps(original))
            for handler in group["hooks"]:
                handler["command"] = command
            existing.append(group)
    plan.append(("file", hook_file, json.dumps(config, indent=2) + "\n"))
    return plan


def plan_agy(home):
    hooks_file = home / ".gemini/config/hooks.json"
    try:
        config = json.loads(hooks_file.read_text()) if hooks_file.exists() else {}
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise ValueError(f"Invalid Antigravity hooks file {hooks_file}: {error}; no files changed")
    if not isinstance(config, dict):
        raise ValueError(f"Invalid Antigravity hooks object in {hooks_file}; no files changed")
    command = "python3 " + shlex.quote(str(ROOT / "integrations/agy/hooks/register.py"))
    config["rex-annotation"] = {
        "SessionStart": [{"type": "command", "command": command, "timeout": 5}],
        "PreInvocation": [{"type": "command", "command": command, "timeout": 5}],
        "Stop": [{"type": "command", "command": command, "timeout": 5}],
    }
    content = json.dumps(config, indent=2) + "\n"
    if hooks_file.exists() and hooks_file.read_text() == content:
        return []
    return [("file", hooks_file, content)]


def plan_cli(home):
    destination = home / ".local/bin/rex-annotation"
    if destination.is_symlink() and destination.resolve() == (ROOT / "bin/rex-annotation").resolve():
        return []
    if destination.exists() or destination.is_symlink():
        raise ValueError(f"Refusing to replace unrelated CLI entry {destination}; move it yourself first")
    existing = shutil.which("rex-annotation")
    if existing:
        print(f"rex-annotation is already available at {existing}; leaving it unchanged")
        return []
    return [("link", destination, ROOT / "bin/rex-annotation")]


def _apply(plan):
    for kind, path, value in plan:
        path.parent.mkdir(parents=True, exist_ok=True)
        if kind == "link":
            path.symlink_to(value, target_is_directory=value.is_dir())
        elif not path.exists() or path.read_text() != value:
            path.write_text(value)
        print(f"Installed {path}")


def _install_pi(timeout=20):
    executable = shutil.which("pi")
    if not executable:
        raise ValueError("Pi CLI 'pi' is not available on PATH")
    try:
        result = subprocess.run([executable, "install", str(ROOT)], capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired as error:
        parts = [part.decode(errors="replace") if isinstance(part, bytes) else (part or "") for part in (error.stdout, error.stderr)]
        raise ValueError(f"pi install timed out after {timeout}s; inspect Pi settings before retrying\n{''.join(parts)}")
    if result.stdout:
        print(result.stdout, end="" if result.stdout.endswith("\n") else "\n")
    if result.stderr:
        print(result.stderr, file=sys.stderr, end="" if result.stderr.endswith("\n") else "\n")
    if result.returncode:
        raise ValueError(f"pi install failed with exit code {result.returncode}")
    from status import _pi_installed
    state, detail, _ = _pi_installed(Path.home())
    if state != "installed":
        raise ValueError("Pi registration verification failed: " + detail)


def _reload_rex():
    executable = shutil.which("rex")
    if not executable:
        raise ValueError("Rex CLI is missing; install Rex before requesting --reload-rex")
    for command in ("check", "reload"):
        try:
            result = subprocess.run([executable, "--autostart=false", "config", command], capture_output=True, text=True, timeout=8)
        except subprocess.TimeoutExpired:
            raise ValueError("Rex config " + command + " timed out; config files were saved. Inspect rex-annotation status before retrying")
        if result.returncode:
            raise ValueError("Rex config " + command + " failed; config files were saved. " + result.stdout + result.stderr)
        if result.stdout:
            print(result.stdout.strip())


def _activate_rex(required=False):
    executable = shutil.which("rex")
    if not executable:
        if required:
            raise ValueError("Rex CLI is missing; install Rex before requesting --reload-rex")
        return False
    command = [executable, "--autostart=false", "--timeout", "3s", "actions", "--json"]
    try:
        running = subprocess.run(command, capture_output=True, text=True, timeout=5)
    except subprocess.TimeoutExpired:
        raise ValueError("Rex activation probe timed out; configuration was saved but activation is unverified")
    if running.returncode:
        if required:
            raise ValueError("Rex is not running; start Rex before requesting --reload-rex")
        return False
    _reload_rex()
    try:
        verified = subprocess.run(command, capture_output=True, text=True, timeout=5)
    except subprocess.TimeoutExpired:
        raise ValueError("Rex action verification timed out after config reload")
    try:
        actions = json.loads(verified.stdout)["actions"] if verified.returncode == 0 else []
        active = any(action.get("name") == "annotate_open" for action in actions)
    except (ValueError, KeyError, TypeError, AttributeError):
        active = False
    if not active:
        raise ValueError("Rex config reloaded but the annotation action is unavailable; inspect Rex configuration errors")
    return True


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rex", action="store_true", help="install only the Rex loader unless agent options are also supplied")
    parser.add_argument("--hooks-only", action="store_true", help="configure detected/selected agent hooks without touching Rex init.lua or CLI symlinks (for Amber build)")
    parser.add_argument("--pi", action="store_true", help="register this root package with Pi")
    parser.add_argument("--codex", action="store_true", help="link the Codex skill and merge its native hooks")
    parser.add_argument("--claude", action="store_true", help="merge automatic lifecycle hooks into Claude settings")
    parser.add_argument("--agy", action="store_true", help="merge automatic lifecycle hooks into Antigravity hooks.json")
    parser.add_argument("--all", action="store_true", help="configure Pi, Codex, Claude, and Antigravity along with Rex")
    parser.add_argument("--detect", action="store_true", help="detect installed agent CLIs (the default without selection flags)")
    parser.add_argument("--reload-rex", action="store_true", help="check and reload Rex config after setup; never reload an agent")
    args = parser.parse_args(argv)
    home = Path.home()
    hook_agents = ("codex", "claude", "agy")
    all_agents = hook_agents if args.hooks_only else ("pi", "codex", "claude", "agy")
    selected = {name for name in ("pi", "codex", "claude", "agy") if getattr(args, name)}
    if args.hooks_only:
        selected.discard("pi")
    if args.all:
        selected.update(all_agents)
    if args.detect or not (selected or args.all or args.rex):
        detected = {name for name in all_agents if shutil.which(name)}
        if shutil.which("cux"):
            detected.add("claude")
        selected.update(detected)
        print("Detected agents: " + (", ".join(sorted(detected)) or "none (Rex-only setup)"))
    try:
        for name in sorted(selected):
            available = shutil.which(name) or (name == "claude" and shutil.which("cux"))
            if not available:
                label = "Claude Code or CUX" if name == "claude" else ("Antigravity (agy)" if name == "agy" else name)
                raise ValueError(f"{label} CLI is not available on PATH; install it before selecting this integration")
        plan = [] if args.hooks_only else plan_rex(home)
        if "codex" in selected:
            plan += plan_codex(home)
        if "claude" in selected:
            plan += plan_claude(home)
        if "agy" in selected:
            plan += plan_agy(home)
        if not args.hooks_only:
            plan += plan_cli(home)
        # Validate and prepare the local changes before invoking a selected agent CLI.
        if "pi" in selected and not args.hooks_only:
            _install_pi()
        _apply(plan)
        if "codex" in selected:
            from codex_setup import configure_codex
            print(configure_codex(ROOT, home)["detail"])
        reloaded = False if args.hooks_only else _activate_rex(required=args.reload_rex)
    except (OSError, ValueError) as error:
        parser.exit(1, "Setup incomplete: " + str(error) + "\n")
    if args.hooks_only:
        print("Agent hooks configured (Rex config untouched for Amber).")
    else:
        print("Rex config reloaded. No agent process was reloaded." if reloaded else
              "Rex is not running; saved config will load when Rex starts. No agent process was reloaded.")
    print("Next: rex-annotation status (read-only checks with specific fixes)")
    if "codex" in selected:
        print("Codex lifecycle hooks are enabled and this integration's exact definitions are trusted.")
    if "pi" in selected:
        print("Pi registration requested for this checkout; an already-running Pi process is unchanged.")
    if "claude" in selected:
        config_dir = Path(os.environ.get("CLAUDE_CONFIG_DIR") or str(home / ".claude")).expanduser()
        print(f"Claude lifecycle hooks merged into {config_dir / 'settings.json'}; trust and hook-disable policies were not changed.")
    if "agy" in selected:
        print(f"Antigravity lifecycle hooks merged into {home / '.gemini/config/hooks.json'}; existing agy processes also work via PID inspection.")
    labels = {"claude": "Claude/CUX", "agy": "Antigravity"}
    configured = ", ".join(labels.get(name, name) for name in sorted(selected))
    print("Ready for new sessions: " + (configured or "Rex") + ".")
    print("Use normal codex/claude/cux/agy commands from a Rex pane; existing agent processes stay untouched.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
