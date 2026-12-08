"""Model switching through the TUI, using local providers and fake keys only."""
import json
import os
from pathlib import Path
import tempfile
import subprocess
import threading

from mock_providers import Mock
from test_interjections import Terminal, wait_for, screen


def test_model(tmp):
    tmp.mkdir()
    home = tmp / "home"
    home.mkdir()
    release = threading.Event()

    class GatedResponses(Mock):
        def serve(self, handler, body):
            assert release.wait(10), "first response never released"
            super().serve(handler, body)

    openai = GatedResponses("responses", custom_run=True)
    deepseek = Mock("chat_completions")
    config = home / "config.toml"
    config.write_text(f'# keep\nprovider = "deepseek"\neffort = "high" # keep effort comment\n[openai]\nbase_url = "{openai.url}"\n[deepseek]\nbase_url = "{deepseek.url}"\n')
    env = {k: v for k, v in os.environ.items() if not k.startswith(("NIB_", "CODEX_")) and k not in ("OPENAI_API_KEY", "DEEPSEEK_API_KEY")}
    env.update(HOME=str(home), NIB_HOME=str(home), NIB_PROVIDER="deepseek", OPENAI_API_KEY=openai.key, DEEPSEEK_API_KEY=deepseek.key, TERM="xterm-256color")
    terminal = None

    def logs():
        return {p.stem for p in (home / "sessions").glob("*.jsonl") if not p.name.endswith(".calls.jsonl")}

    def model_saved(model):
        return f'model = "{model}"' in config.read_text()

    try:
        terminal = Terminal(tmp, env)
        original, = logs()
        terminal.send("/model\r")
        terminal.until(b"current")
        terminal.until(b"gpt-6.1-terra")
        terminal.until(b"deepseek-flash")
        terminal.send("\x15/model gpt-6.1-t")
        wait_for(lambda: "/model gpt-6.1-t" in "\n".join(screen(terminal.read(), 120, 32)), "model filter")
        terminal.send("\r")
        terminal.wait_frame("Choose reasoning effort")
        assert not model_saved("gpt-6.1-terra")
        terminal.send("\x1b")
        terminal.wait_frame("/model ")
        wait_for(lambda: "Choose reasoning effort" not in "\n".join(screen(terminal.read(), 120, 32)), "back to model menu")
        assert not model_saved("gpt-6.1-terra")
        terminal.send("\x15/model gpt-6.1-t\r")
        terminal.wait_frame("Choose reasoning effort")
        terminal.send("\r")
        terminal.wait_frame("NIB_PROVIDER overrides at startup")
        wait_for(lambda: model_saved("gpt-6.1-terra"), "saved model")
        assert logs() == {original}
        assert config.read_text().startswith('# keep\nprovider = "openai"\n# keep effort comment\n')

        terminal.send("again first\r")
        wait_for(lambda: len(openai.requests) == 1, "gated first request")
        terminal.send("/model deepseek/deepseek-flash\t\r")
        terminal.wait_frame("Turn running · retry command when it ends")
        assert logs() == {original}
        assert 'provider = "openai"' in config.read_text()
        terminal.send("\x15")
        release.set()
        terminal.wait_turn("mock answer")
        first = openai.requests[-1][2]
        assert first["model"] == "gpt-6.1-terra"
        assert "effort" not in first.get("reasoning", {})

        terminal.send("/model deepseek/deepseek-flash\t\r")
        terminal.wait_frame("deepseek-flash · new session")
        wait_for(lambda: len(logs()) == 2, "DeepSeek session")
        deep_id, = logs() - {original}
        terminal.send("/effort max\r")
        terminal.wait_frame("effort: max")
        terminal.send("again deepseek\r")
        wait_for(lambda: len(deepseek.requests) == 1, "DeepSeek request")
        terminal.wait_turn("mock answer")
        deep = deepseek.requests[-1][2]
        assert deep["model"] == "deepseek-flash"
        assert deep["reasoning_effort"] == "max"
        assert "again first" not in json.dumps(deep["messages"])

        terminal.send("/model openai/gpt-6.1-sol\r")
        terminal.wait_frame("openai · gpt-6.1-sol · new session")
        wait_for(lambda: len(logs()) == 3, "OpenAI session")
        retained = logs()
        assert 'effort = ' not in config.read_text()
        terminal.send("again before switch\r")
        wait_for(lambda: len(openai.requests) == 2, "OpenAI request after DeepSeek")
        terminal.wait_turn("mock answer")
        before = openai.requests[-1][2]
        assert before["model"] == "gpt-6.1-sol"
        assert "effort" not in before.get("reasoning", {})
        assert "again deepseek" not in json.dumps(before["input"])

        terminal.send("/effort high\r")
        terminal.wait_frame("effort: high")
        terminal.send("/model openai/gpt-6.1-sol\r")
        terminal.wait_frame("openai · gpt-6.1-sol · NIB_PROVIDER")
        assert 'effort = "high"' in config.read_text()
        terminal.send("/model gpt-6.1-t\r")
        terminal.wait_frame("Choose reasoning effort")
        terminal.send("\x1b[B" * 6 + "\r")
        terminal.wait_frame("openai · gpt-6.1-terra · NIB_PROVIDER")
        assert logs() == retained
        assert model_saved("gpt-6.1-terra")
        assert 'effort = "high"' in config.read_text()
        terminal.send("again after switch\r")
        wait_for(lambda: len(openai.requests) == 3, "same-service model switch request")
        terminal.wait_turn("mock answer")
        switched = openai.requests[-1][2]
        assert switched["model"] == "gpt-6.1-terra"
        assert switched["reasoning"]["effort"] == "high"
        assert "again before switch" in json.dumps(switched["input"])
        assert "again after switch" in json.dumps(switched["input"])
        assert "mock answer" in json.dumps(switched["input"])
        assert not any(item.get("type") == "reasoning" for item in switched["input"])

        resumed = subprocess.run([str(Path(__file__).resolve().parents[1] / "zig-out/bin/nib"), "ask", "--resume", original, "again resumed"], cwd=tmp, env={**env, "NIB_PROVIDER": "openai", "NIB_MODEL": "gpt-6.1-sol"}, capture_output=True, text=True, timeout=15)
        assert resumed.returncode == 0, resumed.stderr
        assert "mock answer" in resumed.stdout
        request = openai.requests[-1][2]
        assert request["model"] == "gpt-6.1-terra"
        assert "again first" in json.dumps(request["input"])
        assert any(item.get("type") == "reasoning" for item in request["input"])
        saved = config.read_bytes()
        # Resume a different service in an existing TUI, then send a Turn.
        terminal.send(f"/resume {deep_id}\r")
        terminal.wait_frame(f"resumed session {deep_id[:8]}")
        terminal.send("again restored deepseek\r")
        wait_for(lambda: len(deepseek.requests) == 2, "restored DeepSeek request")
        terminal.wait_turn("mock answer")
        assert deepseek.requests[-1][2]["model"] == "deepseek-flash"
        assert "again deepseek" in json.dumps(deepseek.requests[-1][2]["messages"])
        assert config.read_bytes() == saved
        terminal.close()
        terminal = None
        # The latest session is DeepSeek despite startup selecting OpenAI.
        terminal = Terminal(tmp, {**env, "NIB_PROVIDER": "openai", "NIB_MODEL": "gpt-6.1-sol"}, args=("-c",))
        terminal.send("again latest\r")
        wait_for(lambda: len(deepseek.requests) == 3, "continued DeepSeek request")
        terminal.wait_turn("mock answer")
        assert config.read_bytes() == saved
        assert not openai.errors and not deepseek.errors, (openai.errors, deepseek.errors)
    finally:
        release.set()
        if terminal:
            terminal.close()
        openai.close()
        deepseek.close()


def test_resume_profile_status(tmp):
    tmp.mkdir()
    home = tmp / "home"
    home.mkdir()
    mock = Mock("responses", custom_run=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("NIB_", "CODEX_"))}
    env.update(HOME=str(home), NIB_HOME=str(home), NIB_PROVIDER="openai",
               OPENAI_API_KEY=mock.key, TERM="xterm-256color")
    (home / "config.toml").write_text(f'[openai]\nbase_url = "{mock.url}"\ncontext_window = 128000\n')
    sessions = home / "sessions"
    bin_path = Path(__file__).resolve().parents[1] / "zig-out/bin/nib"

    def start(model):
        previous = set(sessions.glob("*.jsonl"))
        result = subprocess.run([str(bin_path), "ask", "again original"], cwd=tmp,
                                env={**env, "NIB_MODEL": model}, capture_output=True,
                                text=True, timeout=15)
        assert result.returncode == 0, result.stderr
        log, = set(sessions.glob("*.jsonl")) - previous
        return log

    def check_status(log, model, profile, send_turn=False, switch=False):
        terminal = Terminal(tmp, {**env, "NIB_MODEL": "gpt-6.2-astra",
                                  "NIB_TUNE": "delivery=user,validation=single"})
        try:
            terminal.send(f"/resume {log.stem}\r")
            terminal.until(f"resumed session {log.stem[:8]}".encode())
            if switch:
                terminal.send(f"/model openai/{model}\r")
                terminal.wait_frame(f"openai · {model} · NIB_PROVIDER")
            terminal.send("/status\r")
            terminal.until(b"No completed turn yet.")
            visible = "\n".join(screen(terminal.read(), 120, 32))
            assert model in visible, visible
            lines = [line.strip() for line in visible.splitlines() if "retained session Profile:" in line]
            assert lines == ([] if profile is None else [f"{model} · retained session Profile: {profile}"]), visible
            if send_turn:
                before = len(log.read_bytes().splitlines())
                terminal.send("again resumed\r")
                wait_for(lambda: log.read_bytes().count(b"\n") > before, "resumed Step")
                terminal.wait_turn("mock answer")
                return mock.requests[-1][2]
        finally:
            terminal.close()

    try:
        original = start("deepseek-flash")
        header_bytes = original.read_bytes().splitlines()[0]
        header = json.loads(header_bytes)
        system = mock.requests[-1][2]["instructions"].encode()
        assert system == header["messages"][0]["content"].encode()
        assert (header["family"], header["profile"]) == ("deepseek", "deepseek")
        assert header["tuning"] == {"delivery": "tool", "validation": "none", "continuation": "generic"}
        check_status(original, "deepseek-flash", None)

        target = "gpt-6.1-sol"
        resumed = check_status(original, target, "deepseek", send_turn=True, switch=True)
        assert resumed["model"] == target
        assert resumed["instructions"].encode() == system
        records = original.read_bytes().splitlines()
        assert records[0] == header_bytes
        assert json.loads(records[-1])["model"] == target
        # The latest Step now matches the request, but the header still wins.
        check_status(original, target, "deepseek")

        legacy = sessions / ("1" * 32 + ".jsonl")
        del header["profile"]
        del header["family"]
        legacy.write_bytes(b"\n".join([json.dumps(header).encode(), *records[1:]]) + b"\n")
        check_status(legacy, target, "unknown")
        check_status(legacy, "deepseek-flash", None, switch=True)
        del header["model"]
        legacy.write_bytes(b"\n".join([json.dumps(header).encode(), *records[1:]]) + b"\n")
        check_status(legacy, target, None)

        fallback = start("gemini-flash")
        assert json.loads(fallback.read_bytes().splitlines()[0])["profile"] == "default"
        check_status(fallback, "gemini-pro", None, switch=True)
        check_status(fallback, "other-model", "default", switch=True)  # different family, same Profile
        assert not mock.errors, mock.errors
    finally:
        mock.close()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="nib-model-") as directory:
        test_model(Path(directory) / "model")
        test_resume_profile_status(Path(directory) / "resume-profile")
    print("model switch: ok")
