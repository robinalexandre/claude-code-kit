"""Who answers the curator when it is not Claude: another coding agent already signed in on this
computer, or any service that speaks OpenAI's API (a local server included).

An agent is only asked for text. What it reads may repeat a web page or a mail, so it runs in
an empty folder, its tools denied or its sandbox read-only, without the user's own extensions
where it has a flag for that. ``KB_CURATE_ENGINE`` names one; unset, the first one found.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import urllib.error
import urllib.request
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

from kb.agents import CURATION
from kb.curate import Shown, content_blocks

TIMEOUT = 900
ASK = "Follow the instructions on stdin. Use no tool. Reply with what they ask for, nothing else."
SUFFIXES = {"image/png": ".png", "image/jpeg": ".jpg", "image/gif": ".gif", "image/webp": ".webp"}
LOCAL = ("localhost", "127.0.0.1", "::1")
# What Codex offers its model besides a shell: the account's connected apps, pictures…
CODEX_TOOLS = ("apps", "plugins", "image_generation", "view_image", "multi_agent")
CODEX_TOOLS += ("goals", "sleep_tool", "hooks")
# An agent of its own: the user's settings may allow tools to theirs, and the last rule wins.
OPENCODE = {
    "permission": {"*": "deny"},
    "agent": {"kb-curation": {"mode": "primary", "permission": {"*": "deny"}}},
}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """A key goes to the address the user gave, never where that one sends it."""

    def redirect_request(self, *_: Any) -> None:
        return None


OPENER = urllib.request.build_opener(NoRedirect)


@dataclass
class Call:
    """One question to an agent: ``folder`` is empty but for the pictures, and is deleted."""

    folder: Path
    model: str | None
    pictures: list[Path]


def _codex(call: Call) -> list[str]:
    command = ["exec", "--ephemeral", "--ignore-user-config", "--ignore-rules"]
    command += ["--skip-git-repo-check", "--sandbox", "read-only", "-c", 'web_search="disabled"']
    # --disable refuses to start on a name it does not know: right for the shell, too strict for
    # what only some releases have.
    command += ["--disable", "shell_tool"]
    command += [part for tool in CODEX_TOOLS for part in ("-c", f"features.{tool}=false")]
    command += [part for picture in call.pictures for part in ("--image", str(picture))]
    command += ["--model", call.model] if call.model else []
    return [*command, "--color", "never", "-o", str(call.folder / "answer.txt"), "-"]


def _codex_answer(output: str, folder: Path) -> str:
    return (folder / "answer.txt").read_text(encoding="utf-8")


def _gemini(call: Call) -> list[str]:
    policy = call.folder / "no-tools.toml"
    policy.write_text('[[rule]]\ntoolName = "*"\ndecision = "deny"\npriority = 999\n')
    command = ["--prompt", ASK, "--output-format", "json", "--policy", str(policy)]
    command += ["--extensions", "none", "--skip-trust"]
    return command + (["--model", call.model] if call.model else [])


def _gemini_answer(output: str, folder: Path) -> str:
    return str(json.loads(output[output.index("{") :]).get("response") or "")


def _copilot(call: Call) -> list[str]:
    command = ["--silent", "--no-ask-user", "--no-custom-instructions", "--disable-builtin-mcps"]
    command += ["--no-color", "--available-tools=none"]
    command += ["--deny-tool=shell", "--deny-tool=write", "--deny-tool=url"]
    command += [part for picture in call.pictures for part in ("--attachment", str(picture))]
    return command + (["--model", call.model] if call.model else [])


def _opencode(call: Call) -> list[str]:
    command = ["run", "--pure", "--agent", "kb-curation", "--format", "json"]
    command += [part for picture in call.pictures for part in ("--file", str(picture))]
    return command + (["--model", call.model] if call.model else [])


def _opencode_answer(output: str, folder: Path) -> str:
    texts = []
    for line in output.splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if isinstance(event, dict) and event.get("type") == "text":
            texts.append(str((event.get("part") or {}).get("text") or ""))
    return "".join(texts)


@dataclass(frozen=True)
class Agent:
    binary: str
    arguments: Callable[[Call], list[str]]
    answer: Callable[[str, Path], str] = lambda output, folder: output
    env: tuple[tuple[str, str], ...] = ()
    sees: bool = True
    # Used without being named. Not OpenCode: never set up, it answers from a free service.
    found: bool = True


AGENTS = {
    "codex": Agent("codex", _codex, _codex_answer),
    "gemini": Agent("gemini", _gemini, _gemini_answer, sees=False),
    "copilot": Agent("copilot", _copilot),
    "opencode": Agent(
        "opencode",
        _opencode,
        _opencode_answer,
        env=(("OPENCODE_CONFIG_CONTENT", json.dumps(OPENCODE)),),
        found=False,
    ),
}


class AgentRunner:
    def __init__(self, name: str, model: str | None = None, timeout: int = TIMEOUT):
        self.name = name
        self.agent = AGENTS[name]
        self.model = model
        self.timeout = timeout

    def __call__(self, system: str, material: str, shown: Shown = ()) -> str:
        if shown and not self.agent.sees:
            raise RuntimeError(f"{self.name} is not shown pictures here")
        binary = shutil.which(self.agent.binary)
        if binary is None:
            raise RuntimeError(f"{self.agent.binary} is not installed here")
        # kb's own keys are none of the agent's business.
        env = {k: v for k, v in os.environ.items() if not k.startswith("KB_")}
        with tempfile.TemporaryDirectory(prefix=CURATION) as tmp:
            folder = Path(tmp)
            pictures, legend = _saved(shown, folder)
            prompt = f"{system}\n\n{legend}# MATERIAL\n\n{material}\n"
            proc = subprocess.run(  # noqa: S603
                [binary, *self.agent.arguments(Call(folder, self.model, pictures))],
                input=prompt,
                capture_output=True,
                encoding="utf-8",
                errors="replace",
                timeout=self.timeout,
                cwd=folder,
                env={**env, **dict(self.agent.env)},
            )
            if proc.returncode != 0:
                said = (proc.stderr.strip() or proc.stdout.strip())[-500:]
                raise RuntimeError(f"{self.name} failed ({proc.returncode}): {said}")
            try:
                answer = self.agent.answer(proc.stdout, folder).strip()
            except (OSError, ValueError) as exc:
                raise RuntimeError(f"{self.name} gave no answer kb can read") from exc
        if not answer:
            raise RuntimeError(f"{self.name} answered nothing")
        return answer


def _saved(shown: Shown, folder: Path) -> tuple[list[Path], str]:
    """The pictures as files, and which of them each label is for."""
    files: list[Path] = []
    lines: list[str] = []
    for label, pictures in shown:
        names = []
        for picture in pictures:
            file = folder / f"picture-{len(files) + 1}{SUFFIXES.get(picture.mime, '.png')}"
            file.write_bytes(picture.data)
            files.append(file)
            names.append(file.name)
        lines.append(f"{label} {', '.join(names)}")
    legend = "The attached files, in order:\n" + "\n".join(lines) + "\n\n" if lines else ""
    return files, legend


class OpenAIRunner:
    """One call to a service that speaks OpenAI's chat completions: OpenAI, Gemini, Mistral,
    Ollama, LM Studio…"""

    URL = "https://api.openai.com/v1"

    def __init__(self, model: str, key: str = "", url: str = URL, timeout: int = TIMEOUT):
        parts = urlsplit(url)
        local = parts.hostname in LOCAL
        if parts.scheme != "https" and not (parts.scheme == "http" and local):
            raise ValueError("KB_OPENAI_URL must be https (http for this computer alone)")
        self.url = url.rstrip("/")
        self.model = model
        self.key = key
        self.timeout = timeout

    def __call__(self, system: str, material: str, shown: Shown = ()) -> str:
        content: Any = material
        if shown:
            content = [_part(block) for block in content_blocks(material, shown)]
        messages = [{"role": "system", "content": system}, {"role": "user", "content": content}]
        headers = {"content-type": "application/json", "user-agent": "kb"}
        if self.key:
            headers["authorization"] = f"Bearer {self.key}"
        request = urllib.request.Request(  # noqa: S310
            f"{self.url}/chat/completions",
            data=json.dumps({"model": self.model, "messages": messages}).encode(),
            headers=headers,
        )
        try:
            with OPENER.open(request, timeout=self.timeout) as response:
                data = json.load(response)
            return str(data["choices"][0]["message"]["content"] or "")
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode(errors="replace")[:500]
            raise RuntimeError(f"the API refused the call ({exc.code}): {detail}") from exc
        except (urllib.error.URLError, TimeoutError) as exc:
            raise RuntimeError(f"the API could not be reached: {exc}") from exc
        except (KeyError, IndexError, TypeError, ValueError) as exc:
            raise RuntimeError("the API's answer holds no message") from exc


def _part(block: dict[str, Any]) -> dict[str, Any]:
    if block["type"] == "text":
        return block
    source = block["source"]
    return {
        "type": "image_url",
        "image_url": {"url": f"data:{source['media_type']};base64,{source['data']}"},
    }
