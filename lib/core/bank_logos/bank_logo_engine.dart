// FYONA Bank Logo Engine — the device side (owner, 01-12).
//
//  * A bank / wallet gets its official logo by itself, right after it is
//    created — never delaying the creation: local directory first (instant,
//    offline), the server's verified logo cache next, discovery last.
//  * Doubt → no logo (default icon). A wrong logo is worse than none.
//  * What the user chose wins forever: a picture from the device, an
//    institution picked by hand, or «no picture» — the engine never replaces
//    it automatically.
//  * Logos and pictures live on the device (offline), once per content
//    (sha-256 file names); a business choice reaches the branch's other
//    devices through the existing media relay (bank_appearance_relay.dart).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'bank_matcher.dart';

/// What a bank looks like in one scope (personal user / business branch).
class BankAppearance {
  /// auto: the engine's verified institution · custom: a picture from the
  /// device · none: the user removed the picture (default icon).
  final String mode;
  final String? institutionId;

  /// sha-256 of the custom picture file.
  final String? file;

  /// Last change (ms since epoch): the newest wins between devices.
  final int at;

  /// True when a person chose it (picked an institution by hand).
  final bool manual;

  const BankAppearance({
    required this.mode,
    this.institutionId,
    this.file,
    required this.at,
    this.manual = false,
  });

  bool get isCustom => mode == 'custom';
  bool get isNone => mode == 'none';

  Map<String, dynamic> toJson() => {
        'm': mode,
        if (institutionId != null) 'i': institutionId,
        if (file != null) 'f': file,
        't': at,
        if (manual) 'h': 1,
      };

  static BankAppearance? fromJson(Object? j) {
    if (j is! Map) return null;
    final m = '${j['m'] ?? ''}';
    if (!const {'auto', 'custom', 'none'}.contains(m)) return null;
    return BankAppearance(
      mode: m,
      institutionId: j['i'] as String?,
      file: j['f'] as String?,
      at: (j['t'] as num?)?.toInt() ?? 0,
      manual: j['h'] == 1,
    );
  }
}

/// The server side (verified logos + lookup). Injected for tests.
abstract class BankLogoRemote {
  /// The verified logo PNG, or null when the server has none (404).
  /// Throws when offline (nothing is remembered then).
  Future<Uint8List?> logo(String institutionId);

  /// `{institution: {...}|null, confidence, candidates: [...]}`.
  Future<Map<String, dynamic>> lookup(String query, {String? country, bool discover = true});
}

class BankLogoEngine extends ChangeNotifier {
  BankLogoEngine({
    BankLogoRemote? remote,
    Future<Directory> Function()? filesRoot,
    Future<String> Function(String)? loadAsset,
    DateTime Function()? clock,
  })  : _remote = remote,
        _filesRoot = filesRoot ?? _defaultRoot,
        _loadAsset = loadAsset ?? rootBundle.loadString,
        _clock = clock ?? DateTime.now;

  static BankLogoEngine? _instance;
  static BankLogoEngine get instance => _instance ??= BankLogoEngine();

  /// Tests / app start: replace the shared engine.
  static set instance(BankLogoEngine e) => _instance = e;

  BankLogoRemote? _remote;
  set remote(BankLogoRemote? r) => _remote = r;

  final Future<Directory> Function() _filesRoot;
  final Future<String> Function(String) _loadAsset;
  final DateTime Function() _clock;

  /// Called after a change made on THIS device (business relay).
  void Function(String scope, String bankName, BankAppearance appearance, Uint8List? picture)?
      onLocalChange;

  static const _kAppearance = 'bank_appearance_v1';
  // v2: forget the «no logo» answers given while the server could not reach
  // the logo sources (01-12); logo files stay on disk.
  static const _kIndex = 'bank_logo_index_v2';
  static const _kExtra = 'bank_directory_extra_v1';
  static const _kMiss = 'bank_logo_miss_v2';
  static const retryNone = Duration(days: 7);
  static const retryMiss = Duration(days: 3);

  /// A logo file is asked again after this (banks change seasonal icons);
  /// the old one stays on screen until the new one arrives.
  static const refreshLogo = Duration(days: 30);

  /// Logos the app ships (the owner's own payment-page pictures).
  static const builtIn = {
    'ye-al-kuraimi-islamic-microfinance-bank': 'assets/images/banks/kuraimi.jpg',
    'ye-jaib': 'assets/images/banks/jeep.jpg',
    'ye-al-qutaibi-islamic-microfinance-bank': 'assets/images/banks/qutaibi.jpg',
    'sy-sham-cash': 'assets/images/banks/shamcash.jpg',
  };

  static Future<Directory> _defaultRoot() async {
    try {
      return Directory('${(await getApplicationSupportDirectory()).path}/bank_logos');
    } catch (_) {
      return Directory('${Directory.systemTemp.path}/fyona-bank-logos');
    }
  }

  // ── state ──
  bool _ready = false;
  Future<void>? _loading;
  final Map<String, BankAppearance> _appearance = {};
  final Map<String, Map<String, dynamic>> _index = {}; // inst → {s: sha?, t: ms}
  final Map<String, int> _miss = {}; // key → ms
  final List<BankInstitution> _directory = [];
  final List<BankInstitution> _extra = [];
  Directory? _root;
  final Map<String, Future<void>> _inflight = {};

  Set<String> countryHints = const {};

  bool get ready => _ready;

  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    try {
      final raw = jsonDecode(await _loadAsset('assets/banks/bank_directory.json')) as Map;
      for (final j in (raw['institutions'] as List).whereType<Map>()) {
        final id = '${j['id']}';
        _directory.add(BankInstitution.fromJson(Map<String, dynamic>.from(j), asset: builtIn[id]));
      }
    } catch (_) {}
    final sp = await SharedPreferences.getInstance();
    _decodeInto(sp.getString(_kAppearance), (k, v) {
      final a = BankAppearance.fromJson(v);
      if (a != null) _appearance[k] = a;
    });
    _decodeInto(sp.getString(_kIndex), (k, v) {
      if (v is Map) _index[k] = Map<String, dynamic>.from(v);
    });
    _decodeInto(sp.getString(_kMiss), (k, v) {
      if (v is num) _miss[k] = v.toInt();
    });
    try {
      for (final j in (jsonDecode(sp.getString(_kExtra) ?? '[]') as List).whereType<Map>()) {
        _extra.add(BankInstitution.fromJson(Map<String, dynamic>.from(j)));
      }
    } catch (_) {}
    _root = await _filesRoot();
    _ready = true;
    notifyListeners();
  }

  static void _decodeInto(String? raw, void Function(String, Object?) put) {
    if (raw == null) return;
    try {
      (jsonDecode(raw) as Map).forEach((k, v) => put('$k', v));
    } catch (_) {}
  }

  Future<void> _save() async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString(_kAppearance,
        jsonEncode({for (final e in _appearance.entries) e.key: e.value.toJson()}));
    await sp.setString(_kIndex, jsonEncode(_index));
    await sp.setString(_kMiss, jsonEncode(_miss));
    await sp.setString(_kExtra, jsonEncode([for (final e in _extra) e.toJson()]));
  }

  // ── keys & lookups ──

  static String keyOf(String scope, String bankName) =>
      '$scope|${BankMatcher.norm(bankName)}';

  Iterable<BankInstitution> get institutions => _directory.followedBy(_extra);

  BankInstitution? institution(String? id) {
    if (id == null) return null;
    for (final e in institutions) {
      if (e.id == id) return e;
    }
    return null;
  }

  BankAppearance? appearanceOf(String scope, String bankName) =>
      _appearance[keyOf(scope, bankName)];

  File? _file(String? sha) =>
      sha == null || _root == null ? null : File('${_root!.path}/$sha.png');

  /// What to draw for this bank right now (null → the default icon).
  /// Synchronous and cheap: safe inside build().
  BankLogoImage? imageOf(String scope, String bankName) {
    final a = _appearance[keyOf(scope, bankName)];
    if (a == null || a.isNone) return null;
    if (a.isCustom) {
      final f = _file(a.file);
      return f != null && f.existsSync() ? BankLogoImage.file(f) : null;
    }
    final inst = institution(a.institutionId);
    if (inst?.asset != null) return BankLogoImage.asset(inst!.asset!);
    final sha = _index[a.institutionId]?['s'] as String?;
    final f = _file(sha);
    return f != null && f.existsSync() ? BankLogoImage.file(f) : null;
  }

  /// Local match (instant, offline).
  BankMatch matchLocal(String bankName, {Set<String> countries = const {}}) =>
      BankMatcher.match(bankName, institutions, countries: {...countryHints, ...countries});

  // ── automatic logo (never blocks the caller) ──

  /// Gives [bankName] its official logo when it has no appearance yet.
  /// Screens call this: it is LOCAL ONLY (instant, offline, no request) —
  /// whatever needs the server waits in a small queue that the app's
  /// background check drains while online ([drainRemote]). Deduplicated.
  void ensure(String scope, String bankName, {Set<String> countries = const {}}) {
    final key = keyOf(scope, bankName);
    if (_inflight.containsKey(key)) return;
    final f = _ensure(scope, bankName, countries, remote: false)
        .whenComplete(() {
          _inflight.remove(key);
        });
    _inflight[key] = f;
  }

  /// Banks waiting for the server: key → (scope, name, countries).
  final Map<String, (String, String, Set<String>)> _wanted = {};

  /// Background (online): lookups and logo files for what the screens
  /// asked, a few per call so it never floods the network.
  Future<void> drainRemote({int max = 4}) async {
    if (_remote == null || _wanted.isEmpty) return;
    final batch = _wanted.entries.take(max).toList();
    for (final e in batch) {
      _wanted.remove(e.key);
      final (scope, name, countries) = e.value;
      await ensureNow(scope, name, countries: countries);
    }
  }

  /// [ensure] with the server too, awaitable (background drain, tests).
  Future<void> ensureNow(String scope, String bankName, {Set<String> countries = const {}}) {
    final key = keyOf(scope, bankName);
    return _inflight[key] ??=
        _ensure(scope, bankName, countries).whenComplete(() {
          _inflight.remove(key);
        });
  }

  Future<void> _ensure(String scope, String bankName, Set<String> countries,
      {bool remote = true}) async {
    await load();
    final key = keyOf(scope, bankName);
    if (BankMatcher.isGeneric(bankName)) return;
    var a = _appearance[key];
    if (a == null) {
      final now = _clock().millisecondsSinceEpoch;
      final m = matchLocal(bankName, countries: countries);
      var inst = m.institution;
      if (inst == null) {
        final missAt = _miss[key];
        if (missAt != null && now - missAt < retryMiss.inMilliseconds) return;
        if (!remote) {
          _wanted[key] = (scope, bankName, countries);
          return;
        }
        inst = await _lookupRemote(bankName, countries);
        if (inst == null) {
          _miss[key] = now;
          await _save();
          return;
        }
      }
      // The user may have chosen something while we were looking.
      if (_appearance[key] != null) return;
      a = BankAppearance(mode: 'auto', institutionId: inst.id, at: now);
      _appearance[key] = a;
      _miss.remove(key);
      await _save();
      notifyListeners();
    }
    if (a.mode == 'auto' && a.institutionId != null) {
      if (!remote) {
        if (_needsLogo(a.institutionId!)) _wanted[key] = (scope, bankName, countries);
        return;
      }
      await _fetchLogo(a.institutionId!);
    }
  }

  /// No logo file yet, and not a recent «verified: none».
  bool _needsLogo(String instId) {
    if (institution(instId)?.asset != null) return false;
    final row = _index[instId];
    if (row == null) return true;
    final sha = row['s'] as String?;
    final t = (row['t'] as num?)?.toInt() ?? 0;
    final age = _clock().millisecondsSinceEpoch - t;
    if (sha != null) {
      return !(_file(sha)?.existsSync() ?? false) || age >= refreshLogo.inMilliseconds;
    }
    return age >= retryNone.inMilliseconds;
  }

  Future<BankInstitution?> _lookupRemote(String bankName, Set<String> countries) async {
    final remote = _remote;
    if (remote == null) return null;
    try {
      final hints = {...countries, ...countryHints};
      final r = await remote.lookup(bankName, country: hints.length == 1 ? hints.first : null);
      final j = r['institution'];
      final conf = (r['confidence'] as num?)?.toDouble() ?? 0;
      if (j is! Map || conf < 0.86) return null;
      final inst = BankInstitution.fromJson(Map<String, dynamic>.from(j));
      final known = institution(inst.id);
      if (known != null) return known;
      _extra.add(inst); // enrich: the next match is local
      return inst;
    } catch (_) {
      return null; // offline: tried again later
    }
  }

  /// [force]: the user asked (search / pick) — an earlier «no logo» does
  /// not stop the request.
  Future<void> _fetchLogo(String instId, {bool force = false}) async {
    final inst = institution(instId);
    if (inst?.asset != null) return;
    final now = _clock().millisecondsSinceEpoch;
    final row = _index[instId];
    if (row != null && !(force && row['s'] == null)) {
      final sha = row['s'] as String?;
      final t = (row['t'] as num?)?.toInt() ?? 0;
      if (sha != null && (_file(sha)?.existsSync() ?? false) && now - t < refreshLogo.inMilliseconds) {
        return;
      }
      if (sha == null && now - t < retryNone.inMilliseconds) return;
    }
    final remote = _remote;
    if (remote == null) return;
    final key = 'logo:$instId';
    if (_inflight.containsKey(key)) return _inflight[key];
    final f = () async {
      Uint8List? png;
      try {
        png = await remote.logo(instId);
      } catch (_) {
        return; // offline: nothing remembered, tried again later
      }
      String? sha;
      if (png != null && png.isNotEmpty) sha = await _writeFile(png);
      // A refresh that finds nothing keeps the verified logo already here.
      sha ??= _index[instId]?['s'] as String?;
      _index[instId] = {'s': sha, 't': now};
      await _save();
      notifyListeners();
    }();
    _inflight[key] = f;
    try {
      await f;
    } finally {
      _inflight.remove(key);
    }
  }

  Future<String> _writeFile(Uint8List bytes) async {
    await load();
    final sha = sha256.convert(bytes).toString();
    final file = _file(sha)!;
    if (!file.existsSync() || file.lengthSync() != bytes.length) {
      await file.parent.create(recursive: true);
      final tmp = File('${file.path}.part');
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(file.path);
    }
    return sha;
  }

  // ── what the user chooses (always wins) ──

  /// A picture from the device: squared, ≤256 px, compressed.
  Future<void> setPicture(String scope, String bankName, Uint8List picked) async {
    await load();
    final bytes = await compute(squarePicture, picked);
    if (bytes == null) throw const FormatException('not an image');
    final sha = await _writeFile(bytes);
    await _set(scope, bankName,
        BankAppearance(mode: 'custom', file: sha, at: _clock().millisecondsSinceEpoch),
        picture: bytes);
  }

  /// An institution picked by hand from «re-search». Applied only when its
  /// logo is really here (owner, 01-12: «تم اعتماد الشعار» was shown while
  /// nothing changed). Returns false — and changes nothing — otherwise.
  Future<bool> setInstitution(String scope, String bankName, BankInstitution inst) async {
    await load();
    if (institution(inst.id) == null) _extra.add(inst);
    if (inst.asset == null) {
      await _fetchLogo(inst.id, force: true);
      final f = _file(_index[inst.id]?['s'] as String?);
      if (f == null || !f.existsSync()) return false;
    }
    await _set(
        scope,
        bankName,
        BankAppearance(
            mode: 'auto', institutionId: inst.id, at: _clock().millisecondsSinceEpoch, manual: true));
    return true;
  }

  /// «Delete the picture»: back to the bank's original icon, and the engine
  /// never puts a logo back by itself.
  Future<void> removePicture(String scope, String bankName) async {
    await load();
    await _set(scope, bankName,
        BankAppearance(mode: 'none', at: _clock().millisecondsSinceEpoch));
  }

  /// The bank was renamed: its look follows it.
  Future<void> rename(String scope, String oldName, String newName) async {
    await load();
    final a = _appearance.remove(keyOf(scope, oldName));
    _miss.remove(keyOf(scope, oldName));
    if (a == null) {
      await _save();
      notifyListeners();
      return;
    }
    await _set(scope, newName,
        BankAppearance(
            mode: a.mode,
            institutionId: a.institutionId,
            file: a.file,
            at: _clock().millisecondsSinceEpoch,
            manual: a.manual),
        picture: a.isCustom ? await _readFile(a.file) : null);
  }

  Future<Uint8List?> _readFile(String? sha) async {
    final f = _file(sha);
    return f != null && f.existsSync() ? f.readAsBytes() : null;
  }

  Future<void> _set(String scope, String bankName, BankAppearance a,
      {Uint8List? picture}) async {
    final key = keyOf(scope, bankName);
    _appearance[key] = a;
    _miss.remove(key);
    await _save();
    notifyListeners();
    onLocalChange?.call(scope, bankName, a, picture);
  }

  /// A change made on another device of the branch. Older than ours → kept
  /// ours (the newest choice wins everywhere).
  Future<bool> applyRemote(String scope, String bankName, BankAppearance a,
      {Uint8List? picture, BankInstitution? inst}) async {
    await load();
    final key = keyOf(scope, bankName);
    final mine = _appearance[key];
    if (mine != null && mine.at >= a.at) return false;
    var applied = a;
    if (a.isCustom) {
      if (picture == null) return false;
      applied = BankAppearance(mode: 'custom', file: await _writeFile(picture), at: a.at);
    }
    if (inst != null && institution(inst.id) == null) _extra.add(inst);
    _appearance[key] = applied;
    _miss.remove(key);
    await _save();
    notifyListeners();
    if (applied.mode == 'auto' && applied.institutionId != null) {
      unawaited(_fetchLogo(applied.institutionId!));
    }
    return true;
  }

  /// «Search the official logo again»: local candidates + the server's.
  Future<List<(BankInstitution, double)>> search(String query,
      {Set<String> countries = const {}}) async {
    await load();
    final out = <String, (BankInstitution, double)>{};
    if (!BankMatcher.isGeneric(query)) {
      for (final c in matchLocal(query, countries: countries).candidates) {
        out[c.$1.id] = c;
      }
    }
    final remote = _remote;
    if (remote != null && query.trim().isNotEmpty) {
      try {
        final r = await remote.lookup(query);
        final list = [
          if (r['institution'] is Map) {...(r['institution'] as Map), 'score': r['confidence']},
          ...(r['candidates'] as List? ?? const []),
        ];
        for (final j in list.whereType<Map>()) {
          final inst = BankInstitution.fromJson(Map<String, dynamic>.from(j));
          final s = (j['score'] as num?)?.toDouble() ?? 0;
          final known = institution(inst.id) ?? inst;
          if (!out.containsKey(known.id) || out[known.id]!.$2 < s) out[known.id] = (known, s);
        }
      } catch (_) {}
    }
    final list = out.values.toList()..sort((a, b) => b.$2.compareTo(a.$2));
    return list.take(8).toList();
  }

  /// A candidate's logo for the search list (fetched once, then cached).
  Future<BankLogoImage?> logoOf(BankInstitution inst) async {
    await load();
    if (inst.asset != null) return BankLogoImage.asset(inst.asset!);
    await _fetchLogo(inst.id, force: true);
    final f = _file(_index[inst.id]?['s'] as String?);
    return f != null && f.existsSync() ? BankLogoImage.file(f) : null;
  }

  @visibleForTesting
  Future<void> resetForTest() async {
    _appearance.clear();
    _index.clear();
    _miss.clear();
    _extra.clear();
    await _save();
  }
}

/// A picture to draw: a file on the device or an image shipped with the app.
class BankLogoImage {
  final File? file;
  final String? asset;
  const BankLogoImage.file(File this.file) : asset = null;
  const BankLogoImage.asset(String this.asset) : file = null;
}

/// Center-square, ≤256 px; PNG when transparent, JPEG otherwise (small).
Uint8List? squarePicture(Uint8List raw) {
  img.Image? im;
  try {
    im = img.decodeImage(raw);
  } catch (_) {
    return null; // not a picture (the decoder throws on some garbage)
  }
  if (im == null || im.width < 16 || im.height < 16) return null;
  final side = im.width < im.height ? im.width : im.height;
  var sq = img.copyCrop(im,
      x: (im.width - side) ~/ 2, y: (im.height - side) ~/ 2, width: side, height: side);
  if (side > 256) sq = img.copyResize(sq, width: 256, height: 256, interpolation: img.Interpolation.average);
  final alpha = sq.hasAlpha;
  return Uint8List.fromList(alpha ? img.encodePng(sq, level: 6) : img.encodeJpg(sq, quality: 86));
}
