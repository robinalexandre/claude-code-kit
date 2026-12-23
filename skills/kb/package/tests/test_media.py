import json
import shutil
import subprocess
from pathlib import Path

import pytest
from pictures import mp4, png

from kb import cli, media
from kb.graph import collect, compose, lint
from kb.index import Index
from kb.media import MediaError, examine, files_in, local_ref, resolve, sniff, store, type_of
from kb.notes import load_note, load_notes, parse_note


@pytest.fixture
def root(tmp_path: Path) -> Path:
    base = tmp_path / "knowledge"
    (base / "media").mkdir(parents=True)
    (base / "media" / "rack.png").write_bytes(png())
    (base / "media" / "tour.mp4").write_bytes(mp4())
    (base / "rack.md").write_text(
        "---\nname: rack\ntitle: The network rack\nmedia: [media/rack.png, media/tour.mp4]\n---\n"
        "The switch sits in U2.\n"
    )
    (base / "plain.md").write_text("---\nname: plain\ntitle: The switch\n---\nNo picture.\n")
    return base


def test_a_file_is_what_its_bytes_say():
    assert sniff(png()) == "png"
    assert sniff(b"\xff\xd8\xff\xe0") == "jpeg"
    assert sniff(b"GIF89a") == "gif"
    assert sniff(b"RIFF\0\0\0\0WEBPVP8 ") == "webp"
    assert sniff(mp4()) == "mp4"
    assert sniff(b"\0\0\0\x14ftypqt  ") == "mov"
    assert sniff(b"\x1a\x45\xdf\xa3\x9fB\x86\x81\x01B\x82\x84webm") == "webm"
    assert sniff(b"\0\0\0\x18ftypheic") is None
    assert sniff(b"<svg xmlns='http://www.w3.org/2000/svg'>") is None
    assert sniff(b"") is None


def test_the_reason_a_file_is_refused_is_said(tmp_path: Path):
    for name, data, why in (
        ("photo.heic", b"\0\0\0\x18ftypheic", "save it as JPEG or PNG"),
        ("logo.svg", b"<svg/>", "not a PNG"),
        ("locked.png", b"\0GITCRYPT\0abc", "still encrypted"),
    ):
        (tmp_path / name).write_bytes(data)
        with pytest.raises(MediaError, match=why):
            type_of(tmp_path / name)
    with pytest.raises(MediaError, match="cannot be read"):
        type_of(tmp_path / "absent.png")


def test_a_note_keeps_its_pictures_through_a_rewrite():
    text = (
        "---\nname: a\ntitle: A\nmedia: [media/x.png, media/Boiler (1).jpg, notes.pdf]\n---\n\n"
        "See ![the plan](media/plan.webp) and ![web](https://example.com/y.png).\n"
    )
    note = parse_note(text)
    assert note.media == ["media/x.png", "media/Boiler (1).jpg", "media/plan.webp"]
    again = parse_note(note.to_markdown())
    assert again.media == note.media
    assert "plan.webp" not in note.to_markdown().split("---")[1]


def test_only_files_inside_the_notes_folder(root: Path, tmp_path: Path):
    (tmp_path / "outside.png").write_bytes(png())
    (root / ".hidden").mkdir()
    (root / ".hidden" / "h.png").write_bytes(png())
    (root / "sub").mkdir()
    note = root / "sub" / "n.md"
    assert resolve("media/rack.png", note, root) == (root / "media" / "rack.png").resolve()
    assert resolve("../media/rack.png", note, root) == (root / "media" / "rack.png").resolve()
    for bad in ("../../outside.png", "../outside.png", ".hidden/h.png", str(tmp_path / "x.png")):
        assert resolve(bad, note, root) is None
    for bad in ("file:///etc/x.png", "C:\\x.png", "/etc/x.png", "media/x.svg", "", "x.png\0.png"):
        assert not local_ref(bad)
    try:
        (root / "media" / "link.png").symlink_to(tmp_path / "outside.png")
    except OSError:
        return
    assert resolve("media/link.png", note, root) is None
    assert "link.png" not in [p.name for p in files_in(root)]


def test_a_name_that_lies_is_not_shown(root: Path):
    (root / "media" / "fake.png").write_bytes(b"<html>")
    (root / "media" / "swap.jpg").write_bytes(png())
    found, problems = examine(
        ["media/rack.png", "media/fake.png", "media/swap.jpg", "media/no.png", "media/rack.png"],
        root / "rack.md",
        root,
    )
    assert [m.file for m in found] == ["media/rack.png"]
    assert len(problems) == 3


def test_store_never_replaces_and_caps_the_size(root: Path, tmp_path: Path, monkeypatch):
    source = tmp_path / "in.PNG"
    source.write_bytes(png(seed=9))
    assert store(source, root, "rack").name == "rack-2.png"
    assert (root / "media" / "rack.png").read_bytes() == png()
    odd = tmp_path / "wrong.jpg"
    odd.write_bytes(png())
    assert store(odd, root, "odd").name == "odd.png"
    source.write_bytes(png(pad=2000))
    monkeypatch.setenv("KB_MEDIA_MAX_MB", "0.001")
    with pytest.raises(MediaError, match="KB_MEDIA_MAX_MB"):
        store(source, root, "big")


def test_the_index_knows_the_pictures(root: Path, tmp_path: Path):
    index = Index(tmp_path / "i.sqlite")
    index.update(load_notes([root]), [root])
    [hit] = index.search("switch", mode="text", media=True)
    assert hit.name == "rack" and [m["kind"] for m in hit.media] == ["image", "video"]
    assert {h.name for h in index.search("switch", mode="text")} == {"rack", "plain"}

    # The file goes, the note stays as it is: the next update sees it.
    (root / "media" / "rack.png").unlink()
    stats = index.update(load_notes([root]), [root])
    assert stats.unchanged == 2
    [hit] = index.search("switch", mode="text", media=True)
    assert [m["file"] for m in hit.media] == ["media/tour.mp4"]


def test_an_index_made_before_pictures_gains_them(root: Path, tmp_path: Path):
    index = Index(tmp_path / "i.sqlite")
    index.update(load_notes([root]), [root])
    index.conn.execute("ALTER TABLE notes DROP COLUMN media")
    index.conn.commit()
    index.close()
    index = Index(tmp_path / "i.sqlite")
    assert index.update(load_notes([root]), [root]).unchanged == 2
    assert len(index.search("switch", mode="text", media=True)) == 1


def test_the_map_marks_them_and_ignores_their_dates(root: Path, tmp_path: Path):
    import os
    from datetime import UTC, datetime

    index = Index(tmp_path / "i.sqlite")
    index.update(load_notes([root]), [root])
    data = collect(index)
    graph, _ = compose(data, None, datetime(2026, 12, 1, tzinfo=UTC))
    assert {n["name"]: n["media"] for n in graph["nodes"]} == {
        "rack": ["image", "video"],
        "plain": [],
    }
    os.utime(root / "media" / "rack.png", (1, 1))
    index.update(load_notes([root]), [root])
    assert collect(index).digest == data.digest
    (root / "media" / "rack.png").unlink()
    index.update(load_notes([root]), [root])
    assert collect(index).digest != data.digest


def test_lint_and_check_tell_missing_and_loose_files(root: Path, monkeypatch, capsys):
    from datetime import date

    (root / "media" / "loose.png").write_bytes(png(seed=4))
    (root / "media" / "tour.mp4").unlink()
    findings = lint(load_notes([root]), [], date(2026, 12, 1), writable=root)
    kinds = {f.kind: f for f in findings if f.kind.endswith("media")}
    assert kinds["missing-media"].name == "rack" and "tour.mp4" in kinds["missing-media"].detail
    assert kinds["loose-media"].name == "loose.png"
    monkeypatch.setenv("KB_NOTES", str(root))
    assert cli.main(["check"]) == 1
    assert "tour.mp4: no such picture" in capsys.readouterr().out


def test_search_and_show_say_where_the_files_are(root: Path, tmp_path: Path, monkeypatch, capsys):
    monkeypatch.setenv("KB_NOTES", str(root))
    monkeypatch.setenv("KB_DB", str(tmp_path / "i.sqlite"))
    monkeypatch.setenv("KB_EMBED", "none")
    cli.main(["index"])
    capsys.readouterr()
    where = str((root / "media" / "rack.png").resolve())
    assert cli.main(["search", "--media", "switch"]) == 0
    out = capsys.readouterr().out
    assert f"image: {where}" in out and "plain" not in out
    for argv in (["show", "rack"], ["show", "--brief", "rack"]):
        cli.main(argv)
        assert f"image: {where}" in capsys.readouterr().out
    cli.main(["--json", "search", "switch", "--media"])
    assert json.loads(capsys.readouterr().out)[0]["media"][0]["path"] == where


def test_the_site_shows_them_from_the_disk(root: Path, tmp_path: Path, monkeypatch, capsys):
    monkeypatch.setenv("KB_NOTES", str(root))
    monkeypatch.setenv("KB_DB", str(tmp_path / "i.sqlite"))
    monkeypatch.setenv("KB_EMBED", "none")
    cli.main(["index"])
    out = tmp_path / "page" / "site.html"
    assert cli.main(["site", "--out", str(out)]) == 0
    page = out.read_text(encoding="utf-8")
    assert (root / "media" / "rack.png").resolve().as_uri() in page
    assert "default-src 'none'" in page and "http:" not in page.split("Content-Security")[1][:300]


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="needs ffmpeg")
def test_a_video_is_seen_as_a_few_frames(tmp_path: Path):
    clip = tmp_path / "clip.mp4"
    subprocess.run(
        ["ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc=duration=3:size=320x180"]
        + ["-pix_fmt", "yuv420p", str(clip)],
        check=True,
    )
    stills = media.pictures(clip)
    assert 2 <= len(stills) <= media.FRAMES
    assert all(s.mime == "image/jpeg" and sniff(s.data) == "jpeg" for s in stills)


def test_without_ffmpeg_a_video_and_a_heavy_image_say_so(tmp_path: Path, monkeypatch):
    monkeypatch.setattr(media.shutil, "which", lambda name: None)
    clip = tmp_path / "clip.mp4"
    clip.write_bytes(mp4())
    with pytest.raises(MediaError, match="needs ffmpeg"):
        media.pictures(clip)
    heavy = tmp_path / "heavy.png"
    heavy.write_bytes(png(pad=media.LOOK_BYTES))
    with pytest.raises(MediaError, match="needs ffmpeg"):
        media.pictures(heavy)


def test_merging_text_into_a_note_keeps_its_pictures(root: Path):
    from datetime import date

    from kb.curate import _merge

    note = load_note(root / "rack.md")
    _merge(note, "More.", [], [], None, [], date(2026, 12, 1))
    assert load_note(root / "rack.md").media == ["media/rack.png", "media/tour.mp4"]
