#!/usr/bin/osascript -l JavaScript
// Referee for Alfred: one keyword, "rf", then what you want, as Raycast's commands do.
//
//   rf                      the commands
//   rf search stat          Referee's search, its results here, or the full search window
//   rf notes | meetings | ai use | library | evidence | scout   the current project's, typed to narrow
//   rf project              switch project
//   rf note Title // body   a new note           rf ai Used for // tool // version // how you checked
//   rf link [url]           save a link (the page open in your browser, with none typed)
//   rf check some sentence  check it against your reading   rf research   research mode on or off
//   rf capture | var        open Referee's quick capture, or VAR
//
// It talks to Referee on this Mac (localhost), as the Raycast extension does: Referee has to be open.
// "filter" answers Alfred as you type; "run" does what was chosen and returns a line for the notification.

const app = Application.currentApplication();
app.includeStandardAdditions = true;
const SERVER = "http://localhost:8000";

const quote = (s) => "'" + String(s).replace(/'/g, "'\\''") + "'";

function referee(path, body) {
  const post = body === undefined ? "" : ` -X POST -H 'Content-Type: application/json' --data-binary ${quote(JSON.stringify(body))}`;
  let out;
  try {
    out = app.doShellScript(`/usr/bin/curl -sf -m 60 -H 'X-Referee: 1'${post} ${quote(SERVER + "/" + path)}`);
  } catch (e) {
    throw new Error("Referee isn't running. Open it, then try again.");
  }
  return JSON.parse(out || "null");
}

const enc = encodeURIComponent;
const today = () => new Date().toISOString().slice(0, 10);
const project = () => referee("settings").project || "";

// Words typed after a command narrow its list: every word somewhere in the item.
const narrow = (items, words, text) => items.filter((i) => words.every((w) => text(i).toLowerCase().includes(w)));

function item(title, subtitle, arg, extra) {
  return Object.assign({ title, subtitle: subtitle || "", arg, valid: arg !== undefined }, extra || {});
}

function full(title, body) {
  // ⌘L shows it in large type; ⌘C copies it.
  return { text: { largetype: body || title, copy: body || title } };
}

const COMMANDS = [
  ["search", "Search Referee", "Your notes, sources, meetings and reading"],
  ["notes", "Notes", "The current project's notes"],
  ["meetings", "Meetings", "The current project's meetings"],
  ["ai use", "AI use", "The current project's log of AI use"],
  ["library", "Library", "The current project's sources"],
  ["evidence", "Evidence", "Each checked claim, with what backs it"],
  ["scout", "Scout", "New papers for the current project"],
  ["project", "Switch project", "What you read is saved to the current project"],
  ["note", "New note", "rf note Title // the note"],
  ["ai", "Log AI use", "rf ai Used for // tool // version // how you checked"],
  ["link", "Save link", "The page open in your browser, or a link you type"],
  ["check", "Check text", "Against your reading"],
  ["research", "Research mode", "On or off"],
  ["capture", "Quick capture", "Referee's own capture window"],
  ["var", "VAR", "Open VAR"],
];

function filter(query) {
  const q = query.replace(/^\s+/, "");
  const lower = q.toLowerCase();
  const name = COMMANDS.map((c) => c[0]).sort((a, b) => b.length - a.length)
    .find((c) => lower === c || lower.startsWith(c + " "));
  if (!name) {
    // The commands, narrowed by what's typed; Tab fills one in.
    const words = lower.split(/\s+/).filter(Boolean);
    const found = narrow(COMMANDS, words, (c) => c[0] + " " + c[1]);
    return (found.length ? found : COMMANDS).map(([key, title, sub]) =>
      item(title, sub, undefined, { autocomplete: key + " ", valid: false }));
  }
  const rest = q.slice(name.length).trim();
  const words = rest.toLowerCase().split(/\s+/).filter(Boolean);

  switch (name) {
    case "search": {
      const out = [item(rest ? `Search Referee for “${rest}”` : "Open Referee's search", "In Referee's search window, with pages as they print",
                        "open:referee://find?q=" + enc(rest))];
      if (rest.length < 2) return out;
      const found = referee("find?q=" + enc(rest));
      for (const r of found.items || []) {
        const link = r.url ? "open:" + SERVER + "/open?url=" + enc(r.url) + (r.page ? "&page=" + r.page : "")
          : r.kind === "meeting" ? "open:referee://meeting/" + r.id : "open:referee://open/" + (r.kind === "ai-use" ? "ai-use" : "notes");
        out.push(item(r.title, [r.kind.replace("-", " "), r.detail].filter(Boolean).join(" · "), link, full(r.title, r.title)));
      }
      for (const p of found.passages || []) {
        out.push(item(p.display || p.text, [p.title, p.page ? "p. " + p.page : ""].filter(Boolean).join(" · "),
                      "open:" + SERVER + "/open?url=" + enc(p.url) + (p.page ? "&page=" + p.page : ""), full(p.display || p.text)));
      }
      return out;
    }
    case "notes": {
      const notes = referee("notes?project=" + enc(project())).slice().reverse();
      const shown = narrow(notes, words, (n) => (n.title || "") + " " + (n.body || ""));
      return shown.length ? shown.map((n) => item(n.title || "Untitled", (n.body || "").replace(/\s+/g, " ").slice(0, 120),
        "open:referee://note/" + n.id, full(n.title, `${n.title}\n\n${n.body || ""}`)))
        : [item("No notes found", project() ? "In " + project() : "")];
    }
    case "meetings": {
      const meetings = referee("meetings?project=" + enc(project())).sort((a, b) => (b.date || "").localeCompare(a.date || ""));
      const shown = narrow(meetings, words, (m) => [m.title, m.notes, m.attendees, m.decisions].join(" "));
      return shown.length ? shown.map((m) => {
        const actions = (m.actions || []).filter((a) => a.text).map((a) => `${a.done ? "✓" : "–"} ${a.text}${a.who ? ` (${a.who})` : ""}${a.due ? `, by ${a.due}` : ""}`);
        const text = [m.title || "Meeting", [m.date, m.attendees].filter(Boolean).join(" · "), m.notes, m.decisions && "Decisions: " + m.decisions,
                      actions.length && "Action points:\n" + actions.join("\n")].filter(Boolean).join("\n\n");
        return item(m.title || "Meeting", [m.date, m.attendees].filter(Boolean).join(" · "), "open:referee://meeting/" + m.id, full(m.title, text));
      }) : [item("No meetings found", project() ? "In " + project() : "")];
    }
    case "ai use": {
      const entries = referee("ai-log?project=" + enc(project())).sort((a, b) => (b.date || "").localeCompare(a.date || ""));
      const shown = narrow(entries, words, (e) => [e.purpose, e.tool, e.prompt, e.checked].join(" "));
      return shown.length ? shown.map((e) => {
        const text = [e.purpose || "AI use", [e.tool, e.version, e.date].filter(Boolean).join(" · "),
                      e.prompt && "What you asked: " + e.prompt, e.response && "What it gave you: " + e.response,
                      e.checked && "How you checked it: " + e.checked].filter(Boolean).join("\n\n");
        return item(e.purpose || "AI use", [e.tool, e.date].filter(Boolean).join(" · "), "open:referee://open/ai-use", full(e.purpose, text));
      }) : [item("No AI use found", project() ? "In " + project() : "")];
    }
    case "library": {
      const here = project();
      const sources = referee("sources").filter((s) => (s.project || "") === here);
      const shown = narrow(sources, words, (s) => [s.name, s.title, s.site, [].concat(s.authors || []).join(" ")].join(" "));
      return shown.length ? shown.map((s) => {
        const title = s.name || s.title || s.url;
        return item(title, [[].concat(s.authors || []).join(", "), s.site, (s.date || "").slice(0, 4)].filter(Boolean).join(" · "),
                    "open:" + SERVER + "/open?url=" + enc(s.url), { text: { copy: s.url, largetype: title } });
      }) : [item("No sources found", here ? "In " + here : "")];
    }
    case "evidence": {
      const claims = referee("claims?project=" + enc(project()));
      const shown = narrow(claims, words, (c) => c.sentence + " " + (c.document || ""));
      const verdict = (c) => c.label === "supports" ? (c.overstated ? "Backed, stated more strongly" : c.too_close ? "Backed, too close" : "Backed")
        : c.label === "contradicts" ? "Contradicted" : c.label === "misquote" ? "Misquoted" : "Needs a source";
      return shown.length ? shown.map((c) => {
        const source = (c.source || {}).title || (c.source || {}).url || "";
        return item(c.sentence, [verdict(c), source, c.page ? "p. " + c.page : "", c.document].filter(Boolean).join(" · "),
                    (c.source || {}).url ? "open:" + SERVER + "/open?url=" + enc(c.source.url) + (c.page ? "&page=" + c.page : "") : "open:referee://open/evidence",
                    full(c.sentence));
      }) : [item("No checked writing found", project() ? "In " + project() : "")];
    }
    case "scout": {
      const here = project();
      const papers = (referee("scout?project=" + enc(here)).papers || []).filter((p) => p.state !== "added");
      const shown = narrow(papers, words, (p) => [p.title, (p.authors || []).join(" "), p.abstract].join(" "));
      return shown.length ? shown.map((p) => item(p.title, [(p.authors || []).join(", "), p.year].filter(Boolean).join(" · "),
        "open:" + (p.url && p.url.startsWith("http") ? p.url : p.doi ? "https://doi.org/" + p.doi : "referee://open/scout"),
        full(p.title, `${p.title}\n\n${p.abstract || ""}`)))
        : [item("No new papers", here ? "Scout looks for papers for " + here : "")];
    }
    case "project": {
      const settings = referee("settings");
      const shown = narrow(settings.projects || [], words, (p) => p);
      return shown.map((p) => item(p, p === settings.project ? "Current" : "Switch to this project", "project:" + p));
    }
    case "note": {
      const [title, ...body] = rest.split("//");
      return [item(title.trim() ? `Save note “${title.trim()}”` : "New note", title.trim() ? "In the current project" : "rf note Title // the note",
                   title.trim() ? "note:" + JSON.stringify({ title: title.trim(), body: body.join("//").trim() }) : undefined)];
    }
    case "ai": {
      const [purpose, tool, version, checked] = rest.split("//").map((s) => s.trim());
      return [item(purpose ? `Log AI use: ${purpose}` : "Log AI use", purpose ? [tool, version].filter(Boolean).join(" · ") || "In the current project"
                   : "rf ai Used for // tool // version // how you checked",
                   purpose ? "ai:" + JSON.stringify({ purpose, tool: tool || "", version: version || "", checked: checked || "" }) : undefined)];
    }
    case "link": {
      const url = rest || frontPage();
      return [url.startsWith("http") ? item(`Save ${url}`, "As a source in the current project", "link:" + url)
        : item("Save link", "Type or paste a link, or open the page in your browser")];
    }
    case "check":
      return [rest ? item(`Check “${rest}”`, "Against your reading", "check:" + rest) : item("Check text", "rf check the sentence")];
    case "research":
      return [item(referee("writing").focus ? "Turn research mode off" : "Turn research mode on", "Pages you read are saved to the current project", "research")];
    case "capture":
      return [item("Quick capture", "Referee's capture window", "open:referee://capture")];
    case "var":
      return [item("Open VAR", "", "open:referee://open/var")];
  }
  return [];
}

// The page open in the front browser: Safari, or a Chromium browser.
function frontPage() {
  for (const name of ["Google Chrome", "Arc", "Brave Browser", "Microsoft Edge", "Safari"]) {
    try {
      const browser = Application(name);
      if (!browser.running()) continue;
      return name === "Safari" ? browser.documents[0].url() : browser.windows[0].activeTab.url();
    } catch (e) { /* not open, or no window */ }
  }
  return "";
}

function verdictLine(v) {
  if (!v || !v.match) return v && v.needs_source ? "Needs a source: nothing you've read supports it." : "Nothing in your reading speaks to it.";
  const where = [(v.source || {}).title, v.page ? "p. " + v.page : ""].filter(Boolean).join(", ");
  return (v.label === "supports" ? "Backed by " : v.label === "contradicts" ? "Contradicted by " : "Check the wording against ") + (where || "your reading") + ".";
}

function perform(arg) {
  const [kind, ...more] = arg.split(":");
  const value = more.join(":");
  switch (kind) {
    case "open":
      app.doShellScript("/usr/bin/open -g " + quote(value));
      return "";
    case "project":
      referee("settings", { project: value });
      return "Now in " + value;
    case "note": {
      const note = JSON.parse(value);
      referee("notes", { title: note.title, body: note.body, project: project(), attachments: [] });
      return "Note saved";
    }
    case "ai":
      referee("ai-log", Object.assign(JSON.parse(value), { project: project(), date: today(), prompt: "", response: "" }));
      return "AI use logged";
    case "link": {
      const result = referee("sources/add-url", { url: value });
      return result.ok ? "Saved to Referee" : result.reason || "Couldn't save that link";
    }
    case "check":
      return verdictLine(referee("check", { sentence: value, document: "Selected text (Alfred)" }));
    case "research": {
      const on = !referee("writing").focus;
      referee("focus", { on });
      const here = project();
      return on ? "Research mode on" + (here ? ": " + here : "") : "Research mode off";
    }
  }
  return "";
}

function run(argv) {
  const [mode, ...rest] = argv;
  const text = rest.join(" ");
  if (mode === "run") {
    try { return perform(text); } catch (e) { return e.message; }
  }
  try {
    return JSON.stringify({ items: filter(text) });
  } catch (e) {
    return JSON.stringify({ items: [item(e.message, "", undefined)] });
  }
}
