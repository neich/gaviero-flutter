# Gaviero Remote

Android (and iOS-capable) client for the gaviero TUI's remote sidecar. Pair
once per machine, pick which running instance to attach to, and drive every
conversation tab independently of the desktop's active tab.

Everything goes through **gaviero-relay**: one subdomain on port 443 of a VPS
you control. The relay is the
optional `crates/gaviero-relay` server in the gaviero repo; deployment is in its
README, and the full setup is in `docs/remote-relay.md`. Wire protocol **1.3**
(`gaviero.v1`).

```
phone ──TLS (SNI = <workspace-id>-<machine>.<relay host>)──▶ relay :443 ──▶ gaviero sidecar
gaviero ──wss://<relay host>/v1/host (dials out)──────────▶ relay
phone alert service ◀── /v1/phone/stream ── relay
```

## Desktop setup

Put the same two keys in `~/.gaviero/settings.json` on every machine:

```json
{ "remote": { "relay": {
    "host": "gaviero.example.com",
    "secret": "<the relay's --secret-file contents>"
} } }
```

Without `remote.relay.host` the sidecar does not start. With it, the sidecar
binds loopback only and dials out to the relay, so the machine needs no open
port and no DNS record. In the TUI, `/remote` shows
`Relay: wss://… — route … — registered`. Any other state (a 401, a timeout)
tells you why the phone can't connect.

## Security

- **End-to-end TLS:** TLS runs from the phone to the sidecar. The relay only
  sees the route name and ciphertext.
- **Pinned CA:** the pairing QR carries the machine's private CA (`tls_ca`).
  The app trusts **only** that CA for the machine (never the system roots)
  and keeps host-name checking on.
- **Routing:** with `relay_host` in the QR, every connection to that machine is
  dialled to the relay on 443. TLS starts with SNI = the URL host, which is the
  instance's route and is never looked up in DNS. Both pieces are in
  `lib/src/services/pinned_tls.dart`.

## Pairing

1. On the PC, in the gaviero TUI, run `/remote`.
2. In the app, scan the QR (FAB on the instance picker, or **Pair a
   machine**).
3. The token is stored in platform secure storage. It is never logged or
   put in a URL.

Pair by QR: it is the only way to pair a machine, because only the QR carries
the CA and the relay fields. The manual form (machine + token) only replaces
the token of a machine already paired by QR. A QR from a gaviero without
`remote.relay.host` is refused with that hint.

A QR's token is a **machine** token: every workspace on that PC reuses it.
`/remote rotate` on the desktop invalidates it; the app returns to pairing
for that machine only.

## Instances

The home screen lists every paired machine and every instance last seen on
it. One QR is enough per machine: every instance's route serves the machine's
instance list (`/v1/instances`) through the relay, so the other running
workspaces on that PC show up without scanning their QRs.

| Chip | Meaning |
|---|---|
| online | Listed by the machine (heartbeat ≤ 90 s) |
| in use | Another phone is connected — connecting replaces it |
| offline | Known, but not listed this refresh |
| unknown | `GET /v1/instances` returned 404 (1.0 desktop); still connectable |
| needs pairing | Token got `401` / close `4001` / `4006` |

Pull to refresh. Tap a row to connect (one instance at a time). Long-press
forgets that instance; machine overflow forgets the whole machine.

If a last-used instance is stored, the app opens chat immediately; the
connection banner covers "instance offline".

## Alerts

Pairing a relay machine starts the app's own alert service,
`RelayAlertService.kt`, and asks once for the battery-optimisation
exemption. The ntfy app is not needed. The service is a `specialUse`
foreground service with a permanent low-priority notification. It holds the
relay's `/v1/phone/stream` (NDJSON over HTTPS), one stream per relay.
- **Delivery:** it posts "<workspace> · Agent finished / needs you" while the
  phone is locked or the app is closed. The relay sends only
  `{machine, workspace, conv, kind}`; the app writes the text.
- **Resilience:** it reconnects on network/VPN changes and restarts after a
  reboot (`BootReceiver.kt`). An alarm finds a stream that died without
  closing; the relay then replays what was missed (it keeps alerts for 6 h),
  so an alert can be a few minutes late instead of lost.
- **Battery:** an idle stream costs one radio wake-up per keepalive line. The
  app asks the relay for one every 210 s, and drops to 60 s on a network that
  forgets idle connections sooner. This needs a relay that knows the
  `keepalive` parameter; an older one keeps sending every 25 s. The chat
  connection is separate: it closes 30 s after the app leaves the screen and
  reconnects when you come back. No wake lock is held while idle.
- **Tapping** an alert opens `gaviero-remote://open?host=&workspace=&conv=`,
  the conversation if the instance is paired, otherwise the instance picker.
- **No duplicates:** in-app local notifications are skipped for relay
  machines.
- **Plumbing:** native Kotlin with `HttpURLConnection` + `org.json`, so no new
  package. Dart only pushes the config through the `dev.gaviero/relay_alerts`
  MethodChannel (`lib/src/services/relay_alerts.dart`).

On the desktop, ntfy publishing still runs while
`notifications.ntfy.enabled` is on. Turn it off once relay alerts reach your
phone.

## Tabs

A scrollable strip under the app bar lists every conversation in desktop
order. The tab you are looking at is local (`viewedId`); the desktop's
active tab is marked in the drawer but not followed unless **Follow
desktop** is on.

Composer, interrupt, permissions, and paging target the viewed tab.
**Show on desktop** (tab long-press / drawer overflow) is the explicit
desktop-switch command.

## `@` file references

Typing `@` in the composer lists matching workspace files from the desktop
(same matcher as the desktop popup); tapping one inserts `@<path> `, and the
desktop reads that file into the prompt on send. Needs a gaviero build that
advertises the `file_completions` capability — older desktops simply show no
suggestions.

## `$` skills

Typing `$` and at least two letters lists matching skills from the desktop's
catalog, each with its description (same matcher and ranking as the desktop
popup). Tapping one inserts exactly what the desktop would — `$name`,
`$label/name` when two scopes share the name, `()` when it takes arguments —
and the desktop resolves the skill on send. `\$` stays literal. Needs a gaviero
build that advertises `skill_completions` (protocol 1.8); older desktops simply
show no suggestions.

## Previous prompts

The ↑ / ↓ buttons at the left of the slash chips walk the viewed
conversation's sent prompts, like Up / Down in the desktop chat. ↑ puts the
previous prompt in the box, ready to edit or resend. ↓ goes to the next one,
and ↓ past the newest gives back what you were typing. Sending ends browsing,
and the next ↑ starts again from the newest. The list is every user message
loaded on the phone; scroll up to load older pages. Truncated prompts
(over 128 KiB) are left out. A hardware keyboard's arrow keys follow the
desktop rule: Up browses only from an empty box or while browsing, and moves
the caret first in a multi-line prompt.

## Sections

A bar at the top of every connected screen switches between **Files**,
**Shells**, **Swarm**, and **Conversations**; it stays visible over opened
files and reviews too. On a narrow phone only the selected section shows its
name; the others show their icon (long-press for the name). Each section keeps its state while you are elsewhere — the
expanded folders and open file, the selected shell tab and its unsent
command, the conversation and scroll position — so switching back lands where
you left off. A section is loaded the first time you open it; a hidden Shells
or Swarm section stops polling. After a reconnect, Files reopens the folders that were
open and Shells returns to the same tab. Back closes what the section opened,
then returns to Conversations. Conversations shows a badge for permission
requests while you are in another section.

The server icon at the left of the bar opens the instance picker from any
section; Back returns to the instance you came from, untouched. Every
instance keeps its sections and conversations when you switch away, so
coming back lands where you left off. Only the instance on screen holds a
connection: the one you leave disconnects (so it never displaces another
device), and reconnects with a fresh snapshot when you return. The four most
recently used instances are kept, in memory only — a cold start opens the
last instance with fresh sections.

## Swarm

The **Swarm** section mirrors the desktop SWARM panel (`Alt+W`), read-only:
the script, its phase, tier and estimated cost, the running / queued / done /
failed counts and the run-wide message; one row per agent with its state, tier
(`C` cheap, `E` expensive), latest activity and run time; and below them the
chosen agent's output — streamed text, tool calls, state changes and file
writes, scrolled to the end until you scroll up. The header over the output
names the agent and its `provider:model`, plus its branch and changed files
once the run finishes. The expand button hides the agent rows.

Until you tap an agent the output follows the computer's selection (which
follows the agent that started last); tapping one never moves the desktop's,
and the locate button returns to following it. The desktop runs one script at
a time, so the section shows that run — after it ends, until the next starts.
Scripts are started and stopped on the computer only. Polls once a second
while the section is on screen and sends only output that changed (at most the
newest 64 KiB). Needs a gaviero build that advertises `swarm_activity`
(protocol 1.10); older desktops show an update message.

## CLI runs

The instances screen has two tabs: **Instances** and **CLI runs**. The CLI runs
tab lists the `gaviero-cli` runs of every paired computer: script, folder,
computer, state (running, completed, completed with failures, failed, or
interrupted when the CLI process went away), start time and agent counts.
Running ones come first, then the newest. Each computer keeps its newest 20. Tap
a run to open it in the same view as the Swarm section: header, agent rows and
the chosen agent's output. That view follows the agent that started last until
you tap one. It is read-only.

A computer serves its CLI runs through any running Gaviero window with remote
on (`GET /v1/cli-runs`, protocol 1.11), so a run is visible only while one is
open there. The tab polls every 3 s while shown, and an open run every second
until it has finished. Computers on an older Gaviero, or not reachable, get a
note under the list.

## Explorer

The **Files** section is a read-only view of the desktop workspace. Root folders match the desktop explorer and `@` completion; tap a
folder to expand it (directories first, `.git` hidden) and tap a file to open
it. Rust, TypeScript, and every other grammar-backed language are highlighted
from the desktop's tree-sitter captures; Markdown opens in **Preview** with a
**Raw** toggle. Files over 48 KiB show the first 48 KiB without highlighting,
and binary files are not shown. Nothing here writes — there is no save,
rename, or delete action.

The search button in an open file's title bar finds text in what is shown:
a Markdown **Preview** is searched as rendered (no `**`, link targets or
fence markers), **Raw** and code as written, ignoring case. Every match is
highlighted, the current one in orange, with a `3/12` counter; the ↑ and ↓
arrows step through them and wrap at either end. A new search starts at the
top of the view rather than the top of the file. Back (or the arrow on the
left) closes the search before it closes the file.

Links in a Markdown preview are followed. `http`, `https`, and `mailto`
links (bare URLs too) open in the phone's browser or mail app; other schemes
and paths on the computer's disk are refused with a message. Workspace links
resolve against the open file (`/x` is the root of its workspace folder, and
nothing climbs out of it) and open another viewer; Back returns to the
previous one. A line target — `#L42`, `#L10-L20`, or `path:42` — scrolls to
those lines and marks them, switching a Markdown file to **Raw**. A heading
anchor — `#install` in the same document, or `setup.md#install` — scrolls
the **Preview** to that heading (GitHub-style slugs: lower case, punctuation
dropped, spaces as hyphens, repeats numbered `-1`, `-2`; the heading text
itself also works); `#` alone goes back to the top, and an anchor with no
matching heading says so. Folder links are not followed yet. Links in chat
work the same way, read from the workspace root:
a first segment naming a workspace folder picks it, anything else is read
from the first folder, and the file opens in **Files**. Needs a gaviero build that advertises the
`file_browser` capability; older desktops show an update hint and receive no
requests.

## Turn review

When a chat turn changes files on disk, the desktop holds that
conversation's next prompt until every changed file is decided. The chat
view shows a review card listing each file (A/M/D, overlap / binary /
"can only be accepted" flags) with four decisions, each applied at once:
**Accept** / **Reject** a file, **Accept all** / **Reject all** for the files
still undecided. Reject goes back to the pre-prompt version; decisions are
final. Send is disabled for prompts (slash lines still go) until the last
file is decided. Rejecting a file edited after the turn needs a confirmation
that only the desktop can give. Needs a gaviero build that advertises the
`turn_review` capability.

A review whose conversation has no tab here (closed on the desktop, or none
named) is never hidden: a badge in the app bar opens a list of them. Values
from a newer desktop (an unknown change kind, decision, or outcome) show as
`?` / "decided on desktop" rather than discarding the snapshot that carried
them. `/reset` and `/clear` say so when a review is pending — clearing the
chat does not decide it.

## Build

```bash
flutter test
flutter analyze
flutter build apk --release
```

Toolchain pin: Flutter 3.47.4 / Dart 3.13.3. Do not add `http`, `dio`,
Riverpod, or a router package. `app_links` (^7.2.1) is the one extra package
allowed; it routes alert taps (`gaviero-remote://open?…`) to the instance.
