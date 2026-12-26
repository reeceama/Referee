"""Documents written in Apple Pages, checked as they're written.

Referee for Mac reads the front Pages document's text every few seconds (Pages can be read by
script, but gives apps no way to add comments or marks) and sends it here. Each new or changed
sentence is checked in the background, like a Word document's; sentences no longer in it leave
Evidence. The results are shown in Referee's panel beside Pages, never written into the document.
"""

import json
import threading
from pathlib import Path
from typing import Callable, Dict, List, Optional

from writing_folder import sentences


class PagesDocuments:

    def __init__(self, path: Path, check: Callable[[str, str], Optional[Dict]], forget: Callable[[List[str]], None]):

        self.path, self.check, self.forget = path, check, forget
        try:
            self.documents: Dict[str, Dict] = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            self.documents = {}     # document -> {"order": [sentence], "results": {sentence: result}}
        self.lock = threading.Lock()
        self.busy: set = set()

    def _save(self) -> None:

        try:
            self.path.write_text(json.dumps(self.documents), encoding="utf-8")
        except OSError:
            pass

    @staticmethod
    def name(title: str) -> str:

        # "Coursework report.pages" -> "Coursework report (Pages)", as other editors' documents are named.
        title = title[:-6] if title.lower().endswith(".pages") else title
        return f"{title} (Pages)"

    def update(self, title: str, text: str) -> Dict:

        """
        The document as it is now: sentences no longer in it are forgotten, new ones are checked in
        the background. Returns what's known so far.
        """

        document = self.name(title)
        found = [item["sentence"] for item in sentences(text)]
        with self.lock:
            saved = self.documents.setdefault(document, {"order": [], "results": {}})
            gone = [s for s in saved["results"] if s not in set(found)]
            for sentence in gone:
                saved["results"].pop(sentence, None)
            saved["order"] = found
            self._save()
            start = document not in self.busy and any(s not in saved["results"] for s in found)
            if start:
                self.busy.add(document)
        if gone:
            self.forget(gone)
        if start:
            threading.Thread(target=self._check_new, args=(document,), daemon=True).start()
        return self.results(title)

    def _check_new(self, document: str) -> None:

        try:
            while True:
                with self.lock:
                    saved = self.documents.get(document) or {"order": [], "results": {}}
                    waiting = [s for s in saved["order"] if s not in saved["results"]]
                if not waiting:
                    return
                result = self.check(waiting[0], document)
                if result is None:      # no answer (no key, or offline): tried again at the next update
                    return
                with self.lock:
                    if waiting[0] in self.documents.get(document, {}).get("order", []):
                        self.documents[document]["results"][waiting[0]] = result
                        self._save()
        finally:
            with self.lock:
                self.busy.discard(document)

    def results(self, title: str) -> Dict:

        """
        {"document", "sentences": [{"sentence", "result"}] in the order written, "waiting": how many aren't checked yet}.
        """

        document = self.name(title)
        with self.lock:
            saved = self.documents.get(document) or {"order": [], "results": {}}
            done = [{"sentence": s, "result": saved["results"][s]} for s in saved["order"] if s in saved["results"]]
            return {"document": document, "sentences": done, "waiting": len(saved["order"]) - len(done)}
