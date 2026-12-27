import 'dart:async';
import 'dart:convert';
// import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../models/word_sentence.dart';
import '../models/ai_engine.dart';
import '../models/word_type.dart';
import '../widgets.dart';
import "../utils/http_date.dart";

class AiException implements Exception {
  final String message;
  AiException(this.message);

  @override
  String toString() => message;
}

class AiService {
  /// The generation every request goes to. Set once from settings (see
  /// [AppState]) rather than threaded through each call: there is one engine per
  /// process, and passing it to forty call sites would only create forty chances
  /// to forget.
  static AiEngine engine = AiEngine.gemini3;

  static String _endpoint(String model) =>
      'https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent';

  /// Which model actually answered, and how many answers each has given.
  ///
  /// The chain means the model that serves a request is not always the one that
  /// was asked first, and nothing in the response says which it was. Counting
  /// here is the only way to know whether you are really running on 3.8 or
  /// quietly living on the fallback — without putting a badge on every screen.
  static String lastModel = '';
  static Map<String, int> modelCalls = {};

  /// What the current request is doing right now: which model is being asked,
  /// or how long it is waiting out a rate limit. Empty when nothing is in
  /// flight.
  ///
  /// A notifier rather than a snackbar: a single call can try four models and
  /// sit through two backoffs, and four snackbars would cover the screen to say
  /// what one line beside the existing spinner says better. Screens that show a
  /// spinner for an AI call watch this and print it underneath.
  static final ValueNotifier<String> activity = ValueNotifier<String>('');

  /// Incremented when a *new model* is tried. The banner flashes on this, not on
  /// every text change, so the elapsed-time ticks below don't strobe.
  static final ValueNotifier<int> activityStep = ValueNotifier<int>(0);

  static const String _kUsageKey = 'aiModelUsage';

  /// Restores the tally at startup so it reads as history, not "since launch".
  static Future<void> loadUsage() async {
    try {
      final raw = await SharedPreferencesAsync().getString(_kUsageKey);
      if (raw == null) return;
      final map = (jsonDecode(raw) as Map).cast<String, dynamic>();
      lastModel = map['last'] as String? ?? '';
      modelCalls = ((map['calls'] as Map?) ?? {}).map((k, v) => MapEntry(k.toString(), (v as num).toInt()));
      failures = [
        for (final f in (map['failures'] as List?) ?? const [])
          if (f is Map)
            (
              at: DateTime.tryParse(f['at']?.toString() ?? '') ?? DateTime.now(),
              model: f['model']?.toString() ?? '?',
              detail: f['detail']?.toString() ?? '',
            ),
      ];
    } catch (_) {}
  }

  /// A rolling log of failed attempts, oldest first: every fallback the app has
  /// taken, with when and why.
  ///
  /// A list, not a per-model map — a map keeps only the newest failure for each
  /// model, so five entries is the most it could ever show and a repeated
  /// pattern (the same model refusing all afternoon) stayed invisible. Capped
  /// and persisted alongside the usage tally, so it survives a restart and is
  /// still there when you go looking after the fact.
  static List<({DateTime at, String model, String detail})> failures = [];

  static const int _kMaxFailures = 60;

  /// The newest failure per model, derived from [failures].
  static Map<String, String> get lastErrors {
    final out = <String, String>{};
    for (final f in failures) out[f.model] = f.detail;
    return out;
  }

  /// Why the previous model was abandoned, carried into the next model's
  /// message so the banner explains the move instead of just naming a new
  /// model. Null on a first attempt.
  static String? _lastReason;

  /// Model ids are long and all start the same way; the tail is the part that
  /// distinguishes them.
  static String _shortName(String model) => model.replaceFirst('gemini-', '');

  static String _shortReason(int status) => switch (status) {
    429 => 'rate-limited',
    404 => 'unavailable',
    401 || 403 => 'key rejected',
    _ when status >= 500 => 'server busy',
    _ => 'failed',
  };

  /// Posts to [model], reporting it through [activity].
  ///
  /// The delay before a first attempt announces itself is what keeps the banner
  /// off screen for ordinary fast calls while still explaining a slow one —
  /// which, from the outside, is indistinguishable from a hung spinner.
  static Future<http.Response> _postAnnounced(
    String model,
    String apiKey,
    dynamic body, {
    required bool immediate,
    required Duration timeout,
  }) async {
    final name = _shortName(model);
    final because = _lastReason == null ? '' : '$_lastReason — ';
    final started = DateTime.now();
    var base = '';
    Timer? announce;
    activityStep.value++;
    if (immediate) {
      base = '${because}trying $name…';
      activity.value = base;
    } else {
      announce = Timer(const Duration(milliseconds: 1500), () {
        base = 'Asking $name…';
        activity.value = base;
      });
    }
    // A generation can now run for a minute or more, and a message frozen for
    // that long reads as a hang. Ticking the elapsed time is the cheapest honest
    // way to show it is still going — and the wording changes once it is long
    // enough to be worth explaining.
    final tick = Timer.periodic(const Duration(seconds: 10), (_) {
      if (base.isEmpty) return;
      final secs = DateTime.now().difference(started).inSeconds;
      final note = secs >= 45 ? ' — long texts take a while' : '';
      activity.value = '$base  ${secs}s$note';
    });
    try {
      return await _post(_endpoint(model), apiKey, body).timeout(timeout);
    } finally {
      announce?.cancel();
      tick.cancel();
    }
  }

  /// Stands in for "nothing answered at all" — every model timed out, so there
  /// is no real response to report. Shaped like Gemini's own error body so the
  /// usual error path can read it.
  static http.Response _noAnswer() => http.Response(
    jsonEncode({
      'error': {'status': 'UNAVAILABLE', 'message': 'No model answered in time.'},
    }),
    503,
  );

  static void _recordError(String model, http.Response resp) {
    var detail = '';
    try {
      final err = jsonDecode(resp.body)['error'];
      if (err is Map) detail = (err['message'] as String? ?? '').split('\n').first.trim();
    } catch (_) {}
    if (detail.length > 200) detail = '${detail.substring(0, 197)}…';
    _recordFailure(model, detail.isEmpty ? '${resp.statusCode}' : '${resp.statusCode} — $detail');
  }

  static void _recordFailure(String model, String detail) {
    failures.add((at: DateTime.now(), model: model, detail: detail));
    if (failures.length > _kMaxFailures) failures.removeRange(0, failures.length - _kMaxFailures);
    _persistUsage();
  }

  static void _recordUse(String model) {
    lastModel = model;
    modelCalls[model] = (modelCalls[model] ?? 0) + 1;
    _persistUsage();
  }

  /// Fire and forget: a lost tally is not worth failing or delaying a request.
  static void _persistUsage() {
    unawaited(
      SharedPreferencesAsync().setString(
        _kUsageKey,
        jsonEncode({
          'last': lastModel,
          'calls': modelCalls,
          'failures': [
            for (final f in failures) {'at': f.at.toIso8601String(), 'model': f.model, 'detail': f.detail},
          ],
        }),
      ),
    );
  }

  /// Asks one model a trivial question and reports what it says.
  ///
  /// Per model rather than per chain so the caller can show progress: the probe
  /// is the one way to tell "this account cannot use 3.8 at all" (404, or a 429
  /// with a zero limit) from "3.8 was briefly overloaded" — a distinction the
  /// normal error path hides, because by then the chain has moved on and the
  /// message describes only whatever answered last.
  static Future<({int status, String detail})> probeModel(String apiKey, String model) async {
    try {
      final resp = await _post(
        _endpoint(model),
        apiKey,
        _adaptBody({
          'contents': [
            {
              'parts': [
                {'text': 'ping'},
              ],
            },
          ],
          'generationConfig': {'maxOutputTokens': 8},
        }),
      );
      var detail = '';
      if (resp.statusCode != 200) {
        try {
          final err = jsonDecode(resp.body)['error'];
          if (err is Map) detail = (err['message'] as String? ?? '').split('\n').first.trim();
        } catch (_) {}
        if (detail.length > 140) detail = '${detail.substring(0, 137)}…';
      }
      return (status: resp.statusCode, detail: detail);
    } catch (e) {
      return (status: -1, detail: e.toString().split('\n').first.trim());
    }
  }

  /// Forgets the tally (Settings → the model-usage dialog).
  static Future<void> clearUsage() async {
    lastModel = '';
    modelCalls = {};
    failures = [];
    try {
      await SharedPreferencesAsync().remove(_kUsageKey);
    } catch (_) {}
  }

  /// How much a generator whose prompt asks the model to **count** is allowed
  /// to think.
  ///
  /// The Listen generators ask it to count new words against a 400-phrase list
  /// and rewrite anything over budget; `generateSentencesForWords` asks it to
  /// give each of up to eight words exactly N sentences, each in a different
  /// grammatical form, none of them on that word's avoid list. Both are
  /// reasoning work rather than prose. The engine default of `low` was chosen
  /// to save tokens on short jobs, and on 3.x it suppresses exactly that step;
  /// 2.5 had no such cap, which is why its output came out easier. `medium` is
  /// the level 3.8 itself defaults to.
  ///
  /// Named for the work and not for Listen since 2026-12-26, which is when the
  /// word-list generator was found to be doing the same kind of counting at
  /// `low` — it had simply never been given the level, and a constant named
  /// after one caller is part of why nobody thought to.
  static const String _kReasoningThinking = 'medium';

  /// Rewrites a request body for the selected engine.
  ///
  /// Done centrally, at the one place every request passes through, so a call
  /// site can go on asking for the temperature it wants without knowing whether
  /// the current model accepts one. Gemini 3.x removed the sampling parameters
  /// and added a thinking level, while 2.5 takes sampling and no level, so both
  /// directions of that reshaping are live; sending a parameter a model doesn't
  /// take can fail the request outright, so they are stripped rather than left
  /// to luck.
  static Map<String, dynamic> _adaptBody(dynamic body, {String? thinking}) {
    if (body is! Map) return <String, dynamic>{};
    final out = Map<String, dynamic>.from(body);
    final cfg = out['generationConfig'];
    final g = cfg is Map ? Map<String, dynamic>.from(cfg) : <String, dynamic>{};
    if (!engine.acceptsSampling) {
      for (final k in const ['temperature', 'topP', 'top_p', 'topK', 'top_k', 'candidateCount', 'candidate_count']) {
        g.remove(k);
      }
    }
    // Only 3.x takes a thinking level at all; a caller's request is honoured
    // there and ignored on an engine that has no such control.
    final level = engine.thinkingLevel == null ? null : (thinking ?? engine.thinkingLevel);
    if (level != null) g['thinkingConfig'] = {'thinkingLevel': level};
    if (g.isNotEmpty) out['generationConfig'] = g;
    return out;
  }

  // static Future<http.Response> queryModel(String apiKey, body) async {
  //   try {
  //     final uri = Uri.parse('$_modelEndpoint?key=$apiKey');
  //     final resp = await http.post(uri, headers: {'Content-Type': 'application/json'}, body: jsonEncode(body));
  //     // final String respstr = 'status=${resp.statusCode}\nheaders=${resp.headers}\nbody=${resp.body}';
  //     if (resp.statusCode == 429) {
  //       // debugPrint("got resp $respstr");
  //       final uri = Uri.parse('$_fallbackModelEndpoint?key=$apiKey');
  //       final resp = await http.post(uri, headers: {'Content-Type': 'application/json'}, body: jsonEncode(body));
  //       return resp;
  //     }
  //     return resp;
  //   } catch (_) {
  //     http.Response resp = http.Response("exception", -1);
  //     return resp;
  //   }
  // }

  // A 429 whose RetryInfo asks us to wait longer than this is a daily-cap
  // exhaustion (per-minute windows recover in <60s). We don't block on those —
  // we return the 429 so the caller can surface "try again later".
  static const Duration _maxBackoff = Duration(seconds: 60);

  // Everything a single call may spend, across every model and retry — request
  // time included, which is the part that actually runs away. Checked before
  // every request and every backoff, not only between passes.
  //
  // The default is sized for an *interactive* call, where someone is watching a
  // spinner. [_kBulkTotalWait] is the other case.
  static const Duration _maxTotalWait = Duration(seconds: 150);

  /// The budget for a generation that runs to minutes: the Listen batch, the
  /// story, and the word-list generator.
  ///
  /// The third is the one that is genuinely *watched* — `word_lists_screen`
  /// shows a per-chunk count while it runs — and it holds this budget anyway,
  /// because 150s is less than one successful chunk took when measured
  /// (see the call site in `generateSentencesForWords`). A deadline below the
  /// work's own latency does not make it interactive, it only throws away calls
  /// that were about to succeed.
  ///
  /// 150s cannot ride out the thing that actually stops these calls. A free-tier
  /// 503 ("this model is currently experiencing high demand") is not a blip —
  /// Google acknowledges it as recurring overload, and it has lasted hours at a
  /// stretch, clustered by time of day. Against that, giving up after two and a
  /// half minutes only moves the retry to the learner, who presses the button
  /// again and pays the same time for the same answer. These two calls are the
  /// ones that can afford to wait instead: they run in the background, produce a
  /// whole batch at once, and `AiActivityBanner` already says what they are
  /// doing and why, so a long wait reads as progress rather than as a hang.
  static const Duration _kBulkTotalWait = Duration(minutes: 8);

  /// How long a model that answered 5xx is left out of the chain.
  ///
  /// "The model is overloaded" is usually momentary, which is why one earns
  /// [_kOverloadRetries] immediate retries on itself — but *usually* is not
  /// always, and the failure mode when it isn't is expensive. In November 2026
  /// `gemini-3.8-flash` returned 503 to this project for days while 3.6 and
  /// 3.5-flash-lite answered normally. In that state asking 3.8 first on every
  /// pass is pure cost: three refusals and two backoffs, paid before the chain
  /// reaches a model that can answer, and all of it out of the one budget the
  /// call shares — which is most of why generation stopped working at all rather
  /// than merely getting slower.
  ///
  /// Ten minutes is long enough that it isn't re-paid on every press, and short
  /// enough that recovery needs no action from anyone: the first call after it
  /// lapses tries the model again, and one success is all it takes.
  static const Duration _kOverloadCooldown = Duration(minutes: 10);

  // Model id → the time it may be asked again. Deliberately **not** persisted:
  // a restart should re-probe rather than inherit a verdict that may be an hour
  // stale, and the state is worth nothing across sessions anyway.
  static final Map<String, DateTime> _coolUntil = {};

  /// Whether [model] is still inside its overload cooldown, clearing the entry
  /// once it isn't so the map cannot grow without bound.
  static bool _isCooling(String model) {
    final until = _coolUntil[model];
    if (until == null) return false;
    if (DateTime.now().isBefore(until)) return true;
    _coolUntil.remove(model);
    return false;
  }

  // One HTTP request.
  //
  // Long on purpose. The first model in the chain is the one doing the actual
  // work — twenty-odd sentences with translations, with thinking on — and that
  // genuinely runs to a minute or more. A tighter cap made things *slower*, not
  // safer: it cut off a generation that was going to succeed, threw the work
  // away, and fell through to models that refuse instantly because the minute's
  // quota is already spent, before a later pass came back to the first model and
  // finally got the answer. This is here only to catch a request that has truly
  // stopped answering.
  static const Duration _requestTimeout = Duration(seconds: 120);

  // The floor under a clamped request budget.
  //
  // A request is bounded by what is left of the call's deadline (see
  // [_requestBudget]) but never by *nothing*: a model that is going to refuse
  // does it in milliseconds, and that refusal is worth having, since it is how
  // the chain reaches a model that can answer. So a request made with the
  // deadline already spent still gets long enough to say "rate-limited" —
  // enough for every outcome except the slow generation the clamp exists to
  // cut off.
  static const Duration _kMinRequestBudget = Duration(seconds: 15);

  /// How long the next request may take: [_requestTimeout], or the time left
  /// before [deadline], whichever is sooner — floored at [_kMinRequestBudget].
  ///
  /// This is what makes [_maxTotalWait] mean anything. The deadline used to be
  /// consulted only *between* requests, while each request carried the full
  /// [_requestTimeout] of its own, so three models that each hung spent 360s
  /// against a 150s budget — the "it takes forever to tell me it failed" case,
  /// and one no check placed between requests could ever have caught, because
  /// the entire overrun happens inside one of them. Clamping per request bounds
  /// the whole call at roughly the deadline plus one floor, while still letting
  /// the first model have its full minute when it is the only thing running.
  static Duration _requestBudget(DateTime deadline) {
    final left = deadline.difference(DateTime.now());
    if (left >= _requestTimeout) return _requestTimeout;
    return left > _kMinRequestBudget ? left : _kMinRequestBudget;
  }

  // "The model is overloaded" (5xx) is momentary, unlike a quota refusal.
  // Stepping straight down the chain for it means the best model is barely ever
  // used — a story written by 3.5-flash-lite when 3.8 would have answered a
  // couple of seconds later. So a 5xx is retried on the *same* model first; a 429 gets no
  // such retry, since a quota refusal repeats.
  static const int _kOverloadRetries = 2;

  /// How many extra goes a model gets at producing a *usable* reply. One, where
  /// an overloaded model gets two, because the two failures cost different
  /// amounts and repeat for different reasons: a 5xx comes back in moments and
  /// is genuinely momentary, while a truncated generation has already run for a
  /// minute and will truncate again at the same ceiling unless something
  /// varies. One retry is worth it — that is how often this clears in practice,
  /// and it is the whole reason the third attempt by hand worked — and a second
  /// would mostly spend another minute to say the same thing.
  static const int _kUnusableRetries = 1;
  static const Duration _kOverloadBackoff = Duration(seconds: 2);

  /// Parses `error.details[].retryDelay` (e.g. "27s") from a 429 body.
  static Duration? _retryDelayFrom(String body) {
    try {
      final details = (jsonDecode(body)['error']?['details'] as List?) ?? const [];
      for (final d in details) {
        if (d is Map && (d['@type']?.toString().contains('RetryInfo') ?? false)) {
          final m = RegExp(r'^(\d+(?:\.\d+)?)s$').firstMatch((d['retryDelay'] ?? '').toString().trim());
          if (m != null) return Duration(milliseconds: (double.parse(m.group(1)!) * 1000).round());
        }
      }
    } catch (_) {}
    return null;
  }

  /// True if a 429 body is a *daily* quota exhaustion (vs a per-minute window).
  /// Waiting it out is pointless, so callers should bail immediately.
  static bool isDailyQuota(String body) {
    try {
      final details = (jsonDecode(body)['error']?['details'] as List?) ?? const [];
      for (final d in details) {
        if (d is Map && (d['@type']?.toString().contains('QuotaFailure') ?? false)) {
          for (final v in (d['violations'] as List?) ?? const []) {
            final id = '${(v as Map)['quotaId'] ?? ''} ${v['quotaMetric'] ?? ''}'.toLowerCase();
            if (id.contains('perday') || id.contains('per_day') || id.contains('per day')) return true;
          }
        }
      }
    } catch (_) {}
    return false;
  }

  static Future<http.Response> _post(String endpoint, String apiKey, body) => http.post(
    Uri.parse('$endpoint?key=$apiKey'),
    headers: {'Content-Type': 'application/json'},
    body: jsonEncode(body),
  );

  static Future<http.Response> queryModel(
    String apiKey,
    body, {
    int maxRetries = 3,
    bool allowFallback = true,
    String? thinking,
    // Everything this call may spend. Defaults to the interactive budget; the
    // background generators pass [_kBulkTotalWait].
    Duration? totalWait,
    // Start one notch below the flagship — see [AiEngine.workhorseChain], which
    // carries the measurements. For a generator doing bookkeeping rather than
    // writing, where the flagship is several times slower for no better answer.
    bool workhorseFirst = false,
  }) async {
    try {
      body = _adaptBody(body, thinking: thinking);
      // A caller may want the primary model only (e.g. manual re-translate,
      // which must not silently produce a weaker lite translation). It then gets
      // the failure back and can say "try again later" instead of caching worse
      // output.
      // `allowFallback: false` keeps meaning "the primary or nothing", which is
      // the stronger claim and so wins over [workhorseFirst]: a manual
      // re-translate must ask the good model or fail, never quietly settle for
      // a quicker one.
      final chain = allowFallback ? (workhorseFirst ? engine.workhorseChain : engine.models) : [engine.primaryModel];
      // A model inside its overload cooldown is skipped — but **never all of
      // them**. The cooldown is an optimisation about where to start, not a
      // verdict on whether the chain is usable, and an empty walk would turn a
      // passing outage into a hard failure for ten minutes. Falling back to the
      // full chain also means `allowFallback: false` still reaches its primary:
      // a manual re-translate has to ask the good model or fail, never quietly
      // produce something weaker.
      //
      // Recomputed per pass rather than once, which is the half that matters
      // inside a single call: a model cooled by *this* call's first pass is then
      // skipped by its later ones, instead of being asked four times over with
      // three attempts and two backoffs each. Hoisting it would have left that
      // waste exactly where it was and only helped the following call.
      List<String> walkFor() {
        final live = [
          for (final m in chain)
            if (!_isCooling(m)) m,
        ];
        return live.isEmpty ? chain : live;
      }

      // A hard wall-clock stop. Without it a chain of five models, each with its
      // own RetryInfo backoff, can spin for minutes behind a spinner while the
      // user waits on what is meant to be an interactive action.
      final deadline = DateTime.now().add(totalWait ?? _maxTotalWait);
      _lastReason = null;

      // Nullable: every model in the chain can time out without ever producing
      // a response to hold onto.
      http.Response? last;
      // One pass down the chain, then up to [maxRetries] more after a backoff.
      for (var attempt = 0; attempt <= maxRetries; attempt++) {
        var dailyCapped = false;
        final walk = walkFor();
        for (final model in walk) {
          // An early exit, and only once a pass has already been made: the
          // chain is walked once whatever the clock says, because a model that
          // refuses does it in milliseconds and that refusal is how the chain
          // reaches one that answers. Gating this on `attempt > 0` is therefore
          // deliberate — what keeps a *slow* chain inside the deadline is
          // [_requestBudget] clamping each request, not this check, which can
          // only ever fire between two of them.
          if (DateTime.now().isAfter(deadline) && attempt > 0) {
            activity.value = '';
            return last ?? _noAnswer();
          }
          http.Response? resp;
          var overloadTries = 0;
          var unusableTries = 0;
          // Why the last 200 was no good, null while it was fine. Declared out
          // here because the chain walk below has to tell "this model answered
          // badly" from "this model refused", and they arrive as the same code.
          String? unusable;
          while (true) {
            // Held in a local because the catch below reports it: "timed out
            // after 120s" was simply untrue of any request but the first.
            final budget = _requestBudget(deadline);
            try {
              resp = await _postAnnounced(
                model,
                apiKey,
                body,
                // A fallback is announced at once — something already went wrong.
                // The very first attempt only announces itself if it turns out to
                // be slow, so a normal quick call stays silent.
                immediate: !(model == walk.first && attempt == 0 && overloadTries + unusableTries == 0),
                timeout: budget,
              );
            } on TimeoutException {
              // Treated exactly like a 5xx: this model isn't answering, the next
              // one might.
              _recordFailure(model, 'timed out after ${budget.inSeconds}s');
              _lastReason = '${_shortName(model)} timed out';
              resp = null;
              break;
            }
            // A 200 the caller cannot parse is a failure of the request, not of
            // the caller, so it is judged here beside the status code. It is
            // logged at once: the whole point is that it stops being invisible,
            // whether or not the retry below goes on to rescue it.
            unusable = resp.statusCode == 200 ? _unusableReason(resp) : null;
            if (unusable != null) {
              _recordUse(model);
              _recordFailure(model, 'unusable reply — $unusable');
            }
            // Only an overloaded model earns another go at itself, and only
            // while there is time left for it. An unusable reply earns fewer.
            final again = unusable != null
                ? unusableTries < _kUnusableRetries
                : resp.statusCode >= 500 && overloadTries < _kOverloadRetries;
            if (!again || DateTime.now().isAfter(deadline)) break;
            if (unusable != null) {
              unusableTries++;
              activity.value = '${_shortName(model)} answered incompletely — trying again…';
            } else {
              overloadTries++;
              activity.value = '${_shortName(model)} busy — trying it again…';
            }
            await Future.delayed(_kOverloadBackoff * (overloadTries + unusableTries));
          }
          if (resp == null) continue;
          if (unusable != null) {
            // Like a 5xx: ask the next model. Kept as `last` so that if nobody
            // does better the caller receives the real reply and reports what
            // was wrong with it (`badReply`) instead of a generic outage.
            _lastReason = '${_shortName(model)} answered incompletely';
            last = resp;
            // The one place the deadline is honoured on the first pass too. The
            // others cost a fast refusal each; this one has already paid for a
            // full generation per try, and walking a three-model chain after
            // that is how a minute's wait becomes six.
            if (DateTime.now().isAfter(deadline)) {
              activity.value = '';
              return resp;
            }
            continue;
          }
          if (resp.statusCode == 200) {
            _recordUse(model);
            activity.value = '';
            return resp;
          }
          _recordError(model, resp);
          last = resp;
          // Reached only after the in-call retries above are spent, so this is
          // a model that refused, waited, and refused again — sustained
          // overload rather than a spike. Leave it out of the chain for a while
          // so the *next* call starts somewhere that answers. Only 5xx: a 429
          // is a quota refusal whose window is its own, and cooling the primary
          // on one would quietly move every generation onto the Lite at the end
          // of the chain.
          if (resp.statusCode >= 500) _coolUntil[model] = DateTime.now().add(_kOverloadCooldown);
          // Worth asking the next model: it is rate-limited (429), overloaded or
          // erroring server-side (5xx), or simply not available to this key
          // (404 — which is exactly what a model the account can't use returns,
          // and aborting the whole chain on it would make one missing model look
          // like a total outage). Anything else — a bad key, a malformed
          // request — will fail identically everywhere, so report it now.
          final worthNext = resp.statusCode == 429 || resp.statusCode == 404 || resp.statusCode >= 500;
          if (!worthNext) {
            activity.value = '';
            return resp;
          }
          _lastReason = '${_shortName(model)} ${_shortReason(resp.statusCode)}';
          dailyCapped = dailyCapped || isDailyQuota(resp.body);
        }
        // Every model failed. A daily cap won't lift by waiting, and a caller
        // that opted out of fallbacks wants the failure now, not in a minute.
        if (dailyCapped || !allowFallback) {
          activity.value = '';
          return last ?? _noAnswer();
        }
        // Per-minute window: honor RetryInfo with bounded backoff (recovers <60s).
        final delay = last == null ? null : _retryDelayFrom(last.body);
        if (delay == null || delay > _maxBackoff || DateTime.now().add(delay).isAfter(deadline)) {
          activity.value = '';
          return last ?? _noAnswer();
        }
        activity.value = 'Every model busy — waiting ${delay.inSeconds}s…';
        _lastReason = null;
        await Future.delayed(delay + const Duration(milliseconds: 300));
      }
      activity.value = '';
      return last ?? _noAnswer();
    } catch (e) {
      activity.value = '';
      // Keep the real cause (SocketException, HandshakeException, etc.)
      throw AiException('Network/HTTP failure calling Gemini: $e');
    }
  }

  /// Evaluate a user's "prediction" answer using the AI model.
  ///
  /// The evaluator should be *meaning-aware* and forgiving about:
  /// - phonetic/transliteration input (e.g. Greeklish)
  /// - minor typos
  /// - missing tonos/diacritics
  /// - acceptable alternate word order
  ///
  /// Returns a JSON-like Map with these fields:
  /// - verdict: correct | mostly_correct | partially_correct | incorrect
  /// - score: 0..1
  /// - normalized_user_l2: a best-effort rewrite of the user's answer into the target script
  /// - feedback_short: 1-2 lines, friendly
  /// - feedback_detail: short actionable notes
  /// - target_word: assessment about the word-of-interest (can be empty)
  static Future<Map<String, dynamic>> evaluatePrediction({
    required String apiKey,
    required String knownLanguage,
    required String targetLanguage,
    required String promptL1,
    required String expectedL2,
    required String userAnswer,
    required String wordOfInterestL2,
    required String wordOfInterestL1,
  }) async {
    if (apiKey.trim().isEmpty) {
      throw Exception('AI API key is empty (set it in Settings).');
    }

    final prompt =
        '''
You are a strict-but-kind language tutor and evaluator.

KNOWN LANGUAGE: $knownLanguage
TARGET LANGUAGE: $targetLanguage

TASK:
Given:
1) The prompt in the known language (what the learner saw)
2) The expected answer in the target language (canonical)
3) The learner's typed answer (may include Latin transliteration/phonetics, missing accents, small typos)
4) The "word of interest" (the word the sentence was generated from), in both languages

Decide how correct the learner's answer is.

IMPORTANT RULES:
- Be meaning-aware. If the learner wrote an equivalent sentence that conveys the same meaning, count it as correct.
- Be forgiving about word order if meaning is preserved.
- Be forgiving about missing tonos/diacritics.
- If the learner used Latin transliteration or phonetics, treat it as an attempt to write the target language and map it mentally to the target script.
- If the learner mixed some known-language words, don't fail them automatically; judge whether they correctly produced the key target-language parts and meaning.
- Prefer encouragement. If it's correct, be HAPPY.

INPUT:
PROMPT: $promptL1
EXPECTED: $expectedL2
LEARNER_ANSWER: $userAnswer
WORD_OF_INTEREST_TARGET: $wordOfInterestL2
WORD_OF_INTEREST_KNOWN: $wordOfInterestL1

OUTPUT FORMAT (VERY IMPORTANT):
Return ONLY a JSON object and nothing else.
No markdown, no code fences, no explanations outside JSON.

The JSON must be:
{
  "verdict": "correct"|"mostly_correct"|"partially_correct"|"incorrect",
  "score": number,
  "normalized_user_l2": string,
  "feedback_short": string,
  "feedback_detail": string,
  "target_word": string
}

Guidance for score:
- correct: 0.92..1.0
- mostly_correct: 0.75..0.91
- partially_correct: 0.45..0.74
- incorrect: 0.0..0.44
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
          'type': 'object',
          'properties': {
            'verdict': {
              'type': 'string',
              'enum': ['correct', 'mostly_correct', 'partially_correct', 'incorrect'],
            },
            'score': {'type': 'number'},
            'normalized_user_l2': {'type': 'string'},
            'feedback_short': {'type': 'string'},
            'feedback_detail': {'type': 'string'},
            'target_word': {'type': 'string'},
          },
          'required': ['verdict', 'score', 'normalized_user_l2', 'feedback_short', 'feedback_detail', 'target_word'],
        },
        // Keep it cheap + deterministic.
        'temperature': 0.2,
      },
    };

    final resp = await queryModel(apiKey, body);
    final text = requireReplyText(resp, 'evaluatePrediction');

    late Object? out;
    try {
      out = jsonDecode(text);
    } catch (e) {
      badReply(resp, 'evaluatePrediction', e);
    }
    if (out is! Map) badReply(resp, 'evaluatePrediction', 'reply was not a JSON object');
    return out.cast<String, dynamic>();
  }

  /// Maps the model's `word_type` string onto the enum. Anything unrecognised
  /// becomes [WordType.other], which is also what an older cached response
  /// without the field yields.
  static WordType _wordTypeFrom(String? raw) {
    final v = (raw ?? '').trim().toLowerCase();
    if (v.contains('both')) return WordType.both;
    if (v.contains('verb')) return WordType.verb;
    if (v.contains('noun')) return WordType.noun;
    return WordType.other;
  }

  static ({String wordL2, String wordL1, WordType type, String typeLabel, List<WordSentence> sentences})
  _parseWordAndSentencesJson({
    required String jsonString,
    required String fallbackWord,
    required String fallbackKnownWord,
    required List<String> connectorWords,
  }) {
    final decoded = jsonDecode(jsonString);
    if (decoded is! Map) throw Exception('AI returned non-object JSON for combined word+sentences.');

    final wordL2 = ((decoded['word_l2'] as String?) ?? '').trim();
    final outWord = wordL2.isEmpty ? fallbackWord : wordL2;

    final wordL1 = ((decoded['word_l1'] as String?) ?? '').trim();
    final outKnownWord = wordL1.isEmpty ? fallbackKnownWord : wordL1;

    final raw = decoded['sentences'];
    if (raw is! List) throw Exception('AI combined response missing "sentences" array.');

    final result = <WordSentence>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final l2raw = (item['l2'] as String? ?? '').trim();
      final l2 = normalizeMarkersWithConnectorPolicy(l2raw, connectorWords);
      final l1 = (item['l1'] as String? ?? '').trim();
      if (l2.isEmpty && l1.isEmpty) continue;
      final l1conj = (item['l1conj'] as String? ?? outKnownWord).trim();
      // A sentence may carry its own base word: for an ambiguous entry the two
      // senses are usually different lexemes in L2 (English "walk" is
      // περπατάω but περπάτημα), and the cloze needs the one this sentence
      // actually uses.
      final own = (item['word'] as String? ?? '').trim();
      result.add(WordSentence(l2: l2, l1: l1, word: own.isEmpty ? outWord : own, translatedWord: l1conj));
    }

    final rawType = (decoded['word_type'] as String? ?? '').trim();
    return (
      wordL2: outWord,
      wordL1: outKnownWord,
      type: _wordTypeFrom(rawType),
      typeLabel: rawType.isEmpty ? WordType.other.label : rawType,
      sentences: result,
    );
  }

  /// Normalize a user-typed language name to a canonical English name
  /// (e.g. "ellinika", "Ελληνικά", "gr" -> "Greek").
  /// If anything goes wrong, just return the original input trimmed.
  static String _normKey(String s) {
    final lower = s.trim().toLowerCase();
    final cleaned = lower.replaceAll(RegExp(r"[_\-.,/\\()\[\]{}:;'|]+"), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    return cleaned;
  }

  static String? _commonLanguageLookup(String input) {
    final k = _normKey(input);

    // Common aliases → canonical English name
    const map = <String, String>{
      // English
      'en': 'English',
      'eng': 'English',
      'english': 'English',

      // Greek
      'el': 'Greek',
      'ell': 'Greek',
      'gr': 'Greek',
      'greek': 'Greek',
      'modern greek': 'Greek',
      'ελληνικά': 'Greek',
      'ελληνικα': 'Greek',

      // Hebrew
      'he': 'Hebrew',
      'heb': 'Hebrew',
      'hebrew': 'Hebrew',
      'עברית': 'Hebrew',

      // German
      'de': 'German',
      'deu': 'German',
      'ger': 'German',
      'german': 'German',
      'deutsch': 'German',

      // French
      'fr': 'French',
      'fra': 'French',
      'french': 'French',
      'français': 'French',
      'francais': 'French',

      // Spanish
      'es': 'Spanish',
      'spa': 'Spanish',
      'spanish': 'Spanish',
      'español': 'Spanish',
      'espanol': 'Spanish',

      // Italian
      'it': 'Italian',
      'ita': 'Italian',
      'italian': 'Italian',
      'italiano': 'Italian',

      // Portuguese
      'pt': 'Portuguese',
      'por': 'Portuguese',
      'portuguese': 'Portuguese',
      'português': 'Portuguese',
      'portugues': 'Portuguese',

      // Russian
      'ru': 'Russian',
      'rus': 'Russian',
      'russian': 'Russian',
      'русский': 'Russian',

      // Turkish
      'tr': 'Turkish',
      'tur': 'Turkish',
      'turkish': 'Turkish',
      'türkçe': 'Turkish',
      'turkce': 'Turkish',

      // Arabic
      'ar': 'Arabic',
      'ara': 'Arabic',
      'arabic': 'Arabic',
      'العربية': 'Arabic',

      // Chinese
      'zh': 'Chinese',
      'chi': 'Chinese',
      'chinese': 'Chinese',
      '中文': 'Chinese',

      // Japanese
      'ja': 'Japanese',
      'jpn': 'Japanese',
      'japanese': 'Japanese',
      '日本語': 'Japanese',

      // Korean
      'ko': 'Korean',
      'kor': 'Korean',
      'korean': 'Korean',
      '한국어': 'Korean',
    };

    return map[k];
  }

  /// Normalize a user-typed language name to a canonical English name.
  ///
  /// Order:
  /// 1) common offline aliases
  /// 2) cached conversions (stored/loaded in settings)
  /// 3) Gemini (only if apiKey provided)
  ///
  /// If Gemini is used and succeeds, this updates [cache] (if provided).
  static Future<String> normalizeLanguageName({
    required String apiKey,
    required String userInput,
    Map<String, String>? cache,
  }) async {
    final input = userInput.trim();
    if (input.isEmpty) return input;

    // 1) Offline common lookup
    final common = _commonLanguageLookup(input);
    if (common != null) {
      cache?[_normKey(input)] = common;
      return common;
    }

    // 2) Cache lookup
    final key = _normKey(input);
    final cached = cache?[key];
    if (cached != null && cached.trim().isNotEmpty) {
      return cached.trim();
    }

    // 3) Gemini fallback (only if key exists)
    final keyTrimmed = apiKey.trim();
    if (keyTrimmed.isEmpty) return input;

    final prompt =
        '''
You normalize language names.

The user types something that *means* a language:
- It might be in English ("Greek", "english", "modern greek", "deutsch").
- It might be in the local language ("Ελληνικά", "Français", "עברית").
- It might be an abbreviation ("el", "en", "gr", "heb").
- It might contain minor typos ("greeek", "engish").

TASK:
1. Infer which language they mean.
2. Return ONLY a short English language name, like:
   - "Greek"
   - "English"
   - "German"
   - "Hebrew"
   - "Modern Greek"
3. If you really cannot tell, just return the original input unchanged.
4. No quotes, no extra words, no explanation.

USER INPUT: "$input"
''';

    final body = {
      'contents': [
        {
          'parts': [
            {'text': prompt},
          ],
        },
      ],
    };

    final resp = await queryModel(apiKey, body);
    // Fails soft throughout: [replyText] is null for a non-200 and for a body
    // that won't parse, so every "no answer" lands on the same return.
    final text = replyText(resp);
    if (text == null) {
      noteBadReply(resp, 'normalizeWordToTargetScript', null);
      return input;
    }

    final normalized = text.split('\n').first.trim();
    if (normalized.isEmpty) {
      noteBadReply(resp, 'normalizeWordToTargetScript', 'reply held no word');
      return input;
    }

    cache?[key] = normalized;
    return normalized;
  }

  //   // Translate a single word from known language (L1) into target language (L2).
  //   static Future<String> translateSingleWordToTarget({
  //     required String apiKey,
  //     required String input,
  //     required String knownLanguage,
  //     required String targetLanguage,
  //   }) async {
  //     if (apiKey.trim().isEmpty) {
  //       throw Exception('AI API key is empty (set it in Settings).');
  //     }
  //
  //     final prompt = '''
  // You translate a *single word* into the TARGET LANGUAGE.
  //
  // KNOWN LANGUAGE (L1): $knownLanguage
  // TARGET LANGUAGE (L2): $targetLanguage
  //
  // USER INPUT (L1): "$input"
  //
  // Rules:
  // 1. Translate this into ONE common, natural word in $targetLanguage.
  // 2. Use the correct native script of $targetLanguage (e.g. Greek letters for Greek, Cyrillic for Russian).
  // 3. If the input already looks like a correct $targetLanguage word, return it unchanged.
  // 4. Return ONLY the final L2 word, no quotes, no explanation, no extra text.
  // ''';
  //
  //     final body = {
  //       'contents': [
  //         {
  //           'parts': [
  //             {'text': prompt},
  //           ],
  //         },
  //       ],
  //     };
  //
  //     final resp = await queryModel(apiKey, body);
  //
  //     if (resp.statusCode != 200) {
  //       // throw Exception('AI error ${resp.statusCode}: ${resp.body}');
  //       _throwAiError(resp, 'translateSingleWordToTarget');
  //     }
  //
  //     final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
  //     final candidates = decoded['candidates'] as List?;
  //     if (candidates == null || candidates.isEmpty) {
  //       throw Exception('AI returned no candidates for translateSingleWordToTarget');
  //     }
  //
  //     final content = candidates.first['content'] as Map<String, dynamic>?;
  //     final parts = content?['parts'] as List?;
  //     if (parts == null || parts.isEmpty) {
  //       throw Exception('AI returned empty content for translateSingleWordToTarget');
  //     }
  //
  //     final text = (parts.first['text'] as String? ?? '').trim();
  //     if (text.isEmpty) {
  //       throw Exception('AI returned empty text for translateSingleWordToTarget');
  //     }
  //
  //     return text.split('\n').first.trim();
  //   }

  /// Option A: one request that (a) produces/normalizes the final L2 word and (b) generates the sentences.
  /// This is used when adding a new word, to avoid doing two back-to-back Gemini calls.
  static Future<({String wordL2, String wordL1, WordType type, String typeLabel, List<WordSentence> sentences})>
  generateWordAndSentences({
    required String apiKey,
    String? wordL1,
    String? wordL2,
    required String knownLanguage,
    required String targetLanguage,
    required int simpleCount,
    required int conjugatedCount,
    required List<String> connectorWords,
  }) async {
    var sc = simpleCount;
    var cc = conjugatedCount;
    if (defaultTargetPlatform == TargetPlatform.linux) {
      sc = min(1, sc);
      cc = min(5, cc);
    }
    if (apiKey.trim().isEmpty) throw Exception('AI API key is empty (set it in Settings).');

    final l1 = (wordL1 ?? '').trim();
    final l2 = (wordL2 ?? '').trim();
    if (l1.isEmpty && l2.isEmpty) throw Exception('Enter a word in either known or target language.');
    if (l1.isNotEmpty && l2.isNotEmpty) throw Exception('Please fill only one of the two fields, not both.');

    final total = sc + cc;
    // The model decides the part of speech while it is already reading and
    // normalizing the word — strictly easier than what it is doing anyway, and
    // it cannot be overruled by a mis-tapped dropdown. Free text, not a fixed
    // set: parts of speech don't enumerate cleanly, and a word that is two of
    // them is exactly the case worth teaching both sides of.
    const typeText = '''DECIDE IT YOURSELF from the input word, and report it in "word_type".
- A short lower-case label: "verb", "noun", "adjective", "adverb",
  "preposition", "phrase"… whatever the word actually is.
- If it is commonly used as MORE THAN ONE part of speech, do NOT pick one.
  Give a combined label — "verb & noun", "noun & adjective" — and split TASK
  B's sentences between those senses, roughly evenly and interleaved rather
  than grouped, so the learner meets both as they go.
- Judge that ambiguity in the language the user typed the word in. Combine at
  most two senses: the two most common ones.
- When the senses are different words in the target language, WORD_L2 is the
  more common sense, and each sentence of another sense carries its own base
  form in that sentence's "word" field (still exactly one [[...]] per sentence,
  around whichever word that sentence is teaching).''';
    final connectorsList = connectorWords.where((w) => w.trim().isNotEmpty).toList();
    final connectorsText = connectorsList.isEmpty ? '[]' : '[${connectorsList.map((w) => '"$w"').join(', ')}]';

    final inputSection = l2.isNotEmpty
        ? '''
USER INPUT WORD (might be phonetic LATIN or already correct L2): "$l2"

TASK A (normalize the word to L2):
1. If the word is phonetic Latin, convert it into the correct native $targetLanguage script.
2. If it is already in the correct script, keep it as-is.
3. Output the final normalized L2 word as: WORD_L2
4. Output the final normalized L1 word as: WORD_L1
'''
        : '''
USER INPUT WORD (L1): "$l1"

TASK A (translate to L2):
1. Translate this into ONE common, natural word in $targetLanguage.
2. Use the correct native script of $targetLanguage (e.g. Greek letters for Greek, Cyrillic for Russian).
3. If the input already looks like a correct $targetLanguage word, return it unchanged.
4. Output the final L2 word as: WORD_L2
5. Output the final L1 word as: WORD_L1 in $knownLanguage
7. If the input L1 is not in $knownLanguage, translate it to $knownLanguage and output as WORD_L1
''';

    final prompt =
        '''
You are an expert language generator.

TARGET LANGUAGE (L2): $targetLanguage
KNOWN LANGUAGE (L1): $knownLanguage

WORD TYPE:
$typeText

CONNECTOR WORDS (very important):
$connectorsText

$inputSection

TASK B (generate sentences using WORD_L2):

Rules:
1. Generate $total very short, simple sentences in L2 using WORD_L2.
2. First $sc sentences:
   - Use the simplest form of WORD_L2
     - verbs: 1st person present
     - nouns: base form (nominative singular)
3. Next $cc sentences:
   - Use other natural forms (different tenses/persons/cases/etc.).
4. CONNECTORS USAGE (IMPORTANT):
   - In AT LEAST 70% of the sentences, use ONE OR MORE of the connector words from: $connectorsText
   - Use them exactly as written (correct script), unless a very small change is required by grammar.
   - You can repeat the same connector across many sentences.
   - If there are no connector words (empty list), just ignore this rule.
5. Vocabulary:
   - Use only very common, easy words besides WORD_L2 and the connectors.
   - Sentences must be short and simple.
6. For WORD_L2 inside each L2 sentence:
   - Surround ONLY the main word form with [[double square brackets]].
   - There must be EXACTLY ONE [[...]] per sentence.
   - Do NOT put [[ ]] around connector words.
   - If the main word appears more than once, mark ONLY the FIRST occurrence.
   Example: Χθες [[πήγα]] στο σχολείο.
   BAD: [[και]] [[πήγα]] ...
   GOOD: και [[πήγα]] ...

For each sentence, return:
- "l2": sentence in target language (L2, correct script)
- "l1": sentence translated into known language (L1)

RETURN FORMAT (VERY IMPORTANT):
Return ONLY a JSON object and nothing else.
No explanations, no markdown, no comments.

The JSON object must be:
{
  "word_l2": "...",
  "word_l1": "...",
  "word_type": "verb" | "noun" | "adjective" | "noun & adjective" | ...,
  "sentences": [
    {"l2": "...", "l1": "...", "word": "base L2 word this sentence teaches"},
    ...
  ]
}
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
          'type': 'object',
          'properties': {
            'word_l2': {'type': 'string', 'description': 'Final L2 word in correct script.'},
            'word_l1': {'type': 'string', 'description': 'Final L1 word in correct script.'},
            'word_type': {
              'type': 'string',
              'description':
                  'Short lower-case part-of-speech label for the input word, e.g. "verb", "adjective". When '
                  'the word is commonly two parts of speech, a combined label such as "noun & adjective", '
                  'and the sentences must then cover both senses.',
            },
            'sentences': {
              'type': 'array',
              'items': {
                'type': 'object',
                'properties': {
                  'l2': {
                    'type': 'string',
                    'description': 'L2 sentence. MUST contain exactly one [[...]] around the word form.',
                  },
                  'l1': {'type': 'string', 'description': 'L1 translation.'},
                  'word': {
                    'type': 'string',
                    'description':
                        'Base L2 form this sentence teaches. Same as word_l2 except for the other sense of a '
                        '"both" word, where it is that sense\'s own word.',
                  },
                },
                'required': ['l2', 'l1'],
              },
            },
          },
          'required': ['word_l2', 'word_l1', 'word_type', 'sentences'],
        },
      },
    };

    final resp = await queryModel(apiKey, body);
    final text = requireReplyText(resp, 'generateWordAndSentences');

    late ({String wordL2, String wordL1, WordType type, String typeLabel, List<WordSentence> sentences}) parsed;
    try {
      parsed = _parseWordAndSentencesJson(
        jsonString: text,
        fallbackWord: l2.isNotEmpty ? l2 : l1,
        fallbackKnownWord: l1,
        connectorWords: connectorWords,
      );
    } catch (e) {
      badReply(resp, 'generateWordAndSentences', e);
    }
    var sentences = parsed.sentences;
    if (sentences.length > total) sentences = sentences.take(total).toList();
    if (sentences.isEmpty) badReply(resp, 'generateWordAndSentences', 'no sentences in the reply');

    return (
      wordL2: parsed.wordL2,
      wordL1: parsed.wordL1,
      type: parsed.type,
      typeLabel: parsed.typeLabel,
      sentences: sentences,
    );
  }

  static Future<List<WordSentence>> generateSentences({
    required String apiKey,
    required String word,
    required String knownWord,

    /// The label the AI gave this word when it was added, passed back verbatim
    /// so a later batch is shaped like the first instead of quietly narrowing
    /// a two-sense word to one.
    required String typeLabel,
    required String knownLanguage,
    required String targetLanguage,
    required int simpleCount,
    required int conjugatedCount,
    required List<String> connectorWords,
  }) async {
    if (defaultTargetPlatform == TargetPlatform.linux) {
      simpleCount = min(1, simpleCount);
      conjugatedCount = min(5, conjugatedCount);
    }
    if (apiKey.trim().isEmpty) {
      throw Exception('AI API key is empty (set it in Settings).');
    }

    final total = simpleCount + conjugatedCount;
    final label = typeLabel.trim().isEmpty ? 'unknown' : typeLabel.trim();
    // A combined label ("noun & adjective") must keep covering both senses here
    // too, or the second batch quietly narrows the word to one of them.
    final typeText = label.contains('&') ? '$label — split the sentences between those senses, interleaved' : label;

    final connectorsList = connectorWords.where((w) => w.trim().isNotEmpty).toList();
    final connectorsText = connectorsList.isEmpty ? '[]' : '[${connectorsList.map((w) => '"$w"').join(', ')}]';

    final prompt =
        '''
You are an expert language generator.

TARGET LANGUAGE (L2): $targetLanguage
KNOWN LANGUAGE (L1): $knownLanguage

MAIN WORD IN L2 (already in correct script): "$word"
WORD TYPE: $typeText

CONNECTOR WORDS (very important):
$connectorsText

Rules:

1. Generate $total very short, simple sentences in L2 using the main word.
2. First $simpleCount sentences:
   - Use the simplest form of the main word
     - verbs: 1st person present
     - nouns: base form (nominative singular)
3. Next $conjugatedCount sentences:
   - Use other natural forms (different tenses/persons/cases/etc.).

4. CONNECTORS USAGE (IMPORTANT):
   - In AT LEAST 70% of the sentences, use ONE OR MORE of the connector words from:
     $connectorsText
   - Use them exactly as written (correct script), unless a very small change is required by grammar.
   - You can repeat the same connector across many sentences.
   - If there are no connector words (empty list), just ignore this rule.

5. Vocabulary:
   - Use only very common, easy words besides the main word and the connectors.
   - Sentences must be short and simple.
   
6. For the main word:
   - Surround ONLY the main word form with [[double square brackets]].
   - There must be EXACTLY ONE [[...]] per sentence.
   - Do NOT put [[ ]] around connector words.
   - Use the main word EXACTLY once per sentence, even if it's the first word.
Example: 
  Sentence: Χθες [[πήγα]] στο σχολείο.

For each sentence, return:
- "l2": sentence in target language (L2, correct script)
- "l1": sentence translated into known language (L1)
- "L1Conj": the correct conjugated form of the main word (for example: if L1 is english: she will go, i went) 

RETURN FORMAT (VERY IMPORTANT):
Return ONLY a JSON array and nothing else.
No explanations, no markdown, no comments.

Example of the format (structure only):

[
  {"l2": "sentence in L2", "l1": "sentence in L1", "L1Conj": "conjugated main word"},
  {"l2": "sentence in L2", "l1": "sentence in L1", "L1Conj": "conjugated main word"}
]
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
              'l2': {
                'type': 'string',
                'description': 'L2 sentence. MUST contain exactly one [[...]] around the main word form.',
              },
              'l1': {'type': 'string', 'description': 'L1 translation.'},
              'l1conj': {'type': 'string', 'description': 'conjugated main word in L1.'},
            },
            'required': ['l2', 'l1', 'l1conj'],
          },
        },
      },
    };

    final resp = await queryModel(apiKey, body);

    final text = requireReplyText(resp, 'generateSentences');

    // final match = RegExp(r'\[[\s\S]*\]').firstMatch(text);
    // if (match == null) {
    //   throw Exception('AI response did not contain a valid JSON array:\n$text');
    // }
    // final jsonString = match.group(0)!;

    late List<dynamic> list;
    try {
      list = jsonDecode(text.trim()) as List<dynamic>;
    } catch (e) {
      badReply(resp, 'generateSentences', e);
    }

    if (list.length > total) {
      list = list.take(total).toList();
    }

    final result = <WordSentence>[];
    for (final item in list) {
      final m = (item as Map).cast<String, dynamic>();
      final l2raw = (m['l2'] as String? ?? '').trim();
      final l2 = removeDuplicateMainWord(normalizeMarkersWithConnectorPolicy(l2raw, connectorWords));
      final l1 = (m['l1'] as String? ?? '').trim();
      final l1conj = (m['l1conj'] as String? ?? knownWord).trim();
      // debugPrint("got l1conj $l1conj");
      result.add(WordSentence(l2: l2, l1: l1, word: word, translatedWord: l1conj));
    }

    return result;
  }

  /// How many new words a whole short text may carry, whatever its sentence
  /// count. The per-sentence rule alone multiplies: three sentences at two new
  /// words each is six unknowns in a scene the listener has never met, and eight
  /// such texts in a run is dozens of them, none repeated. A long story spends
  /// its new words on people and things that come back, so each one gets several
  /// chances and teaches itself — which is why the story keeps the looser rule.
  static const int _kNewWordsPerText = 2;

  /// How many words a story part may introduce. Counted on **first appearance
  /// only**: a word the story has already used belongs to it, and bringing it
  /// back is how the listener learns it. Counting every appearance would make
  /// "never reuse a word" the cheapest way to comply, destroying the recurrence
  /// that is exactly why a story is easier to follow than a pile of scenes.
  static const int _kNewWordsPerPart = 2;

  /// The hard vocabulary limit, shared by every Listen generator.
  ///
  /// Defined once because the two prompts must not drift: a story and a batch of
  /// micro-texts are heard by the same ears. It replaced an earlier *invitation*
  /// to add new words, which a stronger model read as licence and answered with
  /// prose the learner couldn't follow — pleasant to read, useless to listen to.
  ///
  /// One budget, one scope: [budget] new words per *text*, or per *part* when
  /// [perPart]. There is deliberately **no** per-sentence sub-cap — an extra
  /// "at most two per sentence" rule made the learner's own number unreachable
  /// (two sentences can never spend six), and the number they chose has to be
  /// the number that applies.
  static String _vocabularyCeiling({required int budget, required bool perPart}) {
    final unit = perPart ? 'part' : 'text';
    final rule = budget == 0
        ? '''Use NO new words at all. Every word must be on the list above, or
another form of one, or a name or a number. When you cannot say something with
those words, say something else.'''
        : '''In each $unit, use AT MOST $budget new ${budget == 1 ? 'word' : 'words'} — in the
whole $unit, not per sentence and not on average. Fewer is better. None is
perfectly fine.''';
    final scope = perPart
        ? '''

A word counts as new only the FIRST time the story uses it. After that it belongs
to the story, and using it again is how the listener comes to know it — so when
you need a word you have already introduced, reach for that one rather than for
another new one. Repetition across the parts is what makes a story followable.'''
        : '''

Each of these texts is a scene the listener has never heard, so a new word here
has nothing to lean on and never comes back. That is why the budget is per text,
and small.''';
    final check = budget == 0
        ? "Every word must be on the list; remove any that isn't."
        : 'Count the new words in each $unit against the $budget it is allowed'
              '${perPart ? ', counting only words the story had not used before' : ''}.';
    return '''
VOCABULARY CEILING — THE HARDEST RULE HERE
A word is NEW if neither it nor any other form of it appears in the vocabulary
list above. $rule$scope

A listener cannot stop to look anything up. One unknown word too many and they
are still working on it while the next sentence plays, which costs them the rest.

* Other grammatical forms of a listed word are NOT new: different tense, case,
  number, person, mood, or a participle. Use them freely — that is the point,
  and it is where the variety in these texts should come from.
* Names of people and places do not count, nor do numbers.
* A new word must be inferable from the sentence around it or from what has
  already happened. If it cannot be guessed, use a listed word instead.
* The limit is on WORDS. It is not a limit on the story. A plot can be as
  tense, as awkward or as funny as you like inside a tiny vocabulary — what two
  people want from each other costs nothing to say. So when a sentence will not
  fit, rewrite the sentence; never simplify what happens, and never pick the
  duller of two events because it is easier to word.
* Never spend the budget on a word the listener does not need.

Before you answer, re-read what you have written. $check Rewrite anything over the
limit. Do this check on the finished text, not from memory of intending to comply.
''';
  }

  /// Told to a generator whose vocabulary list is in L2 rather than in the
  /// language the bank is authored in. Shared by both generators for the same
  /// reason [_vocabularyCeiling] is: a story and a batch of micro-texts are
  /// heard by the same ears, and a rule on one and not the other just moves the
  /// problem.
  ///
  /// It is what makes the ceiling enforceable. Given an English list, "a word
  /// this learner knows" is a judgement about what the English would translate
  /// to — made hundreds of times per text, on a model that has every incentive
  /// to decide that a word it wants is probably fine — so the budget was being
  /// overspent however the limit was worded. An L2 list turns the same question
  /// into a lookup, and that is the whole of the fix: no number changes, only
  /// what the model is comparing against.
  ///
  /// It also costs something, which is why it is not simply always on. The list
  /// now contains sentences in the language being written, so copying one is
  /// available in a way it never was before — hence the second half, and hence
  /// the empty string in the other case rather than a reworded paragraph: with
  /// the option off, both prompts are byte-for-byte what they were before it
  /// existed.
  static String _poolInTargetNote(String targetLanguage) =>
      '''

THIS LIST IS IN $targetLanguage
It is not a description of the learner's level. It is the sentences they have
already worked through, in the language you are writing in, so the words on it
are literally the words they know.

That makes the ceiling below something you can CHECK rather than estimate: a
word in your text is new unless that word, or another form of that word, is
somewhere on the list. Read the list and compare, word by word, before you
answer. Do not reason about which word would be the natural equivalent, and do
not assume a word is safe because it is a common one.

It also shows you exactly which sentences to stay clear of. Take the words and
leave the sentences: never reproduce one, never lightly reword one, and never
chain several of them together.
''';

  /// Maximum seed phrases fed to the generator, and the character budget they
  /// share. The point is a broad picture of the learner's vocabulary, so more
  /// is better — but not so much that the reference buries the instructions.
  static const int _kMaxSeedPhrases = 400;
  static const int _kMaxSeedChars = 20000;

  /// How many HTTP requests one run may spend, and how many already-written
  /// openings a request is told to steer away from.
  ///
  /// A run asks for its whole count in **one** request and only makes a second
  /// to top up a shortfall. It used to split the run into fixed 8-text chunks,
  /// which was a mistake: every request re-sends the entire ~20k-character
  /// vocabulary, and Gemini's free tier caps tokens *per minute*, so three or
  /// four of them back-to-back exhausted the quota, every model in the chain
  /// returned 429, and the later chunks died — each after burning its full
  /// `_maxTotalWait` walking the chain. Asking for 25 failed outright; asking
  /// for 20 returned 8 after several minutes. One request per run is what the
  /// quota actually affords, and it is also what the reserve was designed
  /// around.
  static const int _kMaxRequestsPerRun = 2;

  /// Most texts one request may ask for. 24 is not a guess — it is the size
  /// `_kFetchBatch` asked for in a single call for months, so it is known to
  /// fit both the quota and the model's output limit. A larger ask risks a
  /// response long enough to be truncated, which surfaces as a JSON decode
  /// failure rather than anything self-explanatory, so anything above this
  /// spills into the second pass.
  static const int _kMaxTextsPerRequest = 24;
  static const int _kMaxAvoidOpenings = 30;

  /// Generates listening-comprehension texts: long sentences or micro-stories
  /// in L2, each with its L1 translation.
  ///
  /// [knownPhrases] is every sentence from the selected subjects, **flattened**
  /// — no subject grouping, deliberately. Grouped, narrow seed lists made the
  /// model build each story around two or three of them, which a learner who
  /// already knows those phrases can simply recognise rather than decode. As
  /// one large unlabelled pool the list stops steering the plot and does what
  /// it should: describe the vocabulary and level the learner can follow.
  ///
  /// Those phrases are normally in [knownLanguage], which is how the bank is
  /// authored. With [phrasesInTarget] the caller has substituted their cached
  /// [targetLanguage] translations instead — same sentences, other side — and
  /// the prompt says so. See [_poolInTargetNote] for why that matters more than
  /// any wording of the limit itself.
  static Future<List<({String l2, String l1})>> generateListeningTexts({
    required String apiKey,
    required List<String> knownPhrases,
    required String knownLanguage,
    required String targetLanguage,
    required int count,
    required int sentencesPerText,
    bool phrasesInTarget = false,
    // The learner's choice, per generator (see [_kNewWordsPerText] for why the
    // short texts need their own).
    int newWordsPerText = _kNewWordsPerText,
    // The `l2` of texts the learner already has, newest first — so a run does
    // not quietly rewrite what earlier runs produced.
    List<String> avoidTexts = const [],
  }) async {
    if (apiKey.trim().isEmpty) {
      throw Exception('AI API key is empty (set it in Settings).');
    }
    if (knownPhrases.isEmpty) return const [];

    // One request for the whole count, and at most one more to top up a
    // shortfall (see [_kMaxRequestsPerRun]). The variety this generator needed
    // comes from things that cost no extra requests at all: `_seedPairs` gives
    // every text its own shape and place, `avoid` carries the openings of what
    // the learner already has, `within.shuffle()` stops the blandest texts
    // being handed out first, and dedup is on the normalised opening. Splitting
    // the run into more requests was the one change that bought variety with
    // quota, and the quota could not pay.
    final out = <({String l2, String l1})>[];
    final openings = <String>{};
    final avoid = <String>[];
    for (final a in avoidTexts) {
      if (a.trim().isEmpty) continue;
      openings.add(_opening(a));
      avoid.add(_firstWords(a));
    }
    Object? failure;
    for (var pass = 0; pass < _kMaxRequestsPerRun && out.length < count; pass++) {
      final want = min(count - out.length, _kMaxTextsPerRequest);
      List<({String l2, String l1})> chunk;
      try {
        chunk = await _listeningTextChunk(
          apiKey: apiKey,
          knownPhrases: knownPhrases,
          knownLanguage: knownLanguage,
          targetLanguage: targetLanguage,
          count: want,
          sentencesPerText: sentencesPerText,
          newWordsPerText: newWordsPerText,
          phrasesInTarget: phrasesInTarget,
          avoid: avoid.take(_kMaxAvoidOpenings).toList(),
        );
      } catch (e) {
        // Keep what the earlier chunks produced: a short batch beats none, and
        // the next press tries again.
        failure = e;
        break;
      }
      if (chunk.isEmpty) break;
      var added = 0;
      for (final t in chunk) {
        // Near-duplicate, not exact. Two texts that open the same way and
        // differ by a word are the same text to a listener, and `l2` equality
        // never caught one of them.
        if (!openings.add(_opening(t.l2))) continue;
        out.add(t);
        added++;
      }
      avoid.insertAll(0, chunk.map((t) => _firstWords(t.l2)));
      // A pass that produced nothing new means another would too.
      if (added == 0) break;
    }
    if (out.isEmpty && failure != null) throw failure;
    return out.take(count).toList();
  }

  /// A dedup key: the opening of a text, normalised to words. Long enough to
  /// tell two scenes apart, short enough that a reworded duplicate still
  /// collides with the original.
  static String _opening(String text, {int words = 10}) => text
      .toLowerCase()
      .replaceAll(RegExp(r'[^\p{L}\p{N}\s]', unicode: true), ' ')
      .split(RegExp(r'\s+'))
      .where((w) => w.isNotEmpty)
      .take(words)
      .join(' ');

  /// The same opening, left readable, for showing the model what it has
  /// already written.
  static String _firstWords(String text, {int words = 12}) =>
      text.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).take(words).join(' ');

  /// One request's worth of texts; [count] here is the chunk size, not the run.
  ///
  /// [avoid] is the readable opening of every text the learner already has,
  /// including the ones earlier chunks of this same run produced — the
  /// micro-text counterpart of [generateStory]'s `avoidTitles`, and the only
  /// thing that stops chunk three rewriting chunk one.
  static Future<List<({String l2, String l1})>> _listeningTextChunk({
    required String apiKey,
    required List<String> knownPhrases,
    required String knownLanguage,
    required String targetLanguage,
    required int count,
    required int sentencesPerText,
    required int newWordsPerText,
    required bool phrasesInTarget,
    required List<String> avoid,
  }) async {
    // Re-shuffled per chunk, not per run: with a bank larger than the budget
    // this is what makes successive chunks see different cross-sections.
    final pool = [...knownPhrases]..shuffle();
    final seeds = <String>[];
    var chars = 0;
    for (final phrase in pool) {
      if (seeds.length >= _kMaxSeedPhrases) break;
      // `continue`, not `break`: one long phrase must not truncate the pool
      // when shorter ones would still fit the budget.
      if (chars + phrase.length > _kMaxSeedChars) continue;
      seeds.add(phrase);
      chars += phrase.length;
    }
    final vocabulary = seeds.map((x) => '  - $x').join('\n');
    final poolNote = phrasesInTarget ? _poolInTargetNote(targetLanguage) : '';
    final avoidBlock = avoid.isEmpty
        ? ''
        : '''

ALREADY WRITTEN FOR THIS LEARNER
The openings of texts they already have. Do not retell any of these situations,
and do not open a text the way any of them opens:
${avoid.map((a) => '  - $a…').join('\n')}
''';

    // Variety across a batch normally comes from temperature — raised to 1.15
    // below, precisely so eight texts don't turn into eight versions of one
    // café scene. Gemini 3.x removes that control, so on those models the
    // spread has to be bought in the prompt instead: one concrete situation per
    // text, the same trick [generateStory] uses. See [_seedPairs] for why they
    // are walked rather than drawn.
    final scenes = _seedPairs(count);
    final situations = AiService.engine.acceptsSampling
        ? ''
        : '''

ONE SITUATION PER TEXT (use them in order, one each — they are starting points,
not plots, and none of them appears in the vocabulary list):
${[for (var i = 0; i < count; i++) '  ${i + 1}. ${scenes[i]}'].join('\n')}
''';

    final prompt =
        '''
You are writing short listening-comprehension texts for a language learner.

TARGET LANGUAGE (L2): $targetLanguage
KNOWN LANGUAGE (L1): $knownLanguage

THE LEARNER'S ACTIVE VOCABULARY
Below is what this learner has studied, in one flat list with no topics or
grouping — deliberately, so nothing steers you toward a particular theme. Read
it as a picture of the words, structures, tenses and register they can follow.
$vocabulary
$poolNote
HOW TO USE THAT LIST — READ THIS TWICE
The learner knows every one of those phrases by heart. So:
* A text assembled from them, or recognisably built around two or three of
  them, is guessed rather than understood, and is worthless as practice.
* Never quote a phrase, never lightly reword one, never chain several together.
* Invent situations that do NOT appear anywhere in the list. Recombine the
  vocabulary into things the learner has never heard.
* You have real freedom in *what happens*: any everyday scene is fair game,
  whether or not the list hints at it. You have very little freedom in *which
  words say it* — see the ceiling below.
${_vocabularyCeiling(budget: newWordsPerText, perPart: false)}$_tiredProps
YOUR TASK
Write $count different texts in $targetLanguage. Each one is a tiny, complete
story.

WHAT MAKES A TEXT ACCEPTABLE
1. ONE coherent scene. The same people, the same place, the same stretch of
   time from beginning to end. Something actually happens: a small setup, a
   development, and an outcome or a closing thought. A listener should be able
   to retell what happened.
2. Every sentence follows from the one before it. A set of true, unrelated
   statements that merely share a subject is a FAILURE, even when every
   sentence is perfectly correct on its own.
3. Length: about $sentencesPerText sentences, each roughly as long as the
   phrases in the list above. Aim for that overall size, not an exact count.
4. It stands alone. No title, no preamble, no naming of themes. Start straight
   into the scene.
5. Vary across the set: different people, places, moods, tenses and outcomes.
   No two texts should open the same way or retell the same situation. Spread
   your word choice across the whole vocabulary list as well — reach into parts
   of it you have not used yet. If several texts lean on the same handful of
   phrases the set is wrong, even when the scenes differ.$situations$avoidBlock
6. Write for the ear: natural connected speech, at an upper-beginner to
   intermediate level. No headings, bullet points, emoji, surrounding quotation
   marks, or parenthetical asides.
7. "l1" is a faithful, natural translation of the whole of "l2" — not a summary.

THE SHAPE TO AIM FOR (shown in English so you can see the structure — write
yours in $targetLanguage):
  GOOD: "I got to the bakery ten minutes before closing. There was only one
  loaf left, and the woman ahead of me was already reaching for it. She saw my
  face, laughed, and cut it in half for us both."
    → one scene, connected sentences, something happens, it resolves.
  BAD: "I like bread. The bakery near my house opens at seven. My sister is a
  doctor. Yesterday the weather was nice."
    → correct sentences with no scene and no connection. Never produce this.

RETURN FORMAT (VERY IMPORTANT):
Return ONLY a JSON array and nothing else. No explanations, no markdown.

[
  {"l2": "text in $targetLanguage", "l1": "translation in $knownLanguage",
   "new_words": ["every word in l2 that is new by the rule above"]}
]

"new_words" is the count you were told to make: list the new words you actually
used in that text. A text whose list is longer than $newWordsPerText is over
budget — rewrite it before returning it rather than listing them all.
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
        // Storytelling, not extraction: a little extra spread keeps the set of
        // texts from collapsing into variations of one scene.
        'temperature': 1.15,
        'responseMimeType': 'application/json',
        'responseSchema': {
          'type': 'array',
          'items': {
            'type': 'object',
            'properties': {
              'l2': {
                'type': 'string',
                'description':
                    'One self-contained micro-story in L2: a single connected scene with a beginning, '
                    'a development and an outcome. Never a list of unrelated sentences.',
              },
              'l1': {'type': 'string', 'description': 'Faithful full translation of l2 into L1.'},
              'new_words': {
                'type': 'array',
                'items': {'type': 'string'},
                'description':
                    'Every word in l2 that is new to the learner by the vocabulary rule. Listing them is '
                    'what forces the count; a text over budget must be rewritten, not merely reported.',
              },
            },
            'required': ['l2', 'l1', 'new_words'],
          },
        },
      },
    };

    // Background work, so it gets the long budget: the thing that stops this
    // call is a sustained 503, which two and a half minutes cannot outlast.
    final resp = await queryModel(apiKey, body, thinking: _kReasoningThinking, totalWait: _kBulkTotalWait);
    final text = requireReplyText(resp, 'generateListeningTexts');

    late List<dynamic> list;
    try {
      list = jsonDecode(text) as List<dynamic>;
    } catch (e) {
      badReply(resp, 'generateListeningTexts', e);
    }

    // Asking is not enough — the budget is checked here. A run fetches far more
    // texts than it hands out, so an over-budget one can simply be discarded.
    final within = <({String l2, String l1})>[];
    final over = <({int newWords, String l2, String l1})>[];
    for (final item in list) {
      final m = (item as Map).cast<String, dynamic>();
      final l2 = (m['l2'] as String? ?? '').trim();
      final l1 = (m['l1'] as String? ?? '').trim();
      if (l2.isEmpty) continue;
      final declared = ((m['new_words'] as List?) ?? const []).where((w) => '$w'.trim().isNotEmpty).length;
      if (declared <= newWordsPerText) {
        within.add((l2: l2, l1: l1));
      } else {
        over.add((newWords: declared, l2: l2, l1: l1));
      }
    }
    // If too few complied, fill up from the least-offending rather than
    // returning nothing: a batch the learner finds hard beats a batch that
    // doesn't exist, and the next run gets another chance.
    // Shuffled before the over-budget ones are appended. The caller hands out
    // the first few and banks the rest, so leaving `within` in the model's own
    // order systematically gave the learner the batch's most conservative
    // texts first — the ones that reuse the core vocabulary — which is exactly
    // what reads as repetition.
    within.shuffle();
    over.sort((a, b) => a.newWords.compareTo(b.newWords));
    final out = [...within, for (final o in over) (l2: o.l2, l1: o.l1)];
    return out.take(count).toList();
  }

  /// Generates ONE long story in L2, already split into consecutive parts.
  ///
  /// The counterpart of [generateListeningTexts]: same seed pool and the same
  /// "this is the level, not the plot" framing, but one continuous narrative
  /// instead of many unrelated scenes. Parts come back pre-split so Listen mode
  /// can play them exactly as it plays micro-stories — the model knows where its
  /// own sentence boundaries are, and asking it to segment is far safer than
  /// splitting L2 prose on punctuation afterwards (there would be no way to keep
  /// the translation aligned if we did).
  ///
  /// The outline is requested *first, in the same response*: committing to a
  /// plot before writing the prose is what stops a long text from wandering and
  /// then ending because it ran out of room. It is never shown to the user.
  static Future<({String titleL2, String titleL1, String outline, List<({String l2, String l1})> parts})>
  generateStory({
    required String apiKey,
    required List<String> knownPhrases,
    required String knownLanguage,
    required String targetLanguage,
    required int parts,
    required int sentencesPerPart,
    int newWordsPerPart = _kNewWordsPerPart,
    // As in [generateListeningTexts]: the seed pool is in [targetLanguage]
    // rather than in [knownLanguage]. See [_poolInTargetNote].
    bool phrasesInTarget = false,
    String theme = '',
    // How the story should feel. Separate from [theme] on purpose: a mood
    // alone ("suspense") is not a situation, and given only that the model
    // drifts to the same few scenes, so the situation still comes from the
    // theme or, failing that, a random seed.
    String mood = '',
    // Stories the learner has already been given. The model remembers none of
    // them, so without this list it happily writes the same story twice.
    List<String> avoidTitles = const [],
  }) async {
    if (apiKey.trim().isEmpty) {
      throw Exception('AI API key is empty (set it in Settings).');
    }
    if (knownPhrases.isEmpty) {
      throw Exception('No sentences in the selected subjects.');
    }

    final pool = [...knownPhrases]..shuffle();
    final seeds = <String>[];
    var chars = 0;
    for (final phrase in pool) {
      if (seeds.length >= _kMaxSeedPhrases || chars + phrase.length > _kMaxSeedChars) break;
      seeds.add(phrase);
      chars += phrase.length;
    }
    final vocabulary = seeds.map((x) => '  - $x').join('\n');
    final poolNote = phrasesInTarget ? _poolInTargetNote(targetLanguage) : '';
    // Given per generation rather than left to the model: asked to "be creative"
    // it reliably returns the same handful of gentle scenes, so the variety has
    // to come from the instruction.
    final seedIdea = theme.trim().isNotEmpty ? theme.trim() : _seedPairs(1).first;
    final moodLine = mood.trim().isEmpty
        ? ''
        : '\nMood: ${mood.trim()} — let it set the tone and what is at stake. The seed idea is still what happens.';
    final avoidBlock = avoidTitles.isEmpty
        ? ''
        : '\n\nSTORIES THIS LEARNER HAS ALREADY HEARD — write nothing resembling any of\n'
              'them: a different situation, different people, a different kind of problem.\n'
              '${avoidTitles.map((t) => '  - $t').join('\n')}';

    final prompt =
        '''
You are writing a short story for a language learner to listen to.

TARGET LANGUAGE (L2): $targetLanguage
KNOWN LANGUAGE (L1): $knownLanguage

THE LEARNER'S ACTIVE VOCABULARY
One flat list, no topics or grouping. Read it as a picture of the words,
structures, tenses and register they can follow.
$vocabulary
$poolNote
HOW TO USE THAT LIST — READ THIS TWICE
It tells you their LEVEL. It is NOT a plot outline, NOT sentences to reuse, and
NOT a list of topics to cover. They know every phrase on it by heart, so a story
recognisably assembled out of them is recognised rather than understood, and is
worthless as practice. Invent situations that appear nowhere in the list — the
freedom is in what happens, not in which words say it.
${_vocabularyCeiling(budget: newWordsPerPart, perPart: true)}$_tiredProps
YOUR TASK
Write ONE short story in $targetLanguage — a real short story, the kind that
would sit in a collection, not a language exercise.

Seed idea: $seedIdea$moodLine$avoidBlock

Answer in two stages, both inside the JSON:
1. "outline": 3-6 sentences in $knownLanguage. Who the people are, what the
   problem is, what complicates it, how it ends. Commit to this BEFORE writing
   any prose.
2. "parts": each with "l2", "l1", and "new_words" — the words that part
   introduces which the story had not used before. Listing them is how you keep
   the per-part budget; a part over budget gets rewritten, not reported.
   The story itself is divided into exactly $parts consecutive
   parts of about $sentencesPerPart sentences each. Part 2 continues part 1.
   These are slices of ONE story, never separate vignettes, and the learner
   hears them in order.

WHAT MAKES THE STORY ACCEPTABLE
1. Two or three named characters. Use their names and keep them straight
   throughout.
2. Something is wrong by the end of part 1. Not "a lovely day at the market".
3. Concrete physical detail, taken from the place the seed names — what is in
   the room, the noise, the weather, what people are doing with their hands.
   Dialogue is welcome. Detail is scenery; it is never the plot.
4. An ending that resolves the situation. NO moral, NO "and so they learned", NO
   narrator stepping in to explain the point.
5. Sentences roughly as long as the phrases in the vocabulary list above.
   Written for the ear: natural connected speech, no headings, bullets, emoji or
   parenthetical asides.
6. Each part's "l1" is a faithful, natural translation of that part's "l2" — not
   a summary.
7. "title_l2" is the story's title in $targetLanguage, "title_l1" the same title
   in $knownLanguage. Short, and not a summary of the plot.

Return JSON only.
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
        // Lower than the micro-story batch: there, spread stops many texts
        // collapsing into one scene. Here there is only one text, and what
        // matters instead is that it holds together over its whole length.
        'temperature': 1.0,
        'responseMimeType': 'application/json',
        'responseSchema': {
          'type': 'object',
          'properties': {
            'outline': {
              'type': 'string',
              'description': 'The plot, in L1, decided before the prose is written. Never shown to the learner.',
            },
            'title_l2': {'type': 'string'},
            'title_l1': {'type': 'string'},
            'parts': {
              'type': 'array',
              'items': {
                'type': 'object',
                'properties': {
                  'l2': {
                    'type': 'string',
                    'description': 'One consecutive slice of the story in L2. Continues directly from the part before.',
                  },
                  'l1': {'type': 'string', 'description': 'Faithful full translation of l2 into L1.'},
                  'new_words': {
                    'type': 'array',
                    'items': {'type': 'string'},
                    'description':
                        'Words this part introduces that the story had not used before. Listing them is what '
                        'forces the per-part count.',
                  },
                },
                'required': ['l2', 'l1', 'new_words'],
              },
            },
          },
          'required': ['outline', 'title_l2', 'title_l1', 'parts'],
        },
      },
    };

    // Background work, so it gets the long budget: the thing that stops this
    // call is a sustained 503, which two and a half minutes cannot outlast.
    final resp = await queryModel(apiKey, body, thinking: _kReasoningThinking, totalWait: _kBulkTotalWait);
    final text = requireReplyText(resp, 'generateStory');

    late Map<String, dynamic> map;
    try {
      map = (jsonDecode(text) as Map).cast<String, dynamic>();
    } catch (e) {
      badReply(resp, 'generateStory', e);
    }

    final out = <({String l2, String l1})>[];
    for (final item in (map['parts'] as List?) ?? const []) {
      final m = (item as Map).cast<String, dynamic>();
      final l2 = (m['l2'] as String? ?? '').trim();
      final l1 = (m['l1'] as String? ?? '').trim();
      if (l2.isEmpty) continue;
      out.add((l2: l2, l1: l1));
    }
    if (out.isEmpty) badReply(resp, 'generateStory', 'story came back with no parts');

    return (
      titleL2: (map['title_l2'] as String? ?? '').trim(),
      titleL1: (map['title_l1'] as String? ?? '').trim(),
      outline: (map['outline'] as String? ?? '').trim(),
      parts: out,
    );
  }

  /// What a story is *about* — a situation between people, never an object.
  ///
  /// Two lists crossed rather than one walked, because the variety used to come
  /// from `temperature: 1.0` and Gemini 3.x removes that control: with sampling
  /// gone the seed is the *only* thing that differs between two runs on the same
  /// vocabulary, so fifteen seeds meant fifteen stories. A shape and a place
  /// drawn independently give a few hundred, and the place does real work — it
  /// decides who is present and what they can do, which is most of what makes
  /// one story unlike another.
  ///
  /// Every shape is a pressure between people. The earlier list had three
  /// object-shaped seeds ('an object that keeps turning up', 'a small theft',
  /// 'a message that arrives too late') and those are the ones that came back as
  /// a parcel, a bag or a box — see [_tiredProps].
  static const List<String> _storyShapes = [
    'someone has to admit a mistake to the person who will mind most',
    'two people need the same thing and only one can have it',
    'a favour is asked that is awkward to refuse and worse to grant',
    'someone waits for a person who does not come',
    'a kind lie has to be kept up once it is believed',
    'a decision made in a second has to be defended for an hour',
    'someone turns up where they were not invited and will not leave',
    'someone is taken for somebody else and lets it go on',
    'a rule is broken for a reason that is hard to say out loud',
    'help has to be asked of the person last argued with',
    'a plan depends on somebody who cannot be relied on',
    'someone says the thing everyone had agreed not to mention',
    'two people who avoid each other are made to wait together',
    'somebody is late for the one thing that cannot be repeated',
    'a promise made carelessly is taken seriously',
    'bad news has to be given and keeps not being given',
    'someone is thanked for what another person did',
    'a long-standing arrangement is changed by one person without asking',
    'somebody is good at something nobody around them values',
    'an apology is offered and not accepted',
  ];

  /// Where it happens, and therefore who is in the room. Deliberately ordinary
  /// and deliberately specific: a named place at a named time of day constrains
  /// the scene, while 'a town' or 'a house' leaves the model free to drift back
  /// to the same kitchen it always writes.
  static const List<String> _storyPlaces = [
    'a bus on a long route, late at night',
    'a restaurant kitchen before it opens',
    'an office queue where everybody has waited too long',
    'a stairwell between two front doors',
    'a market stall in the rain',
    'a school corridor during a lesson',
    'a car park after everyone else has gone',
    'a waiting room, very early in the morning',
    'a village square during a festival nobody is enjoying',
    'a small shop ten minutes before closing',
    'a train stopped between two stations',
    'a flat being packed up to be left',
    'a beach out of season',
    'a kitchen table with a meal going cold',
    'a building site on a day off',
    'the back seat of a taxi in traffic',
    'a hotel reception at four in the afternoon',
    'a pharmacy with one customer and no stock',
    'a football pitch after the game, in the dark',
    'a workshop where a repair is taking far too long',
  ];

  /// [count] seeds, each one shape in one place.
  ///
  /// Both lists are shuffled once and then zipped, rather than drawn at random
  /// per seed: a fresh draw per text would hand two texts in the same batch the
  /// same shape often enough to matter, which is the exact failure this is here
  /// to prevent. Walking them guarantees [count] distinct shapes and [count]
  /// distinct places as long as count stays under the list lengths.
  static List<String> _seedPairs(int count) {
    final shapes = _storyShapes.toList()..shuffle();
    final places = _storyPlaces.toList()..shuffle();
    // The place is staggered by the lap, so a [count] past the list lengths
    // starts pairing differently instead of dealing pair 1 over again.
    return [
      for (var i = 0; i < count; i++)
        '${shapes[i % shapes.length]} — in ${places[(i + i ~/ places.length) % places.length]}',
    ];
  }

  /// What a model reaches for when it is asked for a simple story in a small
  /// vocabulary, and must not.
  ///
  /// The container is the one that matters. It is the cheapest plot device in
  /// any language: nobody has to say what is inside, so it costs not one word
  /// against the vocabulary ceiling while supplying a whole story's worth of
  /// mystery. Under that ceiling it isn't a cliché the model happens to like,
  /// it is the *optimal* answer — which is why it turned up in every story
  /// rather than merely often, and why naming it is the only thing that stops
  /// it.
  static const String _tiredProps = '''

WHAT NOT TO REACH FOR
These are the defaults a story in a small vocabulary falls into. None of them
may appear:
* A box, parcel, package, envelope, bag or any container whose contents are the
  point. No unopened thing, nobody wondering what is inside. It costs you
  nothing to write and the listener nothing to follow, and that is the problem.
* A lost or found object as the reason the story happens — keys, a wallet, a
  phone, a letter. One may sit on a table; none may drive the plot.
* A dream, a note that explains everything, a coincidence that solves the
  problem, or a person who exists only to deliver information.
* A moral, a lesson learned, or a closing line that tells the listener what to
  think.
The story has to work because of what two people want from each other. If you
took every object out of your outline and it stopped being a story, write the
outline again.
''';

  /// The few-shot examples below are written in Greek script, so they only help
  /// when Greek is what's being learned — shown to a German learner they'd just
  /// be noise (or a nudge toward the wrong alphabet).
  static bool _isGreek(String language) => language.trim().toLowerCase().startsWith('greek');

  // Convert a single word from phonetic Latin to proper target-language script.
  static Future<String> normalizeWordToTargetScript({
    required String apiKey,
    required String word,
    required String targetLanguage,
  }) async {
    if (apiKey.trim().isEmpty) {
      throw Exception('AI API key is empty (set it in Settings).');
    }

    final prompt =
        '''
You are a transliteration helper.

TARGET LANGUAGE: $targetLanguage
USER INPUT WORD: "$word"

The user might type the word in phonetic LATIN characters that approximate a $targetLanguage word.
${_isGreek(targetLanguage) ? '''Examples:
- "thelo" -> "θέλω"
- "kalispera" -> "καλησπέρα"
- "gia" -> "για"
- "apo" -> "από"
''' : 'For example, a learner may spell out the sounds of the word using the Latin alphabet.'}

TASK:
1. If the word is phonetic Latin, convert it into the correct native $targetLanguage script.
2. If it is already in the correct script, keep it as-is.
3. Return ONLY the corrected word, no quotes, no extra text, no explanation.
''';

    final body = {
      'contents': [
        {
          'parts': [
            {'text': prompt},
          ],
        },
      ],
    };

    final resp = await queryModel(apiKey, body);

    final text = requireReplyText(resp, 'normalizeWordToTargetScript');

    final firstLine = text.split('\n').first.trim();
    return firstLine;
  }

  /// Simple key test for SettingsScreen.
  /// Returns true if Gemini replies with 200 OK.
  /// Translates whole blocks of text between two languages, keeping each result
  /// aligned with the block it came from.
  ///
  /// Listen's file import is what needs this: that material is the user's own
  /// text, so only one side of the l2/l1 pair exists and the other has to be
  /// produced — unlike every generator here, which returns both sides at once.
  ///
  /// Items go out as **JSON**, not as the numbered plain list the Sentence
  /// Bank's batch translator uses: a block here is several sentences and may
  /// contain newlines, which a "1. …" list has no way to delimit. Results are
  /// realigned by the model's own `n` rather than by position, for the same
  /// reason the bank does it — one dropped or reordered item would otherwise
  /// shift every translation after it onto the wrong text, which reads as
  /// plausible output and is almost impossible to notice. A slot the model
  /// never answered comes back as an empty string, and what to do about that is
  /// the caller's call: a story cannot survive a hole, a list of independent
  /// texts can.
  static Future<List<String>> translateTexts({
    required String apiKey,
    required List<String> texts,
    required String fromLanguage,
    required String toLanguage,
  }) async {
    if (apiKey.trim().isEmpty) throw Exception('AI API key is empty (set it in Settings).');
    if (texts.isEmpty) return const [];

    final items = jsonEncode([
      for (var i = 0; i < texts.length; i++) {'n': i + 1, 's': texts[i]},
    ]);
    final prompt =
        '''
Translate each item below from $fromLanguage to $toLanguage.

Rules:
- Return ONLY a JSON array of objects, each {"n": <the item's number>, "t": <its translation>}.
- Keep the same "n" each item was given. Do not merge, drop, or reorder items.
- Translate the item in full — every sentence of it, in the same order, and the
  same number of sentences out as in.
- Natural, faithful prose in $toLanguage: not word-for-word, and never a summary.
- No commentary, no notes, no markdown.

Items (JSON):
$items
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
        // Stripped on 3.x by [_adaptBody]; kept for the engines that take it,
        // where a translation wants the least invention available.
        'temperature': 0.2,
      },
    };

    final resp = await queryModel(apiKey, body);
    final text = requireReplyText(resp, 'translateTexts');
    late Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (e) {
      badReply(resp, 'translateTexts', e);
    }
    if (decoded is! List) badReply(resp, 'translateTexts', 'reply was not a JSON array');
    final out = List<String>.filled(texts.length, '');
    for (final item in decoded) {
      if (item is! Map) continue;
      final raw = item['n'];
      final idx = (raw is int ? raw : int.tryParse('$raw') ?? 0) - 1;
      if (idx < 0 || idx >= out.length) continue;
      out[idx] = (item['t'] as String? ?? '').trim();
    }
    return out;
  }

  /// Sentences for a **word list**: [perWord] per word, each in a different
  /// grammatical form.
  ///
  /// The counterpart of [generateSentences] for the audio modes rather than for
  /// notifications, and the differences are all consequences of that. It takes
  /// **many words in one request** (a word's prompt context is tiny, so one
  /// word per call would pay for the instructions over and over), each tagged
  /// with the language the learner typed it in, since a list is collected from
  /// both sides and the model is being asked to normalize it anyway. It returns
  /// no cloze markers, no `L1Conj` and no part-of-speech label: none of them is
  /// read by a bank subject, whose sentences are plain source text.
  ///
  /// `form` is the field that earns its place. It names the form each sentence
  /// used, which is what the caller feeds back as the item's `avoid` on a later
  /// round — without it "generate three more" returns the three forms the model
  /// reaches for first, which are the three it already gave.
  ///
  /// Items are realigned by the model's own `n`, never by position, for the
  /// same reason [translateTexts] does it: one dropped item would otherwise
  /// shift every sentence after it onto the wrong word, which reads as
  /// plausible output and would be cached under it.
  static Future<List<({String word, String wordTarget, String wordKnown, String l2, String l1, String form})>>
  generateSentencesForWords({
    required String apiKey,
    required List<({String word, String language, List<String> avoid})> words,
    required int perWord,
    required String knownLanguage,
    required String targetLanguage,
  }) async {
    if (apiKey.trim().isEmpty) throw Exception('AI API key is empty (set it in Settings).');
    if (words.isEmpty || perWord <= 0) return const [];

    final items = jsonEncode([
      for (var i = 0; i < words.length; i++)
        {
          'n': i + 1,
          'word': words[i].word,
          'language': words[i].language,
          if (words[i].avoid.isNotEmpty) 'avoid': words[i].avoid,
        },
    ]);

    final prompt =
        '''
You are an expert language generator.

L1 (the language the learner already knows): $knownLanguage
L2 (the language being learned): $targetLanguage

For each item below, write exactly $perWord short sentences in L2 that use that
item's word.

Rules:
- Each item names the word and the language it was typed in. Settle the L2 word
  first, and report both forms in "word_l2" and "word_l1".
  - If the item is in L1, use its ordinary L2 equivalent.
  - If the item is in L2, that word IS the word. Fix only its script, accents
    and spelling, and if an inflected form was typed give the dictionary form of
    that same word. Never swap it for a synonym, a fuller or more standard
    variant, or a near-equivalent, even where a dictionary lists it under
    another headword: a colloquial word stays colloquial. If the typed word is
    already a citation form, "word_l2" is that word unchanged.
- Every sentence for an item must use the word in "word_l2" itself, never
  another word in its place.
- The $perWord sentences for one word must each use a DIFFERENT grammatical form
  of that word — tense, person, number, case, mood, definiteness, degree,
  whichever distinctions the word actually has in L2. Changing the rest of the
  sentence while the word itself stays in one form does NOT count.
- Some words do not have that many forms: an adverb, an indeclinable noun, a
  word that simply does not inflect that far. Where a word has fewer forms than
  the sentences asked of it, reuse a form rather than straining — write a
  plainly different sentence around it and name the form as it really is. Never
  invent a form the word does not have, never swap the word for one that
  inflects further, and never call two sentences different forms when they are
  not. Running out of forms is an ordinary fact about a word, not a failure, and
  it is not a reason to return fewer sentences than asked for.
- "form" names the form used, in plain English: "1st person singular past",
  "plural accusative", "comparative". One short phrase, never a sentence.
- If an item carries "avoid", none of its sentences may use a form already
  listed there. Reach for a form the word has but the list does not — and if
  the list already names every form the word has, the rule above applies:
  reuse one, in a sentence that differs in everything else.
- Sentences must be short, simple and natural — everyday wording around the
  word, nothing literary. The word being drilled is the only difficult thing a
  sentence is allowed to contain.
- "l1" is a faithful translation of that whole sentence into $knownLanguage,
  not a paraphrase and not a gloss of the word alone.
- Keep each item's "n". Do not merge, drop or reorder items, and give every
  item its $perWord sentences.
- No commentary, no notes, no markdown.

Items (JSON):
$items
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
              'word_l2': {'type': 'string'},
              'word_l1': {'type': 'string'},
              'sentences': {
                'type': 'array',
                'items': {
                  'type': 'object',
                  'properties': {
                    'l2': {'type': 'string'},
                    'l1': {'type': 'string'},
                    'form': {'type': 'string', 'description': 'the grammatical form of the word used here'},
                  },
                  'required': ['l2', 'l1', 'form'],
                },
              },
            },
            'required': ['n', 'word_l2', 'word_l1', 'sentences'],
          },
        },
        // Stripped on 3.x by [_adaptBody]; on an engine that still takes it, a
        // little invention is wanted here — the forms are the point, and a cold
        // sampler returns the same three for every word.
        'temperature': 0.9,
      },
    };

    // Two deliberate choices here, both settled by measurement on 2026-12-27
    // rather than by argument — see [AiEngine.workhorseChain] for the numbers.
    //
    // **`workhorseFirst`**, because this is the one generator whose prompt is
    // pure bookkeeping, and the flagship was 4–8× slower than the model below it
    // for output that scored identically. That is the whole of the "generating a
    // word list takes forever" complaint: a 40-word list went from about sixteen
    // minutes to three and a half, with nothing else changed.
    //
    // **The bulk budget stays**, and the reason is worth recording because the
    // obvious fix was to cut it: a *successful* chunk on the flagship took 195s,
    // so the interactive 150s deadline would have killed calls that were going
    // to land. The budget was never the thing making this slow — it is the
    // ceiling, and the latency was under it. It stays for the case where both
    // workhorses are down and the chain reaches the flagship after all.
    final resp = await queryModel(
      apiKey,
      body,
      thinking: _kReasoningThinking,
      totalWait: _kBulkTotalWait,
      workhorseFirst: true,
    );
    final text = requireReplyText(resp, 'generateSentencesForWords');
    late Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (e) {
      badReply(resp, 'generateSentencesForWords', e);
    }
    if (decoded is! List) badReply(resp, 'generateSentencesForWords', 'reply was not a JSON array');

    final out = <({String word, String wordTarget, String wordKnown, String l2, String l1, String form})>[];
    var corrupted = 0;
    for (final item in decoded) {
      if (item is! Map) continue;
      final raw = item['n'];
      final idx = (raw is int ? raw : int.tryParse('$raw') ?? 0) - 1;
      if (idx < 0 || idx >= words.length) continue;
      final wordTarget = (item['word_l2'] as String? ?? '').trim();
      final wordKnown = (item['word_l1'] as String? ?? '').trim();
      for (final sent in (item['sentences'] as List? ?? const [])) {
        if (sent is! Map) continue;
        final l2 = (sent['l2'] as String? ?? '').trim();
        final l1 = (sent['l1'] as String? ?? '').trim();
        if (l2.isEmpty || l1.isEmpty) continue;
        // A sentence whose L2 carries a script-corrupted word is dropped, not
        // repaired: there is no way to know which letter was meant, and the gap
        // it leaves is one the next Generate asks for anyway — the screen
        // already requests exactly what each word is short of. Counted so the
        // drop is visible in Settings rather than silent.
        if (looksScriptCorrupted(l2)) {
          corrupted++;
          continue;
        }
        out.add((
          word: words[idx].word,
          wordTarget: wordTarget,
          wordKnown: wordKnown,
          l2: l2,
          l1: l1,
          form: (sent['form'] as String? ?? '').trim(),
        ));
      }
    }
    // Recorded even when the rest of the reply was fine, because this is the one
    // defect that is invisible downstream: the sentence is well-formed JSON, it
    // uses the right word, and only the spelling is wrong. Without a line in the
    // failure log, a model that started corrupting text would look healthy.
    if (corrupted > 0) {
      noteBadReply(resp, 'generateSentencesForWords', '$corrupted script-corrupted sentence(s) dropped');
    }
    if (out.isEmpty) badReply(resp, 'generateSentencesForWords', 'reply carried no usable sentences');
    return out;
  }

  /// A token holding letters from **two scripts at once**, which is what a
  /// corrupted word looks like.
  ///
  /// `gemini-3.5-flash-lite` answered `θυsάσαι` for θυμάσαι on 2026-12-27 — a
  /// Latin `s` inside a Greek word. That model is now barred outright
  /// ([AiEngine.models]), but the bar fixes the instance and not the class: any
  /// model can do this, and 48 clean sentences from `gemini-3.6-flash` cannot
  /// rule out a defect measured at roughly 1 in 200. So the reply is checked
  /// rather than the model trusted.
  ///
  /// Deliberately **within one token**: `το WiFi` is ordinary Greek and must
  /// pass, while `θυsάσαι` must not. A hyphenated hybrid like `WiFi-ρούτερ` is
  /// the known false positive, and losing it is the right trade — these
  /// sentences are *drilled*, in audio, where a misspelling cannot be seen and
  /// questioned, so a wrongly dropped sentence costs one regeneration while a
  /// wrongly kept one is rehearsed for weeks.
  /// The token class is an explicit `\p{L}` and **not** `\w` or `[^\W\d_]`,
  /// because Dart's `\w` is the ECMAScript **ASCII** class even under
  /// `unicode: true` — the same trap already recorded for the `\b`-anchored
  /// Greek abbreviations in `speech_text.dart`. Written the obvious way first,
  /// this matched nothing at all: every Greek letter fell outside the class, so
  /// a corrupted word could never satisfy the Greek lookahead. Verified against
  /// `θυsάσαι`, `kλειδιά` and `παράθuρο` on the catching side and `Το WiFi`,
  /// `email`, `iPhone` and `OTE Tower` on the passing side.
  ///
  /// `{2,}` because a lone letter is a single script by definition: a Latin `H`
  /// standing in for Eta is a real corruption this cannot see, and widening to
  /// catch it would flag ordinary initials.
  static final RegExp _mixedScript = RegExp(
    r'(?=\p{L}*[\u0370-\u03ff\u1f00-\u1fff])(?=\p{L}*[A-Za-z])\p{L}{2,}',
    unicode: true,
  );

  /// Whether [text] contains a word corrupted across two scripts.
  static bool looksScriptCorrupted(String text) => _mixedScript.hasMatch(text);

  static Future<bool> testApiKey(String apiKey) async {
    final key = apiKey.trim();
    if (key.isEmpty) return false;

    final body = {
      'contents': [
        {
          'parts': [
            {'text': 'Test.'},
          ],
        },
      ],
    };

    final resp = await queryModel(apiKey, body);
    return resp.statusCode == 200;
  }

  /// The reply's text and the model that produced it, from a single decode.
  ///
  /// This is the **only** place in the app that knows the wire shape of a
  /// reply. It used to be hand-written at nine call sites across this file and
  /// `sentence_bank_service.dart`, which is why they had drifted: each threw
  /// its own wording for the same failure, some wrapped `jsonDecode` in a try
  /// and some let a `FormatException` escape raw, and all nine read
  /// `parts.first`.
  ///
  /// That last one was a latent bug, now fixed here for every caller at once:
  /// a reply split across several parts lost everything after the first, and
  /// since all of these payloads are JSON a dropped tail is a *parse failure*
  /// rather than partial content. So the parts are **joined**.
  ///
  /// Both fields are null when the body isn't the JSON this expects, a non-200
  /// included. A caller that wants the status to raise goes through
  /// [requireReplyText]; one that fails soft reads null as "no answer" and
  /// needs no try/catch of its own.
  static ({String? text, String? modelVersion, String? finishReason}) replyOf(http.Response resp) {
    const none = (text: null, modelVersion: null, finishReason: null);
    if (resp.statusCode != 200) return none;
    try {
      final decoded = jsonDecode(resp.body);
      if (decoded is! Map) return none;
      final candidate = (decoded['candidates'] as List?)?.firstOrNull as Map?;
      final parts = (candidate?['content'] as Map?)?['parts'] as List?;
      final text = (parts ?? const [])
          .map((part) => (part is Map ? part['text'] as String? : null) ?? '')
          .join()
          .trim();
      return (
        text: text.isEmpty ? null : text,
        modelVersion: decoded['modelVersion'] as String?,
        finishReason: candidate?['finishReason'] as String?,
      );
    } catch (_) {
      return none;
    }
  }

  /// Why a 200 cannot be used, in a few words, or null when it can be.
  ///
  /// This is read **inside** [queryModel], which is the point: a reply that was
  /// cut off or never written is a transient failure of the same kind as a 5xx,
  /// and the model that produced it is the one to ask again. Until this existed
  /// the status code was the only thing the chain walk looked at, so a 200
  /// carrying a truncated answer was returned as a success, counted as one in
  /// the usage tally, and left to fail in the caller's `jsonDecode` with
  /// nothing written to the failure log — which is exactly how an unusable
  /// reply could be reported to the user and leave no trace anywhere.
  static String? _unusableReason(http.Response resp) {
    final reply = replyOf(resp);
    if (reply.text == null) return 'it carried no text';
    return _finishProblem(reply.finishReason);
  }

  /// What a `finishReason` means for the usability of the reply, or null where
  /// the reply is complete.
  ///
  /// `MAX_TOKENS` is the one worth knowing about by name. Every generator here
  /// asks for `application/json` against a `responseSchema`, so the model
  /// cannot answer with prose or a markdown fence — which leaves truncation as
  /// essentially the only way the JSON fails to decode. On 3.x the model's
  /// thinking tokens are spent from the same output budget as its answer, and
  /// no call site sets `maxOutputTokens`, so the ceiling is the model's own
  /// default and a long generation can genuinely reach it.
  static String? _finishProblem(String? reason) => switch (reason) {
    null || '' || 'STOP' || 'FINISH_REASON_UNSPECIFIED' => null,
    'MAX_TOKENS' => "it was cut off at the model's output limit",
    'SAFETY' => 'the model stopped on its safety filter',
    'PROHIBITED_CONTENT' => 'the model refused the content',
    'RECITATION' => 'the model stopped to avoid reciting its training data',
    'MALFORMED_FUNCTION_CALL' => 'the model answered with a malformed call',
    _ => 'the model stopped early ($reason)',
  };

  /// Head and tail of [s] on one line, for a log entry.
  ///
  /// The whole payload used to go into the *exception message*, which put a
  /// 23-sentence generation into a snackbar and told the reader nothing. The
  /// excerpt belongs in the log, where there is room for it and somewhere to
  /// read it from.
  static String _excerpt(String s, {int head = 120, int tail = 120}) {
    final flat = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (flat.length <= head + tail + 3) return flat;
    return '${flat.substring(0, head)} … ${flat.substring(flat.length - tail)}';
  }

  /// Reports a 200 whose content the caller could not use: writes it to the
  /// failure log — naming the call, the model, why, and an excerpt — and throws
  /// a short [AiException] fit for a snackbar.
  ///
  /// Every parse failure in this file goes through here, so "the model answered
  /// but the answer was no good" is as visible in Settings as a 429 is. The
  /// call is still counted in the usage tally, because the model did answer:
  /// the tally says what was asked of whom, and this log says what came back.
  static Never badReply(http.Response resp, String what, Object? cause) {
    noteBadReply(resp, what, cause);
    final reply = replyOf(resp);
    final problem = reply.text == null ? 'no text in the reply' : _finishProblem(reply.finishReason);
    throw AiException(
      problem == null
          ? 'The AI reply could not be read ($what). Please try again.'
          : 'The AI reply was unusable — $problem. Please try again.',
    );
  }

  /// [badReply] without the throw, for the callers that **fail soft**.
  ///
  /// Those are the ones this was most needed for: they return a fallback — the
  /// input unchanged, or the source sentence in place of a translation — so
  /// before this they were the only failures in the app that produced neither
  /// an error on screen nor a line in any log. The result looks like success
  /// and reads like stale data.
  ///
  /// A non-200 is skipped, because [queryModel] has already recorded the status
  /// and this is about what came back in a reply that did arrive.
  static void noteBadReply(http.Response resp, String what, Object? cause) {
    if (resp.statusCode != 200) return;
    final reply = replyOf(resp);
    final why =
        (reply.text == null ? 'no text in the reply' : _finishProblem(reply.finishReason)) ?? 'could not be read';
    _recordFailure(
      reply.modelVersion ?? (lastModel.isEmpty ? '(unknown model)' : lastModel),
      '$what: reply $why'
      '${reply.finishReason == null ? '' : ' [finishReason ${reply.finishReason}]'}'
      '${cause == null ? '' : ' — $cause'}'
      '${reply.text == null ? '' : ' — ${_excerpt(reply.text!)}'}',
    );
  }

  /// [replyOf]'s text alone, for a caller that doesn't care which model answered.
  static String? replyText(http.Response resp) => replyOf(resp).text;

  /// [replyText] for the callers that throw: the app's own error for a non-200
  /// (via [_throwAiError], so a quota or bad-key message still reaches the UI)
  /// and one uniform exception for a 200 that carried no text. [what] names the
  /// call in both, which is what the failure log in Settings shows.
  static String requireReplyText(http.Response resp, String what) {
    if (resp.statusCode != 200) _throwAiError(resp, what);
    return replyOf(resp).text ?? badReply(resp, what, null);
  }

  static Never _throwAiError(http.Response resp, String where) {
    // Fast path: handle common cases without assuming JSON.
    if (resp.statusCode == 429) {
      final d = _retryAfterDuration(resp);
      if (d != null && d > Duration.zero)
        throw AiException('Gemini API quota exceeded. ${_formatRetryAfterMessage(d)}');
      final d2 = _retryDelayFromGeminiBody(resp.body);
      if (d2 != null && d2 > Duration.zero)
        throw AiException('Gemini API quota exceeded. ${_formatRetryAfterMessage(d2)}');
      throw AiException('Gemini API quota exceeded. Please try again in a bit.');
    }
    if (resp.statusCode == 503 || resp.statusCode == 502) {
      final d = _retryAfterDuration(resp);
      if (d != null && d > Duration.zero)
        throw AiException('AI service is temporarily busy. ${_formatRetryAfterMessage(d)}');
      throw AiException('AI service is temporarily busy. Please try again in a bit.');
    }
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      throw AiException('Gemini API key seems invalid or unauthorized. Check it in Settings.');
    }

    // Now *optionally* parse JSON for nicer messages.
    try {
      final decoded = jsonDecode(resp.body);
      if (decoded is Map && decoded['error'] is Map) {
        final err = decoded['error'] as Map;
        final status = (err['status'] as String?) ?? '';
        final msg = (err['message'] as String?) ?? '';

        // Some Gemini responses use RESOURCE_EXHAUSTED even if code != 429.
        if (status == 'RESOURCE_EXHAUSTED') {
          throw AiException('Gemini API quota exceeded. Please wait a bit or reduce usage.');
        }

        // Generic, but still short
        if (msg.isNotEmpty) {
          throw AiException('AI error ($status): $msg');
        }
      }
    } catch (_) {
      // fall through to generic error
    }

    // Fallback if we couldn’t parse nicely
    throw AiException('AI error ${resp.statusCode} in $where.');
  }

  static Duration? _retryAfterDuration(http.Response resp) {
    final v = resp.headers.entries
        .firstWhere((e) => e.key.toLowerCase() == 'retry-after', orElse: () => const MapEntry('', ''))
        .value
        .trim();
    if (v.isEmpty) return null;

    final seconds = int.tryParse(v);
    if (seconds != null) return Duration(seconds: seconds < 0 ? 0 : seconds);

    final delay = parseDelay(v);
    return delay;
    // // HTTP-date format
    // try {
    //   DateTime whenUtc;
    //   if (kIsWeb) {
    //     whenUtc = DateTime.parse(v).toUtc();
    //   } else {
    //     whenUtc = HttpDate.parse(v);
    //   }
    //   final nowUtc = DateTime.now().toUtc();
    //   final d = whenUtc.difference(nowUtc);
    //   return d.isNegative ? Duration.zero : d;
    // } catch (_) {
    //   return null;
    // }
  }

  static String _formatRetryAfterMessage(Duration d) {
    final nowLocal = DateTime.now();
    final whenLocal = nowLocal.add(d);

    String rel;
    if (d.inSeconds < 60) {
      rel = '${d.inSeconds}s';
    } else if (d.inMinutes < 60) {
      rel = '${d.inMinutes} min';
    } else {
      rel = '${d.inHours} h';
    }

    final hh = whenLocal.hour.toString().padLeft(2, '0');
    final mm = whenLocal.minute.toString().padLeft(2, '0');

    return 'Please try again after $rel (around $hh:$mm).';
  }

  static Duration? _retryDelayFromGeminiBody(String body) {
    try {
      final decoded = jsonDecode(body);
      final error = decoded['error'];
      if (error is! Map) return null;

      final details = error['details'];
      if (details is List) {
        for (final d in details) {
          if (d is Map && d['@type'] == 'type.googleapis.com/google.rpc.RetryInfo') {
            final v = d['retryDelay'];
            if (v is String && v.endsWith('s')) {
              final secs = double.tryParse(v.substring(0, v.length - 1));
              if (secs != null) return Duration(milliseconds: (secs * 1000).round());
            }
          }
        }
      }

      // Fallback: parse from message text
      final msg = error['message'];
      if (msg is String) {
        final m = RegExp(r'retry in ([0-9.]+)s', caseSensitive: false).firstMatch(msg);
        if (m != null) {
          final secs = double.tryParse(m.group(1)!);
          if (secs != null) return Duration(milliseconds: (secs * 1000).round());
        }
      }
    } catch (_) {
      // ignore
    }
    return null;
  }
}
