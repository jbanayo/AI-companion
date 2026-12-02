<p align="center">
  <img src="docs/app-icon.png" alt="The Companion app icon" width="160">
</p>

# The Companion

A macOS menu bar app with a todo list that Claude fills in, plus a few things for people who run coding agents all day:

- **The List:** your todos in one plain Markdown file. Claude Code, Codex and Claude Desktop add to it through a small MCP server, and the menu bar shows what's due.
- **"Waiting on you":** a dot in the menu bar when a Claude Code, Codex or Antigravity session needs you.
- **Saiyan mode:** keeps the Mac awake, lid closed included, while agents work, then sleeps or shuts down when they finish.
- **Teams review:** Claude reads your Microsoft Teams for anything that needs you, and you pick what goes on the list.
- **Telegram:** a digest of what's open, Plane mentions filed as tasks, and chat with Claude about them from your phone.
- **OpenRig teams:** see and steer [OpenRig](https://openrig.dev) agent teams from the popover and Telegram.

Everything runs locally on your Mac, on your own Claude login. Your tasks and settings stay in `data/`, which is gitignored.

## Layout

| Folder | What goes here |
|---|---|
| `spec/` | The `TODO.md` format spec (`format.md`) and `fixtures/`: example files with expected parse results. The MCP server and the app both test against these. |
| `mcp/` | `the-list-mcp`, the local MCP server Claude uses to add, list, and finish tasks. |
| `app/` | `app/TheList/` is the menu bar app. `app/TheListCore/` is the Swift package it uses to read and write `TODO.md`. |
| `hooks/` | Shell hooks: agent status for the "waiting on you" dot, and the guards that keep headless Claude runs read-only. |
| `data/` | **Your real tasks.** `TODO.md`, `settings.json`, `archive/` and the features' state. Gitignored; created on first run. |

## Getting started

You need macOS 14 or later, the Swift toolchain (Command Line Tools are enough), Node 20 or later, `jq`, and [Claude Code](https://claude.com/claude-code).

1. **Build the MCP server:** `cd mcp && npm install && npm run build`.
2. **Connect it to Claude Code** (tasks get `src:claude-code`):
   ```bash
   claude mcp add the-list -s user -- /path/to/node "<repo>/mcp/dist/index.js"
   ```
   Use an absolute path to Node 20+. A bare `node` fails when Claude Code starts without your shell's asdf or nvm setup, as it does in the app's headless runs.
3. **Tell Claude when to use it.** Add something like this to `~/.claude/CLAUDE.md`:
   > When the conversation produces an action item that I personally own, call `get_settings`; if `proactive` is true, propose it as a todo with a priority, group and link, and add it with `add_todo` once I confirm. "Put this in my todo list" means add it straight away.
4. **Build and start the app:**
   ```bash
   cd app/TheList
   ./build-app.sh --install   # builds The Companion.app, copies it to ~/Applications and starts it
   ```

The features below are optional and set up separately.

### Connecting Codex

In `~/.codex/config.toml`, use an absolute path to Node 20, because the Codex app doesn't load your shell's asdf or nvm setup:

```toml
[mcp_servers.the-list]
command = "/path/to/node"
args = ["<repo>/mcp/dist/index.js"]

[mcp_servers.the-list.env]
THE_LIST_SRC = "codex"
```

Restart Codex after editing. Each client sets `THE_LIST_SRC`, which tags the tasks it adds.

## Data

- `data/TODO.md` is the single source of truth. It's plain Markdown and safe to edit by hand. The format is in [spec/format.md](spec/format.md).
- `data/settings.json` holds:
  - `proactive` (`true`/`false`). When `false`, Claude stops suggesting tasks but still adds the ones you ask for.
  - `groups`, the menu in the popover header. Each group has an `id`, a `name`, and the `projects` it covers. A task shows under the group its `group:` key names, else under the group that lists its `project:` (spec §2.8). New Group… in the app adds one, and edits by hand show up live.
  - `owner.name`, your name, used in the prompts of the Telegram chat ("the user" if unset).
  - `plane`, `telegram`, `openrig` and `teamsReview`, described with each feature below.
- `data/reminders-map.json` remembers which Apple Reminder each task was exported to, so Export to Reminders updates them instead of duplicating them. Delete it to start over. The next export then creates fresh reminders, so delete the old "The List · …" lists in Reminders first.
- `data/archive/` gets Done items older than 14 days, one file per month.
- `data/companion-state.json` is the Telegram feature's memory. `data/teams-review.json` and `data/teams-context.md` are the Teams review's.

A full `settings.json` looks like this (every feature key is optional):

```json
{
  "proactive": true,
  "owner": { "name": "Sam" },
  "groups": [
    { "id": "work", "name": "Work", "projects": ["website", "app"] },
    { "id": "personal", "name": "Personal" }
  ],
  "plane": {
    "baseUrl": "https://app.plane.so",
    "workspace": "acme",
    "userId": "<your Plane user id; --telegram-setup fills it in>",
    "tokenPath": "~/.config/the-companion/plane-token",
    "mcpServer": "plane",
    "group": "work",
    "projects": { "WEB": "website", "APP": "app" }
  },
  "telegram": {
    "enabled": true,
    "chatId": 0,
    "userId": 0,
    "tokenPath": "~/.config/the-companion/telegram-token",
    "times": ["09:00", "16:30"],
    "weekdays": [1, 2, 3, 4, 5],
    "model": "claude-sonnet-5-5",
    "claudePath": "~/.local/bin/claude",
    "chatCwd": "~/projects"
  },
  "openrig": { "dashboardURL": "http://my-mac.tail1234.ts.net:7433", "alerts": true },
  "teamsReview": { "firstModel": "claude-opus-5-5", "model": "claude-sonnet-5-5" }
}
```

## "Waiting on you" dot

A yellow dot on the menu bar icon means a Claude Code or Codex session is waiting on you. Either it's stuck on a permission prompt or a question, or it finished its turn and wants your next message. The popover lists each one ("Claude · my-project, needs permission · 4m"), and × dismisses a stale one. The dot clears when you reply.

Hooks in each tool run `hooks/agent-status.sh <claude|codex|antigravity> <state>`. The script keeps one file per live session, holding its latest state, in `/tmp/the-companion-<uid>/agents/`, and deletes it when the session ends. The app watches that folder. It's in `/tmp` rather than `data/` because Codex runs hooks inside its sandbox, which can write to `/tmp` but not to this repo. Files older than 12 hours are ignored, which covers sessions killed without saying so.

When the script gives up (no jq, no session id, a folder it can't write), it adds a line to `/tmp/the-companion-<uid>/hook-errors.log`. To see every hook call with the start of its input, `touch /tmp/the-companion-<uid>/debug`; delete it to stop.

- **Claude Code:** the `hooks` block in `~/.claude/settings.json`.
  - Waiting: `PermissionRequest`, `Notification` (permission and input prompts).
  - `PreToolUse` runs the script as `pretool`: waiting for `AskUserQuestion`, working for any other tool.
  - Finished: `Stop`.
  - Working: `UserPromptSubmit`, `PostToolUse`, `PostToolUseFailure`, `PermissionDenied`.
  - Out of tokens: `StopFailure` on `rate_limit|billing_error`. The reset time is read from the error message.
  - Ended: `SessionEnd`.
- **Codex:** `~/.codex/hooks.json`.
  - Waiting: `PermissionRequest`. Finished: `Stop`.
  - Working: `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `Interrupt`. Ended: `SessionEnd`.
  - Codex runs a new hook only after it has been trusted. Open the Codex CLI once, type `/hooks`, and trust them.
  - Codex's `notify` setting is left alone. It only reports finished turns, and Computer Use already uses it.
- **Antigravity:** `~/.gemini/config/hooks.json`, one named hook, `the-companion`.
  - Working: `SessionStart`, `PreInvocation`, `PostToolUse` (matcher `*`).
  - `Stop` runs the script as `stop`: still working if background tasks run (`fullyIdle: false`), out of tokens on `MAX_TOKEN_BUDGET_EXCEEDED`, finished otherwise.
  - It has no session-end or permission event, so its sessions just age out, and it never shows as blocked on a permission.
  - Its hooks must print a JSON object; the script prints `{}` for Antigravity only.

## Saiyan mode

The switch above the footer keeps the Mac awake so Claude Code and Codex keep working:

- With the screen off, it holds a power assertion, the same as `caffeinate -i`. This needs no password. The screen can still dim and lock.
- With the lid closed, it runs `pmset -a disablesleep 1`, which asks for your Mac password. If you cancel, Saiyan mode stays on for the screen only, and the footer says so.
- **Turning it off, or quitting, doesn't ask for the password.** The first time you turn it on, the same password prompt also installs `/etc/sudoers.d/the-companion`. That one-line rule lets exactly `/usr/bin/pmset -a disablesleep 0` run without a password, which can only give the Mac its normal sleep back. If the rule is missing, turning it off falls back to the password prompt (and installs the rule). To remove it: `sudo rm /etc/sudoers.d/the-companion`.
- It isn't remembered across launches. If a crash leaves the lid setting on, the switch shows on at the next launch, so you can turn it off. You can also check by hand with `pmset -g | grep SleepDisabled`.
- A closed MacBook that stays awake can get hot. Don't put it in a bag with Saiyan mode on.
- While it's on, the menu bar hair goes Super Saiyan.

**When agents finish.** While Saiyan mode is on, "When agents finish" picks what happens once no Claude Code, Codex or Antigravity session is working: keep awake, turn Saiyan off, sleep, or shut down. Waiting on you, finished, out of tokens and ended all count as done. It waits for something to work after you pick, then for everything to stop, then counts down 2 minutes (any new work stops the countdown). Then it turns Saiyan off through the sudoers rule (never a password prompt; without the rule the lid part stays on), and runs `pmset sleepnow` or asks System Events to shut down. Shut down needs the Automation permission the first time.

A working session never goes stale here, since a long build fires no hooks. If one died while working, × it in the list under the switch.

## Teams review

A **Teams review** row on the Agents screen has Claude read your Microsoft Teams, chats and channels, for anything that needs you. You pick what goes to The List in a window.

- **How far back:** the row's menu has 1 day, 3 days, **1 week** (the default), 2 weeks and 30 days.
- **Review** opens the window and starts a run. **Open (n)** shows up while items are waiting to be picked.
- Each item shows:
  - the task as it would read in the list (editable)
  - why it's yours
  - the quoted message
  - who sent it and when
  - an **Open in Teams** link

  Items are grouped by the chat or channel they came from, each with a priority and a group picker. **Add n to The List** files the ticked ones with `src:teams`, a `teams:` key and the message link. Unticked ones are skipped for good. **Decide later** keeps them for next time.

**Setup.** Connect the **Microsoft 365** connector on your claude.ai account (Settings › Connectors) and sign in with your work account. Check that `claude mcp list` shows it as connected. There's no Azure app to register. If your organization doesn't grant the connector `Team.ReadBasic.All`, channels can't be listed one by one, and channel posts are found through message search only.

**How it runs.** It's `claude -p` on this Mac's Claude login, through that connector.
- **The first run** uses **Opus 5.5** to read widely and write `data/teams-context.md`: who you are, the people, what each chat and channel is for, and what counts as yours.
- **Later runs** use **Sonnet 5.5**. They read the context and update it when they learn something lasting.
- **Edit context…** in the window opens the file. Fix anything it got wrong; the next run trusts your edits.
- **Rebuild context with Opus** in the days menu starts the context over. The old file is kept as `.bak`.

**No repeats.** `data/teams-review.json` records what each run has covered, every item it has proposed (pending, added or skipped), and the last run.
- A run only reads the part of the window not reviewed yet, with an hour's overlap.
- The app drops anything already proposed, and anything already on the list: by `teams:` key, by a Teams link to the same message, or by the same title. This doesn't rely on the model.
- Your last 30 picks go into the next prompt, so it learns what you want.
- Decided items are forgotten after 60 days.

**Read-only.** `hooks/teams-guard.sh`, passed with `--settings`, lets through the Microsoft 365 connector's reads and The List's `list_todos` and `get_settings`. It blocks anything that sends, replies, creates, updates or deletes, every other MCP server, Bash, file edits, the web and subagents. The app itself files what you pick. The runs set `THE_COMPANION_HEADLESS`, so they never show as "waiting on you".

**Settings (optional):** `teamsReview` in `settings.json` can set `claudePath`, `firstModel`, `model` and `cwd`. By default it uses the Telegram `claudePath` and `chatCwd`, else `~/.local/bin/claude` and your home folder.

**By hand:** `TheList --teams-review [--days N] [--rebuild] [--dry-run]` runs a review in the terminal and prints the items. A dry run writes nothing, but prints the context a first run would write. `--render out.png --teams-window` draws the window with sample items, and `--render out.png --tab agents --teams` draws the row.

**Limits:** it runs only while the app is open. A first run over a week of busy chats can take several minutes. Each run times out after 15 minutes (first run) or 10.

## Telegram: digest, Plane mentions and chat

The Companion can watch a [Plane](https://plane.so) workspace (cloud or self-hosted) for mentions of you. It files each one in The List and sends a Telegram digest at **9:00 and 16:30 on weekdays** until the mention is resolved. Messages to the bot are answered by **Sonnet 5.5** on this Mac, through Claude Code. All of it runs only while the app is open.

**Setup.**
1. Make a bot with @BotFather (`/newbot`) and send it `/start`.
2. Make a Plane API token (Profile settings › API tokens).
3. From `app/TheList`, run:
   ```bash
   $(swift build --show-bin-path)/TheList --telegram-setup [--plane-url https://app.plane.so] [--plane-workspace acme] [--plane-mcp plane]
   ```
   It asks for anything not given or already saved: the bot token, the Plane URL, the workspace slug and the Plane token. Tokens are stored under `~/.config/the-companion/` (0600). It reads your chat id from the `/start` message and your Plane user id from the token, then writes `plane` and `telegram` into `data/settings.json`.
4. Optionally, in `settings.json`:
   - `plane.group`: the group filed mentions go in.
   - `plane.projects`: Plane project identifiers mapped to your projects, e.g. `{"WEB": "website"}`.
   - `plane.mcpServer`: the name of a Plane MCP server in Claude Code (`claude mcp list`), if you have one, so chat can read Plane.
   - `telegram.chatCwd`: the folder chat runs in. Its `CLAUDE.md` and files are what Claude can read there.
5. Restart the app. A Telegram row shows above the footer, with a switch, the last check ("Checked 14:30 · 3 tags open") and Send digest.

**What counts as a mention:**
- an @mention in a comment
- an @mention in a work item's description
- being newly assigned

Mentions you made yourself are skipped. So is anything from before setup, except mentions from the 3 days before it.

**What a mention becomes.** Each is a P1 task with:
- `src:plane`, plus `group` and `project` when set up as above
- the work item as its link
- the comment as its note
- a `plane:` key (`c-<comment>`, `d-<issue>`, `a-<issue>`), so the same mention is never filed twice

**When a mention is resolved** (any one of these):
- you comment on the item after the mention
- the item moves to a completed or cancelled state
- you tap **Done** in Telegram
- you tick or delete the task in The List

**How the checks run.** The app checks Plane every 30 minutes and before each digest. Plane allows about 60 requests a minute per key, so the app sends about 50 a minute and waits on a 429. A first check covering 3 days can take a few minutes.

**The digest** lists open Plane tasks and anything due today or overdue. A header message notifies. Each task then follows as its own silent message with a Done button, its age and "reminder #n". When nothing is open, nothing is sent. A missed slot (the Mac was asleep) goes out once when the app next runs, and only the latest one. `/list` sends the digest on demand.

**Chat.** Each message runs `claude -p --model claude-sonnet-5-5` in `chatCwd`, with the Plane MCP server (if set) and The List. Questions run one at a time, and the bot shows "typing…" meanwhile. Routing:
- A reply to an answer continues that conversation.
- A reply to a digest task starts one about that task.
- A message within 30 minutes of the last continues it.
- `/new` starts fresh.

Only your own chat and your own Telegram account get through.

**Writes need a tap.** Chat can read Plane, The List and the files freely, but it can't change anything. To act, it ends its answer with `PROPOSE: …`, and the bot shows **Confirm** and **Cancel**. Confirm resumes the same session with `COMPANION_WRITE_OK=1` for that one run. `hooks/telegram-guard.sh` enforces this as a PreToolUse hook passed with `--settings`. It blocks any Plane action that isn't a list, retrieve, search, count or get, and any write to The List, unless the run was confirmed. It also blocks every other MCP server. Edit and Write are disallowed outright, and Bash runs only the `rig` commands described under OpenRig. `hooks/agent-status.sh` ignores these runs (`THE_COMPANION_HEADLESS=1`), so they never show as "waiting on you".

**Files and settings:**
- `data/companion-state.json` holds the last check, the Telegram offset, filed and skipped mentions, reminder counts, which message belongs to which conversation, and pending Confirms. Deleting it starts over, but the next check would refile anything whose task is gone. To redo the setup baseline, run `--telegram-setup` again.
- `telegram` in `settings.json`: `times`, `weekdays` (1 = Monday), `model`, `claudePath`, `chatCwd` and `enabled`.

**By hand:**
- `TheList --plane-scan --dry-run` lists what a check would file or resolve, without writing.
- `--plane-scan` runs a check now.
- `--digest --dry-run` prints the digest, and `--digest` sends it.

**Limits:**
- Nothing runs while the Mac is off or the app is quit.
- Telegram keeps undelivered messages for 24 hours, and anything older is lost. An answer to a message more than an hour old says the Mac was off.
- Chat uses your Claude plan. One question cost about $0.20 of usage in testing, more with a large `chatCwd` context.

## OpenRig teams

[OpenRig](https://openrig.dev) runs a team of agents per project in tmux (`npm install -g @openrig/cli`, on Node 22). The Companion is where you see and steer them:

- **Popover:**
  - A **Teams** section lists each team ("1 working · 1 waiting · 1 task"), with **Dashboard** and **TUI** buttons.
  - "Waiting on you" shows one row per team instead of one per agent.
- **Telegram:**
  - A team agent stuck on a prompt for 2 minutes sends an alert with the end of its screen and the dashboard link.
  - A task you handed out that finishes sends a quiet one-liner.
  - The digest gets a Teams block.
  - In chat, "what's every team doing?" works. "Give qa: …" proposes a task, and Confirm queues it for the team's lead (`rig queue create`).
- **Saiyan mode:** "When agents finish" waits while any team has a seat running or queued work.

**Prompts are answered in the dashboard or the TUI, never from Telegram.** The chat's guard (`hooks/telegram-guard.sh`) lets through only single read-only `rig` commands, plus `rig queue create` after Confirm. `rig send`, which types into an agent and could answer a prompt, is always blocked, along with `up`, `down` and anything else.

**The dashboard on your phone.** With Tailscale on the Mac, the OpenRig daemon also listens on the tailnet address. It needs `rig config set ui.enabled true` and a daemon restart. Then `http://<mac>.<tailnet>.ts.net:7433` opens on any device signed in to your tailnet. Keep the tailnet to your own devices: the dashboard can type into agents.

**Settings** (`openrig` in `data/settings.json`, all optional):

```json
"openrig": {
  "dashboardURL": "http://my-mac.tail1234.ts.net:7433",
  "alerts": true,
  "waitAlertMinutes": 2,
  "pollSeconds": 60,
  "rigPath": "~/.asdf/installs/nodejs/22.23.5/bin/rig"
}
```

`rigPath` defaults to `rig` in the newest asdf Node that has it. The app reads `rig` with that Node first on PATH, so it works from a login item.

**How it knows:**
- Each read runs `rig ps --json`, `rig ps --nodes -A --json --full` and `rig queue list -A --json`, every `pollSeconds` and whenever a team agent's hook state changes.
- `hooks/agent-status.sh` tags team sessions with `rig` and `seat`, from `OPENRIG_SESSION_NAME`.
- Alert state lives in `companion-state.json` under `rigs`: who's waiting since when, what was alerted, and the last state of each task you handed out.

**By hand:** `TheList --rig-status` prints what the app sees. `--render out.png --rigs` draws the popover with sample teams.

**Limits:**
- A chat question about teams adds `rig` output to the run, so it costs a bit more.
- Alerts need the app open and the Mac awake (Saiyan mode).
- Finished-task alerts only cover tasks from outside the teams (`…@external`, like the chat's, which uses your `owner.name`) or from the kernel's operator. Handoffs between a team's own agents stay quiet.

## Stickmen (hidden)

The code is still there (`AgentScene.swift`), but the popover doesn't show it; see the comment in `PopoverView.swift` to bring it back. When shown, it's a short stickman for Claude (coral head) and one for Codex, above Saiyan mode:

- **Running:** that agent is working. That means a prompt or a tool call in the last 15 minutes, so a session that dies without a hook stops counting after that.
- **Sitting:** it has tokens but nothing to do, including when it's waiting on you.
- **Lying down:** it's out of tokens, with the reset time when known.
  - Claude: from the `StopFailure` hook. It stops counting once Claude works again, or after 5 hours.
  - Codex: from its own session logs. Once a minute the app reads the last 64 KB of the newest `~/.codex/sessions/…/rollout-*.jsonl` and checks `rate_limits`: a window at 100% or `rate_limit_reached_type` set means out of tokens until that window's `resets_at`.

**Known issue:** Codex's stickman doesn't move yet. Its desktop app runs the hooks, but no state file has appeared so far. Claude's works.

They're drawn as a handful of lines, with no images. The scene redraws 12 times a second only while a figure is running **and** the popover is on screen; otherwise nothing is drawn. With Reduce Motion on, a running figure holds still. `--render` takes `--claude` and `--codex` (`running`, `sitting` or `lying`) to draw one frame.

## Building and running the app

```bash
cd app/TheList
./build-app.sh                  # builds build/The Companion.app (release) with its icon, signed for this Mac only
open "build/The Companion.app"  # starts it in the menu bar; Quit is in the popover footer
./build-app.sh --install        # builds, copies it to ~/Applications, and restarts it from there
```

**Open at login** (footer, next to Quit) starts the app when you log in, through `SMAppService`. It's off until you tick it, and it points at whichever copy was running when you ticked it, so use the `~/Applications` one. Every rebuild replaces and re-signs the app, which can drop the login item. The app remembers the choice in its defaults (`openAtLogin`) and registers itself again at launch. It shows in System Settings → General → Login Items & Extensions. If it's quit, ⌘Space → "Companion" brings it back.

The app reads `data/TODO.md` (the path is baked into the bundle at build time). To point it somewhere else, launch it with `open --env THE_LIST_TODO_PATH=/path/to/TODO.md "build/The Companion.app"`. To see the popover without clicking, `$(swift build --show-bin-path)/TheList --render out.png [--todo path] [--today YYYY-MM-DD] [--dark]` draws it to a PNG (add `--show-done` to open the Done section, `--group <id>` to show one group, `--agent-on` to show Saiyan mode switched on). `$(swift build --show-bin-path)/TheList --selftest` runs the popover's actions (tick, untick, move, quick-add, an outside edit) through the real store against a scratch list, and the other features against fakes that never touch power settings, Plane, Telegram or Teams. The app logs under the subsystem `com.jbanayo.thelist`.

The logo is drawn in code in `Logo.swift`. The menu bar shows spiky hair in one color that follows the menu bar. It turns into upright Super Saiyan hair while Saiyan mode is on, and a coral dot appears when something is due today or overdue. The app icon is a monkey tail with a coral tip. `build-app.sh` runs `TheList --make-iconset` and `iconutil` to make `AppIcon.icns`.

**Export to Reminders** asks for Reminders access the first time. It only works from the bundled app, because macOS needs the usage text in `Info.plist`. The app is signed ad hoc, so macOS may ask again after a rebuild. If it says access is denied, turn The Companion back on in System Settings → Privacy & Security → Reminders.

## Running the checks

```bash
(cd mcp && npm test)                              # TypeScript: parse and write fixtures, unit and integration tests (Node 20+)
(cd app/TheListCore && swift run fixture-check)   # Swift: fixtures, file safety, a concurrent-write test against mcp/dist, and the features' pure logic
(cd app/TheList && swift build && .build/debug/TheList --selftest)   # the app's actions against a scratch list and fakes
python3 spec/reference.py                         # Python reference: parse fixtures only
```

The Swift concurrent-write test uses the built server in `mcp/dist`, so run `npm run build` (or `npm test`) in `mcp/` first.
