"""The day's sessions of the coding agents other than Claude Code that this computer uses.

Each reader looks where its agent keeps its sessions and finds nothing when the agent is not
there. Only what the user typed, what the agent answered, the names of its tools and the files
it edited are kept, as for Claude Code. These formats belong to their agents and change without
notice: a file that cannot be read is left out, and never stops the others.

``KB_CURATE_AGENTS`` narrows them: names separated by commas (``claude`` is Claude Code), or
nothing for all of them.
"""

from __future__ import annotations

import json
import os
import re
import sqlite3
import sys
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Any
from urllib.parse import unquote, urlsplit

from kb.extract import Session, _repo_label, _timestamp, clean

CLAUDE = "claude"
CURATION = "kb-curation-"
MAX_FILE_BYTES = 200 * 1024 * 1024
ROLLOUT = re.compile(r"rollout-.{19}-([0-9a-f-]{36})(?:_[0-9a-f-]{36})?\.jsonl")
PATCHED = re.compile(r"^\*\*\* (?:Update|Add|Delete) File: (.+)$", re.MULTILINE)
QUERY = re.compile(r"<user_query>([\s\S]*?)</user_query>")
PATH_KEYS = ("file_path", "filePath", "absolute_path", "path")
EDITS = re.compile(r"edit|write|replace|patch|create", re.IGNORECASE)


@dataclass
class Day:
    start: datetime
    end: datetime
    home: Path
    dev_root: Path

    def holds(self, stamp: datetime | None) -> bool:
        return stamp is not None and self.start <= stamp < self.end

    def touched(self, path: Path) -> bool:
        """A file written since the day began: an older one holds nothing of that day."""
        if path.is_symlink():
            return False
        stat = path.stat()
        return stat.st_mtime >= self.start.timestamp() and stat.st_size <= MAX_FILE_BYTES


def wanted() -> set[str]:
    chosen = {
        name.strip().lower()
        for name in (os.environ.get("KB_CURATE_AGENTS") or "").split(",")
        if name.strip()
    }
    return chosen or {CLAUDE, *READERS}


def other_sessions(
    start: datetime, end: datetime, dev_root: Path, home: Path | None = None
) -> list[Session]:
    day = Day(start, end, home or Path.home(), dev_root)
    chosen = wanted()
    sessions: list[Session] = []
    for name, reader in READERS.items():
        if name not in chosen:
            continue
        try:
            for session in reader(day):
                # An agent may keep the calls the curator itself made to it.
                if session.user_messages and CURATION not in session.repo:
                    session.agent = name
                    # Titles are often the first prompt, and may hold what it held.
                    session.title = _line(session.title)
                    session.branch = _line(session.branch)
                    session.files_edited = [_line(f) or "" for f in session.files_edited]
                    sessions.append(session)
        except Exception as exc:  # another agent's format: never in the way of the rest
            print(f"kb: {name} sessions not read: {type(exc).__name__}", file=sys.stderr)
    return sessions


# --- What the readers share ------------------------------------------------------------


def _line(value: Any) -> str | None:
    """One line of free text, without what looks like a secret."""
    return " ".join(clean(value).split()) or None if isinstance(value, str) else None


def _each(paths: Iterator[Path], read: Callable[[Path], Session | None]) -> Iterator[Session]:
    for path in sorted(paths):
        try:
            session = read(path)
        except (OSError, ValueError, TypeError, AttributeError, KeyError) as exc:
            print(f"kb: {path.name} not read: {type(exc).__name__}", file=sys.stderr)
            continue
        if session is not None:
            yield session


def _new(day: Day, session_id: str, cwd: str | None, size: int = 0) -> Session:
    repo = _repo_label(cwd, "unknown", day.dev_root)
    return Session(session_id, repo, None, None, None, None, raw_bytes=size)


def _say(
    session: Session, role: str, text: Any, stamp: datetime, tools: tuple[str, ...] = ()
) -> None:
    text = clean(text) if isinstance(text, str) else ""
    if not text and not tools:
        return
    session.started = min(session.started or stamp, stamp)
    session.ended = max(session.ended or stamp, stamp)
    if role == "user":
        session.user_messages += 1
    else:
        session.assistant_messages += 1
    session.tools.update(tools)
    session.turns.append(
        {"role": role, "at": stamp, "text": text, "tools": list(tools), "pictures": 0}
    )


def _edited(session: Session, tool: str, arguments: Any) -> None:
    found: list[str] = []
    if isinstance(arguments, str):
        found = PATCHED.findall(arguments)
    elif isinstance(arguments, dict) and EDITS.search(tool):
        found = [arguments[k] for k in PATH_KEYS if isinstance(arguments.get(k), str)][:1]
    session.files_edited += [f for f in dict.fromkeys(found) if f not in session.files_edited]


def _lines(path: Path) -> Iterator[dict[str, Any]]:
    with path.open(encoding="utf-8", errors="replace") as fh:
        for line in fh:
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if isinstance(record, dict):
                yield record


def _dict(value: Any) -> dict[str, Any]:
    return value if isinstance(value, dict) else {}


def _list(value: Any) -> list[Any]:
    return value if isinstance(value, list) else []


def _text(content: Any) -> str:
    """The text of a message given as a string, a part or a list of parts."""
    if isinstance(content, str):
        return content
    if isinstance(content, dict):
        return content["text"] if isinstance(content.get("text"), str) else ""
    return "\n".join(filter(None, (_text(part) for part in _list(content))))


def _millis(value: Any) -> datetime | None:
    if isinstance(value, bool) or not isinstance(value, int | float):
        return None
    try:
        return datetime.fromtimestamp(value / 1000).astimezone()
    except (OverflowError, OSError, ValueError):
        return None


# --- Codex: ~/.codex/sessions/<year>/<month>/<day>/rollout-….jsonl -----------------------


def codex(day: Day) -> Iterator[Session]:
    root = Path(os.environ.get("CODEX_HOME") or day.home / ".codex")
    newest: dict[str, Path] = {}
    for path in [*root.glob("sessions/*/*/*/*.jsonl"), *root.glob("archived_sessions/*.jsonl")]:
        name = ROLLOUT.fullmatch(path.name)
        if name is None or not day.touched(path):
            continue
        # A thread rolled back goes on in a new file, which holds the old one's turns too.
        held = newest.get(name[1])
        if held is None or path.stat().st_mtime > held.stat().st_mtime:
            newest[name[1]] = path
    threads = {path: thread for thread, path in newest.items()}
    yield from _each(iter(threads), lambda path: _codex(day, path, threads[path]))


def _codex(day: Day, path: Path, thread: str) -> Session | None:
    session = _new(day, thread, None, path.stat().st_size)
    for record in _lines(path):
        payload = _dict(record.get("payload"))
        kind = record.get("type")
        if kind == "session_meta":
            source = payload.get("source")
            if isinstance(source, dict) and "subagent" in source:
                return None
            session.repo = _repo_label(payload.get("cwd"), "unknown", day.dev_root)
            session.branch = _dict(payload.get("git")).get("branch") or session.branch
            continue
        stamp = _timestamp(record.get("timestamp"))
        if stamp is None or not day.holds(stamp):
            continue
        if kind == "event_msg":
            item = _dict(payload.get("item")) if payload.get("type") == "item_completed" else {}
            if payload.get("type") == "user_message":
                _say(session, "user", payload.get("message"), stamp)
            elif payload.get("type") == "agent_message":
                _say(session, "assistant", payload.get("message"), stamp)
            elif item.get("type") == "UserMessage":
                _say(session, "user", _text(item.get("content")), stamp)
            elif item.get("type") == "AgentMessage":
                _say(session, "assistant", _text(item.get("content")), stamp)
        elif kind == "response_item" and payload.get("type") in (
            "function_call",
            "custom_tool_call",
            "local_shell_call",
        ):
            tool = str(payload.get("name") or "shell")
            _say(session, "assistant", "", stamp, (tool,))
            _edited(session, tool, payload.get("input") or payload.get("arguments"))
    return session


# --- Cursor: ~/.cursor/projects/<folder>/agent-transcripts/<id>/<id>.jsonl ----------------


def cursor(day: Day) -> Iterator[Session]:
    root = day.home / ".cursor" / "projects"
    files = [
        *root.glob("*/agent-transcripts/*.jsonl"),
        *root.glob("*/agent-transcripts/*/*.jsonl"),
    ]
    yield from _each((p for p in files if day.touched(p)), lambda path: _cursor(day, path))


def _cursor(day: Day, path: Path) -> Session | None:
    # Its lines carry no time: the session belongs to the day it was last written.
    stamp = datetime.fromtimestamp(path.stat().st_mtime).astimezone()
    if not day.holds(stamp):
        return None
    project = next(p.parent.name for p in path.parents if p.name == "agent-transcripts")
    session = _new(day, path.stem, None, path.stat().st_size)
    session.repo = _dashed(project, day)
    for record in _lines(path):
        role = record.get("role")
        if role not in ("user", "assistant"):
            continue
        texts: list[str] = []
        tools: list[str] = []
        content = _dict(record.get("message")).get("content")
        for block in [content] if isinstance(content, str) else _list(content):
            if isinstance(block, dict) and block.get("type") == "tool_use":
                tool = str(block.get("name") or "tool")
                tools.append(tool)
                _edited(session, tool, block.get("input"))
            else:
                texts.append(_text(block))
        text = "\n".join(filter(None, texts))
        if role == "user":
            text = "\n".join(QUERY.findall(text)) or text
        _say(session, role, text, stamp, tuple(tools))
    return session


def _dashed(project: str, day: Day) -> str:
    """The name Cursor gives a project's folder, its path with dashes, without the part
    every project here shares."""
    for root in (day.dev_root, day.home):
        prefix = re.sub(r"[^A-Za-z0-9]+", "-", "/".join(root.parts[1:])).strip("-") + "-"
        # On Windows the drive may come first: c-Users-…
        shared = re.match(rf"(?:[a-z]-)?{re.escape(prefix)}", project, re.IGNORECASE)
        if shared:
            return project[shared.end() :]
    return project


# --- GitHub Copilot: its CLI, and the chat of VS Code -------------------------------------


def copilot(day: Day) -> Iterator[Session]:
    root = Path(os.environ.get("COPILOT_HOME") or day.home / ".copilot")
    files = (p for p in root.glob("session-state/*/events.jsonl") if day.touched(p))
    yield from _each(files, lambda path: _copilot_cli(day, path))
    chats = [
        path
        for user in _vscode_folders(day.home)
        for pattern in (
            "workspaceStorage/*/chatSessions/*.json*",
            "globalStorage/emptyWindowChatSessions/*.json*",
        )
        for path in user.glob(pattern)
        if path.suffix in (".json", ".jsonl") and day.touched(path)
    ]
    yield from _each(iter(chats), lambda path: _copilot_chat(day, path))


def _copilot_cli(day: Day, path: Path) -> Session | None:
    session = _new(day, path.parent.name, None, path.stat().st_size)
    for record in _lines(path):
        data, kind = _dict(record.get("data")), record.get("type")
        if kind == "session.start":
            context = _dict(data.get("context"))
            session.repo = _repo_label(context.get("cwd"), "unknown", day.dev_root)
            session.branch = context.get("branch") or session.branch
        elif kind == "session.title_changed":
            session.title = data.get("title") or session.title
        stamp = _timestamp(record.get("timestamp"))
        # A sub-agent's events are part of its parent's work.
        if stamp is None or not day.holds(stamp) or record.get("agentId"):
            continue
        if kind == "user.message" and data.get("isAutopilotContinuation") is not True:
            _say(session, "user", data.get("content"), stamp)
        elif kind == "assistant.message":
            _say(session, "assistant", data.get("content"), stamp)
        elif kind == "tool.execution_start":
            tool = str(data.get("toolName") or "tool")
            _say(session, "assistant", "", stamp, (tool,))
            _edited(session, tool, data.get("arguments"))
    return session


def _vscode_folders(home: Path) -> list[Path]:
    bases = [home / "Library" / "Application Support", home / ".config"]
    bases.append(Path(os.environ.get("APPDATA") or home / "AppData" / "Roaming"))
    names = ("Code", "Code - Insiders", "VSCodium")
    return [base / name / "User" for base in bases for name in names]


def _copilot_chat(day: Day, path: Path) -> Session | None:
    chat = _replayed(path) if path.suffix == ".jsonl" else json.loads(path.read_text("utf-8"))
    chat = _dict(chat)
    session = _new(day, path.stem, _workspace(path), path.stat().st_size)
    title = chat.get("customTitle")
    session.title = title if isinstance(title, str) else None
    for request in _list(chat.get("requests")):
        request = _dict(request)
        stamp = _millis(request.get("timestamp"))
        if stamp is None or not day.holds(stamp):
            continue
        _say(session, "user", _text(request.get("message")), stamp)
        texts: list[str] = []
        tools: list[str] = []
        for part in _list(request.get("response")):
            part = _dict(part)
            if part.get("kind") == "toolInvocationSerialized":
                tools.append(str(part.get("toolId") or "tool"))
            elif part.get("kind") in (None, "markdownContent"):
                value = part.get("value") or part.get("content")
                texts.append(value if isinstance(value, str) else _markdown(value))
        _say(session, "assistant", "".join(texts), stamp, tuple(tools))
    return session


def _markdown(value: Any) -> str:
    text = _dict(value).get("value")
    return text if isinstance(text, str) else ""


def _workspace(path: Path) -> str | None:
    try:
        described = json.loads((path.parents[1] / "workspace.json").read_text("utf-8"))
    except (OSError, ValueError):
        return None
    uri = _dict(described).get("folder") or _dict(described).get("workspace")
    if not isinstance(uri, str) or not uri.startswith("file:"):
        return None
    folder = unquote(urlsplit(uri).path)
    return folder[1:] if re.match(r"/[A-Za-z]:", folder) else folder


def _replayed(path: Path) -> Any:
    """A chat VS Code keeps as a journal: a first state, then values set (1), items pushed on
    a list (2, after cutting it at ``i``) and keys deleted (3)."""
    state: Any = None
    for record in _lines(path):
        kind, keys = record.get("kind"), record.get("k")
        if kind == 0:
            state = record.get("v")
            continue
        if not isinstance(keys, list) or not keys:
            continue
        try:
            target = state
            for key in keys[:-1]:
                target = target[key]
            last = keys[-1]
            if kind == 1:
                target[last] = record.get("v")
            elif kind == 2:
                if isinstance(record.get("i"), int):
                    del target[last][record["i"] :]
                target[last].extend(_list(record.get("v")))
            elif kind == 3:
                del target[last]
        except (KeyError, IndexError, TypeError):
            continue
    return state


# --- Gemini CLI: ~/.gemini/tmp/<project>/chats/session-….json(l) --------------------------


def gemini(day: Day) -> Iterator[Session]:
    root = Path(os.environ.get("GEMINI_CLI_HOME") or day.home) / ".gemini"
    files = (p for p in root.glob("tmp/*/chats/session-*.json*") if day.touched(p))
    yield from _each(files, lambda path: _gemini(day, path))


def _gemini(day: Day, path: Path) -> Session | None:
    if path.suffix == ".json":
        whole = _dict(json.loads(path.read_text("utf-8")))
        records = [whole, *(_dict(m) for m in _list(whole.get("messages")))]
    else:
        records = list(_lines(path))
    marker = path.parents[1] / ".project_root"
    cwd = marker.read_text("utf-8").strip() if marker.is_file() else None
    session = _new(day, path.stem, cwd, path.stat().st_size)
    # A message is written again each time it grows: its last version counts.
    messages: dict[str, dict[str, Any]] = {}
    for record in records:
        if isinstance(record.get("$set"), dict):
            session.title = record["$set"].get("summary") or session.title
        elif "$rewindTo" in record:
            # That message and all after it are gone; one it does not know empties the chat.
            ids = list(messages)
            back = ids.index(record["$rewindTo"]) if record["$rewindTo"] in messages else 0
            messages = {key: messages[key] for key in ids[:back]}
        elif isinstance(record.get("sessionId"), str):
            if record.get("kind") == "subagent":
                return None
            session.id = record["sessionId"]
            session.title = record.get("summary") or session.title
        elif isinstance(record.get("id"), str) and "$patch" not in record:
            messages[record["id"]] = {**messages.get(record["id"], {}), **record}
    for message in messages.values():
        stamp = _timestamp(message.get("timestamp"))
        if stamp is None or not day.holds(stamp):
            continue
        if message.get("type") == "user":
            shown = message.get("displayContent") or message.get("content")
            _say(session, "user", _text(shown), stamp)
        elif message.get("type") == "gemini":
            calls = [_dict(call) for call in _list(message.get("toolCalls"))]
            tools = tuple(str(call.get("name") or "tool") for call in calls)
            _say(session, "assistant", _text(message.get("content")), stamp, tools)
            for call, tool in zip(calls, tools, strict=True):
                _edited(session, tool, call.get("args"))
    return session


# --- OpenCode: a SQLite database, or a tree of JSON files in its older releases -----------


def opencode(day: Day) -> Iterator[Session]:
    data = Path(os.environ.get("XDG_DATA_HOME") or day.home / ".local" / "share") / "opencode"
    database = data / "opencode.db"
    if database.is_file():
        yield from _opencode_database(day, database)
        return
    files = (p for p in data.glob("storage/session/*/*.json") if day.touched(p))
    yield from _each(files, lambda path: _opencode_files(day, path, data / "storage"))


def _opencode_turn(session: Session, day: Day, message: Any, parts: list[Any], at: Any) -> None:
    message, stamp = _dict(message), _millis(at)
    if stamp is None or not day.holds(stamp) or message.get("role") not in ("user", "assistant"):
        return
    texts: list[str] = []
    tools: list[str] = []
    for part in map(_dict, parts):
        if part.get("type") == "text" and not part.get("synthetic"):
            texts.append(_text(part))
        elif part.get("type") == "tool":
            tools.append(str(part.get("tool") or "tool"))
            _edited(session, tools[-1], _dict(part.get("state")).get("input"))
    _say(session, message["role"], "\n".join(filter(None, texts)), stamp, tuple(tools))


def _opencode_database(day: Day, database: Path) -> Iterator[Session]:
    uri = f"{database.resolve().as_uri()}?mode=ro"
    connection = sqlite3.connect(uri, uri=True, timeout=5)
    try:
        since, until = (int(at.timestamp() * 1000) for at in (day.start, day.end))
        rows = connection.execute(
            "SELECT id, directory, title FROM session WHERE parent_id IS NULL AND id IN"
            " (SELECT session_id FROM message WHERE time_created >= ? AND time_created < ?)",
            (since, until),
        ).fetchall()
        for session_id, directory, title in rows:
            session = _new(day, session_id, directory)
            session.title = title
            for message_id, at, data in connection.execute(
                "SELECT id, time_created, data FROM message WHERE session_id = ?"
                " ORDER BY time_created, id",
                (session_id,),
            ).fetchall():
                parts = connection.execute(
                    "SELECT data FROM part WHERE message_id = ? ORDER BY id", (message_id,)
                ).fetchall()
                decoded = [json.loads(part) for (part,) in parts]
                _opencode_turn(session, day, json.loads(data), decoded, at)
            yield session
    finally:
        connection.close()


def _opencode_files(day: Day, path: Path, storage: Path) -> Session | None:
    described = _dict(json.loads(path.read_text("utf-8")))
    if described.get("parentID"):
        return None
    session = _new(day, path.stem, described.get("directory"))
    session.title = described.get("title")
    for file in sorted((storage / "message" / path.stem).glob("*.json")):
        message = _dict(json.loads(file.read_text("utf-8")))
        parts = [
            json.loads(part.read_text("utf-8"))
            for part in sorted((storage / "part" / file.stem).glob("*.json"))
        ]
        _opencode_turn(session, day, message, parts, _dict(message.get("time")).get("created"))
    return session


READERS: dict[str, Callable[[Day], Iterator[Session]]] = {
    "codex": codex,
    "cursor": cursor,
    "copilot": copilot,
    "gemini": gemini,
    "opencode": opencode,
}
