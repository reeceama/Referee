"""Scout: papers, and once a week articles, code, datasets and talks, for each project, searched for
daily while Referee is open.

Where it looks: OpenAlex (journals and preprints) and arXiv, with searches Claude writes from the
project's summary in the person's words (or, without one, words from its sources and writing), and
Semantic Scholar's recommendations from papers the project already has. Each can be turned off.

What it keeps: papers not already in the Library in any version (matched on DOI, arXiv number and
title), close to the project's reading or writing, which Claude, reading the abstract against the
summary, judges to address the project, each with a line on why; at most the project's weekly limit
(3 to start, and never more), the closest first. Papers of any date are looked for, not only new ones.

When switched on for a project (it's off to start, as it costs more), once a week Claude also searches the web for articles, code, datasets, and talks and notes that would
help the project, keeping only what clearly would: a quiet week finds nothing, and that's fine. Each kind
has the same weekly limit, and each is shown in its own section.

The digest can also go by email on a schedule per project, sent by the Mail app on this Mac, so
Referee never handles an email password.
"""

import json
import re
import subprocess
import threading
import time
import uuid
import xml.etree.ElementTree as ET
from collections import Counter
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Callable, Dict, List, Optional

import requests

from embeddings import embed
from keywords import tokens

ARXIV = "https://export.arxiv.org/api/query"
OPENALEX = "https://api.openalex.org/works"
RECOMMEND = "https://api.semanticscholar.org/recommendations/v1/papers"
AGENT = {"User-Agent": "Referee (https://github.com/reeceama/Referee)"}
DAY = 24 * 3600
ATOM = {"a": "http://www.w3.org/2005/Atom"}
WEEK = 7 * 24 * 3600
CLOSE = 0.55       # closeness that's enough without Claude's judgement (no API key)
PREFILTER = 0.42   # closeness for a paper to be worth Claude reading
LIMIT = 3          # finds a week in each section, to start, and at most
KINDS = {"paper": "Academic papers", "article": "Articles", "code": "Code", "dataset": "Datasets", "talk": "Talks and notes"}
WEB = ("article", "code", "dataset", "talk")
COMMON = set("""using based new study analysis approach method methods model models paper data results via toward towards
             introduction notes lecture chapter part review use their our its into over under between""".split())


def _word(t: str) -> bool:
    return len(t) > 3 and not any(c.isdigit() for c in t) and t not in COMMON


def _phrases(texts: List[str], count: int = 4) -> List[str]:
    """The two-word phrases a project's own writing uses most ("poisson regression"), as searches
    for that exact phrase. arXiv and Crossref search titles and abstracts alike."""
    pairs = Counter()
    for text in texts:
        words = tokens(text)
        pairs.update({(a, b) for a, b in zip(words, words[1:]) if _word(a) and _word(b) and a != b})
    return [f'all:"{a} {b}"' for (a, b), n in pairs.most_common(count) if n >= 2]


def _queries(titles: List[str], count: int = 4) -> List[str]:
    """arXiv searches from a project's source titles: two distinctive words from each."""
    words = Counter(t for title in titles for t in set(tokens(title)) if _word(t))
    found = []
    for title in titles:
        picked = sorted({t for t in tokens(title) if t in words}, key=lambda t: -words[t])[:2]
        if len(picked) >= 2:
            query = " AND ".join(f"all:{w}" for w in picked)
            if query not in found:
                found.append(query)
        if len(found) >= count:
            break
    return found


def _arxiv(query: str, since: float) -> List[Dict]:
    """Papers on arXiv for a search: the newest since a date, or (since 0) the most relevant of any date."""
    try:
        response = requests.get(ARXIV, params={"search_query": query, "sortBy": "submittedDate" if since else "relevance", "sortOrder": "descending",
                                               "max_results": 25}, timeout=30, headers={"User-Agent": "Referee"})
        root = ET.fromstring(response.content)
    except (requests.RequestException, ET.ParseError):
        return []
    papers = []
    for entry in root.findall("a:entry", ATOM):
        published = entry.findtext("a:published", "", ATOM)
        try:
            when = datetime.fromisoformat(published.replace("Z", "+00:00")).timestamp()
        except ValueError:
            continue
        if when < since:
            continue
        url = (entry.findtext("a:id", "", ATOM) or "").replace("http://", "https://")
        url = re.sub(r"v\d+$", "", url)
        papers.append({"url": url, "title": " ".join((entry.findtext("a:title", "", ATOM) or "").split()),
                       "abstract": " ".join((entry.findtext("a:summary", "", ATOM) or "").split()),
                       "authors": [a.findtext("a:name", "", ATOM) for a in entry.findall("a:author", ATOM)][:4],
                       "published": when})
    return papers


def _openalex(search: str, since: float) -> List[Dict]:
    """Journal articles and preprints from OpenAlex for a search: published since a date, or (since 0) the
    most relevant of any date."""
    day = datetime.fromtimestamp(since, timezone.utc).strftime("%Y-%m-%d")
    dated = {"filter": f"from_publication_date:{day}"} if since else {}
    try:
        response = requests.get(OPENALEX, params={"search": search, **dated, "per-page": 25,
                                                  "select": "id,doi,title,publication_date,authorships,primary_location,abstract_inverted_index"},
                                timeout=30, headers=AGENT)
        items = response.json()["results"]
    except (requests.RequestException, ValueError, KeyError):
        return []
    papers = []
    for item in items:
        title = " ".join((item.get("title") or "").split())
        try:
            when = datetime.fromisoformat(item["publication_date"]).replace(tzinfo=timezone.utc).timestamp()
        except (KeyError, TypeError, ValueError):
            continue
        if not title or when < since:
            continue
        words = {}
        for word, places in (item.get("abstract_inverted_index") or {}).items():
            for place in places:
                words[place] = word
        venue = ((item.get("primary_location") or {}).get("source") or {}).get("display_name") or ""
        papers.append({"url": item.get("doi") or item.get("id"), "doi": (item.get("doi") or "").replace("https://doi.org/", ""),
                       "title": title, "abstract": " ".join(words[i] for i in sorted(words)),
                       "authors": [(a.get("author") or {}).get("display_name", "") for a in item.get("authorships") or []][:4],
                       "published": when, "venue": venue})
    return papers


def _recommended(papers: List[str], since: float) -> List[Dict]:
    """Semantic Scholar's recommendations from papers the project has ("DOI:…" or "ARXIV:…"), published since a
    date, or (since 0) of any date."""
    if not papers:
        return []
    try:
        response = requests.post(RECOMMEND, json={"positivePaperIds": papers[:20]}, timeout=30, headers=AGENT,
                                 params={"limit": 50, "fields": "title,abstract,authors,venue,publicationDate,externalIds,url"})
        items = response.json().get("recommendedPapers") or []
    except (requests.RequestException, ValueError):
        return []
    found = []
    for item in items:
        try:
            when = datetime.fromisoformat(item.get("publicationDate") or "").replace(tzinfo=timezone.utc).timestamp()
        except ValueError:
            continue
        if when < since or not item.get("title"):
            continue
        ids = item.get("externalIds") or {}
        url = (f"https://doi.org/{ids['DOI']}" if ids.get("DOI") else f"https://arxiv.org/abs/{ids['ArXiv']}" if ids.get("ArXiv")
               else item.get("url"))
        found.append({"url": url, "doi": ids.get("DOI") or "", "title": " ".join(item["title"].split()),
                      "abstract": item.get("abstract") or "", "authors": [a.get("name", "") for a in item.get("authors") or []][:4],
                      "published": when, "venue": item.get("venue") or "Semantic Scholar"})
    return found


def _title(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", " ", (text or "").lower()).strip()


def _keys(item: Dict) -> set:
    """What identifies a paper in any version: its DOI, its arXiv number, its title."""
    url = (item.get("url") or "").lower()
    keys = {("title", _title(item.get("title") or item.get("name") or ""))}
    doi = (item.get("doi") or "").lower() or (url.split("doi.org/", 1)[1] if "doi.org/" in url else "")
    if doi:
        keys.add(("doi", doi))
    arxiv = re.search(r"arxiv\.org/(?:abs|pdf)/([0-9]{4}\.[0-9]{4,5})", url)
    if arxiv:
        keys.add(("arxiv", arxiv.group(1)))
    return {k for k in keys if k[1]}


def _ids(source: Dict) -> Optional[str]:
    """A source as Semantic Scholar knows it: "DOI:…" or "ARXIV:…"."""
    keys = dict(k for k in _keys(source) if k[0] != "title")
    return f"DOI:{keys['doi']}" if "doi" in keys else f"ARXIV:{keys['arxiv']}" if "arxiv" in keys else None


def _searches(summary: str) -> List[str]:
    """Four to six short searches for new papers on a project, written by Claude from its summary."""
    from pydantic import BaseModel
    from var import QUICK, _ask

    class Searches(BaseModel):
        searches: List[str]

    try:
        found = _ask("You write searches for an academic paper index (titles and abstracts).",
                     f"A person's project, in their words:\n{summary}\n\nWrite 4 to 6 searches, each 2 to 5 words, "
                     "that would find papers on this project's specific question, its data and its methods. "
                     "Cover the combination the project is about, not only its general method.",
                     Searches, max_tokens=600, model=QUICK)
    except Exception:
        return []
    return [q.strip() for q in (found.searches if found else []) if q.strip()][:6]


def _turned_down_text(turned_down: List[str]) -> str:
    return ("They turned these finds down (with their reason, where they gave one); leave out anything like them:\n"
            + "\n".join(f"- {t}" for t in turned_down) + "\n\n") if turned_down else ""


def _judge(about: str, papers: List[Dict], turned_down: List[str] = ()) -> Optional[Dict[int, str]]:
    """Which papers address the project, by Claude reading each abstract: {index: why}. None without Claude.
    Sonnet, not Haiku: Haiku let through papers that only shared a word with the project, and few papers
    reach this step, so it costs pence."""
    from pydantic import BaseModel
    from var import MODEL, _ask

    class Judgement(BaseModel):
        paper: int
        relevant: bool
        why: str

    class Judgements(BaseModel):
        papers: List[Judgement]

    listed = "\n\n".join(f"Paper {i}: {p['title']}\n{p['abstract'][:1200]}" for i, p in enumerate(papers, 1))
    try:
        found = _ask("You decide which papers a person working on a project should read. Be strict: a paper "
                     "that only shares a general method or field, and doesn't bear on the project's question, data "
                     "or approach, is not relevant.",
                     f"The project:\n{about}\n\n{_turned_down_text(list(turned_down))}{listed}\n\nFor each paper: relevant or not, and in \"why\" one "
                     "sentence, stating facts only, saying how it bears on the project (or why it doesn't). Say only "
                     "what the abstract says the paper itself does or finds. A method, measure or dataset the abstract "
                     "only mentions, as background or as something it criticises, is not something the paper does or "
                     "compares against; and don't claim results the abstract doesn't report.",
                     Judgements, max_tokens=2500, model=MODEL)
    except Exception:
        return None
    if found is None:
        return None
    return {j.paper: j.why for j in found.papers if j.relevant and 1 <= j.paper <= len(papers)}


WEB_KINDS_TEXT = ("- article: a technical article, tutorial, explainer or blog post on its methods or data\n"
                  "- code: a software package or repository it could use\n"
                  "- dataset: a dataset it could use, or a new version of one it uses\n"
                  "- talk: a recorded talk, seminar slides or lecture notes\n")
def _listed(about: str, reading: List[str], seen: List[str], turned_down: List[str] = ()) -> str:
    return (f"A person's project, in their words:\n{about}\n\n" + _turned_down_text(list(turned_down)) +
            "Already in their reading:\n" + ("\n".join(f"- {t}" for t in list(reading)[:40]) or "(none)") + "\n\n"
            "Already shown to them:\n" + ("\n".join(f"- {t}" for t in seen[-60:]) or "(none)") + "\n\n")


def _search_web(client, about: str, reading: List[str], seen: List[str], model: str = "claude-sonnet-5-5",
                searches: int = 8, turned_down: List[str] = ()) -> Optional[List[Dict]]:
    """Claude's web search, which also judges what it finds: at most 3 of each kind. None if it failed.
    (Tried against Haiku alone and Haiku and Sonnet together: Sonnet alone chose best for what it costs.)"""
    prompt = (_listed(about, reading, seen, turned_down) +
              "Search the web for things that could help with this project, of these kinds:\n" + WEB_KINDS_TEXT + "\n" +
              "Leave out academic papers and preprints (found elsewhere), news, opinion pieces, anything that only "
              "shares the general field, and what's already in their reading or already shown to them, including "
              "datasets and code the project already names. Any date is fine. Be strict: list only what clearly helps, "
              "at most 3 of each kind. Finding nothing for a kind, or nothing at all, is fine; never pad the list.\n\n"
              "End your answer with a JSON array, and nothing after it, of objects with: kind (article, code, "
              "dataset or talk), title, url, venue (the site or publisher, such as GitHub), date (YYYY-MM-DD or "
              "YYYY, or empty if unknown), why (one sentence, facts only, on how it bears on the project).")
    messages = [{"role": "user", "content": prompt}]
    # Haiku has only the basic web search; Sonnet's filters what it reads first.
    tool = "web_search_20250305" if "haiku" in model else "web_search_20260209"
    try:
        for _ in range(3):   # a long search can pause partway; it's continued from where it stopped
            response = client.with_options(timeout=300).messages.create(
                model=model, max_tokens=6000, messages=messages,
                tools=[{"type": tool, "name": "web_search", "max_uses": searches}])
            if response.stop_reason != "pause_turn":
                break
            messages = messages + [{"role": "assistant", "content": response.content}]
    except Exception:
        return None
    if response.stop_reason == "refusal":
        return None
    _web.usage.append((model, response.usage))
    text = "".join(getattr(b, "text", "") for b in response.content if b.type == "text")
    found = re.search(r"\[\s*(?:\{.*\}\s*)?\]", text, re.S)
    try:
        items = json.loads(found.group(0)) if found else []
    except ValueError:
        return None
    finds = []
    for item in items if isinstance(items, list) else []:
        kind, url, title = item.get("kind"), (item.get("url") or "").strip(), " ".join((item.get("title") or "").split())
        if kind not in WEB or not url.startswith("http") or not title:
            continue
        when = 0.0
        for pattern in ("%Y-%m-%d", "%Y-%m", "%Y"):
            try:
                when = datetime.strptime((item.get("date") or "").strip(), pattern).replace(tzinfo=timezone.utc).timestamp()
                break
            except ValueError:
                pass
        finds.append({"kind": kind, "url": url, "title": title, "venue": (item.get("venue") or "").strip(),
                      "published": when, "why": (item.get("why") or "").strip(), "abstract": "", "authors": []})
    return finds


def _web(about: str, shown: List[str], reading: List[str] = (), turned_down: List[str] = ()) -> Optional[List[Dict]]:
    """Articles, code, datasets, and talks and notes on the web that would help a project. None without Claude."""
    from verify import anthropic_client

    client = anthropic_client.get()
    if client is None:
        return None
    _web.usage = []
    finds = _search_web(client, about, list(reading), shown, turned_down=list(turned_down))
    return None if finds is None else [f for f in finds if _reachable(f["url"])]


def _reachable(url: str) -> bool:
    """Whether a find's page is there: a search sometimes gives a plausible link that doesn't exist. Only a
    clear "not found" drops it; a site that refuses automated visits, or a timeout, is given the benefit."""
    try:
        status = requests.get(url, timeout=10, allow_redirects=True, stream=True,
                              headers={"User-Agent": "Mozilla/5.0 (Macintosh) Referee"}).status_code
    except requests.RequestException:
        return True
    return status not in (404, 410)


def _span(papers: List[Dict], since: Optional[float] = None) -> str:
    """When the finds were searched for, from the last email (or the first find) to now: "9–16 November",
    "28 October – 3 November", or "16 November" for one day."""
    start = datetime.fromtimestamp(since or min((p.get("found") or time.time()) for p in papers))
    end = datetime.now()
    if start.date() == end.date():
        return end.strftime('%-d %B')
    if (start.year, start.month) == (end.year, end.month):
        return f"{start.day}–{end.strftime('%-d %B')}"
    if start.year == end.year:
        return f"{start.strftime('%-d %B')} – {end.strftime('%-d %B')}"
    return f"{start.strftime('%-d %B %Y')} – {end.strftime('%-d %B %Y')}"


class Scout:

    def __init__(self, path: Path, sources: Callable[[], List[Dict]], search: Callable, projects: Callable[[], List[str]],
                 add: Callable[[str, str, Dict], Dict], context: Callable[[str], List[Dict]] = lambda project: []):
        self.path, self.sources, self.search, self.projects, self.add = path, sources, search, projects, add
        # The project's own writing besides its sources ({"name": "your write-up", "text": ...}): its
        # notes, and the write-up Linesman watches. Searched from, and compared against.
        self.context = context
        self.lock = threading.Lock()
        try:
            self.data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            self.data = {}
        self.data.setdefault("papers", [])
        self.data.setdefault("checked", {})
        self.data.setdefault("email", "")
        # The weekly email, per project: {"on", "day" (0 = Monday), "time" ("HH:MM")}, and when each
        # was last sent. One address for all of them, kept while they're off.
        self.data.setdefault("digests", {})
        self.data.setdefault("web_checked", {})   # per project, when the web was last searched (weekly)
        self.data.setdefault("passed", {})   # per project, papers Claude judged not relevant: not judged again
        self.data.setdefault("sent", {})
        # Per project: {"summary", "limit" (papers a week), "openalex", "arxiv", "s2" (each on or off),
        # and the searches written from the summary, kept until it changes}.
        self.data.setdefault("settings", {})
        self.data.pop("email_on", None)
        self.checking = False

    def _save(self) -> None:
        self.path.write_text(json.dumps(self.data, indent=1), encoding="utf-8")

    def settings(self, project: str) -> Dict:
        found = self.data["settings"].get(project) or {}
        return {"summary": found.get("summary", ""), "limit": min(LIMIT, int(found.get("limit", LIMIT))),
                "openalex": found.get("openalex", True), "arxiv": found.get("arxiv", True), "s2": found.get("s2", True),
                "web": found.get("web", False), "on": found.get("on", False)}

    def set_settings(self, project: str, changes: Dict) -> Dict:
        with self.lock:
            current = self.data["settings"].setdefault(project, {})
            if "summary" in changes and (changes["summary"] or "").strip() != current.get("summary", ""):
                current["summary"] = (changes["summary"] or "").strip()
                current.pop("searches", None)   # written again from the new summary
            if "limit" in changes and 1 <= int(changes["limit"]) <= LIMIT:
                current["limit"] = int(changes["limit"])
            for key in ("openalex", "arxiv", "s2", "web", "on"):
                if key in changes:
                    current[key] = bool(changes[key])
            self._save()
        return self.settings(project)

    def seeds(self, project: str) -> Dict:
        """What Scout can search from in a project: its kept sources and its own writing."""
        mine = [s for s in self.sources() if s.get("project") == project and s.get("kept")]
        mine.sort(key=lambda s: -(s.get("kept_at") or 0))
        titles = [s.get("title") or s.get("name") or "" for s in mine]
        return {"titles": [t for t in titles if t], "writing": [w for w in self.context(project) if w.get("text", "").strip()],
                "papers": [i for i in (_ids(s) for s in mine) if i]}

    def _searches(self, project: str, seeds: Dict) -> List[str]:
        """The searches for a project: written by Claude from its summary (kept until the summary changes),
        or words from its sources and writing."""
        settings = self.data["settings"].setdefault(project, {})
        if settings.get("summary"):
            if not settings.get("searches"):
                settings["searches"] = _searches(settings["summary"])
            if settings["searches"]:
                return [f'"{q}"' if " " in q else q for q in settings["searches"]]
        old = _queries(seeds["titles"]) + _phrases([w["text"] for w in seeds["writing"]])
        return [" ".join(w.split(":", 1)[1].strip('"') for w in q.split(" AND ")) for q in old]

    def check(self, project: str) -> List[Dict]:
        """Papers for one project: new ones since its last check (the last 90 days, the first time), and the most
        relevant of any date, so older work that would help is found too."""
        settings, seeds = self.settings(project), self.seeds(project)
        since = self.data["checked"].get(project) or time.time() - 90 * DAY
        # Anything already in the Library (any project, any version), and anything Scout has shown before.
        known = self._known(project)
        candidates = []
        for search in self._searches(project, seeds):
            for after in (since, 0):
                if settings["openalex"]:
                    candidates += _openalex(search.strip('"'), after)
                if settings["arxiv"]:
                    words = search.strip('"').split()
                    candidates += _arxiv(f'all:"{" ".join(words)}"' if len(words) > 1 else f"all:{words[0]}", after)
                    time.sleep(3)  # arXiv asks for a pause between requests
        if settings["s2"]:
            candidates += _recommended(seeds["papers"], 0)
        fresh, seen = [], set(known)
        for paper in candidates:
            keys = _keys(paper)
            if keys & seen or not paper.get("abstract"):
                continue
            seen |= keys
            fresh.append(paper)

        # Close to the project's reading, its own writing, or its summary: worth Claude reading.
        writing = seeds["writing"] + ([{"name": "Your summary", "text": settings["summary"]}] if settings["summary"] else [])
        vectors = embed([w["text"][:4000] for w in writing]) if writing else None
        for paper in fresh:
            text = f"{paper['title']}. {paper['abstract'][:800]}"
            best = self.search(text, k=1, projects={project})
            paper["score"], near = (best[0].get("score", 0), best[0]["source"]) if best else (0.0, None)
            paper["near"] = near and (near.get("title") or near.get("name") or near.get("url"))
            if vectors is not None:
                similarity = vectors @ embed([text])[0]
                i = int(similarity.argmax())
                if float(similarity[i]) > paper["score"]:
                    paper["score"], paper["near"] = float(similarity[i]), writing[i]["name"]
        fresh = sorted((p for p in fresh if p["score"] >= PREFILTER), key=lambda p: -p["score"])[:20]

        about = settings["summary"] or ("A project whose reading includes: " + "; ".join(seeds["titles"][:12]))
        judged = _judge(about, fresh, self.turned_down(project)) if fresh else {}
        turned_down = []
        if judged is None:   # no Claude key: closeness alone, at the stricter bar
            kept = [p for p in fresh if p["score"] >= CLOSE]
        else:
            kept = [dict(p, why=judged[i]) for i, p in enumerate(fresh, 1) if i in judged]
            turned_down = [list(k) for i, p in enumerate(fresh, 1) if i not in judged for k in _keys(p)]
        # At most the weekly limit, counting what this week has found already.
        kept = kept[:self._room(project, "paper", settings["limit"])]
        for paper in kept:
            paper.update(id=uuid.uuid4().hex[:12], project=project, found=time.time(), state="new", kind="paper")
        with self.lock:
            if judged is not None:
                passed = self.data["passed"].setdefault(project, [])
                passed += [k for k in turned_down if k not in passed]
            self.data["papers"].extend(kept)
            self.data["checked"][project] = time.time()
            self._save()
        # The web: weekly, or on a project with an email, just before each email (see check_all).
        web = settings["web"] and not self.digest_settings(project)["on"]
        return kept + (self._check_web(project, settings, known) if web else [])

    def _known(self, project: str) -> set:
        """What not to show: anything in the Library (any project, any version), anything Scout has shown
        before, and anything turned down before, so older papers aren't judged again at every check."""
        return set().union(*(_keys(s) for s in self.sources()), *(_keys(p) for p in self.data["papers"]),
                           (tuple(k) for k in self.data["passed"].get(project, [])))

    def _room(self, project: str, kind: str, limit: int) -> int:
        """How many more of a kind this week can have: the limit is at most, never a target."""
        this_week = sum(1 for p in self.data["papers"] if p["project"] == project and p.get("kind", "paper") == kind
                        and p["found"] > time.time() - WEEK and not p.get("imported"))
        return max(0, limit - this_week)

    def _check_web(self, project: str, settings: Dict, known: set, slack: float = 0) -> List[Dict]:
        """Once a week: articles, code, datasets, and talks and notes from the web. Slack lets an email's
        search run a little early, so a weekly email doesn't miss it by minutes."""
        if time.time() - self.data["web_checked"].get(project, 0) < WEEK - slack:
            return []
        seeds = self.seeds(project)
        about = settings["summary"] or ("A project whose reading includes: " + "; ".join(seeds["titles"][:12]))
        shown = [p["title"] for p in self.data["papers"] if p["project"] == project]
        finds = _web(about, shown, seeds["titles"], self.turned_down(project))
        if finds is None:   # no Claude key, or the search failed: tried again at the next check
            return []
        kept, seen = [], set(known)
        for kind in WEB:
            room = self._room(project, kind, settings["limit"])
            for find in (f for f in finds if f["kind"] == kind):
                keys = _keys(find) | {("url", find["url"].rstrip("/").lower())}
                if room <= 0 or keys & seen:
                    continue
                seen |= keys
                room -= 1
                find.update(id=uuid.uuid4().hex[:12], project=project, found=time.time(), state="new", score=1.0)
                kept.append(find)
        with self.lock:
            self.data["papers"].extend(kept)
            self.data["web_checked"][project] = time.time()
            self._save()
        return kept

    def searchable(self, project: str) -> bool:
        """Whether the project has anything to search from: a summary, kept sources, or writing with phrases in it."""
        if self.settings(project)["summary"]:
            return True
        seeds = self.seeds(project)
        return bool(_queries(seeds["titles"]) + _phrases([w["text"] for w in seeds["writing"]]) or seeds["papers"])

    def digest_settings(self, project: str) -> Dict:
        """A project's email: on or off, every how many days (1 daily, 7 weekly), the weekday for
        weekly ones (0 = Monday), the time, and the day counting started from (for every n days)."""
        found = self.data["digests"].get(project) or {}
        return {"on": bool(found.get("on") and self.data.get("email")), "every": int(found.get("every", 7)),
                "day": found.get("day", 0), "time": found.get("time", "09:00"), "start": found.get("start") or time.time()}

    def _scheduled(self, project: str, now: Optional[float] = None) -> float:
        """The most recent time this project's email was due: on its weekday for weekly ones, otherwise
        every n days at its time, counted from the day it was set."""
        settings, now = self.digest_settings(project), now or time.time()
        hour, minute = (int(x) for x in settings["time"].split(":"))
        today = datetime.fromtimestamp(now).replace(hour=hour, minute=minute, second=0, microsecond=0)
        every = max(1, settings["every"])
        if every == 7:
            due = today.timestamp() - ((datetime.fromtimestamp(now).weekday() - settings["day"]) % 7) * 86400
        else:
            first = datetime.fromtimestamp(settings["start"]).replace(hour=hour, minute=minute, second=0, microsecond=0)
            days = (today.date() - first.date()).days
            due = today.timestamp() - (days % every) * 86400
        return due - every * 86400 if due > now else due

    def next_check(self, project: str) -> Optional[float]:
        settings = self.digest_settings(project)
        if settings["on"]:
            return self._scheduled(project) + max(1, settings["every"]) * 86400
        checked = self.data["checked"].get(project)
        return checked + DAY if checked else None

    def check_all(self, due_only: bool = False) -> List[Dict]:
        """Checks each project that's due: at its digest's day and time when it has one (then emails
        what's new), otherwise a week after its last check. Projects with nothing to search from are left."""
        if self.checking:
            return []
        self.checking = True
        try:
            new = []
            for project in self.projects():
                # Paused projects aren't searched or emailed, so cost nothing; Check now still works.
                if not self.searchable(project) or not self.settings(project)["on"]:
                    continue
                digest = self.digest_settings(project)
                if digest["on"]:
                    due = self._scheduled(project)
                    # Searched daily whatever the email's schedule, so a weekly email misses nothing a daily one would.
                    found = self.check(project) if not due_only or time.time() - self.data["checked"].get(project, 0) >= DAY else []
                    if due_only and self.data["sent"].get(project, 0) >= due:
                        new += found
                        continue
                    # The web searched just before the email, so each email has that week's web finds.
                    settings = self.settings(project)
                    if settings["web"]:
                        found += self._check_web(project, settings, self._known(project), slack=DAY / 2)
                    unsent = [p for p in self.data["papers"] if p["project"] == project and p["state"] == "new" and not p.get("emailed")]
                    if unsent and self.email(unsent, project).get("ok"):
                        with self.lock:
                            for p in unsent:
                                p["emailed"] = True
                    with self.lock:
                        self.data["sent"][project] = time.time()
                        self._save()
                    new += found
                elif not due_only or time.time() - self.data["checked"].get(project, 0) >= DAY:
                    new += self.check(project)
            return new
        finally:
            self.checking = False

    def papers(self, project: str) -> Dict:
        listed = [p for p in self.data["papers"] if p["state"] != "dismissed" and (project == "all" or p["project"] == project)
                  and (project != "all" or p["project"] in self.projects())]
        checked = self.data["checked"].get(project) if project != "all" else max(self.data["checked"].values(), default=None)
        return {"papers": sorted(listed, key=lambda p: (-p["found"], -p["score"]))[:100], "checked": checked,
                "searchable": project == "all" or self.searchable(project),
                "next": self.next_check(project) if project != "all" else None,
                # A project with an email has its web search just before each email.
                "web_next": None if project == "all" else self.next_check(project) if self.digest_settings(project)["on"]
                            else self.data["web_checked"].get(project, 0) + WEEK,
                "checking": self.checking, "email": self.data.get("email", ""),
                "digest": self.digest_settings(project) if project != "all" else None,
                "settings": self.settings(project) if project != "all" else None}

    def turned_down(self, project: str) -> List[str]:
        """The finds the person dismissed, newest first, each with their reason if they gave one, so later
        searches leave out things like them."""
        dismissed = sorted((p for p in self.data["papers"] if p["project"] == project and p["state"] == "dismissed"),
                           key=lambda p: -(p.get("dismissed") or p.get("found") or 0))[:30]
        return [p["title"] + (f" (their reason: {p['reason']})" if p.get("reason") else "") for p in dismissed]

    def dismissed(self, project: str) -> List[Dict]:
        """A project's dismissed finds, newest first, with their reasons."""
        return sorted((p for p in self.data["papers"] if p["project"] == project and p["state"] == "dismissed"),
                      key=lambda p: -(p.get("dismissed") or p.get("found") or 0))

    def set_reason(self, paper_id: str, reason: str) -> Dict:
        """Gives (or changes, or with an empty one clears) a dismissed find's reason, after the fact."""
        with self.lock:
            paper = next((p for p in self.data["papers"] if p["id"] == paper_id and p["state"] == "dismissed"), None)
            if paper is None:
                return {"ok": False}
            if reason.strip():
                paper["reason"] = reason.strip()
            else:
                paper.pop("reason", None)
            self._save()
        return {"ok": True}

    def mark(self, paper_id: str, state: str, reason: str = "") -> Dict:
        with self.lock:
            paper = next((p for p in self.data["papers"] if p["id"] == paper_id), None)
            if paper is None:
                return {"ok": False}
        if state == "added":
            result = self.add(paper["url"], paper["project"], paper)
            if not result.get("ok"):
                return result
        if state == "saved":   # saved from the browser, by the extension
            state = "added"
        with self.lock:
            paper["state"] = state
            if state == "dismissed":
                paper["dismissed"] = time.time()
                if reason.strip():
                    paper["reason"] = reason.strip()
            self._save()
        return {"ok": True}

    def set_email(self, project: str, address: Optional[str] = None, on: Optional[bool] = None,
                  day: Optional[int] = None, at: Optional[str] = None, every: Optional[int] = None) -> Dict:
        """A project's email: on or off, every how many days, its weekday (weekly ones) and time
        ("HH:MM"), and the address."""
        with self.lock:
            if address is not None:
                self.data["email"] = address.strip()
            settings = self.data["digests"].setdefault(project, {"on": False, "every": 7, "day": 0, "time": "09:00"})
            if every is not None and 1 <= int(every) <= 60:
                if int(every) != settings.get("every"):
                    settings["start"] = time.time()  # every n days counts from today
                settings["every"] = int(every)
            settings.setdefault("start", time.time())
            if on is not None:
                settings["on"] = bool(on and self.data["email"])
            if day is not None and 0 <= int(day) <= 6:
                settings["day"] = int(day)
            if at and re.fullmatch(r"\d{2}:\d{2}", at):
                settings["time"] = at
            if settings["on"]:
                # Turned on or moved: due from now on, not for the week already gone.
                self.data["sent"][project] = max(self.data["sent"].get(project, 0), self._scheduled(project))
            self._save()
        return {"ok": True, "email": self.data["email"], "digest": self.digest_settings(project)}

    def digest(self, papers: List[Dict], since: Optional[float] = None) -> str:
        """The email: the week, then each section's finds, each with where it's from, why, and its link."""
        projects = list(dict.fromkeys(p["project"] for p in papers))
        lines = [f"Scout, {_span(papers, since)}"]
        for project in projects:
            if len(projects) > 1:
                lines += ["", project or "No project", "=" * len(project or "No project")]
            mine = [p for p in papers if p["project"] == project]
            for kind, heading in KINDS.items():
                found = [p for p in mine if p.get("kind", "paper") == kind]
                if not found:
                    continue
                lines += ["", heading.upper()]
                for p in found:
                    date = datetime.fromtimestamp(p["published"], timezone.utc).strftime("%-d %b %Y") if p.get("published") else ""
                    where = " · ".join(x for x in (p.get("venue") or ("arXiv" if kind == "paper" else ""), date) if x)
                    lines += ["", p["title"]] + ([where] if where else []) + \
                             [p.get("why") or (f"Close to {p['near']}." if p.get("near") else ""), p["url"]]
        lines += ["", "Open Scout in Referee to add or dismiss them: referee://open/scout"]
        return "\n".join(l for l in lines if l is not None)

    def digest_html(self, papers: List[Dict], since: Optional[float] = None) -> str:
        """The email as a newsletter: every colour set, so mail apps don't recolour it (Mail sends it inside
        a quotation, which an iPhone otherwise shows in purple)."""
        from html import escape
        ink, soft, faint, line, link, paper = "#1d1d1f", "#555555", "#8a8a8e", "#e5e5ea", "#0b5cad", "#ffffff"
        projects = list(dict.fromkeys(p["project"] for p in papers))
        font = "font-family:-apple-system,'Helvetica Neue',Helvetica,Arial,sans-serif;"
        rows = []
        for project in projects:
            mine = [p for p in papers if p["project"] == project]
            rows.append(f'<tr><td style="padding:28px 28px 6px;{font}color:{faint};font-size:13px;">Scout · '
                        f'{_span(papers, since)}</td></tr>'
                        f'<tr><td style="padding:0 28px 4px;{font}color:{ink};font-size:24px;font-weight:600;">{escape(project or "No project")}</td></tr>'
                        f'<tr><td style="padding:0 28px 18px;{font}color:{soft};font-size:15px;">{len(mine)} new find{"s" if len(mine) != 1 else ""}</td></tr>')
            for kind, heading in KINDS.items():
                found = [p for p in mine if p.get("kind", "paper") == kind]
                if not found:
                    continue
                rows.append(f'<tr><td style="padding:14px 28px 4px;border-top:1px solid {line};{font}color:{faint};font-size:12px;'
                            f'letter-spacing:0.06em;text-transform:uppercase;">{heading}</td></tr>')
                for p in found:
                    date = datetime.fromtimestamp(p["published"], timezone.utc).strftime("%-d %b %Y") if p.get("published") else ""
                    where = " · ".join(x for x in (p.get("venue") or ("arXiv" if kind == "paper" else ""), date) if x)
                    why = p.get("why") or (f"Close to {p['near']}." if p.get("near") else "")
                    rows.append(f'<tr><td style="padding:10px 28px 16px;{font}">'
                                f'<div style="color:{faint};font-size:12px;margin:0 0 3px;">{escape(where)}</div>'
                                f'<div style="color:{ink};font-size:17px;font-weight:600;line-height:1.35;margin:0 0 6px;">{escape(p["title"])}</div>'
                                f'<div style="color:{soft};font-size:14px;line-height:1.5;margin:0 0 8px;">{escape(why)}</div>'
                                f'<a href="{escape(p["url"])}" style="color:{link};font-size:14px;text-decoration:none;">Open →</a></td></tr>')
        rows.append(f'<tr><td style="padding:18px 28px 28px;border-top:1px solid {line};{font}color:{faint};font-size:13px;">'
                    f'<a href="referee://open/scout" style="color:{link};text-decoration:none;">Open Scout in Referee</a> to add or dismiss them.</td></tr>')
        # Mail sends this inside a quotation; this turns off how mail apps draw one (a coloured bar and text).
        quote = ('<style>blockquote, blockquote[type=cite] {border:0 !important;border-left:0 !important;'
                 'padding:0 !important;margin:0 !important;color:inherit !important;}</style>')
        return (quote + f'<div style="background:#f2f2f7;padding:16px 0;margin:0;border:0;">'
                f'<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:600px;margin:0 auto;'
                f'background:{paper};border-radius:12px;border-collapse:separate;">{"".join(rows)}</table></div>')

    def email(self, papers: List[Dict], project: str = "") -> Dict:
        """Sends a project's digest with the Mail app, from its default account, to the address set in Scout."""
        address = self.data.get("email")
        if not address or not papers:
            return {"ok": False, "reason": "Nothing to send"}
        subject = f"Scout: {len(papers)} new find{'s' if len(papers) != 1 else ''}" + (f" for {project}" if project else "")
        quote = lambda s: '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'
        # The newsletter layout, from "Referee": Mail wraps a scripted email in a quotation, which an iPhone shows
        # in purple when the text is plain, so every colour is set in the email itself.
        html = self.digest_html(papers, self.data["sent"].get(project))
        script = (f"tell application \"Mail\"\n set m to make new outgoing message with properties "
                  f"{{subject:{quote(subject)}, sender:{quote(f'Referee <{address}>')}, visible:false}}\n"
                  f" set html content of m to {quote(html)}\n"
                  f" tell m to make new to recipient at end of to recipients with properties {{address:{quote(address)}}}\n"
                  f" send m\nend tell")
        done = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=60)
        return {"ok": done.returncode == 0, "reason": done.stderr.strip()[:200]}

    def watch(self, every: float = 600) -> None:
        def loop():
            time.sleep(60)
            while True:
                try:
                    self.check_all(due_only=True)
                except Exception:
                    pass
                time.sleep(every)
        threading.Thread(target=loop, daemon=True).start()
