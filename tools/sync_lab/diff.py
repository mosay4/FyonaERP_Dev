"""Which columns differ between two dumps of the lab (by row id)."""
import json
import sys

a, b = (json.load(open(p, encoding="utf-8")) for p in sys.argv[1:3])
seen = {}
for table in a:
    key = lambda r: tuple(str(r.get(k)) for k in ("id", "account_id", "command_id", "sequence"))
    x, y = ({key(json.loads(r)): json.loads(r) for r in d[table]} for d in (a, b))
    for k in x.keys() | y.keys():
        if k not in x or k not in y:
            seen.setdefault((table, "only on " + ("second" if k not in x else "first")), []).append(k)
            continue
        for c in x[k].keys() | y[k].keys():
            if x[k].get(c) != y[k].get(c):
                seen.setdefault((table, c), []).append((x[k].get(c), y[k].get(c)))
for (table, col), rows in seen.items():
    print(f"{table}.{col}: {len(rows)} rows, e.g. {rows[:3]}")
