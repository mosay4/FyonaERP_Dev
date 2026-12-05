"""Walk-forward (expanding window) evaluation, model selection and calibration.

Protocol per horizon h (trading days):

1. For each test block of ``step`` days starting at ``min_train``, every
   model is fitted on all rows whose label was already known (index + h <
   block start: purged) and predicts the block -> raw OOS probabilities.
2. Calibration is also out-of-sample: Platt scaling fitted only on earlier
   OOS predictions whose labels were known before the block.
3. The OOS period is split in time: the first half SELECTS the model (lowest
   calibrated log-loss), the second half EVALUATES it. Reported metrics are
   from the evaluation half only, so selection does not inflate them.
4. Significance: one-sided binomial test of the hit rate against the
   baseline's hit rate (always predicting the training-majority direction)
   on NON-OVERLAPPING samples (every h-th day), because overlapping h-day
   labels are autocorrelated.
"""
from __future__ import annotations

import math

import numpy as np
from scipy.stats import binomtest

from .models import MODELS, Platt

MIN_CAL = 150


def _logloss(p, y):
    p = np.clip(p, 1e-6, 1 - 1e-6)
    return float(-np.mean(y * np.log(p) + (1 - y) * np.log(1 - p)))


def _brier(p, y):
    return float(np.mean((p - y) ** 2))


def walk_forward(X, y, names, h: int, min_train: int = 500, step: int = 21, models=MODELS) -> dict:
    n = len(y)
    labeled = ~np.isnan(y)
    raw = {M.name: np.full(n, np.nan) for M in models}
    cal = {M.name: np.full(n, np.nan) for M in models}
    base_dir = np.full(n, np.nan)
    base_p = np.full(n, np.nan)
    last_lab = int(np.max(np.where(labeled)[0])) if labeled.any() else -1
    for start in range(min_train, last_lab + 1, step):
        end = min(start + step, last_lab + 1)
        tr = np.arange(0, start - h)
        tr = tr[labeled[tr]]
        if len(tr) < min_train - h - 5:
            continue
        base_dir[start:end] = 1.0 if np.mean(y[tr]) >= 0.5 else 0.0
        base_p[start:end] = np.mean(y[tr])
        for M in models:
            try:
                m = M().fit(X[tr], y[tr], names)
                raw[M.name][start:end] = m.predict_proba(X[start:end])
            except Exception:  # noqa: BLE001 - a model failing is recorded as missing
                continue
            prior = np.arange(min_train, start - h)
            prior = prior[~np.isnan(raw[M.name][prior]) & labeled[prior]]
            if len(prior) >= MIN_CAL:
                pl = Platt().fit(raw[M.name][prior], y[prior])
                cal[M.name][start:end] = pl(raw[M.name][start:end])
    return {"raw": raw, "cal": cal, "base_dir": base_dir, "base_p": base_p}


def metrics(p, y, base_dir, h: int, base_p=None) -> dict:
    m = ~np.isnan(p) & ~np.isnan(y) & ~np.isnan(base_dir)
    idx = np.where(m)[0]
    if len(idx) < 20:
        return {"n": int(len(idx))}
    pp, yy, bb = p[idx], y[idx], base_dir[idx]
    hit = ((pp >= 0.5) == (yy == 1)).astype(float)
    bhit = (bb == yy).astype(float)
    sub = idx[::h] if h > 1 else idx
    sm = np.isin(idx, sub)
    k, n_eff = int(hit[sm].sum()), int(sm.sum())
    b_acc_eff = float(bhit[sm].mean())
    pval = float(binomtest(k, n_eff, min(max(b_acc_eff, 0.01), 0.99), alternative="greater").pvalue)
    conf = np.abs(pp - 0.5)
    buckets = []
    for lo, hi in ((0, 0.05), (0.05, 0.1), (0.1, 0.5)):
        sel = (conf >= lo) & (conf < hi)
        buckets.append({"min_edge": lo, "max_edge": hi, "n": int(sel.sum()),
                        "hit_rate": None if not sel.any() else round(float(hit[sel].mean()), 4)})
    bp = base_p[idx] if base_p is not None else np.full(len(yy), 0.5)
    return {
        "n": int(len(idx)), "n_independent": n_eff,
        "accuracy": round(float(hit.mean()), 4),
        "baseline_accuracy": round(float(bhit.mean()), 4),
        "accuracy_independent": round(k / n_eff, 4) if n_eff else None,
        "baseline_accuracy_independent": round(b_acc_eff, 4),
        "p_value": round(pval, 4),
        "brier": round(_brier(pp, yy), 5),
        "brier_baseline": round(_brier(bp, yy), 5),  # constant = training up-rate
        "log_loss_baseline": round(_logloss(bp, yy), 5),
        "log_loss": round(_logloss(pp, yy), 5),
        "up_rate": round(float(np.mean(yy)), 4),
        "hit_rate_by_edge": buckets,
        "from": None, "to": None,
    }


def evaluate(X, y, names, dates, h: int, min_train: int = 500, step: int = 21) -> dict:
    wf = walk_forward(X, y, names, h, min_train, step)
    labeled = ~np.isnan(y)
    oos = np.where(~np.isnan(wf["base_dir"]) & labeled)[0]
    if len(oos) < 100:
        return {"error": "not_enough_history", "n_oos": int(len(oos))}
    mid = oos[len(oos) // 2]
    sel_mask = np.zeros(len(y), bool)
    sel_mask[oos[oos < mid]] = True
    ev_mask = np.zeros(len(y), bool)
    ev_mask[oos[oos >= mid]] = True

    def masked(a, mask):
        out = a.copy()
        out[~mask] = np.nan
        return out

    per_model, scores = {}, {}
    for name in wf["raw"]:
        pc = wf["cal"][name]
        s_sel = metrics(masked(pc, sel_mask), y, wf["base_dir"], h, wf["base_p"])
        s_ev = metrics(masked(pc, ev_mask), y, wf["base_dir"], h, wf["base_p"])
        s_raw = metrics(masked(wf["raw"][name], ev_mask), y, wf["base_dir"], h, wf["base_p"])
        per_model[name] = {"selection": s_sel, "evaluation": s_ev, "evaluation_uncalibrated": s_raw}
        if "log_loss" in s_sel:
            scores[name] = s_sel["log_loss"]
    chosen = min(scores, key=scores.get) if scores else "baseline_majority"
    ev_idx = np.where(ev_mask)[0]
    sel_idx = np.where(sel_mask)[0]
    for name in per_model:
        for part, ix in (("selection", sel_idx), ("evaluation", ev_idx), ("evaluation_uncalibrated", ev_idx)):
            if len(ix):
                per_model[name][part]["from"] = dates[ix[0]]
                per_model[name][part]["to"] = dates[ix[-1]]
    # calibrator for live use: fitted on all OOS raw predictions of the chosen model
    raw = wf["raw"][chosen]
    m = ~np.isnan(raw) & labeled
    platt = Platt().fit(raw[m], y[m]) if m.sum() >= MIN_CAL else Platt()
    return {"chosen": chosen, "models": per_model, "platt": [platt.a, platt.b],
            "oos_from": dates[oos[0]], "oos_to": dates[oos[-1]], "n_oos": int(len(oos)),
            "_wf": wf}


def significant(ev: dict, alpha: float = 0.05) -> bool:
    e = ev.get("models", {}).get(ev.get("chosen"), {}).get("evaluation", {})
    return (ev.get("chosen") != "baseline_majority" and e.get("p_value") is not None
            and e["p_value"] < alpha and e.get("accuracy", 0) > e.get("baseline_accuracy", 1)
            and not math.isnan(e["p_value"]))
