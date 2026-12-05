"""Candidate models. Every model exposes ``fit(X, y, names)`` and
``predict_proba(X) -> P(up)``; NaNs in X are handled per model."""
from __future__ import annotations

import warnings

import numpy as np

warnings.filterwarnings("ignore", module="statsmodels")


def _logistic_1d(score: np.ndarray, y: np.ndarray) -> tuple[float, float]:
    """Fit P(y=1) = sigmoid(a + b*score) (tiny ridge for stability)."""
    import statsmodels.api as sm
    m = ~np.isnan(score) & ~np.isnan(y)
    if m.sum() < 30 or np.std(score[m]) == 0:
        p = float(np.clip(np.nanmean(y), 0.01, 0.99))
        return float(np.log(p / (1 - p))), 0.0
    Xd = sm.add_constant(score[m], has_constant="add")
    try:
        res = sm.GLM(y[m], Xd, family=sm.families.Binomial()).fit_regularized(
            alpha=1e-3, L1_wt=0.0)
        a, b = res.params
    except Exception:  # noqa: BLE001
        p = float(np.clip(np.nanmean(y[m]), 0.01, 0.99))
        a, b = float(np.log(p / (1 - p))), 0.0
    return float(a), float(b)


def _sig(z):
    return 1.0 / (1.0 + np.exp(-np.clip(z, -30, 30)))


class Majority:
    name = "baseline_majority"

    def fit(self, X, y, names):
        self.p = float(np.clip(np.nanmean(y), 0.01, 0.99))
        return self

    def predict_proba(self, X):
        return np.full(len(X), self.p)


class Logit:
    """Ridge logistic regression (statsmodels GLM) on a small, theory-driven
    feature set: momentum, real-yield / USD changes, volatility regime."""
    name = "logistic_regression"
    COLS = ["mom21", "mom63", "mom252", "rsi14", "d_realyield21", "d_usd21",
            "d_breakeven21", "vol_ratio", "dist_ma200"]

    def fit(self, X, y, names):
        import statsmodels.api as sm
        self.idx = [names.index(c) for c in self.COLS if c in names]
        Z = X[:, self.idx]
        self.mu = np.nanmean(Z, axis=0)
        self.sd = np.nanstd(Z, axis=0)
        self.sd[self.sd == 0] = 1
        Z = np.nan_to_num((Z - self.mu) / self.sd)
        m = ~np.isnan(y)
        Xd = sm.add_constant(Z[m], has_constant="add")
        try:
            res = sm.GLM(y[m], Xd, family=sm.families.Binomial()).fit_regularized(alpha=0.01, L1_wt=0.0)
            self.beta = np.asarray(res.params)
        except Exception:  # noqa: BLE001
            p = float(np.clip(np.nanmean(y), 0.01, 0.99))
            self.beta = np.r_[np.log(p / (1 - p)), np.zeros(len(self.idx))]
        return self

    def predict_proba(self, X):
        Z = np.nan_to_num((X[:, self.idx] - self.mu) / self.sd)
        Z = np.clip(Z, -5, 5)
        return _sig(self.beta[0] + Z @ self.beta[1:])


class XGB:
    """Gradient-boosted trees (xgboost native API; shallow, heavily
    regularised; single thread)."""
    name = "xgboost"
    PARAMS = {"objective": "binary:logistic", "max_depth": 2, "eta": 0.03, "subsample": 0.8,
              "colsample_bytree": 0.8, "min_child_weight": 20, "lambda": 5.0, "nthread": 1,
              "tree_method": "hist", "eval_metric": "logloss", "verbosity": 0, "seed": 7}
    ROUNDS = 150

    def fit(self, X, y, names):
        import xgboost as xgb
        m = ~np.isnan(y)
        self.b = xgb.train(self.PARAMS, xgb.DMatrix(X[m], label=y[m]), num_boost_round=self.ROUNDS)
        return self

    def predict_proba(self, X):
        import xgboost as xgb
        return self.b.predict(xgb.DMatrix(X))


class TrendRule:
    """Time-series momentum vote (sign of 1/3/6/12-month returns), mapped to a
    probability with a 2-parameter logistic fitted on the training window."""
    name = "trend_following"
    COLS = ["mom21", "mom63", "mom126", "mom252"]

    def score(self, X, names):
        idx = [names.index(c) for c in self.COLS]
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", RuntimeWarning)
            return np.nanmean(np.sign(X[:, idx]), axis=1)

    def fit(self, X, y, names):
        self.names = names
        self.a, self.b = _logistic_1d(self.score(X, names), y)
        return self

    def predict_proba(self, X):
        s = np.nan_to_num(self.score(X, self.names))
        return _sig(self.a + self.b * s)


class MeanReversion:
    """Fade stretched moves: average of (50 - RSI)/50 and (0.5 - %b)."""
    name = "mean_reversion"

    def score(self, X, names):
        rsi = X[:, names.index("rsi14")]
        pb = X[:, names.index("bb_pctb")]
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", RuntimeWarning)
            return np.nanmean(np.vstack([(50 - rsi) / 50, 0.5 - pb]), axis=0)

    def fit(self, X, y, names):
        self.names = names
        self.a, self.b = _logistic_1d(self.score(X, names), y)
        return self

    def predict_proba(self, X):
        s = np.nan_to_num(self.score(X, self.names))
        return _sig(self.a + self.b * s)


MODELS = [Majority, Logit, XGB, TrendRule, MeanReversion]


class Platt:
    """Platt scaling on logit(p): P = sigmoid(a + b*logit(p))."""

    def __init__(self, a: float = 0.0, b: float = 1.0):
        self.a, self.b = a, b

    @staticmethod
    def _logit(p):
        p = np.clip(p, 1e-4, 1 - 1e-4)
        return np.log(p / (1 - p))

    def fit(self, p, y):
        self.a, self.b = _logistic_1d(self._logit(np.asarray(p, float)), np.asarray(y, float))
        return self

    def __call__(self, p):
        return _sig(self.a + self.b * self._logit(np.asarray(p, float)))
