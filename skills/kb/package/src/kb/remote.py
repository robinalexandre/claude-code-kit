"""Search a hub's copy of the knowledge base when this computer cannot search its own.

A hub serves ``kb serve``'s index behind an app token: ``GET <url>/kb/search`` and
``GET <url>/kb/notes/<name>``. Only the query and the search options are sent, and only
the notes of ``KB_REMOTE_SPACE`` are asked for and kept.
"""

from __future__ import annotations

import importlib.util
import json
import os
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any
from urllib.parse import quote, urlencode, urlsplit

from kb.notes import NAME

SPACES = ("all", "pro", "perso")
MODES = ("fallback", "always", "off")
SEARCH_MODES = ("auto", "text", "hybrid")
TIMEOUT = 8.0
QUERY_CHARS = 200
LIMIT_MAX = 30
TYPES_MAX = 20
ANSWER_BYTES = 4 * 1024 * 1024
LOCAL_HOSTS = ("localhost", "127.0.0.1", "::1")


class RemoteError(Exception):
    """One line saying why the server gave nothing; never carries the token."""


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


@dataclass
class Remote:
    url: str
    space: str = "all"
    mode: str = "fallback"
    timeout: float = TIMEOUT
    token_file: Path | None = None
    token_value: str = field(default="", repr=False)

    def allows(self, space: str) -> bool:
        return self.space == "all" or space == self.space

    def wanted(self, local_empty: bool, search_mode: str, embed: str | None) -> bool:
        """``always``; or ``fallback`` when the index here is empty, or when the search
        needs the semantic model and it cannot run here."""
        if self.mode == "always" or local_empty:
            return True
        return search_mode != "text" and not semantic_available(embed)

    def token(self) -> str:
        value = ""
        if self.token_file is not None:
            try:
                value = self.token_file.read_text(encoding="utf-8").strip()
            except OSError as exc:
                if not self.token_value.strip():
                    reason = exc.strerror or type(exc).__name__
                    raise RemoteError(f"cannot read KB_REMOTE_TOKEN_FILE ({reason})") from None
        value = value or self.token_value.strip()
        if not value:
            raise RemoteError("no token: set KB_REMOTE_TOKEN_FILE or KB_REMOTE_TOKEN")
        return value

    def search(
        self,
        query: str,
        limit: int,
        types: list[str] | None,
        expired: bool,
        mode: str,
        space: str | None = None,
    ) -> list[dict[str, Any]]:
        space = space or self.space
        if not self.allows(space):
            raise RemoteError(f"space {space} is wider than KB_REMOTE_SPACE={self.space}")
        params = [
            ("q", short_query(query)),
            ("limit", str(max(1, min(limit, LIMIT_MAX)))),
            ("space", space),
            ("expired", "1" if expired else "0"),
            ("mode", mode if mode in SEARCH_MODES else "auto"),
        ]
        params += [("type", t) for t in dict.fromkeys(types or [])][:TYPES_MAX]
        data = self._get("/kb/search", params)
        hits = data.get("hits") if isinstance(data, dict) else None
        if not isinstance(hits, list):
            raise RemoteError("the server's answer holds no hits")
        out = []
        for hit in hits:
            if not isinstance(hit, dict) or not isinstance(hit.get("id"), str):
                continue
            if space != "all" and hit.get("space") != space:
                continue
            score = hit.get("score")
            out.append(
                {
                    "name": hit["id"],
                    "title": _text(hit.get("title")) or hit["id"],
                    "type": _text(hit.get("type")) or "fact",
                    "trust": None,
                    "score": float(score) if isinstance(score, int | float) else 0.0,
                    "snippet": _text(hit.get("snippet")),
                    "space": _text(hit.get("space")),
                    "expired": hit.get("expired") is True,
                    "path": None,
                    "remote": True,
                }
            )
        return out[: max(1, limit)]

    def note(self, name: str) -> dict[str, Any] | None:
        """The note named ``name`` with its body, or None when the server has none in
        this computer's space."""
        name = name.lower()
        if not NAME.match(name) or len(name) > 200:
            return None
        try:
            data = self._get(f"/kb/notes/{quote(name)}", [("space", self.space)])
        except _NotFound:
            return None
        note = data.get("note") if isinstance(data, dict) else None
        if not isinstance(note, dict) or not isinstance(note.get("body"), str):
            raise RemoteError("the server's answer holds no note")
        if self.space != "all" and note.get("space") != self.space:
            return None
        return note

    def _get(self, path: str, params: list[tuple[str, str]]) -> Any:
        request = urllib.request.Request(  # noqa: S310
            f"{self.url}{path}?{urlencode(params)}",
            headers={"Accept": "application/json", "User-Agent": "kb"},
        )
        request.add_unredirected_header("Authorization", f"Bearer {self.token()}")
        opener = urllib.request.build_opener(_NoRedirect)
        try:
            with opener.open(request, timeout=self.timeout) as response:
                body = response.read(ANSWER_BYTES + 1)
        except urllib.error.HTTPError as exc:
            if exc.code == 404 and path.startswith("/kb/notes/"):
                raise _NotFound from None
            code = _error_code(exc)
            raise RemoteError(f"HTTP {exc.code}" + (f" {code}" if code else "")) from None
        except urllib.error.URLError as exc:
            raise RemoteError(_reason(exc.reason)) from None
        except (TimeoutError, OSError) as exc:
            raise RemoteError(_reason(exc)) from None
        if len(body) > ANSWER_BYTES:
            raise RemoteError("the server's answer is too large")
        try:
            return json.loads(body)
        except ValueError:
            raise RemoteError("the server's answer is not JSON") from None


class _NotFound(Exception):
    pass


def from_env(environ: dict[str, str] | None = None) -> Remote | None:
    """The server set by the ``KB_REMOTE_*`` settings; None when there is none or it is
    off. A wrong setting raises ValueError: the server is then never asked."""
    env = os.environ if environ is None else environ
    mode = (env.get("KB_REMOTE_MODE") or "fallback").strip().lower()
    url = (env.get("KB_REMOTE_URL") or "").strip().rstrip("/")
    if mode == "off" or not url:
        return None
    if mode not in MODES:
        raise ValueError(f"KB_REMOTE_MODE is fallback, always or off, not {mode!r}")
    space = (env.get("KB_REMOTE_SPACE") or "all").strip().lower()
    if space not in SPACES:
        raise ValueError(f"KB_REMOTE_SPACE is all, pro or perso, not {space!r}")
    check_url(url)
    try:
        timeout = float(env.get("KB_REMOTE_TIMEOUT") or TIMEOUT)
    except ValueError:
        timeout = TIMEOUT
    token_file = (env.get("KB_REMOTE_TOKEN_FILE") or "").strip()
    return Remote(
        url=url,
        space=space,
        mode=mode,
        timeout=max(0.5, min(timeout, 60.0)),
        token_file=Path(token_file).expanduser() if token_file else None,
        token_value=env.get("KB_REMOTE_TOKEN") or "",
    )


def check_url(url: str) -> None:
    parts = urlsplit(url)
    if parts.username or parts.password or parts.query or parts.fragment or not parts.hostname:
        raise ValueError("KB_REMOTE_URL is a plain base URL such as https://example.org/hub/v1")
    if parts.scheme == "https":
        return
    if parts.scheme == "http" and parts.hostname in LOCAL_HOSTS:
        return
    raise ValueError("KB_REMOTE_URL must use https:// (http:// only for localhost)")


def semantic_available(embed: str | None) -> bool:
    kind = (embed or os.environ.get("KB_EMBED") or "fastembed").lower()
    if kind == "none":
        return False
    if kind == "fastembed":
        return importlib.util.find_spec("fastembed") is not None
    return True


def short_query(query: str) -> str:
    """The query on one line, cut at a word to the server's 200 characters."""
    query = " ".join(query.split())
    if len(query) <= QUERY_CHARS:
        return query
    cut = query[: QUERY_CHARS + 1].rsplit(" ", 1)[0]
    return cut if cut else query[:QUERY_CHARS]


def _text(value: Any) -> str:
    return " ".join(value.split()) if isinstance(value, str) else ""


def _error_code(exc: urllib.error.HTTPError) -> str:
    try:
        data = json.loads(exc.read(64 * 1024) or b"{}")
    except (ValueError, OSError):
        return ""
    if isinstance(data, dict) and isinstance(data.get("error"), dict):
        data = data["error"]
    code = data.get("code") if isinstance(data, dict) else None
    return code if isinstance(code, str) and code.isascii() and len(code) <= 40 else ""


def _reason(reason: object) -> str:
    if isinstance(reason, TimeoutError):
        return "timed out"
    text = str(getattr(reason, "strerror", None) or reason).splitlines()
    return (text[0] if text else "unreachable")[:200]
