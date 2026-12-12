# Sync lab: the phone's released code against the computer's

`run.sh` starts the real relay API on a throw-away PostgreSQL, then two
separate processes with their own encrypted stores:

* **phone** — the source of the released phone app (`PHONE_REF`, the commit of
  the Google Play build), untouched; only this test file is copied beside it;
* **computer** — this source, with the computer edition on.

They work online, offline, over the same batch, with lost answers and a
restart, then both must hold the same books. `mirror` runs one fixed list of
work on both sources without a network: the rows must be the same, so the
computer changed no rule of the phone. Not a phone itself: no phone is built.
