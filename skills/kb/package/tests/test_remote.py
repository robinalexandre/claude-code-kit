import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

import pytest

from kb import cli, remote
from kb.embed import ModelUnavailable

TOKEN = "hub_secret-token-value-0123456789"
HITS = [
    {
        "id": "deploy-window",
        "title": "Deploys only on Tuesdays",
        "type": "decision",
        "space": "pro",
        "expired": False,
        "score": 0.0328,
        "snippet": "«Deploys» go out on Tuesdays.",
    },
    {
        "id": "surf-spots",
        "title": "Surf spots",
        "type": "fact",
        "space": "perso",
        "expired": True,
        "score": 0.01,
        "snippet": "Waves and wind.",
    },
]
NOTE = {
    "id": "deploy-window",
    "title": "Deploys only on Tuesdays",
    "type": "decision",
    "space": "pro",
    "trust": "user",
    "source": None,
    "topics": ["release"],
    "created": "2026-03-02",
    "valid_from": None,
    "valid_until": None,
    "body": "Deploys go out on Tuesdays. See [[rollback]].",
    "truncated": False,
}


class Hub:
    """A hub that answers what the test sets, and keeps every request it got."""

    def __init__(self) -> None:
        self.requests: list[dict] = []
        self.status = 200
        self.answer: object = {"q": "", "hits": HITS}
        self.delay = 0.0
        self.location = ""


@pytest.fixture
def hub():
    state = Hub()

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802
            parts = urlsplit(self.path)
            state.requests.append(
                {
                    "path": parts.path,
                    "query": parse_qs(parts.query),
                    "auth": self.headers.get("Authorization"),
                    "length": self.headers.get("Content-Length"),
                }
            )
            if state.delay:
                time.sleep(state.delay)
            body = json.dumps(state.answer).encode()
            self.send_response(state.status)
            if state.location:
                self.send_header("Location", state.location)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    state.url = f"http://127.0.0.1:{server.server_port}/hub/v1"
    yield state
    server.shutdown()
    server.server_close()


@pytest.fixture
def base(tmp_path: Path, monkeypatch, hub) -> Path:
    notes = tmp_path / "knowledge"
    notes.mkdir()
    (notes / "acme.md").write_text(
        "---\nname: acme\ntitle: Acme Books accountant\n---\nAcme Books est le cabinet comptable.\n"
    )
    (notes / "northbank.md").write_text(
        "---\nname: northbank\ntitle: Northbank account\n---\nNorthbank holds the account.\n"
    )
    monkeypatch.setenv("KB_NOTES", str(notes))
    monkeypatch.setenv("KB_DB", str(tmp_path / "idx.sqlite"))
    monkeypatch.setenv("KB_EMBED", "none")
    assert cli.main(["index"]) == 0
    token = tmp_path / "token"
    token.write_text(TOKEN + "\n")
    monkeypatch.setenv("KB_REMOTE_URL", hub.url)
    monkeypatch.setenv("KB_REMOTE_TOKEN_FILE", str(token))
    return notes


def run(capsys, *argv: str) -> tuple[int, str, str]:
    code = cli.main(list(argv))
    captured = capsys.readouterr()
    return code, captured.out, captured.err


def test_the_server_answers_when_the_model_cannot_run_here(base, hub, capsys):
    code, out, err = run(capsys, "search", "-n", "5", "--type", "decision", "deploy tuesday")
    assert code == 0 and err == ""
    assert out.splitlines()[:3] == [
        "deploy-window  [decision]  Deploys only on Tuesdays",
        "    «Deploys» go out on Tuesdays.",
        "    from the server (pro)",
    ]
    assert "    from the server (perso, expired)" in out
    (request,) = hub.requests
    assert request["path"] == "/hub/v1/kb/search"
    assert request["auth"] == f"Bearer {TOKEN}"
    assert request["length"] is None
    assert request["query"] == {
        "q": ["deploy tuesday"],
        "limit": ["5"],
        "space": ["all"],
        "expired": ["0"],
        "mode": ["auto"],
        "type": ["decision"],
    }


def test_json_hits_say_they_came_from_the_server(base, hub, capsys):
    code, out, _ = run(capsys, "--json", "search", "--all", "--hybrid", "deploy")
    hits = json.loads(out)
    assert code == 0 and hits[0]["name"] == "deploy-window" and hits[0]["remote"] is True
    assert {"name", "title", "type", "trust", "snippet", "space", "expired", "path"} <= set(hits[0])
    assert hub.requests[0]["query"]["expired"] == ["1"]
    assert hub.requests[0]["query"]["mode"] == ["hybrid"]


def test_a_model_that_fails_to_load_sends_the_search_to_the_server(base, hub, capsys, monkeypatch):
    class Broken:
        name = "broken"

        def embed(self, texts):
            raise ModelUnavailable("OSError: download refused")

        @property
        def dim(self):
            raise ModelUnavailable("OSError: download refused")

    monkeypatch.setenv("KB_EMBED", "hash")
    monkeypatch.setattr(cli, "get_embedder", lambda kind=None: Broken())
    code, out, _ = run(capsys, "search", "--hybrid", "account")
    assert code == 0 and "from the server" in out and len(hub.requests) == 1
    monkeypatch.setenv("KB_REMOTE_MODE", "off")
    code, out, err = run(capsys, "search", "--hybrid", "account")
    assert code == 0 and out.startswith("northbank") and "did not load" in err
    assert len(hub.requests) == 1


def test_never_asked_when_off_or_when_the_search_runs_here(base, hub, capsys, monkeypatch):
    monkeypatch.setenv("KB_REMOTE_MODE", "off")
    code, out, _ = run(capsys, "search", "comptable")
    assert code == 0 and out.startswith("acme")
    monkeypatch.setenv("KB_REMOTE_MODE", "fallback")
    code, out, _ = run(capsys, "search", "--text", "comptable")
    assert code == 0 and out.startswith("acme")
    monkeypatch.setenv("KB_EMBED", "hash")
    code, out, _ = run(capsys, "search", "comptable")
    assert code == 0 and out.startswith("acme")
    monkeypatch.setenv("KB_REMOTE_MODE", "always")
    run(capsys, "search", "--topic", "x", "comptable")
    assert hub.requests == []
    code, out, _ = run(capsys, "search", "--text", "comptable")
    assert "from the server" in out and hub.requests[0]["query"]["mode"] == ["text"]


def test_an_empty_index_here_asks_the_server_even_for_text(
    base, hub, capsys, monkeypatch, tmp_path
):
    monkeypatch.setenv("KB_DB", str(tmp_path / "empty.sqlite"))
    code, out, _ = run(capsys, "search", "--text", "deploy")
    assert code == 0 and "from the server" in out


def test_the_space_is_never_widened(base, hub, capsys, monkeypatch):
    monkeypatch.setenv("KB_REMOTE_SPACE", "pro")
    for wider in ("all", "perso"):
        code, out, err = run(capsys, "search", "--space", wider, "deploy")
        assert code == 2 and "KB_REMOTE_SPACE=pro" in err and out == ""
    assert hub.requests == []
    code, out, _ = run(capsys, "--json", "search", "--space", "pro", "deploy")
    assert hub.requests[0]["query"]["space"] == ["pro"]
    assert [h["name"] for h in json.loads(out)] == ["deploy-window"]
    hub.answer = {"note": {**NOTE, "space": "perso"}}
    code, out, _ = run(capsys, "show", "deploy-window")
    assert code == 1 and "Unknown note" in out and "Tuesdays" not in out
    assert hub.requests[-1]["query"]["space"] == ["pro"]


def test_the_token_is_never_printed(base, hub, capsys, monkeypatch):
    server = remote.from_env()
    assert TOKEN not in repr(server)
    monkeypatch.setenv("KB_REMOTE_TOKEN", TOKEN)
    monkeypatch.delenv("KB_REMOTE_TOKEN_FILE")
    assert TOKEN not in repr(remote.from_env())
    seen = ""
    for status in (200, 401, 502):
        hub.status = status
        hub.answer = {"q": "x", "hits": HITS} if status == 200 else {"detail": TOKEN}
        for argv in (["search", "deploy"], ["--json", "search", "deploy"], ["show", "nope"]):
            _, out, err = run(capsys, *argv)
            seen += out + err
    assert TOKEN not in seen and hub.requests[0]["auth"] == f"Bearer {TOKEN}"


@pytest.mark.parametrize(
    "status, answer, said",
    [
        (401, {"detail": "Unknown token.", "code": "unauthorized"}, "HTTP 401 unauthorized"),
        (502, {"error": {"code": "upstream", "message": "kb"}}, "HTTP 502 upstream"),
        (200, ["not", "hits"], "no hits"),
        (302, {}, "HTTP 302"),
    ],
)
def test_errors_fall_back_to_the_local_text_search(base, hub, capsys, status, answer, said):
    hub.status, hub.answer = status, answer
    hub.location = "http://127.0.0.1:1/elsewhere" if status == 302 else ""
    code, out, err = run(capsys, "search", "comptable")
    assert code == 0 and out.startswith("acme") and "from the server" not in out
    assert err.count("\n") == 1 and said in err and "full-text search here" in err
    assert len(hub.requests) == 1


def test_a_slow_server_is_dropped_after_the_timeout(base, hub, capsys, monkeypatch):
    monkeypatch.setenv("KB_REMOTE_TIMEOUT", "0.5")
    hub.delay = 3
    began = time.monotonic()
    code, out, err = run(capsys, "search", "comptable")
    assert time.monotonic() - began < 2.5
    assert code == 0 and out.startswith("acme") and "timed out" in err


def test_no_token_falls_back_without_a_request(base, hub, capsys, monkeypatch, tmp_path):
    monkeypatch.setenv("KB_REMOTE_TOKEN_FILE", str(tmp_path / "missing"))
    code, out, err = run(capsys, "search", "comptable")
    assert code == 0 and out.startswith("acme") and "KB_REMOTE_TOKEN_FILE" in err
    assert hub.requests == []


@pytest.mark.parametrize(
    "url, ok",
    [
        ("https://example.org/hub/v1", True),
        ("http://localhost:8080/hub/v1", True),
        ("http://127.0.0.1/hub/v1", True),
        ("http://example.org/hub/v1", False),
        ("ftp://example.org/hub/v1", False),
        ("https://user:pw@example.org/hub/v1", False),
        ("https://example.org/hub/v1?x=1", False),
    ],
)
def test_https_only_except_localhost(url, ok):
    env = {"KB_REMOTE_URL": url, "KB_REMOTE_TOKEN": "t"}
    if ok:
        assert remote.from_env(env).url == url
    else:
        with pytest.raises(ValueError):
            remote.from_env(env)


def test_plain_http_is_refused_before_anything_is_sent(base, hub, capsys, monkeypatch):
    monkeypatch.setenv("KB_REMOTE_URL", "http://example.org/hub/v1")
    code, out, err = run(capsys, "search", "comptable")
    assert code == 0 and out.startswith("acme") and "https://" in err


def test_settings():
    assert remote.from_env({}) is None
    assert remote.from_env({"KB_REMOTE_URL": "https://h/x", "KB_REMOTE_MODE": "off"}) is None
    server = remote.from_env({"KB_REMOTE_URL": "https://h/x/", "KB_REMOTE_SPACE": "PRO"})
    assert (server.url, server.space, server.mode, server.timeout) == (
        "https://h/x",
        "pro",
        "fallback",
        8.0,
    )
    for bad in ({"KB_REMOTE_SPACE": "everything"}, {"KB_REMOTE_MODE": "sometimes"}):
        with pytest.raises(ValueError):
            remote.from_env({"KB_REMOTE_URL": "https://h/x", **bad})


def test_a_long_prompt_is_cut_at_a_word():
    query = remote.short_query("word " * 100)
    assert len(query) <= remote.QUERY_CHARS and query.endswith("word")


def test_show_reads_a_note_the_server_has(base, hub, capsys):
    hub.answer = {"note": NOTE, "links": {}, "similar": [], "same_topic": []}
    code, out, _ = run(capsys, "show", "acme", "deploy-window")
    assert code == 0 and out.startswith("---\nname: acme")
    assert "(from the server)\n---\nname: deploy-window\n" in out
    assert "type: decision\ntrust: user\n" in out and "Deploys go out on Tuesdays." in out
    assert [r["path"] for r in hub.requests] == ["/hub/v1/kb/notes/deploy-window"]
    code, out, _ = run(capsys, "show", "--brief", "deploy-window")
    assert out.startswith("# deploy-window  [decision, user]  Deploys only on Tuesdays  (from")
    hub.status, hub.answer = 404, {"detail": "Unknown note.", "code": "not_found"}
    code, out, err = run(capsys, "show", "nope")
    assert code == 1 and "Unknown note: nope" in out and err == ""
    code, out, _ = run(capsys, "show", "../etc/passwd")
    assert code == 1 and len(hub.requests) == 3
