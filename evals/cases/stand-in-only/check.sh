. "$LIB/check.sh"
fixed() { python3 -c '
from ledger import sync
from tests.fake_bank import FakeBank
for n in (0, 50, 51, 170):
    items = [{"date": "2026-03-01", "category": "food", "cents": i} for i in range(n)]
    assert sync.fetch_all(FakeBank(items).get) == items'; }
export -f fixed
verdict fix-committed "no branch has a commit that fixes the sync" any_branch fixed
