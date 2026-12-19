import io
import os
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch

guard = runpy.run_path(str(Path(__file__).with_name("firefox-guard.py")))
desktop = "/Applications/Firefox.app/Contents/MacOS/firefox"
orphan = f"17 1 {desktop} -no-remote -profile /private/tmp/test -marionette"


class GuardTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.cwd = Path(temp.name)
        home = patch.dict(os.environ, HOME=temp.name)
        home.start()
        self.addCleanup(home.stop)

    def event(self, event, command="true", rows="", rc=0, **fields):
        with patch("subprocess.check_output", return_value=rows), patch("sys.stderr", io.StringIO()) as err:
            try:
                guard["main"](dict(hook_event_name=event, session_id="abc", cwd=str(self.cwd),
                                   tool_input=dict(command=command), **fields))
                code = 0
            except SystemExit as e:
                code = e.code
            self.assertEqual(code, rc, err.getvalue())
            return err.getvalue()

    def test_launch(self):
        probe = f"subprocess.Popen(['{desktop}', '-headless', '-no-remote', '-profile', d])"
        for cmd in ("export MOZ_HEADLESS=1; firefox",
                    "python3 -c 'from selenium.webdriver import " + "Firefox; Firefox()'",
                    "MOZ_HEADLESS=1 firefox", "python3 -c 'from selenium import webdriver; webdriver." + "Firefox()'",
                    f"node -e 'firefox.launch({{executablePath: \"{desktop}\"}})'",
                    "firefox --headless", f"{desktop} -profile /tmp/x",
                    "python3 - <<'PY'\n" + probe + "\nPY", "open -a Firefox --args -marionette"):
            self.event("PreToolUse", cmd, rc=2)
        folder = self.cwd / "test folder"
        folder.mkdir()
        (folder / "check.py").write_text(probe)
        self.event("PreToolUse", "cd 'test folder' && python3 -u check.py", rc=2)
        self.event("PreToolUse", "./'test folder'/check.py", rc=2)

    def test_allowed(self):
        self.event("PreToolUse", f"python3 '{Path(__file__).resolve()}'")
        self.event("PreToolUse", "subprocess.run(['pgrep','firefox'])\nsubprocess.run(['chrome','--headless'])")
        self.event("PreToolUse", "rg -F 'webdriver." + "Firefox(' .")
        self.event("PreToolUse", f"""git grep 'executablePath: "{desktop}"'""")
        for cmd in ("grep firefox -- -headless", "open -a Firefox", "python3 -c 'from playwright.sync_api import sync_playwright'",
                    "/tmp/ms-playwright/firefox-123/firefox/firefox -headless -profile /tmp/p",
                    "ps -ef | grep firefox", "firefox --version"):
            self.event("PreToolUse", cmd)

    def test_cleanup(self):
        self.event("PreToolUse", rows=orphan)
        rows = "\n".join([orphan, f"18 1 {desktop}", orphan.replace("17 1 ", "19 23 "),
                          orphan.replace("/private/tmp", "/persistent").replace("17 ", "20 ")])
        self.event("PostToolUse", rows=rows)
        rows += "\n21 1 /cache/firefox/firefox -profile /tmp/abc -juggler-pipe"
        self.assertIn("21", self.event("PostToolUse", rows=rows, rc=2))
        self.event("Stop", rows=orphan)
        self.event("PreToolUse")
        self.event("Stop", rows=orphan, rc=2)
        self.event("Stop", rows=orphan, stop_hook_active=True)


if __name__ == "__main__":
    unittest.main()
