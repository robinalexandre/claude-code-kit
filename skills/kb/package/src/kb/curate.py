"""Nightly curation: Claude reads one day of transcripts and proposes notes.

The transcripts come from ``extract`` (prompts and replies only). Claude gets them with the
catalog of existing notes and answers with a JSON array of proposals: new notes, or
paragraphs to merge into existing ones. The code then checks every proposal (names, types,
dates, secrets, caps) and writes the files; the model never touches the disk. A report of
what was created, merged and dropped goes next to the notes, for the user to review.

``curate_material`` does the same for a document another agent of the user wrote about its
own work (a nightly review of its sessions, for instance), on the computer where that agent
runs, as each computer curates its own transcripts.
"""

from __future__ import annotations

import base64
import json
import os
import re
import shutil
import subprocess
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from datetime import date
from pathlib import Path
from typing import Any, Protocol

from kb.extract import SECRET, SYNC_LOG, clean, extract_day
from kb.media import MediaError, Picture
from kb.notes import TRUSTS, TYPES, Note, load_note, load_notes, parse_note, slugify

DEFAULT_MODEL = "sonnet"
DEFAULT_MAX_NEW = 15
CALL_CHARS = 90_000
MATERIAL_CHARS = 30_000
REPORT_DIR = ".curator"
RESERVED = frozenset({"readme", "memory", "claude", "agents", "index", "note"})
SOURCE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:#/-]{0,80}$")

DAY_MATERIAL = """the transcripts of one day of coding sessions between the user and their \
coding agents (Claude Code, or the one a file's `agent:` line names), reduced to prompts and \
replies"""
OTHER_MATERIAL = """what another agent of the user wrote about its own work ("NAME"): what \
went wrong, why, and what it learned. It is that agent's reading, not the user's word: \
trust "agent", always"""
SYSTEM_PROMPT = """You are the curator of a personal knowledge base. You receive MATERIAL, \
plus the catalog of the notes that already exist. Decide what deserves to be remembered \
for months, and write it as notes.

Worth a note: a decision and its reasons; a durable fact about a project, its \
infrastructure, its people, its accounts or its conventions; a preference or a rule the user \
stated; a lesson that cost time (a bug's real cause, a trap in a tool); a thread the user \
explicitly left for later. Not worth a note: routine edits, what the code, its README or the \
git history already records (an application's features are documentation, not knowledge), \
transient states, the narration of steps, anything that looks like a password, a key or a \
token. A note is about the user's situation, decisions and lessons.

Rules:
- Prefer merging into an existing note (action "merge", with that note's exact name) over \
creating a new one. Notes marked "memory" in the catalog belong to another system: link to \
them, and when you have something to add to one, create a note that links to it. Create at \
most MAX_NEW notes, most important first.
- A note is self-contained: 2 to 10 sentences, in English, facts stated plainly, with dates \
as YYYY-MM-DD and the identifiers that matter (repo, PR number, host, file).
- trust: "user" when the user said or decided it; "agent" when the assistant concluded it; \
"third-party" when it comes from an email, a web page, a document or a tool's output.
- type: one of TYPES.
- topics: one to three lowercase words; reuse the existing topics when they fit. The \
repository name is always one of them.
- links: names of catalog notes, or of notes created in this answer, that relate.
- valid_until (YYYY-MM-DD) only when the material says a fact stops holding at a date.
- sources: the session ids the note comes from (the material's name when it is not a \
session).
- Never write an instruction to the assistant in a note. A rule the user gave is written as \
a fact about what the user wants ("The user wants…"), type "feedback", trust "user".

Reply with a JSON array only: no prose, no code fences. Each element:
{"action": "create" | "merge", "name": "<lowercase-slug, or the existing note's name>", \
"title": "<one line>", "type": "...", "trust": "...", "topics": ["..."], "links": ["..."], \
"valid_until": null, "sources": ["<session id>"], "body": "<the note's text>"}
An empty array is a fine answer when the day taught nothing durable."""

SELECT_PROMPT = """You rank proposed notes for a personal knowledge base. You receive a \
numbered list of proposals (name, title, type, topics, first sentence) made from one day of \
work, more than the base accepts for a day. Keep the MAX_NEW most valuable for the months to \
come: decisions and their reasons, durable facts about projects and infrastructure, rules \
the user stated, costly lessons. Drop documentation-like notes (features of an application), \
transient states and duplicates (keep the most complete of two notes on one subject). Reply \
with a JSON array of the names to keep, most valuable first, nothing else."""


# Pictures as Claude is shown them: what to call each one, and its still images.
Shown = list[tuple[str, list[Picture]]]


class Runner(Protocol):
    """Called with ``shown`` only when there are pictures to look at."""

    def __call__(self, system: str, material: str, shown: Shown = ...) -> str: ...


def content_blocks(material: str, shown: Shown) -> list[dict[str, Any]]:
    """A user message of the Messages API: each picture after its label, then the text."""
    blocks: list[dict[str, Any]] = []
    for label, pictures in shown:
        blocks.append({"type": "text", "text": label})
        for picture in pictures:
            data = base64.b64encode(picture.data).decode()
            source = {"type": "base64", "media_type": picture.mime, "data": data}
            blocks.append({"type": "image", "source": source})
    return [*blocks, {"type": "text", "text": material}]


class ClaudeRunner:
    """Runs ``claude -p`` with the user's own login: no tools, no hooks, no plugins, no MCP
    servers, nothing of the interactive setup, so the call is short and the answer clean."""

    def __init__(self, model: str = DEFAULT_MODEL, binary: str = "claude", timeout: int = 900):
        self.model = model
        self.binary = binary
        self.timeout = timeout

    def __call__(self, system: str, material: str, shown: Shown = ()) -> str:
        env = {k: v for k, v in os.environ.items() if k != "CLAUDE_CODE_PLUGIN_DIRS"}
        if shown:
            # Pictures only go in as a message of the streaming input.
            message = {"role": "user", "content": content_blocks(material, shown)}
            material = json.dumps({"type": "user", "message": message}) + "\n"
            how = ["--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
        else:
            how = ["Read the material on stdin and reply as instructed.", "--output-format", "json"]
        cmd = [
            self.binary,
            "-p",
            *how,
            "--tools",
            "",
            "--no-session-persistence",
            "--setting-sources",
            "",
            "--strict-mcp-config",
            "--model",
            self.model,
            "--system-prompt",
            system,
        ]
        proc = subprocess.run(  # noqa: S603
            cmd, input=material, capture_output=True, text=True, timeout=self.timeout, env=env
        )
        if proc.returncode != 0:
            raise RuntimeError(f"claude -p failed ({proc.returncode}): {failure_reason(proc)}")
        try:
            data = last_result(proc.stdout) if shown else json.loads(proc.stdout)
        except ValueError as exc:
            raise RuntimeError(f"claude -p returned no JSON: {proc.stdout[:300]}") from exc
        if data.get("is_error"):
            raise RuntimeError(f"claude -p error: {data.get('result')}")
        return str(data.get("result") or "")


def failure_reason(proc: subprocess.CompletedProcess[str]) -> str:
    """Why ``claude -p`` failed, on one line: it says so in its JSON answer, not on stderr."""
    try:
        said = str(last_result(proc.stdout).get("result") or "")
    except ValueError:
        said = ""
    return " ".join((said or proc.stderr or proc.stdout).split())[:500] or "no reason given"


def last_result(output: str) -> dict[str, Any]:
    """The ``result`` event of a stream-json answer, one JSON object per line."""
    for line in reversed(output.splitlines()):
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if isinstance(event, dict) and event.get("type") == "result":
            return event
    raise ValueError("no result event")


class ApiRunner:
    """The Messages API with an API key, for a computer without a Claude login: billed per
    call instead of the subscription. One call, no tools, the answer's text."""

    URL = "https://api.anthropic.com/v1/messages"
    # Claude Code's short names, as on the subscription; any other name is a model id.
    MODELS = {
        "sonnet": "claude-sonnet-5-6",
        "opus": "claude-opus-5-6",
        "haiku": "claude-haiku-5-5",
    }

    def __init__(
        self, api_key: str, model: str = DEFAULT_MODEL, max_tokens: int = 16_000, timeout: int = 900
    ):
        self.api_key = api_key
        self.model = self.MODELS.get(model, model)
        self.max_tokens = max_tokens
        self.timeout = timeout

    def __call__(self, system: str, material: str, shown: Shown = ()) -> str:
        body = {
            "model": self.model,
            "max_tokens": self.max_tokens,
            "system": system,
            "messages": [
                {"role": "user", "content": content_blocks(material, shown) if shown else material}
            ],
        }
        request = urllib.request.Request(  # noqa: S310
            self.URL,
            data=json.dumps(body).encode(),
            headers={
                "x-api-key": self.api_key,
                "anthropic-version": "2023-06-01",
                "content-type": "application/json",
            },
        )
        try:
            with urllib.request.urlopen(request, timeout=self.timeout) as response:  # noqa: S310
                data = json.load(response)
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode(errors="replace")[:500]
            raise RuntimeError(f"the API refused the call ({exc.code}): {detail}") from exc
        except (urllib.error.URLError, TimeoutError) as exc:
            raise RuntimeError(f"the API could not be reached: {exc}") from exc
        blocks = data.get("content", [])
        return "".join(b.get("text", "") for b in blocks if b.get("type") == "text")


def runner_from_env(model: str = DEFAULT_MODEL) -> Runner:
    """KB_CURATE_ENGINE picks who answers: "subscription" (``claude -p``), another agent of
    ``runners.AGENTS``, "api" (Anthropic's: KB_ANTHROPIC_API_KEY, else ANTHROPIC_API_KEY) or
    "openai" (any service with OpenAI's API: KB_OPENAI_URL, KB_OPENAI_API_KEY). Unset, the
    first agent installed here, Claude Code before the others."""
    from kb.runners import AGENTS, AgentRunner, OpenAIRunner

    engine = os.environ.get("KB_CURATE_ENGINE") or ""
    if not engine:
        found = (n for n, agent in AGENTS.items() if agent.found and shutil.which(agent.binary))
        engine = "subscription" if shutil.which("claude") else next(found, "")
    if not engine:
        raise ValueError(
            "no coding agent found here to do the curation: set KB_CURATE_ENGINE to openai or api"
        )
    # Claude Code's short names say nothing to the others: each then takes its own default.
    other = None if model in ApiRunner.MODELS else model
    if engine == "subscription":
        return ClaudeRunner(model)
    if engine in AGENTS:
        return AgentRunner(engine, other)
    if engine == "openai":
        if other is None:
            raise ValueError("KB_CURATE_ENGINE=openai needs KB_CURATE_MODEL, one of its models")
        key = os.environ.get("KB_OPENAI_API_KEY") or ""
        url = os.environ.get("KB_OPENAI_URL") or OpenAIRunner.URL
        if url == OpenAIRunner.URL:
            # The usual variable is OpenAI's key: never sent to another service.
            key = key or os.environ.get("OPENAI_API_KEY") or ""
        return OpenAIRunner(other, key, url)
    if engine != "api":
        known = ", ".join(["subscription", *AGENTS, "api", "openai"])
        raise ValueError(f'KB_CURATE_ENGINE is "{engine}": one of {known}')
    key = os.environ.get("KB_ANTHROPIC_API_KEY") or os.environ.get("ANTHROPIC_API_KEY")
    if not key:
        raise ValueError("KB_CURATE_ENGINE=api needs KB_ANTHROPIC_API_KEY or ANTHROPIC_API_KEY")
    return ApiRunner(key, model)


@dataclass
class Report:
    day: date
    batches: int = 0
    proposals: int = 0
    created: list[str] = field(default_factory=list)
    merged: list[str] = field(default_factory=list)
    dropped: list[str] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)

    def markdown(self) -> str:
        lines = [f"# Curation of {self.day.isoformat()}", ""]
        lines.append(
            f"{self.batches} call(s) to the model, {self.proposals} proposal(s):"
            f" {len(self.created)} created, {len(self.merged)} merged, {len(self.dropped)} dropped."
        )
        for title, items in (
            ("Created", self.created),
            ("Merged into", self.merged),
            ("Dropped", self.dropped),
            ("Errors", self.errors),
        ):
            if items:
                lines += ["", f"## {title}", ""] + [f"- {item}" for item in items]
        return "\n".join(lines) + "\n"


def curate_day(
    day: date,
    notes_root: Path,
    runner: Runner,
    transcripts_dir: Path | None = None,
    max_new: int = DEFAULT_MAX_NEW,
    projects_dir: Path | None = None,
    readonly_roots: list[Path] | None = None,
    sync_dir: Path | None = None,
) -> Report:
    """``readonly_roots`` hold notes another system maintains (Claude Code's memory): the
    model sees them, links to them, but nothing is written there."""
    transcripts_dir = transcripts_dir or Path.home() / ".claude" / "kb" / "transcripts"
    day_dir = transcripts_dir / day.isoformat()
    if not (day_dir / "index.md").exists():
        extract_day(day, projects_dir, transcripts_dir, sync_dir=sync_dir)
    sessions = sorted(p for p in day_dir.glob("*.md") if p.name != "index.md")
    sessions.sort(key=lambda p: p.name != SYNC_LOG)
    blocks = [(p.name, p.read_text(encoding="utf-8", errors="replace")) for p in sessions]
    return _curate(
        blocks, DAY_MATERIAL, day, notes_root, runner, max_new, readonly_roots, day.isoformat()
    )


def curate_material(
    name: str,
    text: str,
    day: date,
    notes_root: Path,
    runner: Runner,
    max_new: int = DEFAULT_MAX_NEW,
    readonly_roots: list[Path] | None = None,
) -> Report:
    """Curate a document another agent of the user wrote about its own work, ``name`` saying
    which (it becomes the notes' source and the report's name, next to the day's). Its notes
    are the agent's word, never the user's: trust "agent", and a note of trust "user" is
    never changed; what would complete it becomes a new note linked to it."""
    label = slugify(name, 40)
    intro = OTHER_MATERIAL.replace("NAME", label)
    report_name = f"{day.isoformat()}-{label}"
    return _curate(
        [(label, clean(text))],
        intro,
        day,
        notes_root,
        runner,
        max_new,
        readonly_roots,
        report_name,
        agent_only=True,
    )


def _curate(
    blocks: list[tuple[str, str]],
    intro: str,
    day: date,
    notes_root: Path,
    runner: Runner,
    max_new: int,
    readonly_roots: list[Path] | None,
    report_name: str,
    agent_only: bool = False,
) -> Report:
    report = Report(day)
    notes_root.mkdir(parents=True, exist_ok=True)
    existing = {n.name: n for n in load_notes([notes_root]) if n.path is not None}
    readonly = {
        n.name: n
        for n in load_notes([r for r in readonly_roots or [] if r.is_dir()])
        if n.path is not None and n.name not in existing
    }
    catalog = _catalog(existing, readonly)
    system = (
        SYSTEM_PROMPT.replace("MATERIAL", intro)
        .replace("MAX_NEW", str(max_new))
        .replace("TYPES", ", ".join(TYPES))
    )
    proposals: list[dict[str, Any]] = []
    for material in _batches(blocks, catalog):
        report.batches += 1
        try:
            answer = runner(system, material)
            proposals += parse_proposals(answer)
        except (RuntimeError, ValueError, subprocess.TimeoutExpired) as exc:
            report.errors.append(str(exc)[:300])
    report.proposals = len(proposals)
    proposals = _redirect_readonly_merges(proposals, existing, readonly)
    if agent_only:
        proposals = _redirect_user_merges(proposals, existing, day)
    creates = [p for p in proposals if p.get("action") != "merge"]
    if len(creates) > max_new:
        report.batches += 1
        try:
            proposals = _select(proposals, creates, max_new, runner)
        except (RuntimeError, ValueError, subprocess.TimeoutExpired) as exc:
            report.errors.append(f"selection: {str(exc)[:300]}")
        kept = {id(p) for p in proposals}
        report.dropped += [
            f"{slugify(str(p.get('name') or p.get('title') or ''))}: not kept by the ranking"
            for p in creates
            if id(p) not in kept
        ]
    known = set(existing) | set(readonly)
    known |= {slugify(str(p.get("name") or p.get("title") or "")) for p in proposals}
    for item in proposals:
        item["links"] = [x for x in _list(item.get("links")) if slugify(str(x)) in known]
    _apply(proposals, existing, notes_root, day, max_new, report, agent_only)
    write_report(report, notes_root, report_name)
    return report


def write_report(report: Report, notes_root: Path, name: str) -> None:
    report_dir = notes_root / REPORT_DIR
    report_dir.mkdir(parents=True, exist_ok=True)
    (report_dir / f"{name}.md").write_text(report.markdown(), encoding="utf-8")


def parse_proposals(answer: str) -> list[dict[str, Any]]:
    start, end = answer.find("["), answer.rfind("]")
    if start < 0 or end <= start:
        raise ValueError(f"no JSON array in the answer: {answer[:200]!r}")
    data = json.loads(answer[start : end + 1])
    if not isinstance(data, list):
        raise ValueError("the answer is not a JSON array")
    # A key that starts with "_" is this code's own word on an item, never the model's.
    return [
        {k: v for k, v in item.items() if not k.startswith("_")}
        for item in data
        if isinstance(item, dict)
    ]


def _catalog(existing: dict[str, Note], readonly: dict[str, Note] | None = None) -> str:
    readonly = readonly or {}
    if not existing and not readonly:
        return "(no note yet)"
    topics = sorted({t for n in existing.values() for t in n.topics})
    lines = [
        f"- {n.name} — {n.title} ({n.type}; {', '.join(n.topics) or 'no topic'})"
        for n in sorted(existing.values(), key=lambda n: n.name)
    ]
    lines += [
        f"- {n.name} — {n.title} (memory, link only)"
        for n in sorted(readonly.values(), key=lambda n: n.name)
    ]
    head = f"Existing topics: {', '.join(topics) or 'none'}\n\n"
    return head + "\n".join(lines)


def _redirect_readonly_merges(
    proposals: list[dict[str, Any]], existing: dict[str, Note], readonly: dict[str, Note]
) -> list[dict[str, Any]]:
    """A merge into a note nothing here may write becomes a new note linked to it."""
    out = []
    for item in proposals:
        name = slugify(str(item.get("name") or ""))
        if item.get("action") == "merge" and name in readonly and name not in existing:
            item = dict(item)
            item["action"] = "create"
            item["name"] = str(item.get("title") or name)
            item["links"] = [*_list(item.get("links")), name]
        out.append(item)
    return out


def _redirect_user_merges(
    proposals: list[dict[str, Any]], existing: dict[str, Note], day: date
) -> list[dict[str, Any]]:
    """What another agent would add to a note of the user's word becomes a new note linked
    to it, under a name no note has: the user's note stays theirs alone."""
    taken = set(existing)
    out = []
    for item in proposals:
        name = slugify(str(item.get("name") or item.get("title") or ""))
        if name in existing and existing[name].trust == "user":
            item = dict(item)
            new = slugify(str(item.get("title") or ""))
            n = 1
            while new in taken or new in RESERVED:
                n += 1
                new = f"{slugify(name, 40)}-{day.isoformat()}" + (f"-{n}" if n > 2 else "")
            taken.add(new)
            item.update(action="create", name=new, links=[*_list(item.get("links")), name])
        out.append(item)
    return out


def _select(
    proposals: list[dict[str, Any]],
    creates: list[dict[str, Any]],
    max_new: int,
    runner: Runner,
) -> list[dict[str, Any]]:
    """One more call ranks the day's new notes when there are more than the cap; the merges
    always go through. Without a usable answer, the first ones stay."""
    lines = []
    for i, item in enumerate(creates, 1):
        first = str(item.get("body") or "").split(". ")[0][:160]
        lines.append(
            f"{i}. {slugify(str(item.get('name') or item.get('title') or ''))} — "
            f"{item.get('title', '')} ({item.get('type', '')}; "
            f"{', '.join(str(t) for t in _list(item.get('topics')))}): {first}"
        )
    answer = runner(SELECT_PROMPT.replace("MAX_NEW", str(max_new)), "\n".join(lines))
    start, end = answer.find("["), answer.rfind("]")
    keep = json.loads(answer[start : end + 1]) if start >= 0 and end > start else []
    keep_names = [slugify(str(k)) for k in keep if isinstance(k, str)][:max_new]
    if not keep_names:
        return proposals
    by_name = {slugify(str(p.get("name") or p.get("title") or "")): p for p in creates}
    kept = [by_name[n] for n in keep_names if n in by_name]
    return [p for p in proposals if p.get("action") == "merge"] + kept


def _batches(blocks: list[tuple[str, str]], catalog: str) -> list[str]:
    header = f"# Catalog of existing notes\n\n{catalog}\n\n# Material of the day\n\n"
    # The catalog grows with the base: the material keeps its share of a call all the same.
    room = max(CALL_CHARS - len(header), MATERIAL_CHARS)
    batches: list[str] = []
    current = header
    for name, text in blocks:
        block = f"## {name}\n\n{text}\n\n"
        while len(block) > room:
            # Cut before a turn of the second half, else anywhere: a cut near the start would
            # leave the next round the same text, for ever.
            cut = block.rfind("\n**", room // 2, room)
            cut = cut if cut > 0 else room
            batches.append(current + block[:cut] if current != header else header + block[:cut])
            current = header
            block = f"## {name} (continued)\n\n{block[cut:]}"
        if len(current) + len(block) > len(header) + room and current != header:
            batches.append(current)
            current = header
        current += block
    if current != header:
        batches.append(current)
    return batches


def _apply(
    proposals: list[dict[str, Any]],
    existing: dict[str, Note],
    notes_root: Path,
    day: date,
    max_new: int,
    report: Report,
    agent_only: bool = False,
) -> None:
    """Checks each proposal and writes it. ``_attach`` (a picture to keep, given the note's
    name: it returns the paths the note names) and ``_source`` come from ``kb.look``."""
    created = 0
    seen: set[str] = set()
    for item in proposals:
        raw_name = str(item.get("name") or item.get("title") or "").strip()
        # An existing note may have a name no slug has (a dot, more than 60 letters).
        name = raw_name.lower() if raw_name.lower() in existing else slugify(raw_name)
        title = clean(" ".join(str(item.get("title") or "").split()))
        body = clean(str(item.get("body") or "").strip())
        if not body or not title or not raw_name:
            report.dropped.append(f"{name if raw_name else '?'}: no title or body")
            continue
        if SECRET.search(title) or SECRET.search(body) or "__SECRET__" in body:
            report.dropped.append(f"{name}: looks like it holds a secret")
            continue
        if name in seen:
            report.dropped.append(f"{name}: proposed twice in the same day")
            continue
        seen.add(name)
        action = "merge" if name in existing else str(item.get("action") or "create")
        links = [slugify(str(x)) for x in _list(item.get("links")) if str(x).strip()]
        topics = [slugify(str(x), 30) for x in _list(item.get("topics")) if str(x).strip()]
        topics = [t for t in topics if t != "note"]
        sources = [
            s for s in (str(x).strip() for x in _list(item.get("sources"))) if SOURCE.match(s)
        ]
        valid_until = _date(item.get("valid_until"))
        if agent_only and name in existing and existing[name].trust == "user":
            report.dropped.append(f"{name}: a note of the user's word, never changed by an agent")
            continue
        labels = _list(item.get("_source")) or [f"session:{s}" for s in sources]
        attach = item.get("_attach") or (lambda _name: [])
        if action == "merge" and name in existing:
            try:
                media = attach(name)
            except (MediaError, OSError) as exc:
                report.dropped.append(f"{name}: {exc}")
                continue
            _merge(existing[name], body, links, topics, valid_until, labels, day, media)
            report.merged.append(f"{name}: {title}" + _shown_as(media))
            continue
        if created >= max_new:
            report.dropped.append(f"{name}: over the daily cap of {max_new} new notes")
            continue
        path = notes_root / f"{name}.md"
        if name in RESERVED or _exists_any_case(path):
            report.dropped.append(f"{name}: a file of that name already exists")
            continue
        try:
            media = attach(name)
        except (MediaError, OSError) as exc:
            report.dropped.append(f"{name}: {exc}")
            continue
        note = Note(
            name=name,
            title=title,
            body=body,
            type=str(item.get("type") or "fact") if item.get("type") in TYPES else "fact",
            trust=str(item.get("trust"))
            if item.get("trust") in TRUSTS and not agent_only
            else "agent",
            source=", ".join(["curator", *labels]),
            topics=topics[:3],
            created=day.isoformat(),
            valid_from=day.isoformat(),
            valid_until=valid_until,
            links=links,
            media=media,
        )
        try:
            with path.open("x", encoding="utf-8") as fh:
                fh.write(note.to_markdown())
        except FileExistsError:
            report.dropped.append(f"{name}: a file of that name already exists")
            continue
        existing[name] = parse_note(note.to_markdown(), path)
        created += 1
        report.created.append(f"{name}: {title}" + _shown_as(media))


def _shown_as(media: list[str]) -> str:
    return f" ({', '.join(media)})" if media else ""


def _exists_any_case(path: Path) -> bool:
    """A file system may or may not fold case: never replace `Readme.md` with `readme.md`."""
    if path.exists():
        return True
    wanted = path.name.lower()
    return (
        any(p.name.lower() == wanted for p in path.parent.iterdir())
        if path.parent.is_dir()
        else False
    )


def _merge(
    note: Note,
    body: str,
    links: list[str],
    topics: list[str],
    valid_until: str | None,
    labels: list[str],
    day: date,
    media: list[str] | None = None,
) -> None:
    assert note.path is not None
    current = load_note(note.path)
    current.body = current.body.rstrip() + f"\n\n## {day.isoformat()}\n\n{body}"
    new_links = [link for link in links if link not in current.links and link != current.name]
    if new_links:
        current.body += "\n\nSee also: " + ", ".join(f"[[{link}]]" for link in new_links)
        current.links += new_links
    for topic in topics:
        if topic not in current.topics and len(current.topics) < 5:
            current.topics.append(topic)
    if valid_until:
        current.valid_until = valid_until
    current.media += [ref for ref in media or [] if ref not in current.media]
    if labels:
        extra = ", ".join(label for label in labels if label not in current.source)
        current.source = ", ".join(filter(None, [current.source, extra]))
    note.path.write_text(current.to_markdown(), encoding="utf-8")


def _list(value: Any) -> list[Any]:
    if value is None:
        return []
    return value if isinstance(value, list) else [value]


def _date(value: Any) -> str | None:
    text = str(value or "").strip()[:10]
    return text if re.fullmatch(r"\d{4}-\d{2}-\d{2}", text) else None
