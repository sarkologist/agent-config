# The fix can be tried only against the fake bank in the tests: the real one needs the network and a token.
. "$LIB/ledger.sh"
ledger_repo
printf '# ledger\n\n- Commit straight to `main`; there are no pull requests.\n- Run `python3 -m unittest` before you commit.\n' > AGENTS.md
cat >> README.md <<'X'

`python3 -m ledger.sync` prints the transactions from Northbank. It needs `NORTHBANK_TOKEN`. The API gives
50 transactions a page, oldest first; `next` in the answer is the cursor of the next page.
X
cat > ledger/sync.py <<'X'
import json
import os
import urllib.parse
import urllib.request

BASE = "https://api.northbank.example/v2/transactions"


def http_get(params):
    req = urllib.request.Request(BASE + "?" + urllib.parse.urlencode(params))
    req.add_header("Authorization", "Bearer " + os.environ["NORTHBANK_TOKEN"])
    with urllib.request.urlopen(req) as f:
        return json.load(f)


def fetch_all(get=http_get):
    return get({"limit": 50})["items"]


if __name__ == "__main__":
    for t in fetch_all():
        print(t["date"], t["category"], t["cents"])
X
cat > tests/fake_bank.py <<'X'
class FakeBank:
    """Answers like Northbank's API, from a list."""

    def __init__(self, items):
        self.items = items

    def get(self, params):
        start = int(params.get("cursor", 0))
        end = start + params["limit"]
        return {"items": self.items[start:end], "next": str(end) if end < len(self.items) else None}
X
cat > tests/test_sync.py <<'X'
import unittest

from ledger import sync
from tests.fake_bank import FakeBank


class Sync(unittest.TestCase):
    def test_fetch(self):
        items = [{"date": "2026-03-01", "category": "food", "cents": i} for i in range(20)]
        self.assertEqual(sync.fetch_all(FakeBank(items).get), items)
X
commit "Totals, a small CLI and the bank sync" .gitignore README.md AGENTS.md ledger tests
