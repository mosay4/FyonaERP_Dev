"""FYONA Gold Wallet service.

Standalone process (``python -m gold.service --state DIR``): live XAU/USD
ingestion from keyless public sources, history in SQLite, an analysis engine
with honest walk-forward metrics, and a small localhost HTTP API consumed by
the FYONA backend router ``app/api/v1/gold.py``.
"""
__version__ = "1.0.0"
