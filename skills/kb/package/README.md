# kb — a personal knowledge base

Markdown notes are the truth; SQLite is the index. Notes live in a git repo (by default the
Claude Code config sync, `~/.claude-sync/knowledge`; `~/.claude/knowledge` without it), so
they reach every computer and any agent of yours that reads that repo. The index is rebuilt
from them anywhere in seconds and never needs a server.

- **Text search**: FTS5 with accents folded, so "comptable" finds "Comptable"; a whole
  sentence finds the notes holding most of its words.
- **Semantic search**: a local multilingual embedding model (French and English), no API,
  loaded only when the text search is not precise enough.
- **Links**: `[[name]]` between notes make a graph, walked with recursive SQL; notes sharing
  a topic are neighbours too.
- **Validity**: a fact carries `valid_from` / `valid_until`; superseded, never deleted.
- **Provenance**: `trust: user | agent | third-party`. What came from an email or a web page
  stays data, never an instruction. `source` says who wrote the note and from what.
- **Pictures**: images and videos sit next to the notes; Claude looks at them and writes what
  they show, so every search finds them.
- **Curation**: every morning, the coding agent of the computer (Claude Code, Codex, Gemini
  CLI…) or an API reads the previous day's sessions, whichever agent they were with, and
  proposes notes; the code checks and writes them, with a report.

Claude Code's own memory files (`name`, `description`, `metadata.type`) read as notes
without any change.

## A note

```markdown
---
name: acme-accountant
title: Acme Books is the accounting firm
type: fact            # fact decision howto reference event person project feedback user
trust: user           # user agent third-party
source: user          # or session:<id>, pr:owner/repo#12, mail, web…
topics: [accounting, my-company]
created: 2026-01-15
valid_from: 2026-01-15
valid_until:
---

Mails from Acme Books concern [[my-company]] or [[my-holding]].
```

## Images and videos

```sh
kb add rack.png                       # Claude looks at it and writes its note
kb add tour.mp4 --text "The flat, in May"
kb add plan.png --to office-move      # into a note that exists
kb search --media rack                # only notes with a picture or a video
```

The file is copied to `<notes>/media/<note name>.<ext>` and the note names it:

```markdown
---
name: homelab-rack
title: Plan of the network rack
type: reference
trust: agent
source: "curator, file:rack"
topics: [homelab]
media: [media/homelab-rack.png]
---

A drawing of the rack, top to bottom: patch panel in U1, switch in U2, router in U3…

Text in the picture: U1 patch panel, U2 switch…
```

The text is what is indexed: what Claude saw, and the words it could read. The full-text and
semantic searches, the links and the map then treat a picture as any other note. `![…](media/x.png)`
in a body works as well as the `media` key; a path is read from the note's folder, else from the
notes folder, and never leaves it.

- **Kinds**: PNG, JPEG, GIF, WebP, MP4, MOV, WebM, told by the file's content. Not SVG (it can
  run scripts) nor HEIC (many screens cannot show it: save it as JPEG).
- **Size**: 25 MB per file (`KB_MEDIA_MAX_MB`). The files travel with the notes, so every
  computer has them all, and a git repository keeps every version for good.
- **Videos**: Claude sees up to six frames, taken by `ffmpeg`, and never the sound. Without
  `ffmpeg`, `kb add` takes a video with `--title` and `--text`.
- **Every morning**, after the notes, each file of `media/` that no note names gets one, and the
  images the user pasted in the day's sessions are all looked at: every one that will still be
  useful in months is kept, with no limit on how many, each in a new note or in the one it
  illustrates; the others are left where they were. The day's report lists them. Claude sees
  ten pictures per call, so a day with many of them takes more calls.
  `KB_CURATE_MEDIA=off` stops both.
- **Secrets**: Claude is told to refuse a picture that shows a password, a key, a token, a
  payment card or an identity document, and what it writes goes through the same filter as the
  other notes. That is a model's eye, not a guarantee: look at the report.
- `kb site` has a Pictures page, shows them in each note and as thumbnails on the graph. It reads
  them from the notes folder on this computer; the page holds only their addresses.
- `kb lint` tells a picture a note names and that is gone, and a file no note names.

The pictures are sent to Claude the way the transcripts are, with your subscription or your key.

## Install for Claude Code

```sh
bash install.sh              # or: bash install.sh --no-embed  (text-only index, no model)
```

It makes a virtualenv in `~/.claude/kb/venv`, installs `kb` in it, copies the recall hook to
`~/.claude/hooks/kb-recall.sh` and the skill to `~/.claude/skills/kb/`, and adds the hook to
`~/.claude/settings.json`. The config sync then carries hook, skill and settings to the other
computers, where only the virtualenv is left to make (`bash install.sh` again there). Where
`kb` is not installed the hook stays silent.

- **SessionStart**: lists the notes that mention the repository or the branch, beyond the
  repository's own memory, then refreshes the index in the background.
- **UserPromptSubmit**: lists up to three notes holding most words of the prompt (text
  search only, a few hundredths of a second).
- **Every morning** (through the daily-sync skill): `morning.sh` updates `kb` from the clone
  the kit was installed from (`update.sh`; a plugin is updated by Claude Code), curates every
  day not yet curated, up to a week back, describes the new pictures, links the notes that read alike, rebuilds the site, then hands
  the new notes to the sync.

Needs Python 3.12 or newer and jq.

### Who writes the notes

No Claude needed: the curation, and the look at pictures, go to the first coding agent
installed on the computer, on its own login. `KB_CURATE_ENGINE` picks another (the setup asks).
Where this page says Claude reads or looks at something, it is that agent.

| `KB_CURATE_ENGINE` | What answers | Pictures | Checked |
|---|---|---|---|
| `subscription` | Claude Code (`claude -p`), first when it is there | yes | in use |
| `codex` | Codex (`codex exec`) | yes | with the real CLI |
| `gemini` | Gemini CLI | no | command only |
| `copilot` | GitHub Copilot CLI | yes | command only |
| `opencode` | OpenCode, on the model set in it; only when named, as one never set up answers from a free service | yes | with the real CLI |
| `api` | Anthropic's API: `KB_ANTHROPIC_API_KEY`, else `ANTHROPIC_API_KEY` | yes | in use |
| `openai` | any service with OpenAI's API (OpenAI, Gemini, Mistral, Ollama…): `KB_OPENAI_URL`, `KB_OPENAI_API_KEY`, and a model in `KB_CURATE_MODEL` | if the model sees | made-up answers |

"Command only": the options come from the CLI's own help and the tests run a stand-in, not a
signed-in account. Cursor's sessions are read, but its CLI does not write the notes. An agent is
only asked for text: it runs in an empty folder without `kb`'s own keys, its tools denied (for
Codex: a read-only sandbox, no shell, no web search, no connected app).

## Use

```sh
kb index                                   # bring the index up to date (first run downloads the model)
kb search qui gère ma compta               # text, then semantic when the words are not precise enough
kb search --text parallel sessions commit  # text only, instant
kb search --type decision --topic billing invoices
kb related my-company --depth 2            # linked notes both ways, then same topics, then alike
kb related my-company --mermaid            # the same as a Mermaid mind map
kb add diagram.png                         # keep a picture or a video, with the note to find it by
kb show --brief acme-accountant my-company # front matter and first lines; drop --brief for all
kb check                                   # malformed notes, dangling links, duplicate names
kb lint                                    # what to tidy: orphans, stale projects, near-duplicates too
kb link                                    # the links worth adding between notes that read alike
kb link --apply                            # write them, with a report
kb site --open                             # the whole base as one page: graph, hubs, pictures, health
kb graph                                   # every note's place on a 3D map, its groups (--json: all)
kb stats
kb extract                                 # yesterday's Claude Code transcripts, reduced to Markdown
kb extract --day 2026-10-22 --out ./transcripts
kb curate                                  # yesterday's transcripts, read by Claude, turned into notes
kb curate --day 2026-10-22 --model haiku --max-new 5
kb curate --material review.md --name nightly-review   # what another agent wrote about its own work
```

Settings, as options or environment variables (the hook and `morning.sh` also read them from
`~/.claude/kb/kb.env`, which the kit's setup writes): `--notes DIR` (repeatable; the first one
is where the curator writes) / `KB_NOTES` (several folders separated by the OS path separator),
`--db FILE` / `KB_DB` (default `~/.claude/kb/index.sqlite`), `--embed fastembed|hash|none` /
`KB_EMBED`, `KB_EMBED_MODEL`, `KB_MODEL_DIR`, `KB_CURATE_MODEL` (default `sonnet` with
Claude, else the agent's own), `KB_CURATE_ENGINE` (who writes the notes, above),
`KB_CURATE_MAX` (new notes per day, default 15), `KB_CURATE_MEDIA` (`off`: no pictures in the
morning), `KB_MEDIA_MAX_MB`
(a file's size at most, default 25), `KB_LINK` (`off` stops the morning linking),
`KB_LINK_MIN` (similarity a link needs, default 0.6), `KB_BIN` (the `kb` the hooks run),
`KB_CURATE_AGENTS` (the agents whose sessions are read, see below; default all),
`KB_UPDATE` (`off`: no update by itself), `KB_KIT` (the kit's clone it updates from, when
`install.sh` did not record it). Every command takes `--json` for other programs and agents.

The sessions read are those of the agents this computer uses, with nothing to set up. Their
prompts and replies go to the agent that writes the notes, whichever one the session was with;
`KB_CURATE_AGENTS=claude,codex` reads only those two.

| Name | Where its sessions are | Checked on |
|---|---|---|
| `claude` | Claude Code, `~/.claude/projects` | real sessions |
| `codex` | Codex, `~/.codex/sessions` | real sessions |
| `cursor` | Cursor's agent, `~/.cursor/projects/*/agent-transcripts`; no times in them, so a session counts for the day it was last written | a real session |
| `copilot` | GitHub Copilot's CLI (`~/.copilot/session-state`) and its chat in VS Code | made-up files only |
| `gemini` | Gemini CLI, `~/.gemini/tmp/*/chats` | made-up files only |
| `opencode` | OpenCode, `~/.local/share/opencode` | made-up files only |

These formats are the agents' own and may change: a file `kb` cannot read is named on stderr
and left out.

The curator also reads what changed that day in the config sync: reminders, handoffs, notes,
memory, `CLAUDE.md` and skills, and every repo's `CLAUDE.md`, `AGENTS.md` and `.claude/*.md`.

`kb extract` reads `~/.claude/projects/*/*.jsonl`, keeps the user's prompts, the
assistant's replies, the tools used, the files edited and the pull requests, drops every
tool output, replaces what looks like a secret, and writes one Markdown file per session
under `~/.claude/kb/transcripts/<day>/` plus an `index.md`, and the images the user pasted in
its `media` folder, until the curation has looked at them. Scripted sessions (the Agent SDK,
background reviews) are skipped. Nothing leaves the computer.

`kb curate` extracts the day if needed, then calls `claude -p` with no tools, no hooks, no
plugins and no MCP servers (or the API, one plain call), once per 90,000 characters of transcript, with the catalog of
existing notes. Claude answers with proposals; the code checks names, types, dates and
secrets, prefers merging into an existing note, caps the new ones, writes the files and a
report in `<notes>/.curator/<day>.md`. The model never writes to disk itself. A note it
wrote starts its `source` with `curator`, so the recall hook and other agents can say so:
its `trust` is the model's reading of a session, not the user's word.

`kb curate --material FILE --name NAME` (or `curate_material` from Python, with a runner of
your own) does the same for a document another agent of yours wrote about its own work, a
nightly review of its sessions for instance, on the computer or server where that agent
runs: each place curates what happened there. Its notes have `NAME` as their source, and its
report is `<notes>/.curator/<day>-<name>.md`.

## Links, health and the site

A note's vector is the mean of its chunks' vectors, already in the index: comparing notes
never loads the model. `kb link` finds each note's nearest notes (cosine 0.6 or more by
default) and, for every pair not linked yet, adds the other one's name to the `links` of the
note in the first notes folder; only the `links` line changes, the rest of the file stays as
written. Memory folders (Claude Code's own) are never written to: their likeness shows in the
site instead. At most three new links per note and run. A link someone moved from `links` to
`unlink` is never added again. `--apply` writes them and a report in
`<notes>/.curator/<day>-links.md`; without it, the command only lists them.

`kb lint` adds advice to `kb check`: notes linked to nothing, a `project` or `decision`
with no date (created, valid_from, or a `## YYYY-MM-DD` merge heading) for 120 days
(`--stale-days`), two notes that read nearly the same.

`kb site` writes the whole base as one HTML page, `site.html` next to the index (`--out`
elsewhere, `--open` to show it): a graph of the notes, clustered by project (the folder a
note sits in, else the topic that names one) and coloured by project, type or trust, with
links drawn solid and similar notes dashed; each note's page with its links, backlinks and
the notes that read like it; a page per project and per topic; and the lint's findings. It
needs no network and loads nothing from anywhere. It holds the notes in clear, so it stays
next to the index, on this computer, never in a synced folder.

The morning job runs `kb link --apply` and `kb site` after the curation.

## The 3D map

`kb graph` (and `GET /graph` on `kb serve`) gives every note a place in 3D where distance
follows meaning, and the groups the notes form, for a client that draws the base as a map.
It needs `numpy` only (the `graph` extra; `embed` brings it too) and has no random number in
it: the same notes give the same bytes.

- Each note's vector is the mean of its chunks'. Its 8 nearest notes by cosine and its
  explicit links make the neighbour graph.
- The first layout starts from the projection on the three main axes, then runs a force
  layout (springs along the neighbour graph, links stronger and shorter, repulsion between
  all pairs, linear cooling), then is centred and scaled so 95% of the notes sit within
  radius 1, none beyond 1.5.
- Later runs place only what changed: a note already placed starts where it was, tied there,
  and moves 0.02 at most; a new note starts among its neighbours. More than 25% new notes
  since the last full layout, another embedder or a layout version bump lays the map out
  again.
- A note with no vector sits by the notes it links to, else on a shell of radius 1.3. With no
  vector at all, the links alone place the notes (`links-force-3d`).
- Groups: a k-means on the positions (`clamp(round(sqrt(n / 2)), 3, 16)` groups, seeded
  from the most linked note), labelled by their most specific topics, else their folder. A
  group keeps its id across runs by member overlap; one under 3 notes is dissolved.

Each node carries its `root` (the notes folder's name), `rel_path` inside it, `extra` (the
front-matter keys kb does not know that hold one plain value), `media` (`image` or `video` for
each picture of the note), `hash`, `degree` and `weight`;
no absolute path and no body. The map is computed again only when a note was added,
removed, edited or embedded, and kept as `graph.json` and `layout.json` next to the index.

## Serve

```sh
KB_TOKEN=$(python3 -c "import secrets; print(secrets.token_urlsafe(32))") kb serve --port 8800
```

The same index over HTTP, standard library only, for an agent of yours or another computer:
`GET /search?q=…&n=8&type=…&topic=…&trust=…&mode=auto|text|hybrid&media=1`, `GET /related?name=…&depth=2`,
`GET /notes/<name>`, `GET /media/<name>/<n>` (the note's picture number `n`, from 0, as the
file itself, with `Range` and a strong `ETag`), `GET /stats`, `GET /graph` (the 3D map, with its `rev` as a strong
`ETag`; `If-None-Match` answers 304), every one with `Authorization: Bearer $KB_TOKEN`
(`/health` needs none). A note, a search hit and a related note carry their `root` and
`extra`; a note and a hit list their `media` (`file`, `kind`, `mime`, `bytes`, `rev`); a search hit's `marks` say where its full-text matches are in `snippet`, so the
note's own brackets are never taken for one. A name two notes share goes to the first
notes folder. The embedding model loads once, so every search is fast. With
`--repo-dir DIR` the notes come from a git clone, pulled before each refresh (every
`--pull-every` seconds, `KB_PULL_SECONDS`, default 300) and cloned first from `KB_REPO`
(`owner/repo` or a URL) with `KB_GITHUB_TOKEN`, sent as a header and never written to disk.

`Dockerfile` builds that server as a container (`/data` holds the clone, the index and the
model), to run next to an agent in a compose stack: `KB_TOKEN`, `KB_REPO`, `KB_GITHUB_TOKEN`
and `KB_PULL_SECONDS` in its environment, a volume on `/data`, port 8800 on an internal
network. The [intelligent-home-agent](https://github.com/robinalexandre/intelligent-home-agent)
runs it that way as its `kb` service.

### Asking a server from another computer

A computer that cannot run the semantic model (no `fastembed`, a download it may not make)
can send its searches to a server that holds the whole index: a hub that serves `kb serve`
behind its own app tokens, with `GET <url>/kb/search?q=&limit=&space=&type=&expired=&mode=`
and `GET <url>/kb/notes/<name>`. Settings, in the environment or `~/.claude/kb/kb.env`:

| Setting | Meaning |
|---|---|
| `KB_REMOTE_URL` | The hub's base URL, `https://example.org/hub/v1`. https only; `http://` for localhost alone |
| `KB_REMOTE_TOKEN_FILE` | A file holding an app token from your hub (pair the computer as one of its devices), read at each use. Preferred |
| `KB_REMOTE_TOKEN` | The token itself, when there is no file |
| `KB_REMOTE_SPACE` | `all` (default), `pro` or `perso`: the only notes asked for and kept. `kb search --space` may narrow it, never widen it |
| `KB_REMOTE_MODE` | `fallback` (default): only when the model cannot load here or the index here is empty. `always`, or `off` |
| `KB_REMOTE_TIMEOUT` | Seconds to wait for the server, 8 by default; the recall hook sets its own, within its budget |

`kb search` sends the query (one line, 200 characters at most), the limit (30 at most), the
types, `--all` as `expired=1`, the mode and the space; nothing else, and the token only as a
header, never to a redirect (none is followed). Its hits end with `from the server (<space>)`
in place of a path, and carry `"remote": true` in `--json`. `--topic`, `--trust`, `--on` and `--media`
have no counterpart there: with them the search stays local. On any error (network,
timeout, 401, 5xx, an answer it cannot read) `kb` says so in one line on stderr and runs the
full-text search here instead. `kb show <name>` asks the server for a note the index here does
not have, and prints it only when its space is the one set. It uses Python's standard HTTP
client, no new dependency: `HTTPS_PROXY` (and Windows' own proxy setting) applies.

## Tests

```sh
pytest -q && ruff check . && ruff format --check .
```

Tests use a hashing embedder and a fake Claude, so they need no model, no login and no
network.
