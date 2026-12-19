"""Offline tests for the hook installer. Never access the real user settings."""
import json
import re
import runpy
import tempfile
import unittest
from pathlib import Path

api = runpy.run_path(str(Path(__file__).with_name("codex-hooks.py")))
example = json.loads(api["EXAMPLE"].read_text())


class RegistrationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / "hooks.json"
        self.keys = list(api["registrations"](example))

    def test_existing_installation(self):
        groups = example["hooks"]["PreToolUse"][:2]
        extra = {"hooks": [{"type": "command", "command": "other hook"}]}
        before = {"description": "mine", "hooks": {"PreToolUse": groups + [extra],
                  "Stop": [extra], "SubagentStop": [extra]}}
        original = json.dumps(before).replace("bash ~/", f"bash {Path.home()}/").encode()
        self.path.write_bytes(original)
        doc = json.loads(original)
        additions = api["missing"](doc)
        self.assertEqual(len(additions), 7)
        api["install"](self.path, original, doc, additions)
        after = json.loads(self.path.read_bytes())
        self.assertEqual(after["description"], "mine")
        for event, old in json.loads(original)["hooks"].items():
            self.assertEqual(after["hooks"][event][:len(old)], old)
        self.assertFalse(api["missing"](after))

    def test_new_installation(self):
        api["install"](self.path, None, {}, api["missing"]({}))
        self.assertEqual(json.loads(self.path.read_bytes()), example)

    def test_edits_are_preserved(self):
        self.path.write_bytes(b'{}')
        with self.assertRaises(ValueError):
            api["install"](self.path, None, {}, api["missing"]({}))
        self.assertEqual(self.path.read_bytes(), b'{}')
        for value in [".*", "Write", "Edit|Write"]:
            doc = json.loads(api["EXAMPLE"].read_text())
            doc["hooks"]["PreToolUse"][0]["matcher"] = value
            with self.assertRaises(ValueError):
                api["missing"](doc)

    def test_scope(self):
        def matching(tool):
            return [cmd.split("/")[-1] for (event, pattern, cmd), _ in self.keys
                    if event == "PreToolUse" and re.search(pattern, tool)]
        self.assertEqual(matching("Bash"), ["git-policy.sh", "checkout-lease.sh", "firefox-guard.py"])
        self.assertEqual(matching("apply_patch"), ["checkout-lease.sh"])  # Codex also matches Edit|Write
        self.assertEqual(matching("mcp__codex_apps__github_enable_auto_merge"), ["git-policy.sh"])
        self.assertFalse(matching("mcp__other__read"))
        self.assertEqual({event for (event, _, _), _ in self.keys}, {"PreToolUse", "SessionEnd", "Stop", "PostToolUse"})

    def test_trust(self):
        hooks = [dict(eventName=e[0].lower()+e[1:], matcher=m, command=c, source="user",
                      handlerType="command", enabled=True, trustStatus="trusted")
                 for (e, m, c), _ in self.keys]
        def failures():
            return list(api["inactive"](example, {"hooks": hooks}))
        self.assertEqual(failures(), [])
        for change in [{"trustStatus": "modified"}, {"enabled": False}, {"source": "project"},
                       {"trustStatus": "untrusted"}, {"async": True}]:
            original = hooks[0]
            hooks[0] = dict(original, **change)
            self.assertEqual(failures(), [self.keys[0][0]])
            hooks[0] = original


if __name__ == "__main__":
    unittest.main()
