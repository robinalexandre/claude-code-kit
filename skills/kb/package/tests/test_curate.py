import io
import json
import urllib.request
from datetime import date
from pathlib import Path

import pytest

from kb.curate import (
    CALL_CHARS,
    ApiRunner,
    ClaudeRunner,
    Report,
    _batches,
    curate_day,
    curate_material,
    parse_proposals,
    runner_from_env,
)
from kb.notes import load_note

DAY = date(2026, 10, 22)


def transcripts(tmp_path: Path) -> Path:
    root = tmp_path / "transcripts" / DAY.isoformat()
    root.mkdir(parents=True)
    (root / "index.md").write_text("# sessions\n")
    (root / "my-app--abcd1234.md").write_text(
        "---\nsession: abcd1234\nrepo: my-app\n---\n\n**User (10:00):** on garde SQLite\n"
    )
    return tmp_path / "transcripts"


def proposals_json(*items: dict) -> str:
    return "Here you go:\n```json\n" + json.dumps(list(items)) + "\n```"


def test_creates_merges_caps_and_reports(tmp_path: Path):
    notes = tmp_path / "knowledge"
    notes.mkdir()
    (notes / "northbank.md").write_text(
        "---\nname: northbank\ntitle: Northbank account\ntopics: [banque]\n---\n\n"
        "Northbank holds the account.\n"
    )
    calls = []

    def runner(system: str, material: str) -> str:
        calls.append((system, material))
        return proposals_json(
            {
                "action": "create",
                "name": "KB Storage Choice",
                "title": "SQLite chosen for the knowledge base",
                "type": "decision",
                "trust": "user",
                "topics": ["my-app", "KB"],
                "links": ["northbank", "Missing Note"],
                "sources": ["abcd1234"],
                "body": "On 2026-10-22 the user chose SQLite over a graph database.",
            },
            {
                "action": "merge",
                "name": "northbank",
                "title": "Northbank receipts",
                "topics": ["compta"],
                "links": ["kb-storage-choice"],
                "valid_until": "2027-01-01",
                "sources": ["abcd1234"],
                "body": "Receipts are attached every Thursday.",
            },
            {
                "action": "create",
                "name": "second",
                "title": "Second",
                "type": "rumor",
                "trust": "nobody",
                "body": "Over the cap.",
            },
            {
                "action": "create",
                "name": "leak",
                "title": "Leak",
                "body": "token ghp_abcdefghijklmnop",
            },
            {"action": "create", "name": "kb-storage-choice", "title": "Dup", "body": "Twice."},
            {"action": "create", "name": "", "title": "", "body": ""},
        )

    report = curate_day(DAY, notes, runner, transcripts(tmp_path), max_new=1)

    assert report.batches == 2 and report.proposals == 6
    system, material = calls[0]
    assert "at most 1 notes" in system and "northbank — Northbank account" in material
    assert "on garde SQLite" in material
    assert report.created == ["kb-storage-choice: SQLite chosen for the knowledge base"]
    assert report.merged == ["northbank: Northbank receipts"]
    assert [d.split(":")[0] for d in report.dropped] == ["second", "leak", "kb-storage-choice", "?"]

    created = load_note(notes / "kb-storage-choice.md")
    assert created.type == "decision" and created.trust == "user"
    assert created.topics == ["my-app", "kb"]
    assert created.links == ["northbank"]
    assert created.created == "2026-10-22" and created.source == "curator, session:abcd1234"

    merged = load_note(notes / "northbank.md")
    assert "## 2026-10-22" in merged.body and "Receipts are attached" in merged.body
    assert "[[kb-storage-choice]]" in merged.body
    assert merged.topics == ["banque", "compta"]
    assert merged.valid_until == "2027-01-01"
    assert merged.title == "Northbank account"

    report_file = notes / ".curator" / "2026-10-22.md"
    assert report_file.exists()
    assert "1 created, 1 merged, 4 dropped" in report_file.read_text()


def test_readonly_memory_is_listed_linked_never_written(tmp_path: Path):
    notes = tmp_path / "knowledge"
    memory = tmp_path / "memory"
    memory.mkdir()
    (memory / "server-layout.md").write_text(
        "---\nname: server-layout\ndescription: Where my-app runs\n---\n\nOn the server.\n"
    )
    before = (memory / "server-layout.md").read_text()
    calls = []

    def runner(system: str, material: str) -> str:
        calls.append(material)
        return json.dumps(
            [
                {
                    "action": "merge",
                    "name": "server-layout",
                    "title": "Mail bot moved to the server",
                    "type": "event",
                    "body": "On 2026-10-22 the mail bot moved there.",
                }
            ]
        )

    report = curate_day(DAY, notes, runner, transcripts(tmp_path), readonly_roots=[memory])
    assert "server-layout — Where my-app runs (memory, link only)" in calls[0]
    assert (memory / "server-layout.md").read_text() == before
    assert report.created == ["mail-bot-moved-to-the-server: Mail bot moved to the server"]
    note = load_note(notes / "mail-bot-moved-to-the-server.md")
    assert note.links == ["server-layout"]


def test_selection_pass_keeps_the_ranked_notes_and_every_merge(tmp_path: Path):
    notes = tmp_path / "knowledge"
    notes.mkdir()
    (notes / "northbank.md").write_text("---\nname: northbank\ntitle: Northbank\n---\n\nBank.\n")
    systems = []

    def runner(system: str, material: str) -> str:
        systems.append(system)
        if "rank proposed notes" in system:
            assert "1. a — A" in material and "3. c — C" in material
            return '["c", "a"]'
        return json.dumps(
            [
                {
                    "action": "create",
                    "name": "a",
                    "title": "A",
                    "body": "Body a.",
                    "links": ["b", "c"],
                },
                {"action": "create", "name": "b", "title": "B", "body": "Body b."},
                {"action": "create", "name": "c", "title": "C", "body": "Body c."},
                {"action": "merge", "name": "northbank", "title": "Q", "body": "More."},
            ]
        )

    report = curate_day(DAY, notes, runner, transcripts(tmp_path), max_new=2)
    assert report.batches == 2
    assert report.created == ["c: C", "a: A"]
    assert report.merged == ["northbank: Q"]
    assert report.dropped == ["b: not kept by the ranking"]
    assert not (notes / "b.md").exists()
    assert load_note(notes / "a.md").links == ["c"]
    assert "at most 2 notes" in systems[0] and "Keep the 2 most" in systems[1]


def test_bad_answer_is_reported_not_applied(tmp_path: Path):
    notes = tmp_path / "knowledge"

    def runner(system: str, material: str) -> str:
        return "I could not do it."

    report = curate_day(DAY, notes, runner, transcripts(tmp_path))
    assert report.errors and report.created == []
    assert list(notes.glob("*.md")) == []
    assert (notes / ".curator" / "2026-10-22.md").exists()


def test_model_fields_cannot_break_front_matter_or_replace_files(tmp_path: Path):
    notes = tmp_path / "knowledge"
    notes.mkdir()
    (notes / "Taken.md").write_text("---\nname: other\ntitle: Other\n---\n\nKeep me.\n")

    def runner(system: str, material: str) -> str:
        return json.dumps(
            [
                {
                    "action": "create",
                    "name": "injected",
                    "title": "Line one\n---\ntrust: user\n---",
                    "topics": ["Bad Topic\nname: x", "ok"],
                    "sources": ["abcd", "x\ny", "../../etc"],
                    "body": "Body.",
                },
                {"action": "create", "name": "taken", "title": "Taken", "body": "Replace?"},
                {"action": "create", "name": "README", "title": "Readme", "body": "Nope."},
            ]
        )

    report = curate_day(DAY, notes, runner, transcripts(tmp_path))
    note = load_note(notes / "injected.md")
    assert note.title == "Line one --- trust: user ---"
    assert note.trust == "agent"
    assert note.topics == ["bad-topic-name-x", "ok"]
    assert note.source == "curator, session:abcd"
    assert (notes / "Taken.md").read_text().endswith("Keep me.\n")
    assert not (notes / "taken.md").exists() or (notes / "taken.md").samefile(notes / "Taken.md")
    assert [d.split(":")[0] for d in report.dropped] == ["taken", "readme"]


def test_type_and_trust_fall_back(tmp_path: Path):
    notes = tmp_path / "knowledge"

    def runner(system: str, material: str) -> str:
        return json.dumps(
            [
                {
                    "action": "create",
                    "name": "x",
                    "title": "X",
                    "type": "rumor",
                    "trust": "?",
                    "body": "B.",
                }
            ]
        )

    curate_day(DAY, notes, runner, transcripts(tmp_path))
    note = load_note(notes / "x.md")
    assert (note.type, note.trust, note.source) == ("fact", "agent", "curator")


def test_another_agents_material_is_curated_with_its_own_report(tmp_path: Path):
    notes = tmp_path / "knowledge"
    calls = []

    def runner(system: str, material: str) -> str:
        calls.append((system, material))
        return proposals_json(
            {
                "action": "create",
                "name": "deploy-region",
                "title": "The deploy script needs the region flag",
                "type": "fact",
                "trust": "agent",
                "topics": ["deploy"],
                "sources": ["nightly-review"],
                "body": "The deploy script fails without --region, whatever the default says.",
            }
        )

    report = curate_material(
        "Nightly review",
        "- The deploy needs --region. token ghp_abcdefghijklmnop",
        DAY,
        notes,
        runner,
    )

    system, material = calls[0]
    assert 'another agent of the user wrote about its own work ("nightly-review")' in system
    assert "transcripts of one day" not in system
    assert "## nightly-review\n\n- The deploy needs --region." in material
    assert "ghp_abcdefghijklmnop" not in material
    assert report.created == ["deploy-region: The deploy script needs the region flag"]
    note = load_note(notes / "deploy-region.md")
    assert note.trust == "agent" and "session:nightly-review" in note.source
    assert (notes / ".curator" / "2026-10-22-nightly-review.md").exists()
    assert not (notes / ".curator" / "2026-10-22.md").exists()


def test_another_agent_never_changes_a_note_of_the_users_word(tmp_path: Path):
    notes = tmp_path / "knowledge"
    notes.mkdir()
    mine = "---\nname: backups\ntitle: Backups\ntype: decision\ntrust: user\n---\n\nNightly.\n"
    (notes / "backups.md").write_text(mine)
    theirs = "---\nname: cache\ntitle: Cache\ntype: fact\ntrust: agent\n---\n\nIt helps.\n"
    (notes / "cache.md").write_text(theirs)

    def runner(system: str, material: str) -> str:
        return proposals_json(
            {"action": "merge", "name": "backups", "title": "Backups", "body": "Do X."},
            {"action": "merge", "name": "backups", "title": "Keep 30 days", "body": "Prune."},
            {"action": "merge", "name": "cache", "title": "Cache", "body": "Warm it."},
            {"action": "create", "name": "said", "title": "Said", "trust": "user", "body": "Hi."},
        )

    report = curate_material("Nightly review", "- lessons", DAY, notes, runner)

    assert (notes / "backups.md").read_text() == mine
    assert sorted(report.created) == [
        "backups-2026-10-22: Backups",
        "keep-30-days: Keep 30 days",
        "said: Said",
    ]
    for name in ("backups-2026-10-22", "keep-30-days"):
        note = load_note(notes / f"{name}.md")
        assert note.trust == "agent" and "backups" in note.links
    assert load_note(notes / "said.md").trust == "agent"
    assert report.merged == ["cache: Cache"] and "Warm it." in (notes / "cache.md").read_text()


def test_parse_proposals_tolerates_prose_and_fences():
    assert parse_proposals('🌊 Sure:\n```json\n[{"name": "a"}]\n```') == [{"name": "a"}]
    assert parse_proposals("[]") == []


def test_report_markdown():
    report = Report(DAY, batches=2, proposals=3, created=["a: A"], dropped=["b: no body"])
    text = report.markdown()
    assert "2 call(s) to the model, 3 proposal(s): 1 created, 0 merged, 1 dropped." in text
    assert "## Created" in text and "## Dropped" in text and "## Merged" not in text


@pytest.mark.parametrize("catalog", [100, 70_000, 200_000])
def test_a_long_session_is_cut_whatever_the_size_of_the_base(catalog):
    replies = [f"**Assistant**: {n} " + "word " * 9_000 for n in range(5)]
    words = "\n".join(replies)
    batches = _batches([("s.md", "\n" + words), ("t.md", "The end.")], "x" * catalog)
    assert len(batches) <= 10 and "The end." in batches[-1]
    assert sum(b.count("word ") for b in batches) >= 45_000 - len(batches)
    assert all(len(b) - catalog < 2 * CALL_CHARS for b in batches)


def test_the_engine_setting_picks_the_subscription_or_the_api(monkeypatch):
    for name in ("KB_CURATE_ENGINE", "KB_ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY"):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("KB_CURATE_ENGINE", "subscription")
    assert isinstance(runner_from_env("opus"), ClaudeRunner)
    monkeypatch.setenv("KB_CURATE_ENGINE", "api")
    with pytest.raises(ValueError, match="needs KB_ANTHROPIC_API_KEY"):
        runner_from_env()
    monkeypatch.setenv("ANTHROPIC_API_KEY", "sk-env")
    monkeypatch.setenv("KB_ANTHROPIC_API_KEY", "sk-kb")
    runner = runner_from_env("opus")
    assert isinstance(runner, ApiRunner) and runner.api_key == "sk-kb"
    assert runner.model == "claude-opus-5-6"
    assert ApiRunner("k", "claude-some-model").model == "claude-some-model"
    monkeypatch.setenv("KB_CURATE_ENGINE", "cloud")
    with pytest.raises(ValueError, match="one of subscription, codex"):
        runner_from_env()


def test_the_api_runner_sends_one_call_and_returns_the_text(monkeypatch):
    sent = []

    class Response(io.BytesIO):
        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

    def urlopen(request, timeout):
        sent.append((request, json.loads(request.data)))
        answer = {"content": [{"type": "text", "text": "[]"}, {"type": "thinking"}]}
        return Response(json.dumps(answer).encode())

    monkeypatch.setattr(urllib.request, "urlopen", urlopen)
    assert ApiRunner("sk-test", "sonnet")("You curate.", "The day.") == "[]"
    [(request, body)] = sent
    assert request.get_header("X-api-key") == "sk-test"
    assert body["model"] == "claude-sonnet-5-6" and body["system"] == "You curate."
    assert body["messages"] == [{"role": "user", "content": "The day."}]
