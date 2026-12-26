"""GitHub repositories VAR may read, chosen by the person: each a set to practise on.

Uses the GitHub CLI (gh) already signed in on this Mac, so Referee never sees or keeps a token. A chosen
repository is cloned read-only into Referee's data folder and its text read: the write-up (.tex, R
Markdown or Quarto) and the code and notes around it for the academic side, the README, code and
notebooks for the professional side. Pulling it again updates
the set's text, so VAR shows the work has changed.
"""

import json
import shutil
import subprocess
import threading
import time
from pathlib import Path
from typing import Dict, List, Optional

GH = next((p for p in ("/opt/homebrew/bin/gh", "/usr/local/bin/gh", shutil.which("gh") or "") if p and Path(p).exists()), None)
CODE = {".md", ".txt", ".py", ".ipynb", ".r", ".rmd", ".qmd", ".sql", ".jl", ".js", ".ts", ".swift", ".java", ".scala", ".tex"}
SKIPPED = {".git", "node_modules", ".venv", "venv", "__pycache__", "build", "dist", ".ipynb_checkpoints"}


def _gh(*args: str, timeout: float = 60) -> Optional[str]:
    if not GH:
        return None
    try:
        done = subprocess.run([GH, *args], capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return done.stdout if done.returncode == 0 else None


def _text(path: Path) -> str:
    if path.suffix.lower() == ".ipynb":
        try:
            cells = json.loads(path.read_text(encoding="utf-8")).get("cells", [])
        except (OSError, ValueError):
            return ""
        return "\n\n".join(("" if c.get("cell_type") == "markdown" else "# [code]\n")
                           + "".join(c.get("source") if isinstance(c.get("source"), list) else [c.get("source") or ""])
                           for c in cells)
    try:
        return path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return ""


def read_repository(folder: Path, academic: bool) -> List[Dict]:
    """The files worth reading, as {"name", "latex"}: the write-up first (academic), or the README first."""
    found = []
    for path in sorted(folder.rglob("*")):
        if any(part in SKIPPED for part in path.relative_to(folder).parts) or not path.is_file():
            continue
        suffix = path.suffix.lower()
        if suffix not in CODE or path.stat().st_size > 400_000:
            continue
        text = _text(path)
        if text.strip():
            name = str(path.relative_to(folder))
            found.append({"name": name, "latex": text if academic and suffix == ".tex" else f"=== {name} ===\n{text}"})
    # Academic: the write-up (a main .tex, or an R Markdown or Quarto report) first, the code after it.
    write_up = lambda f: "\\documentclass" in f["latex"] or f["name"].lower().endswith((".rmd", ".qmd"))
    first = (lambda f: not write_up(f)) if academic else (lambda f: not f["name"].lower().startswith("readme"))
    return sorted(found, key=lambda f: (first(f), f["name"].count("/"), f["name"]))


class GitHubRepos:

    def __init__(self, path: Path, folder: Path, var):
        self.path, self.folder, self.var = path, folder, var
        # Set by the server: checks a README sentence in Evidence, and forgets sentences no longer in it.
        self.check = None
        self.forget = None
        self._me: Optional[List[str]] = None
        self._counted: Dict[str, tuple] = {}   # repo -> (commit it was counted at, the count)
        try:
            self.chosen: Dict[str, Dict] = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            self.chosen = {}

    def _save(self) -> None:
        self.path.write_text(json.dumps(self.chosen, indent=1), encoding="utf-8")

    def status(self) -> Dict:
        if not GH:
            return {"installed": False, "login": None}
        login = (_gh("api", "user", "-q", ".login", timeout=15) or "").strip()
        return {"installed": True, "login": login or None}

    def repositories(self) -> List[Dict]:
        found = json.loads(_gh("repo", "list", "--limit", "200", "--json", "nameWithOwner,isPrivate,updatedAt,description") or "[]")
        return [r | {"chosen": self.chosen.get(r["nameWithOwner"])} for r in found]

    def choose(self, repo: str, side: Optional[str], project: str = "") -> Dict:
        """Links a repository (side "academic", with its project, or "professional"), or unlinks it (side None).
        Linking doesn't add it to VAR: that's chosen in VAR (practise)."""
        if not side:
            self.chosen.pop(repo, None)
            self._save()
            return {"ok": True}
        self.chosen[repo] = {**self.chosen.get(repo, {}), "side": side, "project": project}
        self._save()
        return self.sync(repo)

    def set_readme(self, repo: str, on: bool) -> Dict:
        """Checks the repository's README in Evidence, like any document, or stops."""
        if repo not in self.chosen:
            return {"ok": False}
        self.chosen[repo]["readme"] = bool(on)
        if not on:
            if self.forget:
                self.forget(self.chosen[repo].pop("readme_sentences", []))
        self._save()
        if on:
            threading.Thread(target=self.check_readme, args=(repo,), daemon=True).start()
        return {"ok": True}

    def _folder(self, repo: str) -> Path:
        return self.folder / repo.replace("/", "__")

    def linked(self) -> List[Dict]:
        """The linked repositories, for VAR's list to practise from: [{repo, side, project}]."""
        return [{"repo": name, "side": c.get("side"), "project": c.get("project") or ""} for name, c in self.chosen.items()]

    def practise(self, repo: str, purpose: Optional[str] = None) -> Dict:
        """Adds a linked repository to VAR, as a study set of its own."""
        if repo not in self.chosen:
            return {"ok": False, "reason": "not_linked"}
        return self.sync(repo, practise=True, purpose=purpose)

    def sync(self, repo: Optional[str] = None, practise: bool = False, purpose: Optional[str] = None) -> Dict:
        """Clones or pulls the linked repositories, and updates their VAR study sets, only where VAR has one
        (a set taken out of VAR stays out), or adds one when practise is asked for."""
        done, failed = [], []
        for name, choice in list(self.chosen.items()):
            if repo and name != repo:
                continue
            folder = self._folder(name)
            if (folder / ".git").exists():
                ok = subprocess.run(["git", "-C", str(folder), "pull", "--ff-only", "-q"], capture_output=True).returncode == 0
                if not ok:
                    # GitHub's history was rewritten (a commit amended and force-pushed, say), so it can't be
                    # pulled. This copy is only read, never changed, so it's made to match GitHub again.
                    ok = subprocess.run(["git", "-C", str(folder), "fetch", "-q", "origin"], capture_output=True).returncode == 0 and \
                        subprocess.run(["git", "-C", str(folder), "reset", "-q", "--hard", "@{u}"], capture_output=True).returncode == 0
            else:
                self.folder.mkdir(parents=True, exist_ok=True)
                ok = _gh("repo", "clone", name, str(folder), "--", "--depth", "1", "-q", timeout=300) is not None
            files = read_repository(folder, choice["side"] == "academic") if ok else []
            if not files:
                failed.append(name)
                continue
            set_name = name.split("/")[-1]
            if practise or set_name in self.var.data["documents"]:
                use = purpose or (self.var.data["documents"].get(set_name) or {}).get("purpose") or \
                    ("viva" if choice["side"] == "academic" else "interview")
                self.var.set_files(set_name, files, (choice.get("project") or "") if use == "viva" else "", use)
            choice["synced"] = time.time()
            done.append(name)
            if choice.get("readme"):
                threading.Thread(target=self.check_readme, args=(name,), daemon=True).start()
            if choice["side"] == "academic" and choice.get("project"):
                # The whole history, once, so the contribution record can count your commits.
                threading.Thread(target=self._unshallow, args=(folder,), daemon=True).start()
        self._save()
        return {"ok": not failed, "synced": done, "failed": failed}

    # The README in Evidence

    def document(self, repo: str) -> str:
        return f"{repo.split('/')[-1]} README (GitHub)"

    def check_readme(self, repo: str) -> None:
        """Each sentence of the README checked against the project's reading; reworded or deleted ones forgotten."""
        from writing_folder import sentences
        choice = self.chosen.get(repo)
        folder = self._folder(repo)
        readme = next((p for p in sorted(folder.glob("*")) if p.is_file() and p.stem.lower() == "readme"
                       and p.suffix.lower() in (".md", ".rmd", ".qmd", ".markdown")), None) if folder.is_dir() else None
        if not (choice and choice.get("readme") and readme and self.check):
            return
        found = [item["sentence"] for item in sentences(readme.read_text(encoding="utf-8", errors="replace"))]
        before = choice.get("readme_sentences", [])
        for sentence in found:
            if sentence not in before and self.check(sentence, choice.get("project") or "", self.document(repo)) is None:
                return   # no answer (no key, or offline): tried again at the next update
        gone = [s for s in before if s not in found]
        if gone and self.forget:
            self.forget(gone)
        choice["readme_sentences"] = found
        self._save()

    # Your contribution, from the history

    def _unshallow(self, folder: Path) -> None:
        shallow = subprocess.run(["git", "-C", str(folder), "rev-parse", "--is-shallow-repository"], capture_output=True, text=True)
        if shallow.stdout.strip() == "true":
            subprocess.run(["git", "-C", str(folder), "fetch", "--unshallow", "-q"], capture_output=True, timeout=600)

    def me(self) -> List[str]:
        """The names and emails your commits are made under: GitHub's, and git's on this Mac."""
        if self._me is None:
            found = set()
            user = json.loads(_gh("api", "user", timeout=15) or "{}")
            if user.get("login"):
                found |= {user["login"], f"{user.get('id')}+{user['login']}@users.noreply.github.com", f"{user['login']}@users.noreply.github.com"}
            if user.get("name"):
                found.add(user["name"])
            for key in ("user.name", "user.email"):
                value = subprocess.run(["git", "config", "--global", key], capture_output=True, text=True).stdout.strip()
                if value:
                    found.add(value)
            self._me = sorted(found)
        return self._me

    def contribution(self, repo: str) -> Optional[Dict]:
        """Your commits to a repository and everyone's: {"repo", "mine", "total", "first", "last", "places"}."""
        folder = self._folder(repo)
        git = lambda *args: subprocess.run(["git", "-C", str(folder), *args], capture_output=True, text=True, timeout=60).stdout
        if not (folder / ".git").exists() or git("rev-parse", "--is-shallow-repository").strip() != "false":
            return None   # the history isn't here yet
        head = git("rev-parse", "HEAD").strip()
        if self._counted.get(repo, ("",))[0] == head:
            return self._counted[repo][1]
        # Matched as plain text in "Name <email>", any case; several --author options mean any of them.
        authors = ["-F", "-i", *[f"--author={m}" for m in self.me()]]
        if len(authors) == 2:
            return None
        mine = git("log", "--no-merges", *authors, "--format=%at").split()
        total = int(git("rev-list", "--no-merges", "--count", "HEAD").strip() or 0)
        places: Dict[str, int] = {}
        for line in git("log", "--no-merges", *authors, "--name-only", "--format=").splitlines():
            if line.strip():
                place = line.split("/")[0] + "/" if "/" in line else line
                places[place] = places.get(place, 0) + 1
        day = lambda t: time.strftime("%Y-%m-%d", time.localtime(int(t)))
        found = {"repo": repo, "mine": len(mine), "total": total,
                 "first": day(min(mine)) if mine else None, "last": day(max(mine)) if mine else None,
                 "places": [p for p, _ in sorted(places.items(), key=lambda kv: -kv[1])[:2]]}
        self._counted[repo] = (head, found)
        return found

    def contributions(self, project: str) -> List[Dict]:
        """For the repositories added on the Academic side with this project."""
        return [c for name, choice in self.chosen.items()
                if choice.get("side") == "academic" and choice.get("project") == project and project
                and (c := self.contribution(name))]

    def watch(self, every: float = 600) -> None:
        """Keeps the linked repositories current: each is updated once an hour, in the background."""
        def loop():
            while True:
                for name, choice in list(self.chosen.items()):
                    if time.time() - (choice.get("synced") or 0) > 3600:
                        try:
                            self.sync(name)
                        except Exception:
                            pass
                time.sleep(every)
        if GH:
            threading.Thread(target=loop, daemon=True).start()
