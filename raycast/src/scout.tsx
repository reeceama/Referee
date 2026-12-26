import { Action, ActionPanel, Form, Icon, List, open, showToast, Toast, useNavigation } from "@raycast/api";
import { useEffect, useState } from "react";
import { currentProject, referee } from "./referee";

// Scout: the current project's new finds, in the same sections as the app, to open, add to the
// Library or dismiss without leaving Raycast.

type Find = { id: string; kind?: string; title: string; url: string; venue?: string; published?: string; why?: string; abstract?: string; authors?: string[]; state: string };

const KINDS: [string, string, Icon][] = [
  ["paper", "Academic papers", Icon.Document],
  ["article", "Articles", Icon.Text],
  ["code", "Code", Icon.Code],
  ["dataset", "Datasets", Icon.HardDrive],
  ["talk", "Talks and notes", Icon.Video],
];

export default function Command() {
  const [finds, setFinds] = useState<Find[]>();
  const [project, setProject] = useState("");
  const [error, setError] = useState<string>();

  useEffect(() => {
    (async () => {
      try {
        const name = await currentProject();
        setProject(name);
        const found = await referee<{ papers: Find[] }>(`scout?project=${encodeURIComponent(name)}`);
        setFinds(found.papers.filter((p) => p.state === "new"));
      } catch (e) {
        setError((e as Error).message);
        setFinds([]);
      }
    })();
  }, []);

  const { push, pop } = useNavigation();

  async function mark(find: Find, state: "added" | "dismissed", reason = "") {
    const toast = await showToast({ style: Toast.Style.Animated, title: state === "added" ? "Adding to Library" : "Dismissing" });
    const result = await referee<{ ok?: boolean; open?: string }>("scout/paper", { id: find.id, state, reason }).catch(() => ({ ok: false }) as { ok?: boolean; open?: string });
    if (result.open) {
      // The site blocks Referee but not a browser: the browser extension saves it from there.
      await open(result.open);
      toast.style = Toast.Style.Success;
      toast.title = "Saving from your browser";
      setFinds((all) => all?.filter((f) => f.id !== find.id));
      return;
    }
    if (result.ok === false) {
      toast.style = Toast.Style.Failure;
      toast.title = state === "added" ? "Couldn't add it" : "Couldn't dismiss it";
      return;
    }
    toast.style = Toast.Style.Success;
    toast.title = state === "added" ? "Added to Library" : "Dismissed";
    setFinds((all) => all?.filter((f) => f.id !== find.id));
  }

  return (
    <List isLoading={finds === undefined} isShowingDetail={(finds?.length ?? 0) > 0} navigationTitle={project || undefined}
      searchBarPlaceholder="Search finds">
      <List.EmptyView icon={error ? Icon.ExclamationMark : Icon.Tray} title={error ?? "No new finds"}
        description={error ? undefined : project ? `In ${project}` : undefined} />
      {KINDS.map(([kind, heading, icon]) => {
        const shown = (finds ?? []).filter((f) => (f.kind ?? "paper") === kind);
        return (
          <List.Section key={kind} title={heading}>
            {shown.map((f) => (
              <List.Item key={f.id} icon={icon} title={f.title} keywords={[f.venue ?? "", ...(f.authors ?? [])]}
                detail={<List.Item.Detail markdown={detail(f)} />}
                actions={
                  <ActionPanel>
                    <Action.OpenInBrowser url={f.url} />
                    <Action title="Add to Library" icon={Icon.Plus} shortcut={{ modifiers: ["cmd"], key: "a" }} onAction={() => mark(f, "added")} />
                    <Action title="Dismiss" icon={Icon.XMarkCircle} shortcut={{ modifiers: ["cmd"], key: "d" }} onAction={() => mark(f, "dismissed")} />
                    <Action title="Dismiss with Reason" icon={Icon.XMarkCircle} shortcut={{ modifiers: ["cmd", "shift"], key: "d" }}
                      onAction={() => push(<Reason find={f} done={(reason) => { pop(); mark(f, "dismissed", reason); }} />)} />
                    <Action.Open title="Open in Referee" target="referee://open/scout" icon={Icon.AppWindow} shortcut={{ modifiers: ["cmd"], key: "o" }} />
                    <Action.CopyToClipboard title="Copy Link" content={f.url} />
                  </ActionPanel>
                }
              />
            ))}
          </List.Section>
        );
      })}
    </List>
  );
}

// Why a find is dismissed, so Scout leaves out finds like it later.
function Reason(props: { find: Find; done: (reason: string) => void }) {
  return (
    <Form navigationTitle="Dismiss" actions={<ActionPanel><Action.SubmitForm title="Dismiss" onSubmit={(v: { reason: string }) => props.done(v.reason)} /></ActionPanel>}>
      <Form.Description text={props.find.title} />
      <Form.TextField id="reason" title="Reason" />
    </Form>
  );
}

function detail(f: Find): string {
  const where = [f.venue, f.published?.slice(0, 4)].filter(Boolean).join(" · ");
  const authors = (f.authors ?? []).slice(0, 4).join(", ") + ((f.authors?.length ?? 0) > 4 ? " and others" : "");
  return [`## ${f.title}`, where && `*${where}*`, authors, f.why, f.abstract].filter(Boolean).join("\n\n");
}
