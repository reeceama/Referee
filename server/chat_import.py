"""AI use read from the export files Claude and ChatGPT let you download, so the log needn't be typed.

Claude (Settings → Privacy → Export data) and ChatGPT (Settings → Data controls → Export data) each
send a .zip with a conversations.json in it. Each chat becomes a choice: the person ticks the ones
that belong to a project, and each ticked chat becomes an entry with its date, tool and model (when
the export names it), its title as what it was used for, and its first question and answer. How the
output was checked is left for the person to write. The file is read on this Mac and never sent anywhere.
"""

import json
import zipfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, List

KEEP = 1500   # characters kept of the first question and answer: the gist, not the whole chat


def _read(path: str):

    file = Path(path).expanduser()
    if file.suffix.lower() == ".zip":
        with zipfile.ZipFile(file) as archive:
            name = next((n for n in archive.namelist() if n.rsplit("/", 1)[-1] == "conversations.json"), None)
            if not name:
                raise ValueError("no conversations.json")
            return json.loads(archive.read(name))
    return json.loads(file.read_text(encoding="utf-8"))


def _clip(text: str) -> str:

    text = (text or "").strip()
    return text if len(text) <= KEEP else text[:KEEP].rsplit(" ", 1)[0] + " …"


def _day(value) -> str:

    if isinstance(value, (int, float)):
        return datetime.fromtimestamp(value, timezone.utc).astimezone().date().isoformat()
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00")).astimezone().date().isoformat()
    except ValueError:
        return ""


def _claude(chat: Dict) -> Dict:

    def text(message):
        parts = [c.get("text") or "" for c in message.get("content") or [] if c.get("type") == "text"]
        return "\n\n".join(p for p in parts if p) or message.get("text") or ""
    messages = [m for m in chat.get("chat_messages") or [] if text(m).strip()]
    asked = next((text(m) for m in messages if m.get("sender") == "human"), "")
    answered = next((text(m) for m in messages if m.get("sender") == "assistant"), "")
    return {"id": chat.get("uuid") or "", "title": (chat.get("name") or "").strip(), "date": _day(chat.get("created_at")),
            "tool": "Claude", "version": "", "messages": len(messages), "prompt": _clip(asked), "response": _clip(answered)}


def _chatgpt(chat: Dict) -> Dict:

    # The chat is a tree of messages; the branch shown is the one ending at current_node.
    mapping = chat.get("mapping") or {}
    path, node = [], chat.get("current_node")
    while node and node in mapping:
        path.append(mapping[node])
        node = mapping[node].get("parent")
    path.reverse()

    def text(message):
        parts = ((message or {}).get("content") or {}).get("parts") or []
        return "\n\n".join(p for p in parts if isinstance(p, str) and p.strip())
    messages = [n["message"] for n in path if n.get("message") and text(n["message"]).strip()
                and n["message"].get("author", {}).get("role") in ("user", "assistant")]
    asked = next((text(m) for m in messages if m["author"]["role"] == "user"), "")
    answered = next((text(m) for m in messages if m["author"]["role"] == "assistant"), "")
    models = [m.get("metadata", {}).get("model_slug") for m in messages if m.get("metadata", {}).get("model_slug")]
    model = chat.get("default_model_slug") or (models[0] if models else "")
    return {"id": chat.get("conversation_id") or chat.get("id") or "", "title": (chat.get("title") or "").strip(),
            "date": _day(chat.get("create_time")), "tool": "ChatGPT", "version": model if model not in ("auto",) else "",
            "messages": len(messages), "prompt": _clip(asked), "response": _clip(answered)}


def read(path: str) -> List[Dict]:

    """
    The chats in an export, newest first: [{"id", "title", "date", "tool", "version", "messages", "prompt", "response"}].
    Raises ValueError for a file that isn't a Claude or ChatGPT export.
    """

    data = _read(path)
    if not isinstance(data, list):
        raise ValueError("not a list of chats")
    chats = []
    for chat in data:
        if not isinstance(chat, dict):
            continue
        if "chat_messages" in chat:
            chats.append(_claude(chat))
        elif "mapping" in chat:
            chats.append(_chatgpt(chat))
    if data and not chats:
        raise ValueError("not a Claude or ChatGPT export")
    chats = [c for c in chats if c["id"] and c["messages"]]
    return sorted(chats, key=lambda c: c["date"], reverse=True)
