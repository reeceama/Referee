"""Connecting AI apps to Referee's MCP server (referee_mcp.py), so a chat can use Referee's tools.

Each app keeps its MCP servers somewhere of its own:

    claude:       the Claude Mac app, in claude_desktop_config.json ("mcpServers")
    codex:        the ChatGPT Mac app and Codex, which share ~/.codex/config.toml ([mcp_servers.referee])
    lmstudio:     LM Studio, for local models, in ~/.lmstudio/mcp.json ("mcpServers")
    claude-code:  Claude Code, through its own command (`claude mcp add`), since the file it keeps them in
                  holds the rest of its state and is rewritten while it runs

Connecting adds only Referee's entry and keeps everything else in the file; a copy of the file as it was
is kept beside it (".before-referee"). Disconnecting takes the entry out again. Nothing goes online: the
server runs on this Mac and talks to Referee at localhost.
"""

import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Dict, List, Optional

NAME = "referee"
HOME = Path.home()


def command() -> List[str]:
    """How to start Referee's MCP server: this Python (Referee's own, inside the app when downloaded)
    and the script beside this one."""
    return [sys.executable, str(Path(__file__).with_name("referee_mcp.py"))]


def setup() -> str:
    """The entry to paste into another app's MCP settings (Cursor, VS Code and the like)."""
    run = command()
    return json.dumps({"mcpServers": {NAME: {"command": run[0], "args": run[1:]}}}, indent=2)


def _claude_file() -> Path:
    return HOME / "Library/Application Support/Claude/claude_desktop_config.json"


def _lmstudio_file() -> Path:
    return HOME / ".lmstudio/mcp.json"


def _codex_file() -> Path:
    return Path(os.environ.get("CODEX_HOME") or HOME / ".codex") / "config.toml"


def _backup(path: Path) -> None:
    backup = path.with_name(path.name + ".before-referee")
    if path.exists() and not backup.exists():
        shutil.copy2(path, backup)


# --- JSON files (Claude, LM Studio) ---

def _json_connected(path: Path) -> bool:
    try:
        return NAME in (json.loads(path.read_text(encoding="utf-8")).get("mcpServers") or {})
    except (OSError, ValueError, AttributeError):
        return False


def _json_set(path: Path, on: bool) -> Dict:
    try:
        data = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}
    except ValueError:
        return {"ok": False, "reason": f"{path.name} isn't valid JSON, so Referee left it alone."}
    if not isinstance(data, dict):
        return {"ok": False, "reason": f"{path.name} isn't laid out as expected, so Referee left it alone."}
    servers = data.setdefault("mcpServers", {})
    if on:
        run = command()
        servers[NAME] = {"command": run[0], "args": run[1:]}
    elif NAME in servers:
        servers.pop(NAME)
    else:
        return {"ok": True}
    _backup(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    return {"ok": True}


# --- TOML (ChatGPT and Codex) ---

SECTION = re.compile(r"(?ms)^\[mcp_servers\.referee\][^\n]*\n.*?(?=^\[|\Z)")


def _codex_connected(path: Path) -> bool:
    try:
        return bool(SECTION.search(path.read_text(encoding="utf-8")))
    except OSError:
        return False


def _codex_set(path: Path, on: bool) -> Dict:
    text = path.read_text(encoding="utf-8") if path.exists() else ""
    without = SECTION.sub("", text).rstrip("\n")
    if not on and without == text.rstrip("\n"):
        return {"ok": True}
    if on:
        run = command()
        # TOML basic strings take the same escapes as JSON.
        entry = f"[mcp_servers.{NAME}]\ncommand = {json.dumps(run[0])}\nargs = {json.dumps(run[1:])}\n"
        without = (without + "\n\n" if without else "") + entry
    _backup(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(without.rstrip("\n") + "\n" if without else "", encoding="utf-8")
    return {"ok": True}


# --- Claude Code, through its command ---

def _claude_code() -> Optional[str]:
    found = shutil.which("claude")
    for candidate in [found] + [str(HOME / p) for p in (".local/bin/claude", ".claude/local/claude")] + \
            ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"]:
        if candidate and Path(candidate).exists():
            return candidate
    return None


def _claude_code_connected(cli: Optional[str]) -> bool:
    if not cli:
        return False
    try:
        return subprocess.run([cli, "mcp", "get", NAME], capture_output=True, timeout=20).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def _claude_code_set(cli: Optional[str], on: bool) -> Dict:
    if not cli:
        return {"ok": False, "reason": "Claude Code isn't installed. Copy the command and run it once it is."}
    args = ["mcp", "add", "--scope", "user", NAME, "--", *command()] if on else ["mcp", "remove", "--scope", "user", NAME]
    try:
        done = subprocess.run([cli, *args], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return {"ok": False, "reason": "Claude Code didn't answer."}
    if done.returncode != 0 and on:
        said = (done.stderr or done.stdout).strip().splitlines()
        return {"ok": False, "reason": said[-1] if said else "Claude Code couldn't add it."}
    return {"ok": True}


def claude_code_command() -> str:
    return "claude mcp add --scope user referee -- " + " ".join(json.dumps(p) if " " in p else p for p in command())


# --- Together ---

def status() -> Dict:
    cli = _claude_code()
    return {
        "apps": [
            {"id": "claude", "name": "Claude", "connected": _json_connected(_claude_file()),
             "installed": Path("/Applications/Claude.app").exists() or _claude_file().parent.exists(),
             "about": "The Mac app. Restart Claude after connecting."},
            {"id": "codex", "name": "ChatGPT and Codex", "connected": _codex_connected(_codex_file()),
             "installed": Path("/Applications/ChatGPT.app").exists() or _codex_file().parent.exists(),
             "about": "The ChatGPT Mac app and Codex, not ChatGPT on the web. Restart them after connecting."},
            {"id": "claude-code", "name": "Claude Code", "connected": _claude_code_connected(cli), "installed": bool(cli),
             "about": "In new sessions." if cli else "Not installed: copy the command to run once it is.",
             "command": claude_code_command()},
            {"id": "lmstudio", "name": "LM Studio", "connected": _json_connected(_lmstudio_file()),
             "installed": Path("/Applications/LM Studio.app").exists() or _lmstudio_file().parent.exists(),
             "about": "Local models, on this Mac. Small models use tools less reliably."},
        ],
        "setup": setup(),
    }


def connect(app: str, on: bool = True) -> Dict:
    if app == "claude":
        return _json_set(_claude_file(), on)
    if app == "lmstudio":
        return _json_set(_lmstudio_file(), on)
    if app == "codex":
        return _codex_set(_codex_file(), on)
    if app == "claude-code":
        return _claude_code_set(_claude_code(), on)
    return {"ok": False, "reason": "Unknown app."}
