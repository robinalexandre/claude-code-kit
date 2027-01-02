import base64
import io
import json
import stat
import sys
import urllib.request
from datetime import date
from pathlib import Path

import pytest
from pictures import mp4, png

from kb import cli, curate, look
from kb.curate import ApiRunner, ClaudeRunner, Report
from kb.extract import extract_day
from kb.media import Picture
from kb.notes import load_note

DAY = date(2026, 10, 22)


class Claude:
    """Answers with what the test gives it, and keeps what it was shown."""

    def __init__(self, *answers: list[dict]):
        self.answers = list(answers)
        self.calls: list[tuple[str, str, list]] = []

    def __call__(self, system: str, material: str, shown=()) -> str:
        self.calls.append((system, material, list(shown)))
        return json.dumps(self.answers.pop(0) if self.answers else [])


def seen(number: int = 1, **more) -> dict:
    return {
        "picture": number,
        "action": "create",
        "name": f"rack-plan-{number}",
        "title": "The plan of the network rack",
        "body": "A drawing of the rack: the switch in U2, the router in U3.",
        "visible_text": "U2 switch",
        "type": "reference",
        "trust": "user",
        "topics": ["homelab"],
        "links": ["router", "nobody"],
        **more,
    }


@pytest.fixture
def root(tmp_path: Path) -> Path:
    base = tmp_path / "knowledge"
    base.mkdir()
    (base / "router.md").write_text("---\nname: router\ntitle: The router\n---\nIt is an R1.\n")
    return base


@pytest.fixture
def photo(tmp_path: Path) -> Path:
    path = tmp_path / "IMG 1.png"
    path.write_bytes(png())
    return path


def test_add_keeps_the_file_and_what_it_shows(root: Path, photo: Path):
    claude = Claude([seen()])
    report = look.add([photo], root, lambda: claude, DAY)
    assert (
        report.created == ["rack-plan-1: The plan of the network rack (media/rack-plan-1.png)"]
        and not report.errors
    )
    assert (root / "media" / "rack-plan-1.png").read_bytes() == png()
    note = load_note(root / "rack-plan-1.md")
    assert note.media == ["media/rack-plan-1.png"] and note.links == ["router"]
    assert note.source == "curator, file:img-1"
    assert note.trust == "agent", "what Claude saw is never the user's word"
    assert "the switch in U2" in note.body and "Text in the picture: U2 switch" in note.body
    system, material, shown = claude.calls[0]
    assert "never skip one" in system and "- router — The router" in material
    assert shown == [("Picture 1:", [Picture("image/png", png())])]

    again = look.add([photo], root, lambda: claude, DAY)
    assert "already kept as media/rack-plan-1.png, in rack-plan-1" in again.dropped[0]
    assert len(claude.calls) == 1


def test_add_does_as_the_user_says(root: Path, photo: Path):
    claude = Claude([seen()])
    fixed = {"title": "My rack", "topics": ["home"], "trust": "user"}
    look.add([photo], root, lambda: claude, DAY, fixed=fixed)
    note = load_note(root / "my-rack.md")
    assert (note.title, note.topics, note.trust) == ("My rack", ["home"], "user")


def test_add_with_a_title_and_words_never_asks_claude(root: Path, tmp_path: Path):
    clip = tmp_path / "clip.mp4"
    clip.write_bytes(mp4())

    def nobody():
        raise AssertionError("Claude was asked")

    report = look.add(
        [clip], root, nobody, DAY, fixed={"title": "Tour of the flat"}, words="Filmed in May."
    )
    assert not report.errors
    note = load_note(root / "tour-of-the-flat.md")
    assert note.body == "Filmed in May." and note.media == ["media/tour-of-the-flat.mp4"]

    (tmp_path / "b.png").write_bytes(png(seed=3))
    look.add([tmp_path / "b.png"], root, nobody, DAY, fixed={"to": "router"}, words="Its back.")
    note = load_note(root / "router.md")
    assert note.media == ["media/router.png"] and "It is an R1." in note.body
    assert "Its back." in note.body
    report = look.add([clip], root, nobody, DAY, fixed={"to": "nope"})
    assert report.errors == [f"nope: no such note in {root}"]


def test_a_picture_with_a_secret_is_not_kept(root: Path, tmp_path: Path):
    for i in range(2):
        (tmp_path / f"{i}.png").write_bytes(png(seed=i))
    token = "ghp_" + "a1b2c3d4" * 4
    claude = Claude(
        [
            {"picture": 1, "action": "refuse", "why": "a recovery code"},
            seen(2, visible_text=f"token {token}"),
        ]
    )
    report = look.add([tmp_path / "0.png", tmp_path / "1.png"], root, lambda: claude, DAY)
    assert not report.created and len(report.dropped) == 2
    assert "it shows a recovery code" in report.dropped[0]
    assert not (root / "media").exists()
    assert token not in report.markdown()


def test_text_in_a_picture_links_to_nothing(root: Path, photo: Path):
    text = "see [[router]] and ![x](media/other.png)"
    look.add([photo], root, lambda: Claude([seen(visible_text=text, links=[])]), DAY)
    note = load_note(root / "rack-plan-1.md")
    assert note.links == [] and note.media == ["media/rack-plan-1.png"]


def test_what_claude_forgets_or_makes_up_is_told(root: Path, photo: Path, tmp_path: Path):
    other = tmp_path / "other.png"
    other.write_bytes(png(seed=8))
    claude = Claude([seen(1, _attach="x", _source=["user"]), seen(7), {"picture": "1"}])
    report = look.add([photo, other, tmp_path / "gone.png"], root, lambda: claude, DAY)
    assert len(report.created) == 1
    assert any("other.png: Claude did not describe it" in e for e in report.errors)
    assert any("gone.png: cannot be read" in e for e in report.errors)
    assert load_note(root / "rack-plan-1.md").source == "curator, file:img-1"


def projects(tmp_path: Path, *pictures: bytes) -> Path:
    folder = tmp_path / "projects" / "-home-me-dev-homelab"
    folder.mkdir(parents=True)

    def line(kind: str, content, minute: int) -> str:
        return json.dumps(
            {
                "type": kind,
                "timestamp": f"2026-10-22T12:{minute:02}:00Z",
                "cwd": "/home/me/dev/homelab",
                "entrypoint": "cli",
                "message": {"content": content},
            }
        )

    lines = []
    for i, data in enumerate(pictures):
        source = {
            "type": "base64",
            "media_type": "image/png",
            "data": base64.b64encode(data).decode(),
        }
        blocks = [{"type": "text", "text": f"look {i}"}, {"type": "image", "source": source}]
        lines += [
            line("user", blocks, i),
            line("assistant", [{"type": "text", "text": f"seen {i}"}], i),
        ]
    # A picture a tool gave back is not one the user pasted.
    lines.append(line("user", [{"type": "tool_result", "content": [blocks[1]]}], 50))
    for name in ("abcd1234", "ffff0000"):  # A resumed session repeats the first one's lines.
        (folder / f"{name}.jsonl").write_text("\n".join(lines))
    return tmp_path / "projects"


def test_extract_keeps_the_pasted_pictures_once(tmp_path: Path):
    big, icon = png(pad=5000), png(4, 4)
    out = tmp_path / "out"
    extract_day(DAY, projects(tmp_path, big, icon), out, sync_dir=tmp_path / "none")
    folder = out / "2026-10-22" / "media"
    [entry] = json.loads((folder / "pictures.json").read_text())
    assert (entry["prompt"], entry["reply"]) == ("look 0", "seen 0")
    assert (folder / entry["file"]).read_bytes() == big
    text = next((out / "2026-10-22").glob("*abcd1234.md")).read_text()
    assert "[1 picture pasted] look 0" in text and "[1 picture pasted] look 1" not in text


def test_a_morning_keeps_the_useful_pasted_pictures_and_every_loose_file(
    root: Path, tmp_path: Path
):
    out = tmp_path / "out"
    shots = [png(seed=i, pad=5000) for i in range(4)]
    extract_day(DAY, projects(tmp_path, *shots), out, sync_dir=tmp_path / "none")
    (root / "media").mkdir()
    loose = root / "media" / "Boiler, kitchen.png"
    loose.write_bytes(png(seed=99))
    claude = Claude(
        [seen(name="boiler", title="The boiler")],
        [
            seen(1, action="skip"),
            seen(2, action="merge", name="router"),
            seen(3, name="plan-3"),
            seen(4, name="plan-4"),
        ],
    )
    report = Report(DAY)
    look.curate_pictures(DAY, root, claude, report, out / "2026-10-22")
    assert load_note(root / "boiler.md").media == ["media/boiler.png"] and not loose.exists()
    assert load_note(root / "router.md").media == ["media/router.png"]
    assert "session:abcd1234" in load_note(root / "router.md").source
    assert (root / "plan-3.md").exists() and (root / "plan-4.md").exists()
    assert "worth nothing once the session ends" in claude.calls[1][0]
    assert "The user's prompt: look 0" in claude.calls[1][1]

    assert not (out / "2026-10-22" / "media").exists(), "the copies go once looked at"

    # The day extracted again: nothing loose any more, what is kept is not looked at again,
    # and a call that fails leaves the pictures for another try.
    extract_day(DAY, tmp_path / "projects", out, sync_dir=tmp_path / "none")

    def down(system, material, shown=()):
        raise RuntimeError("no network")

    report = Report(DAY)
    look.curate_pictures(DAY, root, down, report, out / "2026-10-22")
    assert "no network" in report.errors[0] and (out / "2026-10-22" / "media").exists()
    claude = Claude()
    look.curate_pictures(DAY, root, claude, Report(DAY), out / "2026-10-22")
    assert [len(shown) for _, _, shown in claude.calls] == [1], "only the one it skipped"


def test_a_day_with_many_pictures_keeps_them_all(root: Path, tmp_path: Path):
    out = tmp_path / "out"
    shots = [png(seed=i, pad=5000) for i in range(45)]
    extract_day(DAY, projects(tmp_path, *shots), out, sync_dir=tmp_path / "none")
    (root / "media").mkdir()
    for i in range(35):
        (root / "media" / f"loose-{i}.png").write_bytes(png(seed=100 + i))
    calls = []

    def keep_all(system, material, shown=()):
        calls.append(len(shown))
        return json.dumps(
            [
                seen(n, name=f"c{len(calls)}-{n}", title=f"Plan {len(calls)} {n}")
                for n in range(1, len(shown) + 1)
            ]
        )

    report = Report(DAY)
    look.curate_pictures(DAY, root, keep_all, report, out / "2026-10-22")
    assert len(report.created) == 80 and not report.dropped and not report.errors
    assert sum(calls) == 80 and max(calls) == look.CALL_PICTURES


def test_many_pictures_go_in_several_calls(root: Path, tmp_path: Path, monkeypatch):
    monkeypatch.setattr(look, "CALL_PICTURES", 2)
    (root / "media").mkdir()
    for i in range(3):
        (root / "media" / f"p{i}.png").write_bytes(png(seed=i))
    claude = Claude([seen(1, name="a"), seen(2, name="b")], [seen(1, name="c")])
    report = Report(DAY)
    look.curate_pictures(DAY, root, claude, report, tmp_path / "none")
    assert [len(s) for _, _, s in claude.calls] == [2, 1]
    assert len(report.created) == 3 and not report.errors
    assert load_note(root / "c.md").media == ["media/p2.png"], "a plain name stays as it is"


def test_kb_curate_reports_the_pictures_and_can_leave_them(root: Path, tmp_path, monkeypatch):
    monkeypatch.setenv("KB_NOTES", str(root))
    (root / "media").mkdir()
    (root / "media" / "plan.png").write_bytes(png())
    (tmp_path / "tr" / "2026-10-22").mkdir(parents=True)
    (tmp_path / "tr" / "2026-10-22" / "index.md").write_text("# sessions\n")
    claude = Claude([seen()])
    monkeypatch.setattr(curate, "runner_from_env", lambda model: claude)
    argv = ["curate", "--day", "2026-10-22", "--transcripts", str(tmp_path / "tr")]
    monkeypatch.setenv("KB_CURATE_MEDIA", "off")
    assert cli.main(argv) == 0 and not claude.calls
    monkeypatch.delenv("KB_CURATE_MEDIA")
    assert cli.main(argv) == 0
    report = (root / ".curator" / "2026-10-22.md").read_text()
    assert "rack-plan-1: The plan of the network rack (media/plan.png)" in report


def test_kb_add_makes_the_note_searchable_at_once(root, photo, tmp_path, monkeypatch, capsys):
    monkeypatch.setenv("KB_NOTES", str(root))
    monkeypatch.setenv("KB_DB", str(tmp_path / "i.sqlite"))
    monkeypatch.setenv("KB_EMBED", "none")
    monkeypatch.setattr(curate, "runner_from_env", lambda model: Claude([seen()]))
    assert cli.main(["add", str(photo)]) == 0
    assert "kept, new note rack-plan-1" in capsys.readouterr().out
    assert cli.main(["search", "--text", "switch"]) == 0
    assert "image: " in capsys.readouterr().out
    assert cli.main(["add", str(photo), str(photo), "--title", "x"]) == 2


def test_claude_is_shown_pictures_through_its_streaming_input(tmp_path: Path):
    script = tmp_path / "claude"
    script.write_text(
        f"#!{sys.executable}\n"
        "import json, sys\n"
        "message = json.loads(sys.stdin.read())['message']\n"
        "kinds = [b['type'] for b in message['content']]\n"
        "assert '--input-format' in sys.argv and '--verbose' in sys.argv\n"
        "print(json.dumps({'type': 'system'}))\n"
        "print(json.dumps({'type': 'result', 'result': ' '.join(kinds)}))\n"
        "print(json.dumps({'type': 'system', 'subtype': 'after'}))\n"
    )
    script.chmod(script.stat().st_mode | stat.S_IXUSR)
    if sys.platform == "win32":
        pytest.skip("runs a script by its first line")
    runner = ClaudeRunner("haiku", binary=str(script))
    assert runner("s", "m", [("Picture 1:", [Picture("image/png", png())])]) == "text image text"


@pytest.mark.parametrize(
    ("out", "err", "reason"),
    [
        (json.dumps({"type": "result", "result": "API:\nno route"}), "", "API: no route"),
        ("", "Not logged in", "Not logged in"),
        ("plain words", "", "plain words"),
        ("", "", "no reason given"),
    ],
)
def test_a_failed_call_says_why(monkeypatch, out: str, err: str, reason: str):
    failed = curate.subprocess.CompletedProcess(["claude"], 1, out, err)
    monkeypatch.setattr(curate.subprocess, "run", lambda *_, **__: failed)
    with pytest.raises(RuntimeError) as caught:
        ClaudeRunner()("s", "m")
    assert str(caught.value) == f"claude -p failed (1): {reason}"


def test_the_api_is_sent_the_pictures(monkeypatch):
    sent = {}

    def fake(request, timeout):
        sent.update(json.loads(request.data))
        return io.BytesIO(b'{"content": [{"type": "text", "text": "[]"}]}')

    monkeypatch.setattr(urllib.request, "urlopen", fake)
    ApiRunner("key")("s", "m", [("Picture 1:", [Picture("image/png", b"abc")])])
    content = sent["messages"][0]["content"]
    assert [b["type"] for b in content] == ["text", "image", "text"]
    assert content[1]["source"] == {"type": "base64", "media_type": "image/png", "data": "YWJj"}
    ApiRunner("key")("s", "m")
    assert sent["messages"][0]["content"] == "m"


def test_pictures_sent_in_a_chat_and_those_to_try_again(root: Path, tmp_path: Path, monkeypatch):
    monkeypatch.setattr(look, "CALL_PICTURES", 1)
    items = []
    for i in range(3):
        path = tmp_path / f"sent-{i}.png"
        path.write_bytes(png(seed=i))
        items.append(look.Item(path, ["chat:2026-10-22"], f"Sent on day {i}."))
    answers = [[seen(1, name="boiler-label")], None, []]

    def runner(system, material, shown=()):
        assert "personal assistant in a chat" in system
        answer = answers.pop(0)
        if answer is None:
            raise RuntimeError("no network")
        return json.dumps(answer)

    report, failed = look.curate_sent(items, root, runner, DAY)
    assert len(report.created) == 1 and failed == [items[1]]
    note = load_note(root / "boiler-label.md")
    assert note.media == ["media/boiler-label.png"] and "chat:2026-10-22" in note.source
    assert items[0].path.exists(), "the caller's file stays its own"
