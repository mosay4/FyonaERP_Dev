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

## A fault it found (12-12), and the proposal

Two devices that sell from the same stock offline can end with different
books: when several operations cross a limit, each device cancels by the
order it looks at the rows, not by the server's order, so what it decides
depends on how the deliveries happened to be grouped. The released phones do
this among themselves too. `proposal/first_in_order.patch` cancels the first
one in server order and looks again; with it on both sides the books were
the same in every run. It changes the phones' rules, so it is not applied:
it needs one release of all editions together.

    PROPOSAL=tools/sync_lab/proposal/first_in_order.patch tools/sync_lab/run.sh

