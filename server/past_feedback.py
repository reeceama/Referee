"""Feedback received on past work, by project, and the points that keep coming up across it.

Each piece of feedback has a title, a date, who gave it, and its points: what was said, and what the
person changed in response. The reflection counts it, and its check reads it, so a statement about
how feedback was used rests on a record.

Points that keep coming up are found without AI: the points' search vectors are compared, and
points close in meaning, from different pieces of feedback, are grouped. A group is named by its
shortest point, as written.
"""

import json
import time
import uuid
from pathlib import Path
from typing import Dict, List, Optional

SAME_POINT = 0.62   # cosine similarity above which two points say the same thing


class PastFeedback:

    def __init__(self, path: Path):

        self.path = path
        try:
            self.items: List[Dict] = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            self.items = []

    def _save(self) -> None:

        self.path.write_text(json.dumps(self.items, indent=1), encoding="utf-8")

    def all(self, project: Optional[str] = None) -> List[Dict]:

        """
        Newest first. project: None for all of it, "" for feedback in no project.
        """

        found = [f for f in self.items if project is None or (f.get("project") or "") == project]
        return sorted(found, key=lambda f: (f.get("date") or "", f.get("created") or 0), reverse=True)

    def save(self, entry: Dict) -> Dict:

        clean = {
            "id": entry.get("id") or uuid.uuid4().hex,
            "project": entry.get("project") or "",
            "title": (entry.get("title") or "").strip(),
            "date": entry.get("date") or time.strftime("%Y-%m-%d"),
            "source": (entry.get("source") or "").strip(),   # who gave it
            "points": [{"id": p.get("id") or uuid.uuid4().hex, "text": p.get("text") or "", "changed": p.get("changed") or ""}
                       for p in entry.get("points") or []],
            "created": entry.get("created") or time.time(),
        }
        self.items = [f for f in self.items if f["id"] != clean["id"]] + [clean]
        self._save()
        return clean

    def delete(self, entry_id: str) -> bool:

        before = len(self.items)
        self.items = [f for f in self.items if f["id"] != entry_id]
        self._save()
        return len(self.items) < before

    def rename_project(self, old: str, new: Optional[str]) -> None:

        for entry in self.items:
            if entry.get("project") == old:
                entry["project"] = new or ""
        self._save()

    def recurring(self, embed, projects: Optional[List[str]] = None) -> List[Dict]:

        """
        Points made in more than one piece of feedback: [{"point", "times", "titles"}], most often first.
        projects limits it to those projects (an archived project's feedback is left out).
        """

        points = [(f, p["text"].strip()) for f in self.items for p in f["points"]
                  if p["text"].strip() and (projects is None or (f.get("project") or "") in projects)]
        if len({f["id"] for f, _ in points}) < 2:
            return []
        vectors = embed([text for _, text in points])
        similar = vectors @ vectors.T
        groups: List[List[int]] = []
        for i in range(len(points)):
            home = next((g for g in groups if all(similar[i][j] >= SAME_POINT for j in g)), None)
            if home is not None:
                home.append(i)
            else:
                groups.append([i])
        found = []
        for group in groups:
            pieces = list(dict.fromkeys(points[i][0]["id"] for i in group))
            if len(pieces) < 2:
                continue   # said twice in one piece of feedback isn't recurring
            name = min((points[i][1] for i in group), key=len)
            titles = list(dict.fromkeys(points[i][0]["title"] or "Feedback" for i in group))
            found.append({"point": name, "times": len(pieces), "titles": titles})
        return sorted(found, key=lambda g: -g["times"])
