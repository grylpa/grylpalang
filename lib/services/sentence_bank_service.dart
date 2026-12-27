import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:yaml/yaml.dart';

import '../models/sentence_bank.dart';
import '../models/word_list.dart';
import 'ai_service.dart';

/// Builds the daily-quota message with the reset time (midnight US-Pacific, the
/// Gemini free-tier reset) expressed in the device's local timezone.
String _dailyQuotaMessage() {
  try {
    final la = tz.getLocation('America/Los_Angeles');
    final nowLa = tz.TZDateTime.now(la);
    final local = tz.TZDateTime(la, nowLa.year, nowLa.month, nowLa.day + 1).toLocal();
    final now = DateTime.now();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    final dayDiff = DateTime(
      local.year,
      local.month,
      local.day,
    ).difference(DateTime(now.year, now.month, now.day)).inDays;
    final when = dayDiff <= 0 ? ' today' : (dayDiff == 1 ? ' tomorrow' : '');
    return 'Daily Gemini quota reached — resets around $hh:$mm$when.';
  } catch (_) {
    return 'Daily Gemini quota reached — try again later.';
  }
}

/// A translation failure with a user-readable [message]. [daily] marks the
/// free-tier daily-quota exhaustion, where retrying further chunks is pointless.
class TranslationException implements Exception {
  final String message;
  final bool daily;
  TranslationException(this.message, {this.daily = false});
  @override
  String toString() => message;
}

/// Turns a failed Gemini response into a message that means something to a user.
TranslationException _translationError(int status, String body) {
  if (status == 429) {
    final daily = AiService.isDailyQuota(body);
    return TranslationException(
      daily ? _dailyQuotaMessage() : 'Gemini is busy right now — wait a moment and try again.',
      daily: daily,
    );
  }
  return TranslationException('Translation failed — please try again later.');
}

/// Loads, parses, and manages translations for the Sentence Bank.
class SentenceBankService {
  static const String _kAssetPath = 'assets/sentence_bank.yaml';
  static const String _kTranslationCacheKey = 'sentenceBankTranslations';
  // Parallel map (same keys as the translation cache) recording which Gemini
  // model produced each translation, so we can later upgrade ones done by the
  // weaker fallback model. Stored separately to avoid changing the translation
  // cache's flat String→String shape.
  static const String _kTranslationModelsKey = 'sentenceBankTranslationModels';
  static const String _kCachedYamlKey = 'sentenceBankCachedYaml';

  /// Whether the translation recorded under [modelVersion] should be redone by
  /// the current engine's primary model.
  ///
  /// Four things count as weak, and two of them were previously unreachable —
  /// entries nothing in the app could ever repair:
  ///
  ///  * **No tag at all**, which predates model tracking.
  ///  * **An empty tag.** Both AI write paths record `model ?? ''`, so every
  ///    reply that carried no `modelVersion` stored `''` — and the old rule
  ///    (`!= null && contains('lite')`) read that as *non*-weak. An entry of
  ///    unknown provenance was therefore pinned permanently, which is strictly
  ///    worse than carrying no tag, where the identical unknown is a candidate.
  ///    `''` is now the weakest value there is, so those entries repair
  ///    themselves on the next look-ahead pass.
  ///  * **Any Lite**, in any generation. Matched on the *name* rather than on
  ///    the chain, so a Lite left behind by a previous engine stays repairable
  ///    after a switch. Since 2026-12-27 no chain contains a Lite at all (see
  ///    [AiEngine.models]), which makes this rule **purely historical and still
  ///    necessary**: nothing new can be written by one, and every translation an
  ///    older build cached from one is exactly what wants repairing — that bar
  ///    went up because a Lite was caught splicing a Latin letter into a Greek
  ///    word, and those entries are still sitting in the cache.
  ///  * **A non-primary link of the live chain** — which is the fallback that
  ///    actually produces most of them, and the reason this rule was worth
  ///    revisiting. The 3.x chain is 3.8-flash → 3.6-flash, so a 429 on 3.8
  ///    yields `gemini-3.6-flash`: no "lite" anywhere in the name, hence frozen
  ///    for good under the old rule. The upgrader exists to repair
  ///    what a fallback wrote and was missing the common case — and the more
  ///    often the primary is rate-limited, the more of the cache it missed.
  ///
  /// A model belonging to *another* engine's chain is deliberately **not** weak.
  /// It is not evidence that a fallback happened, and treating it as such would
  /// make every engine switch re-translate the entire bank. [_seededModelTag] is
  /// not weak either: those pairs are authoritative and never came from the AI.
  static bool isWeakModel(String? modelVersion) {
    if (modelVersion == null) return true;
    final m = modelVersion.trim().toLowerCase();
    if (m.isEmpty) return true;
    if (m == _seededModelTag) return false;

    final chain = [for (final e in AiService.engine.models) e.trim().toLowerCase()];
    // The primary's own output is never a candidate — upgrading it would mean
    // asking the same model for the same sentence forever. Tested before the
    // name below so that a chain which ever led with a Lite could not loop.
    if (chain.isNotEmpty && _sameModel(m, chain.first)) return false;
    if (m.contains('lite')) return true;
    return chain.skip(1).any((link) => _sameModel(m, link));
  }

  /// Whether the recorded tag [recorded] names the model [modelId].
  ///
  /// Loose, but in one direction and only over a build suffix: the tag comes
  /// from the *response*, which may pin a build the request's id did not name
  /// (`…-flash` answered by `…-flash-001`), so an exact match would miss. The
  /// extension has to look like a build — digits and dots — because `-lite`
  /// extends a *sibling* id rather than naming the same model, and accepting it
  /// here would hide the weakest link in the chain behind the strongest.
  static bool _sameModel(String recorded, String modelId) {
    final id = modelId.trim().toLowerCase();
    if (id.isEmpty) return false;
    if (recorded == id) return true;
    if (!recorded.startsWith(id)) return false;
    return RegExp(r'^[-_.][\d.]+$').hasMatch(recorded.substring(id.length));
  }

  final SharedPreferencesAsync _prefs;

  SentenceBankService(this._prefs);

  // ── Loading ──────────────────────────────────────────────────────────────

  /// Load the sentence bank. With no [url] the bundled local asset is used.
  /// With a [url], the cloud file is fetched (and cached) and combined with the
  /// local asset according to the cloud's `override_local` flag:
  ///   • `override_local: 1` → the cloud file completely replaces the local one.
  ///   • `override_local: 0` (or absent → falls back to the local value) → the
  ///     cloud file is appended onto the local one (subjects merged, sentences
  ///     unioned).
  /// For every scalar setting (language, timings, …): the cloud value wins when
  /// present, otherwise the local value is kept. (The Settings screen still
  /// overrides everything at the tab level via its override fields.)
  /// Loads the bank: the bundled asset, optionally merged with the cloud file,
  /// then every device file, then the word lists generated for [targetLang].
  ///
  /// [targetLang] is what makes the word lists appear, and it is a parameter
  /// rather than a read of `AppSettings` because the store is keyed per target
  /// language. Left empty, no word list is merged — which is the honest answer
  /// when the caller cannot say which language's lists it wants, not a default
  /// worth guessing at.
  Future<SentenceBank> loadBank({String url = '', String targetLang = ''}) async {
    final localYaml = await rootBundle.loadString(_kAssetPath);
    final localParsed = loadYaml(localYaml);
    final localMap = (localParsed is Map) ? _toPlainMap(localParsed) : <String, dynamic>{};

    // Base = bundled asset, optionally merged with (or replaced by) a cloud file.
    Map<String, dynamic> baseMap = localMap;

    if (url.trim().isNotEmpty) {
      final cloudYaml = await _fetchFromUrl(url.trim());
      // If the fetch failed and _fetchFromUrl fell back to the bundled asset,
      // there's nothing to merge — using it as "cloud" would duplicate everything.
      if (cloudYaml != localYaml) {
        // A bad cloud file must never brick the Sentence Bank — fall back to the
        // bundled bank and surface a warning (shown as a snackbar by the tab)
        // instead of throwing a fatal load error.
        try {
          final cloudParsed = loadYaml(cloudYaml);
          if (cloudParsed is! Map) {
            lastFetchWarning = 'Sentence bank file is not valid YAML — using built-in bank.';
          } else {
            final cloudMap = _toPlainMap(cloudParsed);
            // override_local: cloud value if present, else local value (default 0).
            final overrideRaw = cloudMap.containsKey('override_local')
                ? cloudMap['override_local']
                : localMap['override_local'];
            baseMap = _truthy(overrideRaw) ? cloudMap : _mergeBankMaps(localMap, cloudMap);
          }
        } catch (e) {
          lastFetchWarning = 'Sentence bank error (${_shortError(e)}) — using built-in bank.';
        }
      }
    }

    // Merge any files the user loaded from their device on top of the base bank
    // (their subjects appear in the picker; same-named subjects union sentences).
    for (final d in await loadDeviceFiles()) {
      baseMap = _mergeBankMaps(baseMap, d.map);
    }

    // Then the word lists, which are merged here rather than injected by a tab
    // (the way "Active words" is) for one reason: Listen calls this method too,
    // so a subject added in the tab alone would be invisible to the mode half
    // the material is generated for.
    baseMap = await _mergeWordLists(baseMap, targetLang);

    return SentenceBank.fromYaml(baseMap);
  }

  /// Trims a YamlException to its first line (e.g. the "line N, column M …"
  /// message) so the snackbar stays readable.
  static String _shortError(Object e) => e.toString().split('\n').first.trim();

  static bool _truthy(dynamic v) =>
      v == 1 || v == true || (v is String && (v.trim() == '1' || v.trim().toLowerCase() == 'true'));

  /// Recursively converts a (possibly immutable Yaml*) structure into plain,
  /// mutable Dart maps/lists with String keys.
  static Map<String, dynamic> _toPlainMap(Map src) => {
    for (final e in src.entries) e.key.toString(): _toPlainValue(e.value),
  };

  static dynamic _toPlainValue(dynamic v) {
    if (v is Map) return _toPlainMap(v);
    if (v is List) return [for (final e in v) _toPlainValue(e)];
    return v;
  }

  /// Combines [local] and [cloud] bank maps: scalar keys take the cloud value
  /// when present (else local); `subjects` are merged name-by-name (same-named
  /// leaf subjects union their sentences, meta subjects union their includes).
  static Map<String, dynamic> _mergeBankMaps(Map<String, dynamic> local, Map<String, dynamic> cloud) {
    final out = <String, dynamic>{};
    final scalarKeys = {...local.keys, ...cloud.keys}..remove('subjects');
    for (final k in scalarKeys) {
      out[k] = cloud.containsKey(k) ? cloud[k] : local[k];
    }
    final localSubs = (local['subjects'] is Map) ? (local['subjects'] as Map).cast<String, dynamic>() : const {};
    final cloudSubs = (cloud['subjects'] is Map) ? (cloud['subjects'] as Map).cast<String, dynamic>() : const {};
    final mergedSubs = <String, dynamic>{...localSubs};
    for (final e in cloudSubs.entries) {
      mergedSubs[e.key] = mergedSubs.containsKey(e.key) ? _mergeSubject(mergedSubs[e.key], e.value) : e.value;
    }
    out['subjects'] = mergedSubs;
    return out;
  }

  static dynamic _mergeSubject(dynamic local, dynamic cloud) {
    if (local is! Map || cloud is! Map) return cloud;
    List unionLists(String key) {
      final seen = <String>{};
      final merged = <dynamic>[];
      for (final s in [...((local[key] as List?) ?? const []), ...((cloud[key] as List?) ?? const [])]) {
        final asKey = s?.toString() ?? '';
        if (asKey.trim().isEmpty || !seen.add(asKey)) continue;
        merged.add(s);
      }
      return merged;
    }

    if (local.containsKey('sentences') && cloud.containsKey('sentences')) {
      return {'sentences': unionLists('sentences')};
    }
    if (local.containsKey('includes') && cloud.containsKey('includes')) {
      return {'includes': unionLists('includes')};
    }
    // Mismatched shapes (leaf vs meta) — the cloud definition wins.
    return cloud;
  }

  /// Non-null if the last [_fetchFromUrl] call fell back to cache or asset.
  String? lastFetchWarning;

  /// Normalizes common GitHub URLs into a fetchable *raw* URL:
  ///  - A Gist **page** URL (`gist.github.com/USER/ID`) → its raw endpoint
  ///    (`gist.githubusercontent.com/USER/ID/raw`). Fetching the page URL would
  ///    download HTML, not the file.
  ///  - A `github.com/.../blob/...` page URL → `raw.githubusercontent.com/...`.
  ///  - Strips the commit hash from raw Gist URLs so we always get the latest.
  static String _normalizeUrl(String url) {
    final u = url.trim();

    // Gist page → raw. Captures an optional "user/" then the hex gist id.
    final gistPage = RegExp(r'^https?://gist\.github\.com/((?:[^/?#]+/)?[0-9a-fA-F]+)/?(?:[?#].*)?$');
    final gm = gistPage.firstMatch(u);
    if (gm != null) {
      return 'https://gist.githubusercontent.com/${gm.group(1)}/raw';
    }

    // github.com blob page → raw.githubusercontent.com
    final blob = RegExp(r'^https?://github\.com/([^/]+/[^/]+)/blob/(.+)$');
    final bm = blob.firstMatch(u);
    if (bm != null) {
      return 'https://raw.githubusercontent.com/${bm.group(1)}/${bm.group(2)}';
    }

    // Already a raw Gist URL with a pinned commit hash → drop it for the latest.
    return u.replaceFirstMapped(RegExp(r'(gist\.githubusercontent\.com/.+/raw/)[0-9a-f]{40}/'), (m) => m.group(1)!);
  }

  Future<String> _fetchFromUrl(String url) async {
    lastFetchWarning = null;

    // Normalize Gist URLs and append a cache-buster so CDNs never serve a stale copy.
    final normalized = _normalizeUrl(url.trim());
    final uri = Uri.parse(normalized);
    final bustUrl = uri
        .replace(queryParameters: {...uri.queryParameters, '_cb': DateTime.now().millisecondsSinceEpoch.toString()})
        .toString();

    try {
      final resp = await http
          .get(
            Uri.parse(bustUrl),
            headers: const {
              // Some hosts/CDNs block or stale-serve a request with no browser UA, and
              // we want the freshest copy — mirror what a browser sends.
              'User-Agent': 'Mozilla/5.0 (Android; Flutter) Katalaveno/1.0',
              'Accept': 'text/yaml, text/plain, */*',
              'Cache-Control': 'no-cache',
              'Pragma': 'no-cache',
            },
          )
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode == 200) {
        final body = resp.body;
        // Only cache (and use) the fetched file if it actually parses. Caching a
        // broken file would poison every later load — and re-fetching a fixed
        // file later would otherwise keep failing back onto the bad cache.
        if (_isValidBankYaml(body)) {
          await _prefs.setString(_kCachedYamlKey, body);
          return body;
        }
        lastFetchWarning = 'Sentence bank file has a YAML error — using the previous version.';
      } else {
        lastFetchWarning = 'HTTP ${resp.statusCode} — showing cached version.';
      }
    } catch (e) {
      lastFetchWarning = 'Fetch failed (${_shortError(e)}) — showing cached version.';
    }

    // Fall back to the last *valid* cached YAML, else the bundled asset.
    final cached = await _prefs.getString(_kCachedYamlKey);
    if (cached != null && cached.isNotEmpty && _isValidBankYaml(cached)) return cached;
    lastFetchWarning = '${lastFetchWarning ?? 'Fetch failed.'} Using built-in bank.';
    return await rootBundle.loadString(_kAssetPath);
  }

  /// True if [yaml] parses to a YAML mapping (a usable sentence-bank document).
  bool _isValidBankYaml(String yaml) {
    try {
      return loadYaml(yaml) is Map;
    } catch (_) {
      return false;
    }
  }

  // ── Translation cache ─────────────────────────────────────────────────────

  Future<Map<String, String>> _loadCache() => _loadStringMap(_kTranslationCacheKey);
  Future<Map<String, String>> _loadModels() => _loadStringMap(_kTranslationModelsKey);

  Future<Map<String, String>> _loadStringMap(String prefsKey) async {
    final raw = await _prefs.getString(prefsKey);
    if (raw == null || raw.isEmpty) return {};
    final out = <String, String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        // Per-entry filter: a single non-string value would make a blanket
        // `.cast<String, String>()` throw on first access and lose the entire
        // map. Keep every well-typed pair, drop only the bad ones.
        decoded.forEach((k, v) {
          if (k is String && v is String) out[k] = v;
        });
      }
    } catch (_) {
      // Malformed JSON at the top level — nothing recoverable.
    }
    return out;
  }

  // Serializes every read-merge-write (and clear) of the translation cache
  // across *all* SentenceBankService instances — the Sentence Bank tab plus the
  // transient one the Book Reader creates. Each write previously did a full
  // read-modify-write of the whole map; two overlapping writers would each load
  // a snapshot and the later save would clobber the earlier one's additions,
  // silently dropping already-translated sentences and forcing them to be
  // re-fetched. The mutex makes every mutation an atomic read-merge-write so
  // additions only ever accumulate.
  static Future<void> _cacheMutex = Future<void>.value();

  static Future<T> _locked<T>(Future<T> Function() action) async {
    final prior = _cacheMutex;
    final completer = Completer<void>();
    _cacheMutex = completer.future; // never completed with an error, so awaiting is safe
    await prior;
    try {
      return await action();
    } finally {
      completer.complete();
    }
  }

  /// Additively merges [additions] into the persisted cache (and, when given,
  /// [models] into the parallel model-provenance map): under the mutex, re-reads
  /// the latest on-disk maps, layers the new entries on top, and writes back.
  /// Never removes entries a concurrent writer added.
  Future<void> _mergeIntoCache(Map<String, String> additions, {Map<String, String>? models}) async {
    final hasModels = models != null && models.isNotEmpty;
    if (additions.isEmpty && !hasModels) return;
    await _locked(() async {
      if (additions.isNotEmpty) {
        final current = await _loadCache();
        current.addAll(additions);
        await _prefs.setString(_kTranslationCacheKey, jsonEncode(current));
      }
      if (hasModels) {
        final current = await _loadModels();
        current.addAll(models);
        await _prefs.setString(_kTranslationModelsKey, jsonEncode(current));
      }
    });
  }

  Future<void> clearTranslationCache() async {
    await _locked(() async {
      await _prefs.remove(_kTranslationCacheKey);
      await _prefs.remove(_kTranslationModelsKey);
    });
  }

  /// Among [sentences], returns those whose cached translation should be
  /// upgraded with the primary model, per [isWeakModel] — a Lite, a non-primary
  /// link of the live chain, or provenance that was never recorded or came back
  /// unknown. Sentences not yet translated are skipped (the normal translate
  /// flow handles those).
  Future<List<String>> sentencesNeedingUpgrade({
    required List<String> sentences,
    required String sourceLang,
    required String targetLang,
  }) async {
    if (sourceLang.toLowerCase() == targetLang.toLowerCase()) return const [];
    final cache = await _loadCache();
    final models = await _loadModels();
    final out = <String>[];
    final seen = <String>{};
    for (final s in sentences) {
      final key = _cacheKey(sourceLang, targetLang, s);
      if (!cache.containsKey(key) || !seen.add(key)) continue;
      final m = models[key];
      if (isWeakModel(m)) out.add(s);
    }
    return out;
  }

  /// Tag recorded for translations we already know (not produced by the AI),
  /// e.g. Active Words sentences that carry both languages. Non-weak, so the
  /// background upgrader leaves them alone.
  static const String _seededModelTag = 'seeded';

  /// Seeds the translation cache with known source→target [pairs] that don't
  /// need the AI. Overwrites any existing entry (the seeded value is
  /// authoritative) and records a non-weak model so the upgrader skips them.
  /// With [onlyMissing] the pairs already in the cache are left alone and the
  /// write is skipped entirely when none is new. That is for the seeding that
  /// runs on *every* bank load (the word lists): a cache write is a whole-map
  /// read-modify-write under the mutex, and paying it to rewrite values that
  /// are already there would make every reload cost more as the lists grow.
  Future<void> seedTranslations({
    required Map<String, String> pairs,
    required String sourceLang,
    required String targetLang,
    bool onlyMissing = false,
  }) async {
    if (pairs.isEmpty || sourceLang.toLowerCase() == targetLang.toLowerCase()) return;
    final existing = onlyMissing ? await _loadCache() : const <String, String>{};
    final additions = <String, String>{};
    final models = <String, String>{};
    pairs.forEach((src, tgt) {
      if (src.trim().isEmpty || tgt.trim().isEmpty) return;
      final key = _cacheKey(sourceLang, targetLang, src);
      if (onlyMissing && existing[key] == tgt) return;
      additions[key] = tgt;
      models[key] = _seededModelTag;
    });
    if (additions.isEmpty) return;
    await _mergeIntoCache(additions, models: models);
  }

  static String _cacheKey(String sourceLang, String targetLang, String sentence) => '$sourceLang|$targetLang|$sentence';

  // ── Active Words store ─────────────────────────────────────────────────────
  //
  // The "Active words" subject accumulates sentences pulled from notification
  // history over time, independent of history's own small rolling cap. Persisted
  // per target language (its `tgt` text is language-specific), newest-first,
  // capped — oldest evicted first.

  static String _activeWordsKey(String targetLang) => 'sentenceBankActiveWords_$targetLang';

  // The active-words sentences carry `[[word]]` cloze markers and inline
  // "(singular)"/"(plural)" grammar hints (used by the notification/prediction
  // UI). For the Sentence Bank we always drop the cloze markers, but only strip
  // the number hints from the SOURCE — the ready translation keeps its hint,
  // since for some sentences the target form's plurality is conveyed by it.
  // None of this touches the original word/history data.
  static final RegExp _clozeMarkerRe = RegExp(r'\[\[([^\[\]]+)\]\]');
  static final RegExp _numberHintRe = RegExp(r'\s*\((?:singular|plural)\)', caseSensitive: false);

  static String _cleanForBank(String s, {required bool stripNumberHints}) {
    var out = s.replaceAllMapped(_clozeMarkerRe, (m) => m.group(1)!);
    if (stripNumberHints) out = out.replaceAll(_numberHintRe, '');
    return out.replaceAll(RegExp(r'\s{2,}'), ' ').trim();
  }

  static bool _samePairs(List<({String src, String tgt})> a, List<({String src, String tgt})> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].src != b[i].src || a[i].tgt != b[i].tgt) return false;
    }
    return true;
  }

  /// The stored Active Words for [targetLang], newest-first (`src` = known-language
  /// sentence, `tgt` = its target-language translation).
  Future<List<({String src, String tgt})>> loadActiveWords(String targetLang) async {
    final raw = await _prefs.getString(_activeWordsKey(targetLang));
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw) as List;
      return [
        for (final e in list)
          if (e is Map && e['s'] is String && e['t'] is String) (src: e['s'] as String, tgt: e['t'] as String),
      ];
    } catch (_) {
      return [];
    }
  }

  /// Merges [incoming] (newest-first) into the Active Words store: entries whose
  /// `src` isn't already stored are prepended, the list is capped at [cap]
  /// (oldest dropped from the tail), and the result is persisted and returned.
  /// Existing entries are never removed just because they aged out of history.
  Future<List<({String src, String tgt})>> addActiveWords({
    required List<({String src, String tgt})> incoming,
    required String targetLang,
    int cap = 200,
  }) async {
    return _locked(() async {
      // Strip cloze markers from anything already stored (migrates entries saved
      // before stripping existed) and track whether that changed the store.
      final rawCurrent = await loadActiveWords(targetLang);
      final current = [
        for (final e in rawCurrent)
          (src: _cleanForBank(e.src, stripNumberHints: true), tgt: _cleanForBank(e.tgt, stripNumberHints: false)),
      ];
      var changed = !_samePairs(rawCurrent, current);

      final existing = {for (final e in current) e.src};
      final seen = <String>{};
      final newOnes = <({String src, String tgt})>[];
      for (final e in incoming) {
        final s = _cleanForBank(e.src, stripNumberHints: true);
        final t = _cleanForBank(e.tgt, stripNumberHints: false);
        if (s.isEmpty || t.isEmpty || existing.contains(s) || !seen.add(s)) continue;
        newOnes.add((src: s, tgt: t));
      }
      if (newOnes.isNotEmpty) changed = true;

      final merged = [...newOnes, ...current];
      final capped = merged.length > cap ? merged.sublist(0, cap) : merged;
      if (changed) {
        await _prefs.setString(
          _activeWordsKey(targetLang),
          jsonEncode([
            for (final e in capped) {'s': e.src, 't': e.tgt},
          ]),
        );
      }
      return capped;
    });
  }

  // ── Subject history ───────────────────────────────────────────────────────

  static const String _kSubjectHistoryKey = 'sentenceBankSubjectHistory';
  static const String _kLastSubjectKey = 'sentenceBankLastSubject';
  static const String _kSelectedSubjectsKey = 'sentenceBankSelectedSubjects';

  /// Persists the multi-selection of subjects (checkbox picker).
  Future<void> saveSelectedSubjects(List<String> subjects) async {
    await _prefs.setString(_kSelectedSubjectsKey, jsonEncode(subjects));
  }

  /// Loads the saved multi-selection, or null if none was ever saved.
  Future<List<String>?> loadSelectedSubjects() async {
    final raw = await _prefs.getString(_kSelectedSubjectsKey);
    if (raw == null) return null;
    try {
      return (jsonDecode(raw) as List).cast<String>();
    } catch (_) {
      return null;
    }
  }

  /// Returns subjects sorted by recency: most recently selected first,
  /// then any subjects not yet in history in their original order.
  ///
  /// [groups] maps each meta subject to its children, and it is what stops a
  /// group sinking to the bottom for good. **A meta subject is never itself
  /// selected** — selecting one selects its children — so
  /// [recordSubjectSelected] never sees its name and it could never enter the
  /// history at all. Every group therefore sorted behind every subject that
  /// had ever been played, in bank order, however recently its own contents had
  /// been; `kWordListsGroup` sat at the very bottom of that tail because the
  /// word lists are merged in last. A group stands in for its children in the
  /// picker — and for the word lists it is the *only* row they get, since their
  /// leaves are filtered out of the flat list — so it takes **the recency of
  /// its most recent child**.
  Future<List<String>> sortedSubjects(List<String> all, {Map<String, List<String>> groups = const {}}) async {
    final history = await _loadSubjectHistory();
    // First occurrence wins, so a history that somehow holds a duplicate is
    // ranked by the most recent of them.
    final rank = <String, int>{};
    for (var i = 0; i < history.length; i++) rank.putIfAbsent(history[i], () => i);
    int rankOf(String name) {
      var best = rank[name] ?? _kNoRank;
      for (final child in groups[name] ?? const <String>[]) {
        final r = rank[child] ?? _kNoRank;
        if (r < best) best = r;
      }
      return best;
    }

    // Ranked by history position, ties broken by bank order — which is exactly
    // what the two-part list this replaced produced for a subject with no
    // children, since everything unranked shares [_kNoRank] and so keeps the
    // order it came in. `sort` is not stable, hence the explicit index.
    final order = {for (var i = 0; i < all.length; i++) all[i]: i};
    final out = [...all];
    out.sort((a, b) {
      final byRank = rankOf(a).compareTo(rankOf(b));
      return byRank != 0 ? byRank : order[a]!.compareTo(order[b]!);
    });
    return out;
  }

  /// Sorts behind anything that has a history position.
  static const int _kNoRank = 1 << 30;

  /// Returns the last explicitly selected subject that still exists in [all],
  /// or null if none was saved or it no longer exists.
  Future<String?> loadLastSubject(List<String> all) async {
    final saved = await _prefs.getString(_kLastSubjectKey);
    if (saved == null || !all.contains(saved)) return null;
    return saved;
  }

  Future<List<String>> _loadSubjectHistory() async {
    final raw = await _prefs.getString(_kSubjectHistoryKey);
    if (raw == null) return [];
    try {
      return (jsonDecode(raw) as List).cast<String>();
    } catch (_) {
      return [];
    }
  }

  Future<void> recordSubjectSelected(String subject) async {
    await _prefs.setString(_kLastSubjectKey, subject);
    final history = await _loadSubjectHistory();
    history.remove(subject);
    history.insert(0, subject);
    await _prefs.setString(_kSubjectHistoryKey, jsonEncode(history));
  }

  // ── Device files (user-loaded .yml / .txt) ────────────────────────────────
  //
  // Files the user picks from their device, kept only on-device (never uploaded).
  // Each is a bank map ({subjects: {…}}) keyed by the original file name so
  // re-loading the same file replaces its entry rather than duplicating it.

  static const String _kDeviceFilesKey = 'sentenceBankDeviceFiles';

  Future<List<({String file, Map<String, dynamic> map})>> loadDeviceFiles() async {
    final raw = await _prefs.getString(_kDeviceFilesKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return [];
      final out = <({String file, Map<String, dynamic> map})>[];
      for (final e in list) {
        if (e is Map && e['file'] is String && e['map'] is Map) {
          out.add((file: e['file'] as String, map: (e['map'] as Map).cast<String, dynamic>()));
        }
      }
      return out;
    } catch (_) {
      return [];
    }
  }

  Future<void> _saveDeviceFiles(List<({String file, Map<String, dynamic> map})> files) async {
    await _prefs.setString(
      _kDeviceFilesKey,
      jsonEncode([
        for (final f in files) {'file': f.file, 'map': f.map},
      ]),
    );
  }

  /// Adds (or replaces, by [file] name) a loaded device file. [map] is a bank
  /// map with a top-level `subjects` key.
  Future<void> addDeviceFile(String file, Map<String, dynamic> map) async {
    final files = await loadDeviceFiles();
    files.removeWhere((f) => f.file == file);
    files.add((file: file, map: map));
    await _saveDeviceFiles(files);
  }

  Future<void> removeDeviceFile(String file) async {
    final files = await loadDeviceFiles();
    files.removeWhere((f) => f.file == file);
    await _saveDeviceFiles(files);
  }

  Future<void> clearDeviceFiles() async {
    await _prefs.remove(_kDeviceFilesKey);
  }

  // ── Word lists ────────────────────────────────────────────────────────────
  //
  // Words the learner collected, and the sentences generated from them on
  // demand. Each list becomes one leaf subject named after it, and all of them
  // are filed under the [kWordListsGroup] meta subject so they read as one
  // group in the picker. Persisted per target language, like the Active Words
  // store and for the same reason: the generated `tgt` text is in that
  // language and means nothing under another.

  static String _wordListsKey(String targetLang) => 'sentenceBankWordLists_$targetLang';

  Future<List<WordList>> loadWordLists(String targetLang) async {
    if (targetLang.trim().isEmpty) return const [];
    final raw = await _prefs.getString(_wordListsKey(targetLang));
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return const [];
      return [
        for (final e in list)
          if (e is Map) WordList.fromJson(e.cast<String, dynamic>()),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveWordLists(String targetLang, List<WordList> lists) async {
    if (targetLang.trim().isEmpty) return;
    await _prefs.setString(_wordListsKey(targetLang), jsonEncode([for (final l in lists) l.toJson()]));
  }

  /// Adds or replaces [list] (by id) and persists the result.
  Future<List<WordList>> saveWordList(String targetLang, WordList list) async {
    final lists = [...await loadWordLists(targetLang)];
    final at = lists.indexWhere((l) => l.id == list.id);
    if (at >= 0) {
      lists[at] = list;
    } else {
      lists.add(list);
    }
    await saveWordLists(targetLang, lists);
    return lists;
  }

  Future<List<WordList>> removeWordList(String targetLang, String id) async {
    final lists = [...await loadWordLists(targetLang)]..removeWhere((l) => l.id == id);
    await saveWordLists(targetLang, lists);
    return lists;
  }

  /// Merges every word list's generated sentences into [baseMap] as leaf
  /// subjects under one meta group, and seeds their ready translations.
  ///
  /// A list with no sentences yet contributes no subject: an empty subject
  /// would sit in the picker offering nothing to play. Seeding is what keeps
  /// these free of AI calls — the pair was generated together, so the target
  /// side is already known — and it runs on each load rather than once at
  /// generation time because "Clear translations" would otherwise leave the
  /// subject with no translations and nothing able to rebuild them.
  Future<Map<String, dynamic>> _mergeWordLists(Map<String, dynamic> baseMap, String targetLang) async {
    final lists = await loadWordLists(targetLang);
    if (lists.isEmpty) return baseMap;

    final subs = <String, dynamic>{};
    final names = <String>[];
    final seeds = <String, Map<String, String>>{};
    for (final l in lists) {
      if (l.sentences.isEmpty || l.name.trim().isEmpty) continue;
      names.add(l.name);
      subs[l.name] = {
        'sentences': [for (final s in l.sentences) s.src],
        'language': l.knownLanguage,
      };
      final byLang = seeds.putIfAbsent(l.knownLanguage, () => <String, String>{});
      for (final s in l.sentences) byLang[s.src] = s.tgt;
    }
    if (names.isEmpty) return baseMap;

    subs[kWordListsGroup] = {'includes': names};
    final merged = _mergeBankMaps(baseMap, {'subjects': subs});

    for (final e in seeds.entries) {
      await seedTranslations(pairs: e.value, sourceLang: e.key, targetLang: targetLang, onlyMissing: true);
    }
    return merged;
  }

  // ── Subject importance ────────────────────────────────────────────────────
  //
  // Per-subject repeat multiplier set via long-press in the picker. A subject
  // with importance N has each of its sentences emitted N× more into the play
  // order (multiplied with any per-sentence `N,` prefix). 1 = normal (no entry).

  static const String _kSubjectImportanceKey = 'sentenceBankSubjectImportance';

  Future<Map<String, int>> loadSubjectImportance() async {
    final raw = await _prefs.getString(_kSubjectImportanceKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final m = jsonDecode(raw);
      if (m is! Map) return {};
      final out = <String, int>{};
      m.forEach((k, v) {
        final n = (v is num) ? v.toInt() : int.tryParse('$v');
        if (k is String && n != null && n > 1) out[k] = n.clamp(2, 5);
      });
      // The word-list group was renamed on 2026-12-27 and a weight set on it is
      // read (it floors its children's), so the old key is carried over rather
      // than orphaned. Read-side only and not written back: the rename is not
      // worth a migration flag, an install that never weighted the group has
      // nothing to move, and `saveSubjectImportance` stores the live name the
      // next time the row is touched. A weight already under the new name wins,
      // since that one was set deliberately and later.
      final legacy = out.remove(kWordListsGroupLegacy);
      if (legacy != null) out.putIfAbsent(kWordListsGroup, () => legacy);
      return out;
    } catch (_) {
      return {};
    }
  }

  /// Sets [name]'s importance (2–5). [value] <= 1 removes the entry (normal).
  Future<void> setSubjectImportance(String name, int value) async {
    final map = await loadSubjectImportance();
    if (value <= 1) {
      map.remove(name);
    } else {
      map[name] = value.clamp(2, 5);
    }
    await _prefs.setString(_kSubjectImportanceKey, jsonEncode(map));
  }

  // ── Per-sentence importance ───────────────────────────────────────────────
  //
  // Same idea as subject importance but for one sentence, keyed by its spoken
  // form (SbSentence.spoken) so it survives `N,`/hint edits. Absent = 1.
  static const String _kSentenceImportanceKey = 'sentenceBankSentenceImportance';

  Future<Map<String, int>> loadSentenceImportance() async {
    final raw = await _prefs.getString(_kSentenceImportanceKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final m = jsonDecode(raw);
      if (m is! Map) return {};
      final out = <String, int>{};
      m.forEach((k, v) {
        final n = (v is num) ? v.toInt() : int.tryParse('$v');
        if (k is String && n != null && n > 1) out[k] = n.clamp(2, 5);
      });
      return out;
    } catch (_) {
      return {};
    }
  }

  /// Sets [key]'s importance (2–5). [value] <= 1 removes the entry (normal).
  Future<void> setSentenceImportance(String key, int value) async {
    final map = await loadSentenceImportance();
    if (value <= 1) {
      map.remove(key);
    } else {
      map[key] = value.clamp(2, 5);
    }
    await _prefs.setString(_kSentenceImportanceKey, jsonEncode(map));
  }

  // ── Excluded ("mastered") sentences ────────────────────────────────────────
  //
  // Per target language: the set of sentence *spoken forms* (SbSentence.spoken)
  // the user has un-checked in the subject picker so they no longer play. Keyed
  // by content so it survives `N,`/hint edits and matches the translation-cache
  // key; the sentence is only hidden, never deleted, so re-checking restores it.
  static String _excludedKey(String targetLang) => 'sentenceBankExcludedSentences_$targetLang';

  Future<Set<String>> loadExcludedSentences(String targetLang) async {
    final raw = await _prefs.getString(_excludedKey(targetLang));
    if (raw == null || raw.isEmpty) return {};
    try {
      final l = jsonDecode(raw);
      if (l is! List) return {};
      return {
        for (final e in l)
          if (e is String) e,
      };
    } catch (_) {
      return {};
    }
  }

  Future<void> saveExcludedSentences(String targetLang, Set<String> keys) async {
    await _prefs.setString(_excludedKey(targetLang), jsonEncode(keys.toList()));
  }

  // ── Position persistence ──────────────────────────────────────────────────
  //
  // The resume point is remembered by the *sentence text itself*, keyed by the
  // selection (a name-based key), not by a numeric index — so it survives the
  // sentence list changing (e.g. Active Words growing, a subject edited).

  static const String _kResumeKey = 'sentenceBankResumeSentence';

  /// The sentence the user was last on for [selectionKey], or null.
  Future<String?> loadResumeSentence(String selectionKey) async {
    final raw = await _prefs.getString(_kResumeKey);
    if (raw == null) return null;
    try {
      return (jsonDecode(raw) as Map).cast<String, dynamic>()[selectionKey] as String?;
    } catch (_) {
      return null;
    }
  }

  Future<void> saveResumeSentence(String selectionKey, String sentence) async {
    final raw = await _prefs.getString(_kResumeKey);
    final map = <String, String>{};
    if (raw != null) {
      try {
        map.addAll((jsonDecode(raw) as Map).map((k, v) => MapEntry(k.toString(), v.toString())));
      } catch (_) {}
    }
    map[selectionKey] = sentence;
    await _prefs.setString(_kResumeKey, jsonEncode(map));
  }

  /// Returns a cached translation without making any network calls. Returns null if not cached.
  Future<String?> getCached({required String sentence, required String sourceLang, required String targetLang}) async {
    final cache = await _loadCache();
    return cache[_cacheKey(sourceLang, targetLang, sentence)];
  }

  /// The cached target-language text for each of [sentences] that has one,
  /// keyed by the source sentence; sentences with no cached translation are
  /// simply absent, so the map's size is the coverage.
  ///
  /// Reads the store **once**, which is the whole reason it exists alongside
  /// [getCached]: Listen's generators look up a whole subject selection at a
  /// time — hundreds of sentences — and [getCached] re-decodes the entire cache
  /// per call. A translation equal to its source is treated as missing: that is
  /// what a failed translation looks like coming back out of [translateBatch],
  /// and a known-language sentence smuggled into a target-language vocabulary
  /// list is exactly the thing those generators are trying to avoid.
  Future<Map<String, String>> cachedTranslations({
    required List<String> sentences,
    required String sourceLang,
    required String targetLang,
  }) async {
    if (sentences.isEmpty || sourceLang.toLowerCase() == targetLang.toLowerCase()) return const {};
    final cache = await _loadCache();
    final out = <String, String>{};
    for (final sentence in sentences) {
      final tr = cache[_cacheKey(sourceLang, targetLang, sentence)];
      if (tr == null || tr.trim().isEmpty || tr.trim() == sentence.trim()) continue;
      out[sentence] = tr;
    }
    return out;
  }

  /// Translate [sentence] from [sourceLang] to [targetLang].
  /// Returns the cached translation if available; otherwise calls the AI and
  /// caches the result. When [force] is true the cache is bypassed and the fresh
  /// result overwrites any existing entry — used by the manual "re-translate
  /// this sentence" button to repair a bad cached translation.
  Future<String> translate({
    required String sentence,
    required String sourceLang,
    required String targetLang,
    required String apiKey,
    bool force = false,
  }) async {
    if (sourceLang.toLowerCase() == targetLang.toLowerCase()) return sentence;

    final key = _cacheKey(sourceLang, targetLang, sentence);
    if (!force) {
      final cache = await _loadCache();
      if (cache.containsKey(key)) return cache[key]!;
    }

    final result = await _translateViaAi(
      sentence: sentence,
      sourceLang: sourceLang,
      targetLang: targetLang,
      apiKey: apiKey,
      // A forced (manual) re-translate must come from the primary model — never
      // the weaker lite fallback, whose output is what poisoned the cache to
      // begin with. If the primary is rate-limited the call throws and the UI
      // says "try later" rather than caching a worse translation.
      allowFallback: !force,
    );

    // Only cache a real translation — a result equal to the source means the AI
    // failed/echoed; caching it would poison the cache (and get spoken by the
    // target-language TTS). Leave it uncached so it retries next time. Record
    // the model alongside it so the upgrader can judge it later; '' stands for
    // "the reply named no model", which [isWeakModel] now treats as the weakest
    // value there is rather than as a model good enough to keep.
    if (result.text.trim() != sentence.trim()) {
      await _mergeIntoCache({key: result.text}, models: {key: result.model ?? ''});
    }
    return result.text;
  }

  /// Fetches AI translations for [unique] sentences (already de-duplicated and
  /// known to be uncached), in chunks, persisting each chunk's successes via an
  /// additive merge. Returns a parallel list of results (the source text where a
  /// translation failed). When [graceful] is false a chunk error propagates to
  /// the caller (so the manual button can report it); otherwise the chunk falls
  /// back to source so auto mode keeps playing.
  Future<List<String>> _fetchUnique({
    required List<String> unique,
    required String sourceLang,
    required String targetLang,
    required String apiKey,
    required bool graceful,
    int chunkSize = 30,
    void Function(int done, int total)? onProgress,
  }) async {
    final out = List<String>.filled(unique.length, '');
    var done = 0;
    // Chunk requests — sending a whole large subject at once overflows the model
    // and the tail comes back untranslated.
    for (var start = 0; start < unique.length; start += chunkSize) {
      final end = (start + chunkSize).clamp(0, unique.length);
      final chunk = unique.sublist(start, end);
      List<String> fetched;
      String? model;
      try {
        final res = await _translateBatchViaAi(
          sentences: chunk,
          sourceLang: sourceLang,
          targetLang: targetLang,
          apiKey: apiKey,
        );
        fetched = res.translations;
        model = res.model;
      } catch (e) {
        // A daily-quota failure means every remaining chunk will fail too, so
        // the manual run stops and reports it. Any other error (transient 5xx,
        // a bad chunk) only fails this chunk — skip it and keep going so the
        // rest of a large run still completes. Auto mode ([graceful]) never
        // throws: it falls back to source so playback continues.
        if (!graceful && e is TranslationException && e.daily) rethrow;
        fetched = [...chunk];
      }
      final additions = <String, String>{};
      final modelAdditions = <String, String>{};
      for (var c = 0; c < chunk.length; c++) {
        final tr = c < fetched.length ? fetched[c] : chunk[c];
        out[start + c] = tr;
        // Don't cache failures (translation == source); leave them to retry.
        if (tr.trim() != chunk[c].trim()) {
          final key = _cacheKey(sourceLang, targetLang, chunk[c]);
          additions[key] = tr;
          // '' = the reply named no model; weak, so it is retried later.
          modelAdditions[key] = model ?? '';
        }
      }
      await _mergeIntoCache(additions, models: modelAdditions);
      done += chunk.length;
      onProgress?.call(done, unique.length);
    }
    return out;
  }

  /// Translate a batch of sentences, returning cached ones immediately and
  /// fetching the rest. Each distinct uncached sentence is fetched only once,
  /// even if it appears multiple times in [sentences].
  Future<List<String>> translateBatch({
    required List<String> sentences,
    required String sourceLang,
    required String targetLang,
    required String apiKey,
  }) async {
    if (sourceLang.toLowerCase() == targetLang.toLowerCase()) return sentences;

    final cache = await _loadCache();
    final results = List<String?>.filled(sentences.length, null);
    final perIndexKey = [for (final s in sentences) _cacheKey(sourceLang, targetLang, s)];

    // Collect each distinct uncached sentence once.
    final unique = <String>[];
    final keyToUnique = <String, int>{};
    for (var i = 0; i < sentences.length; i++) {
      final key = perIndexKey[i];
      if (cache.containsKey(key)) {
        results[i] = cache[key];
      } else if (!keyToUnique.containsKey(key)) {
        keyToUnique[key] = unique.length;
        unique.add(sentences[i]);
      }
    }

    if (unique.isNotEmpty) {
      final fetched = await _fetchUnique(
        unique: unique,
        sourceLang: sourceLang,
        targetLang: targetLang,
        apiKey: apiKey,
        graceful: true,
      );
      for (var i = 0; i < sentences.length; i++) {
        results[i] ??= fetched[keyToUnique[perIndexKey[i]]!];
      }
    }

    return [for (var i = 0; i < sentences.length; i++) results[i] ?? sentences[i]];
  }

  /// Translate every sentence in [sentences] that is not already cached.
  /// Sends up to [chunkSize] uncached sentences per AI request.
  /// [onProgress] is called after each chunk with (done, total) where total is
  /// the number of sentences that actually needed fetching.
  /// Returns the number of sentences that could not be translated (translation
  /// equalled the source, indicating an API failure).
  Future<int> translateAllUncached({
    required List<String> sentences,
    required String sourceLang,
    required String targetLang,
    required String apiKey,
    int chunkSize = 30,
    void Function(int done, int total, int attempt)? onProgress,
  }) async {
    if (sourceLang.toLowerCase() == targetLang.toLowerCase()) return 0;

    // Try the whole set, then automatically retry whatever is still missing a
    // couple more times before asking the user to tap again — transient 5xx /
    // "busy" errors usually clear. Successes are cached, so each pass only
    // targets the leftovers. A daily-quota failure throws straight out (no point
    // retrying today). [attempt] (0-based) is passed to onProgress so the UI can
    // label retries differently.
    const maxAttempts = 3;
    var failed = 0;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      final cache = await _loadCache();

      // Collect each distinct uncached sentence once (a sentence repeated in the
      // subject is translated a single time).
      final unique = <String>[];
      final seen = <String>{};
      for (final s in sentences) {
        final key = _cacheKey(sourceLang, targetLang, s);
        if (cache.containsKey(key) || !seen.add(key)) continue;
        unique.add(s);
      }

      if (unique.isEmpty) {
        onProgress?.call(0, 0, attempt);
        return 0;
      }

      // Report the total up front so the UI shows "0/N" during the first chunk
      // instead of nothing until the first chunk finishes.
      onProgress?.call(0, unique.length, attempt);

      final fetched = await _fetchUnique(
        unique: unique,
        sourceLang: sourceLang,
        targetLang: targetLang,
        apiKey: apiKey,
        graceful: false,
        chunkSize: chunkSize,
        onProgress: onProgress == null ? null : (done, total) => onProgress(done, total, attempt),
      );

      failed = 0;
      for (var u = 0; u < unique.length; u++) {
        if (fetched[u].trim() == unique[u].trim()) failed++;
      }
      if (failed == 0) return 0;
      if (attempt < maxAttempts - 1) await Future.delayed(const Duration(seconds: 2));
    }
    return failed;
  }

  // ── AI translation ────────────────────────────────────────────────────────

  Future<({String text, String? model})> _translateViaAi({
    required String sentence,
    required String sourceLang,
    required String targetLang,
    required String apiKey,
    bool allowFallback = true,
  }) async {
    if (apiKey.trim().isEmpty) throw Exception('AI API key is empty (set it in Settings).');

    final prompt =
        '''
Translate the following sentence from $sourceLang to $targetLang.
Return ONLY the translation in the "t" field — no explanation, no quotes.

Sentence: $sentence
''';

    final body = {
      'contents': [
        {
          'parts': [
            {'text': prompt},
          ],
        },
      ],
      'generationConfig': {
        // Structured output is what actually prevents the model's chain-of-
        // thought from leaking into the answer: the schema constrains the
        // *answer* part to JSON, so the model may still think (better quality on
        // tricky sentences) without its reasoning ever landing in "t". This is
        // the same contract the batch path relies on — hence thinking is left at
        // the model default here, not disabled.
        'responseMimeType': 'application/json',
        'responseSchema': {
          'type': 'object',
          'properties': {
            't': {'type': 'string'},
          },
          'required': ['t'],
        },
        'temperature': 0.1,
      },
    };

    final resp = await AiService.queryModel(apiKey, body, allowFallback: allowFallback);
    // The status check stays here rather than going through
    // AiService.requireReplyText: a translation failure has to raise
    // _translationError, which is what the retry/provenance logic reads.
    if (resp.statusCode != 200) throw _translationError(resp.statusCode, resp.body);

    final reply = AiService.replyOf(resp);
    final model = reply.modelVersion;
    final text = reply.text;
    if (text == null) throw Exception('AI returned no content.');
    try {
      final obj = jsonDecode(text) as Map<String, dynamic>;
      final t = obj['t']?.toString().trim();
      // Empty/parse failure → return the source so the caller treats it as a
      // failure (uncached, retried) rather than displaying garbage. Noted in
      // the failure log on the way out: the retry is silent by design, which
      // is right for the playlist and leaves nothing to look at afterwards.
      if (t == null || t.isEmpty) {
        AiService.noteBadReply(resp, 'translateSentence', 'reply held no translation');
        return (text: sentence, model: model);
      }
      return (text: t, model: model);
    } catch (e) {
      AiService.noteBadReply(resp, 'translateSentence', e);
      return (text: sentence, model: model);
    }
  }

  Future<({List<String> translations, String? model})> _translateBatchViaAi({
    required List<String> sentences,
    required String sourceLang,
    required String targetLang,
    required String apiKey,
  }) async {
    if (apiKey.trim().isEmpty) throw Exception('AI API key is empty (set it in Settings).');

    final numberedList = sentences.asMap().entries.map((e) => '${e.key + 1}. ${e.value}').join('\n');

    final prompt =
        '''
Translate the following numbered sentences from $sourceLang to $targetLang.
Return ONLY a JSON array of objects, one per sentence, each {"n": <the sentence number>, "t": <its translation>}.
Keep the same "n" the sentence was given. Do not merge, drop, or reorder sentences.
No extra keys, no explanation, no markdown.

Sentences:
$numberedList
''';

    final body = {
      'contents': [
        {
          'parts': [
            {'text': prompt},
          ],
        },
      ],
      'generationConfig': {
        'responseMimeType': 'application/json',
        'responseSchema': {
          'type': 'array',
          'items': {
            'type': 'object',
            'properties': {
              'n': {'type': 'integer'},
              't': {'type': 'string'},
            },
            'required': ['n', 't'],
          },
        },
        'temperature': 0.1,
      },
    };

    final resp = await AiService.queryModel(apiKey, body);
    // Surface a human-readable cause instead of silently returning source text.
    if (resp.statusCode != 200) throw _translationError(resp.statusCode, resp.body);

    final reply = AiService.replyOf(resp);
    final model = reply.modelVersion;
    try {
      final text = reply.text;
      if (text == null) {
        AiService.noteBadReply(resp, 'translateBatch', null);
        return (translations: sentences, model: model);
      }
      final list = jsonDecode(text) as List;
      // Realign by the model's own "n" rather than by position. The old code
      // paired result[i] with sentence[i]; if the model dropped, merged, or
      // reordered even one item, every sentence after it got its neighbour's
      // translation cached against it ("still Greek, but wrong"). Slots the
      // model omits stay empty → returned as source → treated as a failure
      // (not cached) so they retry instead of poisoning the cache.
      final out = List<String>.filled(sentences.length, '');
      for (final item in list) {
        if (item is! Map) continue;
        final n = (item['n'] as num?)?.toInt();
        final t = item['t']?.toString().trim();
        if (n != null && t != null && t.isNotEmpty && n >= 1 && n <= sentences.length) {
          out[n - 1] = t;
        }
      }
      return (
        translations: [for (var i = 0; i < sentences.length; i++) out[i].isEmpty ? sentences[i] : out[i]],
        model: model,
      );
    } catch (e) {
      AiService.noteBadReply(resp, 'translateBatch', e);
      return (translations: sentences, model: null);
    }
  }
}
