/// Gold Wallet switch (owner, 06-12-2026): the feature is PARKED — hidden and
/// stopped everywhere in the app, but every file under lib/features/gold is
/// kept so it can come back later from the same code.
///
/// It is a compile-time constant, so with it off the compiler drops every
/// guarded call (no menu item, no route, no alerts, no background work, no
/// Sara tools) and the gold code adds nothing to start-up or memory.
///
/// To bring it back: build with `--dart-define=FYONA_GOLD=true` (and set
/// `GOLD_FEATURE_ENABLED=true` on the API + start fyona-gold.service and
/// fyona-gold-publish.timer on the server).
const bool kGoldFeatureEnabled = bool.fromEnvironment('FYONA_GOLD');
