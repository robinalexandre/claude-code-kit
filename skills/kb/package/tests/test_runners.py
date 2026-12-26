"""The curation without Claude: each agent's command, its answer, and OpenAI's API. The agents
are stand-ins that note what they were given."""

import io
import json
import sys
from pathlib import Path

import pytest

from kb import runners
from kb.curate import ApiRunner, ClaudeRunner, runner_from_env
from kb.media import Picture
from kb.runners import AGENTS, AgentRunner, OpenAIRunner

posix = pytest.mark.skipif(sys.platform == "win32", reason="the stand-ins are shell scripts")
SHOWN = [("Picture 1:", [Picture("image/png", b"abc")])]


@pytest.fixture(autouse=True)
def no_settings(monkeypatch):
    for name in ("KB_CURATE_ENGINE", "KB_OPENAI_API_KEY", "KB_OPENAI_URL", "OPENAI_API_KEY"):
        monkeypatch.delenv(name, raising=False)


def stand_in(tmp_path: Path, monkeypatch, name: str, says: str) -> Path:
    folder = tmp_path / "bin"
    folder.mkdir()
    script = folder / name
    script.write_text(
        f'#!/bin/sh\nprintf "%s\\n" "$@" > "{tmp_path}/args"\n'
        f'/bin/cat > "{tmp_path}/stdin"\n/bin/pwd > "{tmp_path}/cwd"\n{says}\n'
    )
    script.chmod(0o755)
    monkeypatch.setenv("PATH", str(folder))
    return tmp_path


@posix
@pytest.mark.parametrize(
    ("name", "says", "flags"),
    [
        (
            "codex",
            'while [ "$1" != -o ]; do shift; done; echo "[1]" > "$2"',
            [
                *("read-only", "--ephemeral", "--ignore-user-config", 'web_search="disabled"'),
                *("features.shell_tool=false", "features.apps=false"),
            ],
        ),
        ("gemini", "echo 'note'; echo '{\"response\": \"[1]\"}'", ["--policy", "--output-format"]),
        ("copilot", "echo '[1]'", ["--deny-tool=shell", "--deny-tool=write", "--deny-tool=url"]),
        (
            "opencode",
            'echo "$OPENCODE_CONFIG_CONTENT" | /usr/bin/grep -q "kb-curation.*deny" || exit 1\n'
            '[ -z "$KB_REMOTE_TOKEN" ] || exit 1\n'
            'echo \'{"type": "text", "part": {"text": "[1]"}}\'',
            ["run", "--pure"],
        ),
    ],
)
def test_an_agent_is_asked_for_text_in_an_empty_folder(tmp_path, monkeypatch, name, says, flags):
    seen = stand_in(tmp_path, monkeypatch, name, says)
    monkeypatch.setenv("KB_REMOTE_TOKEN", "a-token")
    assert AgentRunner(name, "some-model")("You curate.", "The day.") == "[1]"
    arguments = (seen / "args").read_text().splitlines()
    assert set(flags) <= set(arguments) and "some-model" in arguments
    assert (seen / "stdin").read_text() == "You curate.\n\n# MATERIAL\n\nThe day.\n"
    assert not Path((seen / "cwd").read_text().strip()).exists()


@posix
def test_pictures_go_as_files_named_in_the_prompt(tmp_path, monkeypatch):
    seen = stand_in(tmp_path, monkeypatch, "copilot", "echo '[1]'")
    AgentRunner("copilot")("s", "m", SHOWN)
    assert "Picture 1: picture-1.png" in (seen / "stdin").read_text()
    assert "--attachment" in (seen / "args").read_text()
    with pytest.raises(RuntimeError, match="not shown pictures"):
        AgentRunner("gemini")("s", "m", SHOWN)


@posix
def test_a_failed_or_silent_agent_is_an_error(tmp_path, monkeypatch):
    says = '[ -f "$0.quiet" ] || { echo no login >&2; exit 3; }'
    stand_in(tmp_path, monkeypatch, "copilot", says)
    with pytest.raises(RuntimeError, match=r"copilot failed \(3\): no login"):
        AgentRunner("copilot")("s", "m")
    (tmp_path / "bin" / "copilot.quiet").touch()
    with pytest.raises(RuntimeError, match="answered nothing"):
        AgentRunner("copilot")("s", "m")


def test_the_first_agent_found_does_the_curation(monkeypatch):
    here: set[str] = set()
    monkeypatch.setattr("shutil.which", lambda name: name if name in here else None)
    with pytest.raises(ValueError, match="no coding agent found"):
        runner_from_env()
    here.add("opencode")
    with pytest.raises(ValueError, match="no coding agent found"):
        runner_from_env()
    here.add("gemini")
    runner = runner_from_env("sonnet")
    assert isinstance(runner, AgentRunner) and (runner.name, runner.model) == ("gemini", None)
    here.add("claude")
    assert isinstance(runner_from_env(), ClaudeRunner)
    monkeypatch.setenv("KB_CURATE_ENGINE", "codex")
    assert runner_from_env("claude-x-1").model == "claude-x-1"
    assert set(AGENTS) == {"codex", "gemini", "copilot", "opencode"}


def test_openai_settings_and_whose_key_goes_where(monkeypatch):
    monkeypatch.setenv("KB_CURATE_ENGINE", "openai")
    monkeypatch.setenv("OPENAI_API_KEY", "sk-openai")
    with pytest.raises(ValueError, match="needs KB_CURATE_MODEL"):
        runner_from_env()
    assert runner_from_env("gpt-x").key == "sk-openai"
    monkeypatch.setenv("KB_OPENAI_URL", "http://localhost:11434/v1/")
    local = runner_from_env("llama")
    assert (local.key, local.url) == ("", "http://localhost:11434/v1")
    monkeypatch.setenv("KB_OPENAI_URL", "http://example.com/v1")
    with pytest.raises(ValueError, match="must be https"):
        runner_from_env("llama")
    monkeypatch.setenv("KB_CURATE_ENGINE", "api")
    monkeypatch.setenv("KB_ANTHROPIC_API_KEY", "k")
    assert isinstance(runner_from_env(), ApiRunner)


def test_openai_is_sent_one_call(monkeypatch):
    sent = []

    def urlopen(request, timeout):
        sent.append((request, json.loads(request.data)))
        return io.BytesIO(json.dumps(answers.pop(0)).encode())

    answers = [{"choices": [{"message": {"content": "[1]"}}]}, {"choices": []}]
    monkeypatch.setattr(runners.OPENER, "open", urlopen)
    assert runners.NoRedirect().redirect_request(None, None, 302, "", {}, "https://b") is None
    runner = OpenAIRunner("m1", "sk-test")
    assert runner("You curate.", "The day.", SHOWN) == "[1]"
    request, body = sent[0]
    assert request.full_url == "https://api.openai.com/v1/chat/completions"
    assert request.get_header("Authorization") == "Bearer sk-test"
    kinds = [part["type"] for part in body["messages"][1]["content"]]
    assert kinds == ["text", "image_url", "text"]
    with pytest.raises(RuntimeError, match="holds no message"):
        runner("s", "m")
