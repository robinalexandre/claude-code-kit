# Claude Code config sync

Keeps your global Claude Code config the same on every computer through a private git repo of your own (GitHub, GitLab, Azure DevOps, any host) or through [Syncthing](#syncthing-instead-of-a-git-host), and carries handoff notes between them. macOS, Linux and Windows (Git Bash).

## What syncs

| Synced | Where it lives locally |
|---|---|
| `CLAUDE.md`, hooks, mods, skills, status line (and agents, commands, output styles, keybindings, the reminders' phone setting) | `~/.claude/` |
| Settings, including the plugins and marketplaces you enabled | `~/.claude/settings.json`, built from `settings.shared.json` + `machines/<machine>.json` |
| MCP servers added for all projects (`claude mcp add -s user`), without their secrets | `~/.claude.json`, one file per server in `mcp/` |
| Agent config that no repo's git tracks: `CLAUDE.md`, `CLAUDE.local.md`, `AGENTS.md`, `.mcp.json`, everything in `.claude/` (except `worktrees/`), nested `CLAUDE.md` and `AGENTS.md`, and a project's own MCP servers | each repo in the dev folder, stored in `repos/<host>/<owner>/<name>/`; the dev folder itself and its folders that aren't repos, stored in `folders/` |
| Memory of the dev folder | `~/.claude/projects/<dev folder>/memory/` |
| Memory of each repo and folder in the dev folder | `~/.claude/projects/<repo or folder>/memory/`, stored in `memory-repos/<host>/<owner>/<name>/` and `memory-folders/<path>/` |
| Handoff notes | `~/.claude-sync/handoffs/` |

Not synced: sessions, history, credentials and login, claude.ai connectors and skills (`skills/synced`), repos outside the dev folder, and anything a repo tracks itself (that travels with the repo).

**Plugins:** the plugins you installed, the marketplaces they come from and their options all live in `settings.json`, so they sync with it; Claude Code installs the plugins enabled there by itself, in the background after a session starts. So a plugin installed on one computer shows up on the others, set up the same way, at their next session. Options marked sensitive stay in each computer's secure storage. A [claude-code-kit](../README.md) part whose setup is shared (the status line, the email rules, pr-watch's config, the phone for reminders, the chrome-devtools MCP) isn't asked again on the next computer; only what lives on one computer is: the morning schedule, the `~/.zshrc` line, git's hooks.

**MCP servers:** keys and tokens stay on each computer. In `mcp/`, every header value, every env value whose name looks like a secret (key, token, password, auth…), every `--token`-style argument and every `?api_key=`-style URL parameter is replaced by `__SECRET__`. A server that comes from another computer arrives with `__SECRET__` in those places and won't connect until you set the real value on this computer (ask Claude "set the <server> MCP key"). Your own values are kept when the server is later updated from another computer, unless its host or command changed: a key is never sent to a new address. Deleting a server takes it out of `mcp/`, but the other computers keep their copy until you delete it there too.

**Repos and folders:** a repo is recognized by its `origin` URL and its first commit, so it doesn't matter where each computer cloned it, and a different repo with the same URL gets nothing. A repo cloned later gets its config at the next sync; a folder's files arrive once that folder exists. Worktrees are skipped, and so is a file once the repo itself tracks it. Edits to a tracked file that aren't committed yet don't sync: commit and push them, or write a handoff. Repos and folders are checked at most every 2 minutes, and at every session start. Secrets in these files, JSON or text (tokens, `Bearer …`, `password=…`, passwords in URLs), are replaced by `__SECRET__` the same way. The computer they came from keeps its real values when the file is later updated from another computer; if another computer edited the very line that holds a secret, the file is kept apart (see below) rather than lose it. If it removed or rewrote that line, the new version is applied, and the previous copy goes to `.state/trash/` with a warning. Only a private key block, or a file over 1 MB, stays on its computer.

A repo's or folder's memory (the one Claude keeps for sessions started there) follows the same rules: it lands in the memory of the same repo, wherever it's cloned, or of the same folder, once Claude Code knows that folder on the computer it comes from (`~/.claude.json` lists every folder a session ran in).

When the same non-JSON file (a `CLAUDE.md`, a memory, a skill…) differs on two computers the first time they meet, or was edited on both before syncing, neither copy is overwritten: the session-start warning lists it, and it stays out of the sync until you delete one of the two copies (the other one then wins) or make them match.

**Merging:** JSON files merge by key and by list item (`json-merge.sh`), so commands approved on two computers at the same time all end up on both. When both changed the same value, the last one to sync wins. Files of the encrypted folders merge the same way (`crypt-merge.sh` decrypts them, merges JSON by key and other text line by line, and encrypts the result); only the same line changed on both computers stops the sync.

## How it works

Hooks in the shared settings run `sync.sh`:

- **Session start:** shows open handoff notes from the other computers, then syncs in the background. `sync.sh fresh` lets a skill wait for that sync in the background (the reminders skill does).
- **Every morning** (with the [daily-sync](../skills/daily-sync/SKILL.md) skill): `sync.sh morning` syncs, then runs each `~/.claude/skills/*/morning.sh` (the [reminders](../skills/reminders/SKILL.md) skill notifies the day's reminders). Scheduled at several times, it is `sync.sh daily`: the first run of the day does all that, the later ones sync and run only each skill's `again.sh` (what the morning could not do).
- **After each reply and at session end:** copies local changes into the repo, commits, pulls with a rebase, applies what came from the other computers, pushes. All in the background.
- **While a session is open** (with the [reminders-handoffs](../mods/reminders-handoffs) mod): `sync.sh poll` asks the remote whether `main` moved, every minute while its pane is open and every five minutes otherwise (one `git ls-remote`, any host; one check per computer however many sessions are open). It syncs only when another computer pushed, with a light pull: the repo scan and the MCP servers run again only when what came in touches them. Every session on the computer sees the new head and reads again, so a reminder or a handoff written elsewhere shows within a minute.

A change shows up on the other computer in its next session. A session that is already open keeps the `CLAUDE.md` it started with.

A change made straight in the sync repo (a skill renamed in `claude/`, a memory edited in `memory/`) works too: before copying anything from `~/.claude`, each run first puts on the computer what changed in the repo since its last good run, so the change is never undone. Files it removes go to `.state/trash/` for 30 days. If the same file also changed in `~/.claude`, the computer's version wins and the session start warns about it. A JSON file that holds the same content written another way (spacing, line breaks) counts as unchanged, so two computers don't keep pushing their own formatting back.

Safety checks: secrets are replaced by `__SECRET__` in every synced file and each computer keeps its own values; a file that may hold one but can't be redacted (binary, not UTF-8, a private key) stays on its computer; each commit is checked once more for known token formats; more than 10 files deleted at once in `~/.claude` stops the sync (deletions that come from the repo's history are applied), and a conflict (the same line of a non-JSON file changed on both sides) stops it too. Every stop shows up as a warning at the next session start, and Claude can fix it.

## Install

Needs Git, jq and Claude Code.

**The easy way:** install the `config-sync` plugin of [claude-code-kit](../README.md) on each computer (`/plugin install config-sync@claude-code-kit`; handoff, daily-sync and reminders bring it too). At the first session it offers its setup: it asks for the clone URL of an empty private repo on any git host (or creates one on GitHub with `gh`), clones it to `~/.claude-sync`, puts the engine in it on the first computer and runs the install below. Its later versions update the engine in your repo, which the sync then carries to your other computers; once you change an engine file there yourself, it tells you about new versions instead. `kit-engine.json` in the repo records what it put there. The kit's installer runs the same setup: `./install.sh config-sync` (or pick handoff, daily-sync or reminders), or `bash sync/setup.sh` from a clone of the kit.

**By hand:**

1. Create an empty **private** repo on any git host (GitHub, GitLab, Azure DevOps...), for example `claude-config`. The examples below use GitHub's URL; use your host's.
2. On your first computer, clone it to `~/.claude-sync`, copy this folder into it and run the install:

   ```sh
   git clone https://github.com/<you>/claude-config.git ~/.claude-sync
   cp -R claude-code-kit/sync/. ~/.claude-sync/
   ~/.claude-sync/install.sh            # or: install.sh <machine-name> [dev-folder]
   ```

   It asks for a name for this computer (`home-mac`, `work-pc`…: it must differ from your other computers', and a name another computer already reported is refused), a git name and email for the sync's commits and for the folder that holds your git repos, adds the sync hooks to `~/.claude/settings.json` (the previous file is kept as `settings.json.before-sync`), then saves this computer's config in the repo and pushes it.
3. On each other computer, clone the repo (it now holds the sync too) and run the install:

   **macOS / Linux**

   ```sh
   git clone https://github.com/<you>/claude-config.git ~/.claude-sync
   ~/.claude-sync/install.sh
   ```

   **Windows** (PowerShell)

   ```powershell
   git clone https://github.com/<you>/claude-config.git $HOME\.claude-sync
   powershell -ExecutionPolicy Bypass -File $HOME\.claude-sync\install.ps1
   ```

   It backs up the current files (`~/.claude.json` and the agent files of the repos and folders too) to `~/.claude/backups/before-sync-<date>/`, copies the synced config in, adds the shared MCP servers, and creates `machines/<name>.json` if the name is new. MCP servers and repo settings already on that computer are kept and shared with the others.

Then open a new Claude Code session.

On a work computer with a GitHub repo, sign in with a [fine-grained token](https://github.com/settings/personal-access-tokens/new) limited to this repo (Contents: read and write) rather than your whole account.

## Per-computer settings

`machines/<name>.json`:

```json
{
  "devDir": "~/dev",
  "exclude": ["skills/video-montage"],
  "mcpExclude": ["some-server"],
  "settings": { "remoteControlAtStartup": true }
}
```

- `devDir`: the folder that holds your git repos, where you start Claude. Its memory syncs, and so does the local config of every repo in it (up to 4 levels down).
- `exclude`: paths under `~/.claude` this computer doesn't get.
- `mcpExclude`: MCP servers this computer neither gets nor shares.
- `settings`: merged over `settings.shared.json`: values replace the shared ones, lists are added.

Edits to `~/.claude/settings.json` (from `/config`, permission prompts, by hand) are saved to `settings.shared.json`, so they reach every computer. To keep one on a single computer, move it to that computer's file. Paths under the home folder are stored as `__HOME__`.

Some tools install their own hooks or status line on each computer, with that computer's interpreter (`py -3` on Windows, `python3` elsewhere): shared, they fail on the others (exit 127). List a part of their command in `sync.json`, at the root of `~/.claude-sync` and the same for every computer: those hooks and that status line are then never shared nor removed, each computer keeps its own. Add the tool's files to each computer's `exclude` too.

```json
{ "localCommands": ["hooks/some-tool.py"] }
```

## What each computer runs

Every sync (at most every 30 minutes) writes `inventory/<computer>.json` in the repo: the system and its version, the architecture, Claude Code, git, node, jq, gh, python and bash versions, the plugins and mods installed with their versions, each kit cloned in the dev folder (any repo with a `.claude-plugin/marketplace.json` or a kit's `parts.json`: branch, last commit, how far from its upstream, files changed) and the last sync commit. It also holds the [claude-code-kit](../README.md) parts the installer put there and the answers that computer gave the kit's questions (never a secret), so a new computer can be set up like it. So any computer can tell what the others run and when each last synced:

```sh
bash ~/.claude-sync/inventory.sh show    # one block per computer, then what differs between them
bash ~/.claude-sync/inventory.sh json    # the same, as JSON
```

Nothing in it is a secret, but it names your computers and folders: it stays in your private repo.

## When a sync fails

On every computer, the next session starts with the last sync error, if there was one. On Windows, Git Bash sometimes fails to start a process (`fatal error - add_item ... failed`), and that can stop a sync halfway or before it begins. So there a failed sync is tried twice more, 5 then 10 seconds later, and the next sync after every reply is one more try. If every try fails, or no background sync has finished for 15 minutes, you see one message in the session right after Claude's reply. You see it again only if the problem changes. `SYNC_RETRIES=<n>` sets how many times a failed sync is tried again on any system (`0` turns it off).

## Encrypted folders

The repo is private, but its personal folders (your memory, your knowledge notes, an assistant's files) are readable by anyone who gets into your git account. `sync.sh crypt` encrypts them with [git-crypt](https://github.com/AGWA/git-crypt): a git filter that encrypts at commit and decrypts at checkout, with a key that never goes in the repo. On your disk and for Claude nothing changes; on the host those files are ciphertext.

```sh
brew install git-crypt            # apt install git-crypt; Windows: scoop install git-crypt, or a release from github.com/AGWA/git-crypt
bash ~/.claude-sync/sync.sh crypt on memory memory-repos memory-folders knowledge
bash ~/.claude-sync/sync.sh crypt export ~/claude-sync.key    # keep it in your password manager, never in the repo
bash ~/.claude-sync/sync.sh crypt unlock ~/claude-sync.key    # once, on each other computer
bash ~/.claude-sync/sync.sh crypt status
```

The config-sync setup offers it on the first computer, and asks for the key file on the next ones. The encrypted folders are listed at the end of `.gitattributes`, after a marker line the engine's updates keep. A computer without the key (or without git-crypt) is *locked*: it sees ciphertext there, so the sync leaves those folders alone (nothing applied to `~/.claude`, nothing added from there, which git would commit in clear) and the session starts with a line saying so. A file that holds ciphertext instead of its content (an older engine wrote it in your memory, or git-crypt's checkout stopped partway) is never shared nor committed, which would encrypt it twice, and gets its clear version back once the computer is unlocked. Earlier commits still hold the files in clear: rewrite the history if that matters to you. A program that reads the repo through the host's API (not through git) has to encrypt and decrypt the format itself; the key file gives it everything it needs.

## Syncthing instead of a git host

`machines/<computer>.json` holds `"syncMode": "syncthing"` or `"syncMode": "git"`. The setup asks: **syncthing** (its default), **both** (Syncthing, plus a git backup pushed from that computer), or **git** (for a computer where Syncthing can't run, such as a work computer whose IT policy forbids it). A machine file without `syncMode` stays in git mode, so the computers set up before Syncthing keep working as they did.

In syncthing mode, [Syncthing](https://syncthing.net) carries `~/.claude-sync` between your computers, in seconds and without a git host. Every computer still runs the same sync (session start, after each reply, the panes' poll, the morning run): it commits the folder as Syncthing left it to a local git snapshot, applies to `~/.claude` what the other computers changed since its last run (exactly like a pull would), then saves its own changes into the folder, which Syncthing carries on. Nothing pulls from or pushes to a remote, except the backup:

- **Git as a backup only (both).** One place keeps the history: the computer whose machine file says `"gitBackup": true` pushes its snapshot from its own syncs (at most every 30 minutes, and at each session start and morning run), or an always-on node runs `bash ~/.claude-sync/sync.sh backup` on a schedule (cron, Task Scheduler). It never pulls: if something else pushed to the repo, the backup stops and says so, since git is then a second sync path. Exactly one place may push. A node that only keeps the backup (no Claude Code there) gets `"backupOnly": true` in its machine file, so a sync started there by mistake refuses to touch anything. With encrypted folders, that place must have the git-crypt key: the backup refuses to push otherwise.
- **A computer that can only use git (bridge).** When one computer can't run Syncthing (a work computer whose IT policy forbids it), it stays in git mode, and an always-on Syncthing node of yours bridges the two: its machine file says `"syncMode": "syncthing", "backupOnly": true`, its folder is a clone of the git repo (unlocked with the git-crypt key when folders are encrypted) that Syncthing also shares, and it runs `bash ~/.claude-sync/sync.sh bridge` every minute (cron, a systemd timer, a container loop). Each run commits what Syncthing brought, merges what the git computers pushed, moves the folder forward to that merge (Syncthing carries it to the others) and pushes it (the git computers pull it). The merge is computed apart from the folder, so Syncthing never carries a half-merged file; when the same file changed on both sides it stops and says which. The bridge takes the place of the backup: git computers and the bridge all push, so no `gitBackup` computer.
- **What stays on each computer.** `sync.sh stignore` writes `.stignore`, which Syncthing reads: `.git` (each computer has its own snapshot), `.state`, `.machine`, half-written files and tidy's `.bak` copies. **Write it before you add the folder in Syncthing on a computer**, or that computer's `.git` would be sent to the others. Each sync writes it again.
- **Encryption.** Syncthing encrypts the connections; the files arrive in clear on each of your devices, whatever git-crypt does in the git backup. A Syncthing node you don't trust (a rented server you only use as an always-on relay) can be added as an *untrusted* device with a folder password: it then stores ciphertext only. Don't give it that role if it must read the folder.
- **Conflicts.** A file changed on two computers before they met comes back as two files: the newer one under its name, the other as `NAME.sync-conflict-<date>-<time>-<device>.EXT`. Each sync (and `bash ~/.claude-sync/sync.sh tidy`) merges what is safe: a note (a Markdown file in `memory/`, `memory-repos/`, `memory-folders/` or `knowledge/`, or one matching a pattern of `"notes"` in the repo's `sync.json`, e.g. `{"notes": ["assistant/facts/*.md"]}`; never a reminder or handoff, whose front matter must stay single) keeps both texts (through the snapshot's version when there is one, so shared lines stay once); a JSON file keeps the newer side and the other as `FILE.bak` on that computer; a copy identical to the file goes. The rest (a skill, a script, a reminder…) is listed once at the next session start, with the command: `sync.sh tidy keep <file>` keeps the file and drops the copies, `sync.sh tidy take <copy>` takes the copy instead. A conflict copy is never applied to `~/.claude` nor committed.
- **A change arriving mid-sync.** If Syncthing writes a file of `claude/` or `memory/` while a sync runs, that sync leaves it for the next one rather than overwrite or delete it.

### Moving from git to Syncthing

1. On every computer: `bash ~/.claude-sync/sync.sh now`, so they all hold the same commit, then stop what writes to the repo through the host (an agent using its API, another clone).
2. Install Syncthing on each computer and run it as your user's background service (macOS: `brew install syncthing && brew services start syncthing`; Linux: your package manager, then `systemctl --user enable --now syncthing`; Windows: the portable zip from syncthing.net, or `winget install Syncthing.Syncthing`, started at logon by a Task Scheduler task, no admin rights needed).
3. On each computer: `bash ~/.claude-sync/sync.sh stignore`, then set `"syncMode": "syncthing"` in every `machines/*.json` (and `"gitBackup": true` on the one backup computer).
4. Pair the devices in Syncthing and share `~/.claude-sync` with the same folder ID everywhere. Since the folders hold the same files, nothing conflicts.
5. Run `bash ~/.claude-sync/sync.sh now` on each computer and check `bash ~/.claude-sync/sync.sh status` (`mode: syncthing`).

A new computer: write `.stignore` in an empty `~/.claude-sync` (the lines above), add the folder in Syncthing, wait for it to fill, then run `bash ~/.claude-sync/install.sh`: it gives the folder its local snapshot and sets the computer's mode to syncthing.

**Reaching a node through a firewall that only lets HTTPS out.** Syncthing's TLS sends no server name (SNI) but always offers the ALPN protocol `bep/1.0`. Behind Traefik v3, a TCP router `HostSNI(\`*\`) && ALPN(\`bep/1.0\`)` with TLS passthrough on the HTTPS entry point sends Syncthing to the node while every website keeps its own routers; the computers then use `tcp://<host>:443` as that device's address. A network that forces an HTTP proxy with TLS inspection breaks it (Syncthing can't use an HTTP proxy for its connections): there, tunnel to the node over a WebSocket instead.

## Handoff

Install the `handoff` skill from this kit (`skills/handoff`). At the end of a session: "write a handoff". On the other computer: "pick up the handoff".

## Commands

```sh
bash ~/.claude-sync/sync.sh now      # sync right away
bash ~/.claude-sync/sync.sh status   # computer, last commit, last error, encryption, log
bash ~/.claude-sync/sync.sh pause    # no sync on this computer until resume (say why: pause <reason>)
bash ~/.claude-sync/sync.sh resume
bash ~/.claude-sync/sync.sh crypt    # encrypted folders: status | on <folder>… | export <key file> | unlock <key file>
bash ~/.claude-sync/sync.sh tidy     # syncthing mode: merges conflict copies, lists the rest (list | keep <file> | take <copy>)
bash ~/.claude-sync/sync.sh backup   # syncthing mode: commits the folder and pushes it as the git backup
bash ~/.claude-sync/sync.sh bridge   # syncthing mode, always-on node: carries changes both ways with the git computers
bash ~/.claude-sync/sync.sh stignore # syncthing mode: writes .stignore
bash ~/.claude-sync/inventory.sh show   # what every computer runs
```
