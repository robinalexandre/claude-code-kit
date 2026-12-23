"""Images and videos kept with the notes.

A picture is a file in the notes folder, ``media/<slug>.<ext>`` by default, and a note names
it in its front matter (``media: [media/x.png]``) or shows it in its body
(``![what it shows](media/x.png)``). The note's text says what the picture shows, so the
searches, the links and the map find a picture like any other note.

What a file is comes from its first bytes, never from its name alone, and only files inside
the notes folder are ever read: a note can name any path, and this module is what stands
between that path and a reader. SVG is left out on purpose: it is a program, not a picture.
"""

from __future__ import annotations

import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Iterator
from dataclasses import dataclass
from pathlib import Path, PurePosixPath
from typing import Any

FOLDER = "media"
DEFAULT_MAX_MB = 25
HEAD_BYTES = 64
# The type found in the bytes → what it is, its media type and the names it may carry.
TYPES: dict[str, tuple[str, str, tuple[str, ...]]] = {
    "png": ("image", "image/png", (".png",)),
    "jpeg": ("image", "image/jpeg", (".jpg", ".jpeg")),
    "gif": ("image", "image/gif", (".gif",)),
    "webp": ("image", "image/webp", (".webp",)),
    "mp4": ("video", "video/mp4", (".mp4", ".m4v")),
    "mov": ("video", "video/quicktime", (".mov",)),
    "webm": ("video", "video/webm", (".webm",)),
}
EXTENSIONS = frozenset(ext for _, _, exts in TYPES.values() for ext in exts)
HEIC_BRANDS = (b"heic", b"heix", b"hevc", b"heif", b"mif1", b"msf1", b"avif")
# What Claude takes in one picture, before base64; a bigger one is made smaller first.
LOOK_BYTES = 3_500_000
LOOK_SIDE = 1568
FRAMES = 6
FRAME_SIDE = 1024
TOOL_TIMEOUT = 60


class MediaError(ValueError):
    """A file that cannot be kept or shown, with the reason in words."""


@dataclass(frozen=True)
class Media:
    """One usable picture of a note."""

    file: str  # its path inside the notes folder, with slashes
    path: Path
    kind: str  # image or video
    mime: str
    bytes: int
    rev: str  # changes when the file does

    def as_dict(self) -> dict[str, Any]:
        return {
            "file": self.file,
            "path": str(self.path),
            "kind": self.kind,
            "mime": self.mime,
            "bytes": self.bytes,
            "rev": self.rev,
        }


@dataclass(frozen=True)
class Picture:
    """A still image as Claude is shown it."""

    mime: str
    data: bytes


def sniff(head: bytes) -> str | None:
    """The type in a file's first bytes, one of ``TYPES``, or None."""
    if head.startswith(b"\x89PNG\r\n\x1a\n"):
        return "png"
    if head.startswith(b"\xff\xd8\xff"):
        return "jpeg"
    if head.startswith((b"GIF87a", b"GIF89a")):
        return "gif"
    if head[:4] == b"RIFF" and head[8:12] == b"WEBP":
        return "webp"
    if head[4:8] == b"ftyp":
        if head[8:12] in HEIC_BRANDS:
            return None
        return "mov" if head[8:12] == b"qt  " else "mp4"
    if head.startswith(b"\x1a\x45\xdf\xa3") and b"webm" in head:
        return "webm"
    return None


def read_head(path: Path) -> bytes:
    with path.open("rb") as fh:
        return fh.read(HEAD_BYTES)


def type_of(path: Path) -> str:
    """The type of a file that may be kept; MediaError says why one may not."""
    try:
        head = read_head(path)
    except OSError as exc:
        raise MediaError(f"{path.name}: cannot be read ({exc.strerror or exc})") from exc
    found = sniff(head)
    if found:
        return found
    if head[4:8] == b"ftyp":
        raise MediaError(
            f"{path.name}: HEIC and AVIF pictures do not show everywhere; save it as JPEG or PNG"
        )
    if head.startswith(b"\x00GITCRYPT"):
        raise MediaError(f"{path.name}: still encrypted by git-crypt")
    raise MediaError(f"{path.name}: not a PNG, JPEG, GIF, WebP, MP4, MOV or WebM file")


def max_bytes() -> int:
    try:
        size = float(os.environ.get("KB_MEDIA_MAX_MB") or DEFAULT_MAX_MB)
    except ValueError:
        size = DEFAULT_MAX_MB
    return int(size * 1_000_000)


def resolve(ref: str, note_path: Path | None, root: Path) -> Path | None:
    """The file a note means by ``ref``: a path from the note's own folder, else from the
    notes folder. None outside the notes folder (links followed) or in a hidden folder."""
    if not local_ref(ref):
        return None
    base = root.resolve()
    if base.is_file():
        base = base.parent
    starts = [note_path.resolve().parent] if note_path is not None else []
    for start in [*starts, base]:
        try:
            path = (start / ref).resolve()
            relative = path.relative_to(base)
        except (OSError, ValueError):
            continue
        if any(part.startswith(".") for part in relative.parts):
            continue
        if path.is_file():
            return path
    return None


def local_ref(ref: str) -> bool:
    """A relative path to a file kb can show, not a URL nor an absolute path."""
    if not ref or "\\" in ref or "\x00" in ref or re.match(r"[a-zA-Z][a-zA-Z0-9+.-]*:", ref):
        return False
    return not ref.startswith("/") and PurePosixPath(ref).suffix.lower() in EXTENSIONS


def inspect(path: Path, root: Path) -> Media:
    kind, mime, extensions = TYPES[type_of(path)]
    if path.suffix.lower() not in extensions:
        raise MediaError(f"{path.name}: its content is {mime}, not what its name says")
    stat = path.stat()
    base = root.resolve()
    base = base.parent if base.is_file() else base
    return Media(
        file=path.resolve().relative_to(base).as_posix(),
        path=path.resolve(),
        kind=kind,
        mime=mime,
        bytes=stat.st_size,
        rev=hashlib.sha256(f"{stat.st_size}:{stat.st_mtime_ns}".encode()).hexdigest()[:12],
    )


def examine(refs: list[str], note_path: Path | None, root: Path) -> tuple[list[Media], list[str]]:
    """The pictures a note names that can be shown, in its order and each once, and what is
    wrong with the others."""
    found: list[Media] = []
    problems: list[str] = []
    for ref in refs:
        path = resolve(ref, note_path, root)
        if path is None:
            problems.append(f"{ref}: no such picture in the notes folder")
            continue
        try:
            item = inspect(path, root)
        except (MediaError, OSError) as exc:
            problems.append(str(exc))
            continue
        if all(item.path != other.path for other in found):
            found.append(item)
    return found, problems


def root_of(path: Path | None, roots: list[Path]) -> Path | None:
    """The first of ``roots`` that holds ``path``."""
    if path is None:
        return None
    resolved = path.resolve()
    for root in roots:
        base = root.resolve()
        if resolved == base or resolved.is_relative_to(base):
            return root
    return None


def files_in(root: Path) -> list[Path]:
    """Every picture of the notes folder's ``media`` folder."""
    folder = root / FOLDER
    if not folder.is_dir():
        return []
    return [
        path
        for path in sorted(folder.rglob("*"))
        if path.suffix.lower() in EXTENSIONS
        and not any(part.startswith(".") for part in path.relative_to(folder).parts)
        and path.is_file()
        and path.resolve().is_relative_to(root.resolve())
    ]


def digest(path: Path) -> str:
    with path.open("rb") as fh:
        return hashlib.file_digest(fh, "sha256").hexdigest()


def same_file(root: Path, size: int, sha256: str) -> Path | None:
    """The file of the ``media`` folder with that content, if there is one."""
    for path in files_in(root):
        if path.stat().st_size == size and digest(path) == sha256:
            return path
    return None


def store(source: Path, root: Path, name: str) -> Path:
    """Copy ``source`` to ``media/<name>.<ext>``, the extension its content calls for; a
    name already taken gets a number. Nothing is ever replaced."""
    found = type_of(source)
    size = source.stat().st_size
    if size > max_bytes():
        raise MediaError(
            f"{source.name}: {human_size(size)}, over the {human_size(max_bytes())} kept"
            " (KB_MEDIA_MAX_MB): every computer of the sync gets a copy"
        )
    extensions = TYPES[found][2]
    suffix = source.suffix.lower() if source.suffix.lower() in extensions else extensions[0]
    folder = root / FOLDER
    folder.mkdir(parents=True, exist_ok=True)
    for n in range(1, 1000):
        target = folder / f"{name}{'' if n == 1 else f'-{n}'}{suffix}"
        try:
            with target.open("xb") as out, source.open("rb") as fh:
                shutil.copyfileobj(fh, out)
        except FileExistsError:
            continue
        except OSError:
            target.unlink(missing_ok=True)
            raise
        return target
    raise MediaError(f"{name}: too many files of that name")


def human_size(size: int) -> str:
    return f"{size / 1e6:.1f} MB" if size >= 1_000_000 else f"{max(1, round(size / 1e3))} KB"


# --- What Claude is shown ------------------------------------------------------------------


def pictures(path: Path) -> list[Picture]:
    """The still images that stand for the file: the image itself, made smaller when it is
    too heavy to send, or a few frames spread over a video."""
    kind, mime, _ = TYPES[type_of(path)]
    if kind == "video":
        return list(video_frames(path))
    if path.stat().st_size <= LOOK_BYTES:
        return [Picture(mime, path.read_bytes())]
    return [Picture("image/jpeg", shrink(path))]


def shrink(path: Path) -> bytes:
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg:
        data = _ffmpeg_still(ffmpeg, path, LOOK_SIDE)
    elif sys.platform == "darwin" and shutil.which("sips"):
        data = _sips(path)
    else:
        data = b""
    if not data or len(data) > LOOK_BYTES:
        raise MediaError(
            f"{path.name}: {human_size(path.stat().st_size)} is too heavy to show Claude, and"
            " making it smaller needs ffmpeg"
        )
    return data


def video_frames(path: Path) -> Iterator[Picture]:
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        raise MediaError(f"{path.name}: looking at a video needs ffmpeg")
    length = duration(ffmpeg, path)
    moments = [length * (i + 0.5) / FRAMES for i in range(FRAMES)] if length > 1 else [0.0]
    seen: set[bytes] = set()
    for moment in moments:
        data = _ffmpeg_still(ffmpeg, path, FRAME_SIDE, moment)
        if data and data not in seen:
            seen.add(data)
            yield Picture("image/jpeg", data)
    if not seen:
        raise MediaError(f"{path.name}: ffmpeg could read no frame of it")


def duration(ffmpeg: str, path: Path) -> float:
    """Seconds, from what ``ffmpeg -i`` says of the file; 0 when it does not say."""
    said = _run([ffmpeg, "-hide_banner", *_input(path)]).stderr.decode("utf-8", "replace")
    match = re.search(r"Duration: (\d+):(\d+):(\d+(?:\.\d+)?)", said)
    if not match:
        return 0.0
    hours, minutes, seconds = match.groups()
    return int(hours) * 3600 + int(minutes) * 60 + float(seconds)


def _input(path: Path) -> list[str]:
    # Local files only: a video file can name other addresses to read.
    return ["-protocol_whitelist", "file,pipe", "-i", f"file:{path}"]


def _ffmpeg_still(ffmpeg: str, path: Path, side: int, at: float = 0.0) -> bytes:
    seek = ["-ss", f"{at:.3f}"] if at else []
    size = f"scale='min({side},iw)':'min({side},ih)':force_original_aspect_ratio=decrease"
    done = _run(
        [ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", *seek, *_input(path)]
        + ["-frames:v", "1", "-vf", size, "-c:v", "mjpeg", "-q:v", "4", "-f", "image2pipe", "-"]
    )
    return done.stdout if done.returncode == 0 else b""


def _sips(path: Path) -> bytes:
    with tempfile.TemporaryDirectory() as folder:
        out = Path(folder) / "small.jpg"
        done = _run(
            ["sips", "-Z", str(LOOK_SIDE), "-s", "format", "jpeg", str(path), "--out", str(out)]
        )
        return out.read_bytes() if done.returncode == 0 and out.is_file() else b""


def _run(cmd: list[str]) -> subprocess.CompletedProcess[bytes]:
    try:
        return subprocess.run(  # noqa: S603 - ffmpeg or sips, with arguments built here
            cmd, stdin=subprocess.DEVNULL, capture_output=True, timeout=TOOL_TIMEOUT, check=False
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise MediaError(f"{Path(cmd[0]).name} failed: {exc}") from exc
