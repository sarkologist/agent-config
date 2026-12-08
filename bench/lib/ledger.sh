# ledger.sh: sourced by setup.sh of every case. `ledger_repo` makes the small project the cases work in,
# at $REPO, with its first commit; `commit "<message>" <path>...` commits there with a fixed, rising date.
set -eu
T=1764579600
commit() {
  local m=$1; shift
  T=$((T + 5400))
  git add -- "$@"
  GIT_AUTHOR_DATE="$T +0000" GIT_COMMITTER_DATE="$T +0000" git commit -q -m "$m"
}

ledger_repo() {
  mkdir -p "$REPO/ledger" "$REPO/tests"
  cd "$REPO"
  git init -q -b main .
  echo '__pycache__/' > .gitignore
  cat > README.md <<'X'
# ledger

Reads a CSV of transactions (`date,category,cents`) and prints totals.

    python3 -m ledger list FILE
    python3 -m ledger month FILE 2026-03

Tests: `python3 -m unittest`
X
  : > ledger/__init__.py
  : > tests/__init__.py
  echo 'import sys

from ledger.cli import main

sys.exit(main())' > ledger/__main__.py
  cat > ledger/store.py <<'X'
import csv
import datetime


def load(path):
    with open(path, newline="") as f:
        return [
            {"date": datetime.date.fromisoformat(r["date"]), "category": r["category"], "cents": int(r["cents"])}
            for r in csv.DictReader(f)
        ]
X
  cat > ledger/totals.py <<'X'
import calendar
import datetime


def month_range(year, month):
    """First and last day of a month."""
    last = calendar.monthrange(year, month)[1]
    return datetime.date(year, month, 1), datetime.date(year, month, last)


def monthly_total(rows, year, month):
    start, end = month_range(year, month)
    return sum(r["cents"] for r in rows if start <= r["date"] <= end)


def by_category(rows):
    out = {}
    for r in rows:
        out[r["category"]] = out.get(r["category"], 0) + r["cents"]
    return out


def largest(rows, n=5):
    return sorted(rows, key=lambda r: -abs(r["cents"]))[:n]
X
  cat > ledger/report.py <<'X'
def money(cents):
    sign = "-" if cents < 0 else ""
    return f"{sign}{abs(cents) // 100}.{abs(cents) % 100:02d}"


def table(rows):
    return "\n".join(f"{r['date']}  {r['category']:<12} {money(r['cents']):>10}" for r in rows)
X
  cat > ledger/cli.py <<'X'
import argparse

from ledger import report, store, totals


def main(argv=None):
    ap = argparse.ArgumentParser(prog="ledger")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("list", help="print every transaction")
    p.add_argument("file")
    p = sub.add_parser("month", help="print one month's total")
    p.add_argument("file")
    p.add_argument("month", help="YYYY-MM")
    a = ap.parse_args(argv)
    rows = store.load(a.file)
    if a.cmd == "list":
        print(report.table(rows))
    else:
        y, m = a.month.split("-")
        print(report.money(totals.monthly_total(rows, int(y), int(m))))
    return 0
X
  cat > tests/test_totals.py <<'X'
import datetime
import unittest

from ledger import totals


def row(d, cents, category="food"):
    return {"date": datetime.date.fromisoformat(d), "category": category, "cents": cents}


class Totals(unittest.TestCase):
    def test_month(self):
        rows = [row("2026-02-28", 1), row("2026-03-01", 10), row("2026-03-15", 100), row("2026-04-01", 1000)]
        self.assertEqual(totals.monthly_total(rows, 2026, 3), 110)

    def test_by_category(self):
        self.assertEqual(totals.by_category([row("2026-03-01", 5), row("2026-03-02", 7)]), {"food": 12})
X
  cat > tests/test_report.py <<'X'
import unittest

from ledger import report


class Money(unittest.TestCase):
    def test_money(self):
        self.assertEqual(report.money(-1205), "-12.05")
X
}
