import pytest


@pytest.fixture(autouse=True)
def no_local_settings(tmp_path, monkeypatch):
    """The developer's own ~/.claude/kb/kb.env and server never reach the tests."""
    monkeypatch.setenv("KB_ENV", str(tmp_path / "no-kb.env"))
    for key in ("URL", "TOKEN", "TOKEN_FILE", "SPACE", "MODE", "TIMEOUT"):
        monkeypatch.delenv(f"KB_REMOTE_{key}", raising=False)
