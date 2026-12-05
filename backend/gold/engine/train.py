"""Daily retrain: ``python -m gold.engine.train --state DIR``.

Run by the service in a separate, niced process. Writes
``<state>/models.pkl`` and the JSON backtest report (kv ``backtest``).
"""
from __future__ import annotations

import argparse
import json
import os
import time
from pathlib import Path

from ..store import Store
from . import analysis


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--state", required=True)
    ap.add_argument("--nice", type=int, default=10)
    ap.add_argument("--print", action="store_true", help="print the backtest report")
    a = ap.parse_args(argv)
    if a.nice:
        try:
            os.nice(a.nice)
        except OSError:
            pass
    store = Store.in_state(a.state)
    rows, macro = analysis.load_inputs(store)
    t0 = time.time()
    trained = analysis.train(rows, macro)
    trained["train_seconds"] = round(time.time() - t0, 1)
    analysis.save(trained, Path(a.state) / "models.pkl")
    rep = analysis.report(trained)
    store.put("backtest", rep)
    if a.print:
        print(json.dumps(rep, indent=1))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
