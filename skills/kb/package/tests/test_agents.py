"""The sessions of the other coding agents, from files shaped like theirs."""

import json
import os
import sqlite3
from datetime import date, datetime
from pathlib import Path

import pytest

from kb.extract import extract_day

DAY = date(2026, 3, 10)
THREAD = "01a2a908-9493-7cf1-9ef3-3aaae05b5234"
SETTINGS = ("KB_CURATE_AGENTS", "CODEX_HOME", "COPILOT_HOME", "GEMINI_CLI_HOME", "XDG_DATA_HOME")


def at(hour: int, day: int = 10) -> datetime:
    return datetime(2026, 3, day, hour, 0).astimezone()


def iso(hour: int, day: int = 10) -> str:
    return at(hour, day).isoformat()


def millis(hour: int, day: int = 10) -> int:
    return int(at(hour, day).timestamp() * 1000)


@pytest.fixture
def home(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    for name in SETTINGS:
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("APPDATA", str(tmp_path / "AppData" / "Roaming"))
    return tmp_path


def write(path: Path, content, hour: int = 12, day: int = 10) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    if isinstance(content, list):
        text = "".join(json.dumps(record) + "\n" for record in content)
    else:
        text = json.dumps(content)
    path.write_text(text, encoding="utf-8")
    when = at(hour, day).timestamp()
    os.utime(path, (when, when))
    return path


def extract(home: Path):
    return extract_day(
        DAY,
        home / "claude-projects",
        home / "out",
        dev_root=home / "dev",
        sync_dir=home / "none",
        home=home,
    )


def rollout(home: Path, records: list, name: str = f"rollout-2026-03-10T09-00-00-{THREAD}") -> Path:
    return write(home / ".codex" / "sessions" / "2026" / "03" / "10" / f"{name}.jsonl", records)


def codex_records(home: Path, **meta) -> list:
    cwd = str(home / "dev" / "shop")
    patch = "*** Begin Patch\n*** Update File: src/cart.py\n@@\n*** End Patch"
    return [
        {
            "timestamp": iso(9),
            "type": "session_meta",
            "payload": {"id": THREAD, "cwd": cwd, "git": {"branch": "feat/cart"}, **meta},
        },
        {
            "timestamp": iso(9),
            "type": "response_item",
            "payload": {
                "type": "message",
                "role": "user",
                "content": [{"type": "input_text", "text": "injected context"}],
            },
        },
        {
            "timestamp": iso(9),
            "type": "event_msg",
            "payload": {
                "type": "item_completed",
                "item": {
                    "type": "UserMessage",
                    "content": [{"text": "Keep the cart, key ghp_abcdefghijkl1234"}],
                },
            },
        },
        {
            "timestamp": iso(10),
            "type": "response_item",
            "payload": {"type": "custom_tool_call", "name": "apply_patch", "input": patch},
        },
        {
            "timestamp": iso(10),
            "type": "event_msg",
            "payload": {"type": "agent_message", "message": "The cart is kept."},
        },
        {
            "timestamp": iso(9, 11),
            "type": "event_msg",
            "payload": {"type": "user_message", "message": "the day after"},
        },
    ]


def test_codex_threads_are_read_without_the_context_it_injects(home: Path):
    rollout(home, codex_records(home))
    [session] = extract(home).sessions
    assert (session.agent, session.repo, session.branch) == ("codex", "shop", "feat/cart")
    assert (session.user_messages, session.files_edited) == (1, ["src/cart.py"])
    text = (home / "out" / DAY.isoformat() / "shop--codex-e05b5234.md").read_text("utf-8")
    assert "agent: codex" in text and "The cart is kept." in text
    assert "ghp_abcdefghijkl1234" not in text
    assert "injected context" not in text and "the day after" not in text
    index = (home / "out" / DAY.isoformat() / "index.md").read_text("utf-8")
    assert "1 prompts · codex, branch feat/cart" in index


def test_a_codex_subagent_and_a_thread_written_twice_count_once(home: Path):
    rollout(home, codex_records(home, source={"subagent": "review"}))
    assert extract(home).sessions == []
    rollout(home, codex_records(home))
    rollout(
        home,
        codex_records(home),
        f"rollout-2026-03-10T11-00-00-{THREAD}_{THREAD}",
    )
    assert len(extract(home).sessions) == 1


def test_cursor_sessions_belong_to_the_day_they_were_last_written(home: Path):
    project = "-".join([*(home / "dev").parts[1:], "blog"]).replace("_", "-")
    folder = home / ".cursor" / "projects" / project / "agent-transcripts"
    query = "<context>noise</context><user_query>\nAdd a feed\n</user_query>"
    patch = "*** Begin Patch\n*** Add File: feed.xml\n*** End Patch"
    records = [
        {"role": "user", "message": {"content": [{"type": "text", "text": query}]}},
        {
            "role": "assistant",
            "message": {
                "content": [
                    {"type": "text", "text": "Added."},
                    {"type": "tool_use", "name": "ApplyPatch", "input": patch},
                    {"type": "tool_use", "name": "Read", "input": {"path": "a.py"}},
                ]
            },
        },
    ]
    write(folder / "c1" / "c1.jsonl", records)
    write(folder / "old.jsonl", records, day=9)
    write(folder / "later.jsonl", records, day=11)
    [session] = extract(home).sessions
    assert (session.agent, session.id, session.repo) == ("cursor", "c1", "blog")
    assert session.turns[0]["text"] == "Add a feed"
    assert session.files_edited == ["feed.xml"]


def test_the_copilot_cli_and_its_chat_in_vs_code(home: Path):
    write(
        home / ".copilot" / "session-state" / "s-1" / "events.jsonl",
        [
            {
                "type": "session.start",
                "timestamp": iso(8),
                "data": {"context": {"cwd": str(home / "dev" / "api"), "branch": "main"}},
            },
            {"type": "user.message", "timestamp": iso(8), "data": {"content": "Speed it up"}},
            {
                "type": "tool.execution_start",
                "timestamp": iso(8),
                "data": {"toolName": "edit", "arguments": {"path": "db.py"}},
            },
            {
                "type": "assistant.message",
                "timestamp": iso(8),
                "agentId": "sub",
                "data": {"content": "sub-agent"},
            },
            {"type": "assistant.message", "timestamp": iso(8), "data": {"content": "Indexed."}},
        ],
    )
    storage = home / ".config" / "Code" / "User" / "workspaceStorage" / "w1"
    write(storage / "workspace.json", {"folder": (home / "dev" / "site").as_uri()})

    def asked(text: str, hour: int) -> dict:
        answer = [
            {"value": "Done "},
            {"kind": "toolInvocationSerialized", "toolId": "copilot_readFile"},
            {"kind": "markdownContent", "content": {"value": "well."}},
        ]
        return {"timestamp": millis(hour), "message": {"text": text}, "response": answer}

    write(
        storage / "chatSessions" / "chat-1.json",
        {"customTitle": "Footer", "requests": [asked("Fix the footer", 14)]},
    )
    write(
        storage / "chatSessions" / "chat-2.jsonl",
        [
            {"kind": 0, "v": {"requests": []}},
            {"kind": 2, "k": ["requests"], "v": [asked("Draft", 15)]},
            {"kind": 2, "k": ["requests"], "v": [asked("Fix the header", 15)], "i": 0},
            {"kind": 1, "k": ["customTitle"], "v": "Header"},
            {"kind": 1, "k": ["missing", "deep"], "v": 1},
        ],
    )
    sessions = {s.id: s for s in extract(home).sessions}
    assert {s.agent for s in sessions.values()} == {"copilot"}
    cli = sessions["s-1"]
    assert (cli.repo, cli.files_edited, cli.assistant_messages) == ("api", ["db.py"], 2)
    chat = sessions["chat-1"]
    assert (chat.repo, chat.title) == ("site", "Footer")
    assert chat.turns[1]["text"] == "Done well."
    header = sessions["chat-2"]
    assert header.title == "Header"
    assert [t["text"] for t in header.turns if t["role"] == "user"] == ["Fix the header"]


def test_gemini_in_both_of_its_formats(home: Path):
    project = home / ".gemini" / "tmp" / "shop"
    user = {"id": "1", "timestamp": iso(9), "type": "user", "content": [{"text": "Why slow?"}]}
    reply = {"id": "2", "timestamp": iso(9), "type": "gemini", "content": "A loop."}
    grown = {**reply, "toolCalls": [{"id": "c", "name": "replace", "args": {"file_path": "a.py"}}]}
    head = {"sessionId": "g-1", "projectHash": "h"}
    undone = {**user, "id": "3", "content": "Drop it all"}
    more = [undone, {"$rewindTo": "3"}, {"$set": {"summary": "A slow page"}}]
    write(project / "chats" / "session-a.jsonl", [head, user, reply, grown, *more])
    write(
        project / "chats" / "session-b.json",
        {"sessionId": "g-2", "projectHash": "h", "messages": [user, reply]},
    )
    (project / ".project_root").write_text(str(home / "dev" / "shop"))
    sessions = {s.id: s for s in extract(home).sessions}
    assert set(sessions) == {"g-1", "g-2"} and sessions["g-1"].repo == "shop"
    assert sessions["g-1"].assistant_messages == sessions["g-1"].user_messages == 1
    assert sessions["g-1"].title == "A slow page"
    (project / ".project_root").write_text(str(home / "kb-curation-x1"))
    assert extract(home).sessions == []
    assert sessions["g-1"].files_edited == ["a.py"]


def test_opencode_from_its_files_then_its_database(home: Path):
    data = home / ".local" / "share" / "opencode"
    where = str(home / "dev" / "shop")
    write(data / "storage" / "session" / "p" / "ses_1.json", {"directory": where, "title": "Tax"})
    for number, role, text in ((1, "user", "Add the tax"), (2, "assistant", "Added.")):
        message = {"role": role, "time": {"created": millis(9)}}
        write(data / "storage" / "message" / "ses_1" / f"msg_{number}.json", message)
        part = {"type": "text", "text": text}
        write(data / "storage" / "part" / f"msg_{number}" / "p1.json", part)
    [session] = extract(home).sessions
    assert (session.agent, session.title, session.repo) == ("opencode", "Tax", "shop")
    assert [t["text"] for t in session.turns] == ["Add the tax", "Added."]

    db = sqlite3.connect(data / "opencode.db")
    db.executescript(
        "CREATE TABLE session (id TEXT, parent_id TEXT, directory TEXT, title TEXT);"
        "CREATE TABLE message (id TEXT, session_id TEXT, time_created INT, data TEXT);"
        "CREATE TABLE part (id TEXT, message_id TEXT, data TEXT);"
    )
    db.execute("INSERT INTO session VALUES ('ses_2', NULL, ?, 'Rates')", (where,))
    db.execute("INSERT INTO session VALUES ('ses_3', 'ses_2', ?, 'Child')", (where,))
    for session_id in ("ses_2", "ses_3"):
        name = f"m-{session_id}"
        row = (name, session_id, millis(9), json.dumps({"role": "user"}))
        db.execute("INSERT INTO message VALUES (?, ?, ?, ?)", row)
        part = json.dumps({"type": "text", "text": "Which rates?"})
        db.execute("INSERT INTO part VALUES ('p', ?, ?)", (name, part))
    db.commit()
    db.close()
    [session] = extract(home).sessions
    assert (session.id, session.title) == ("ses_2", "Rates")


def test_a_broken_file_or_format_never_stops_the_others(home: Path, capsys):
    rollout(home, codex_records(home))
    chats = home / ".gemini" / "tmp" / "x" / "chats"
    chats.mkdir(parents=True)
    broken = chats / "session-x.json"
    broken.write_text("{")
    os.utime(broken, (at(12).timestamp(),) * 2)
    database = home / ".local" / "share" / "opencode" / "opencode.db"
    database.parent.mkdir(parents=True)
    sqlite3.connect(database).close()
    assert [s.agent for s in extract(home).sessions] == ["codex"]
    err = capsys.readouterr().err
    assert "session-x.json not read" in err and "opencode sessions not read" in err


def test_the_agents_read_can_be_chosen(home: Path, monkeypatch: pytest.MonkeyPatch):
    rollout(home, codex_records(home))
    monkeypatch.setenv("KB_CURATE_AGENTS", "claude, cursor")
    assert extract(home).sessions == []
    monkeypatch.setenv("KB_CURATE_AGENTS", "Codex")
    assert len(extract(home).sessions) == 1


def test_one_folder_of_claude_code_asked_for_reads_nothing_else(home: Path, monkeypatch):
    rollout(home, codex_records(home))
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("USERPROFILE", str(home))
    summary = extract_day(DAY, home / "claude-projects", home / "out", sync_dir=home / "none")
    assert summary.sessions == []
