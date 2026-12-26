# Referee Word helper

Checks the document open in Word as you write, with no add-in and no panel. When you pause, each new finished sentence is checked against your reading:

- supported claims are underlined green and cited, and a reference list is kept at the end of the document, starting on a new page;
- contradicted claims get a wavy red underline, and wording problems a wavy amber one (or highlights, or nothing, as chosen in Referee's settings);
- every warning (misquotes, figures, mixed evidence, claims needing a source, and so on) is added as a Word comment.

Typing in Word also tells the server you're writing, so the browser extension captures what you read. Only one helper runs at a time, so nothing is cited twice.

It works with Word for Mac, through AppleScript. It only attaches to Word when Word is already open, and it only edits the document you're working in.

## Install

Referee.app (`sh macapp/build.sh`) runs the helper while it is open; turn on "Open Referee at login" in its settings. The first time, macOS asks whether the helper may control Microsoft Word: allow it.

## Settings

`~/.referee/config.json` (created on first run):

```json
{"style": "apa"}
```

`style` is `apa`, `harvard`, `mla`, `ieee` or `ams`. Checking uses the current project chosen in the browser extension's popup.

## Limits

- Citations and the reference list are plain text, not Word citation fields.
- New entries are added to the end of the reference list rather than sorted into it.
- Positions are worked out from the document's text, so a sentence inside a table or next to a field may be skipped rather than risk marking the wrong text.
