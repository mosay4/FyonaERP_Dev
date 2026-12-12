# The computer edition on real Windows desktops

* `check_main.dart` — FYONA's own program with the checks as its start: the
  encrypted store with the real Windows vault, and the app's ledger, sync,
  backup and printing tests (`suites.dart`) running inside the built program.
* `package/` — the same programs as MSIX packages, signed with a certificate
  made on the spot. For checks only; nothing here is given to customers.
* `machine.sh` — Windows 10 / 11 Enterprise (Microsoft's evaluation images) in
  a virtual machine, then `guest/guest.ps1` inside it.

Lines marked «finding» report what Windows does; they do not judge it.
The scanners and the printer are virtual: no physical device is involved.
