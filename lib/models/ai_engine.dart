/// Which Gemini generation the app talks to.
///
/// A generation, not a single model: each one is an ordered chain, tried in
/// turn when the one before returns 429. The chain steps *down* gradually and
/// stays in the family — dropping from the newest Flash straight to a Lite
/// skips the models closest to it, and a fallback generations older answers in
/// a different register, which shows up as the odd out-of-place sentence in an
/// otherwise consistent bank.
///
/// Free-tier limits are per model, so each extra link is a genuinely separate
/// allowance rather than a retry against the same one — and every Flash in the
/// chain is worth trying before the Lite at the end of it. The only cost is one
/// fast 429 round trip per link, paid on a request that is already blocked.
///
/// That premise is what makes a **deprecated** model id actively harmful here
/// rather than merely stale. Google retires a model by auto-routing its id to
/// the successor, so the old id keeps answering 200 and nothing in the app can
/// tell — but the traffic is metered against the *target's* quota. Such a link
/// is therefore a guaranteed 429 whenever the link it aliases is blocked, with
/// the whole prompt uploaded to earn it, re-paid on every pass `queryModel`
/// makes. `gemini-3.7-flash` (routed to 3.8) and `gemini-3.5-flash` (routed to
/// 3.6) were both dropped for this on 2026-10-11; a shut-down id would have
/// been harmless by comparison, since a 404 is skipped on the first try. **So
/// a model is only worth a link while it is a model**: check the deprecation
/// table before adding one, and prefer a stable id to a preview, which can be
/// withdrawn in months (`gemini-3-pro-preview` lasted from 2025-11-18 to
/// 2026-03-09).
///
/// Generations have not historically taken the same parameters, which is why
/// this is a type rather than a pair of endpoint strings: Gemini 3.x dropped
/// `temperature` / `top_p` / `top_k` and replaced the thinking budget with a
/// `thinkingLevel` enum, and `AiService._adaptBody` reshapes every request to
/// whichever engine is live so no call site has to know. That machinery is
/// **live rather than dormant**, and the last entry in the list is why: 2.5 is
/// the one engine here that still accepts sampling and takes no thinking level,
/// so selecting it changes the shape of every request the app makes without a
/// line changing at any call site. It is also what let the second engine be
/// swapped off 2.5 by editing this file alone.
enum AiEngine {
  // Default, and listed first so the dropdown opens on it. 3.8 has held up in
  // use once the Listen generators stopped forcing its thinking level down —
  // their word-budget counting is reasoning work, and it does that better than
  // any model before it.
  gemini3(
    id: '3.x',
    label: 'Gemini 3.8',
    description: 'The default: 3.6 Flash, with 3.8 Flash behind it.',
    // It was five until 3.7-flash and 3.5-flash were deprecated into aliases of
    // 3.8 and 3.6 — see the note above on why an alias is worse than an
    // absence. Every id here is documented stable with no shutdown date.
    //
    // **No Lite, anywhere, since 2026-12-27**, and this is a correctness rule
    // rather than a quality preference. Asked for six forms of θυμάμαι,
    // `gemini-3.5-flash-lite` answered `θυsάσαι` — a Latin `s` spliced into a
    // Greek word. Measured across ~200 sentences the rate is about 1 in 200,
    // which sounds survivable and is not: a 40-word list at three each is 120
    // sentences, so most lists would carry a corrupted one, and these sentences
    // are *drilled* — the learner rehearses the misspelling for weeks, in audio
    // where it cannot even be seen and questioned. Everything else about the
    // Lite was fine (correct conjugations, correct six-case declensions, 0%
    // duplicate forms at six-per-word, ~450 tokens/s — 11× the next model up),
    // which is exactly why this needs writing down: it is fast and almost
    // always right, and "almost" is the wrong bar for material that is taught.
    // Deliberately not included for the same reason: 'gemini-3.1-flash-lite'.
    // The Pro models stay out too (another tier — far tighter free-tier
    // allowance, much slower), as does anything '-preview'.
    models: ['gemini-3.8-flash', 'gemini-3.6-flash'],
    // Documented as removed for 3.8. Omitting a parameter is always accepted;
    // sending an unsupported one can 400 — and the worst place to discover that
    // is on the fallback path, so every model in the chain is treated alike.
    acceptsSampling: false,
    // 'medium' is the default and makes the model reason before every answer,
    // which costs output tokens and latency on work this short. Low is enough
    // for sentence generation and grading; the Listen generators override it
    // per call, since counting new words against the seed list *is* reasoning.
    thinkingLevel: 'low',
  ),
  // The escape hatch: pin to the generation *before* the default when the
  // default's register is wrong for learners — which is a real complaint, not a
  // hypothetical one (3.8 wrote harder texts than its predecessor until the
  // Listen generators' thinking level was raised).
  //
  // This used to be the Gemini 2.5 pair, and it was replaced because it had
  // quietly stopped being an option **for anyone but this developer**: since
  // 2026-09-18 Google restricts 2.5 to keys that have actively used it before.
  // This project's key qualifies, since 2.5 was the original chain; a learner
  // who pastes a fresh key gets a 404 from every 2.5 link, so the picker was
  // offering a repair that could only work on the machine it was tested on. A
  // fallback has to be reachable by every install or it isn't one.
  //
  // So the hatch is now the previous-generation Flash, which any key can reach.
  // The overlap with [gemini3]'s own tail is deliberate and not redundancy: the
  // chain reaches 3.6 only after 3.8 has refused a request, while this *starts*
  // there and never asks 3.8 at all — the 429 fallback and the deliberate pin
  // are different jobs.
  geminiPrev(
    // Not '3.6': the id is stored, and this entry means "the generation below
    // the default" rather than one particular model, so it must survive 3.6
    // being swapped out the way 2.5 just was.
    id: 'prev',
    // Named for the model, to stay parallel with the other rows in the
    // dropdown — 'Gemini 3.8' beside 'Previous generation' reads as two
    // different kinds of answer. The *role* is in the description, which
    // has to be rewritten alongside [models] anyway; only [id] is stored, so
    // only [id] has to outlive a swap.
    label: 'Gemini 3.6',
    description: 'The generation below the default: 3.6 Flash only, with no fallback.',
    // One link, since the Lite that used to sit behind it is barred (see the
    // note on the default engine's [models]). That makes this the one engine
    // with no fallback at all: a 503 on 3.6 fails the call rather than
    // degrading it. Accepted deliberately — the alternative is a model that
    // occasionally misspells the word being taught, and a failure the learner
    // can retry beats material they cannot unlearn. The default engine remains
    // the one with a spare link.
    models: ['gemini-3.6-flash'],
    // Every generally-available model has now dropped sampling, so nothing sets
    // this true any more. Kept because it is what *stops* a `temperature` the
    // call sites still pass from reaching the wire, and because the day a model
    // takes one again is the day this has to be expressible.
    acceptsSampling: false,
    // 3.6 accepts 'low'. It also accepts 'minimal', which 3.8 does not — but
    // nothing asks for that, and the reasoning callers override this per call
    // with `_kReasoningThinking` anyway.
    thinkingLevel: 'low',
  ),
  // Last in the list and deliberately not the default: the 2.5 generation,
  // listed for the one thing it still does better than anything above it — it
  // **accepts sampling**. 3.x removed `temperature` / `top_p` / `top_k`, so on
  // either engine above this one every value the call sites pass is stripped by
  // `AiService._adaptBody`, and the only thing that differs between two runs on
  // the same vocabulary is the seed situation. Here `temperature: 1.15` (the
  // Listen texts) and `1.0` (a story) reach the wire again — the variety axis
  // that `_seedPairs` and the avoid-lists were built to stand in for once it
  // was lost.
  //
  // **It is not reachable by every install, and that is why it sits at the end
  // rather than in the chain above.** Since 2026-09-18 Google serves 2.5 only
  // to keys that have actively used it before: this project's original key
  // qualifies, while a freshly pasted one gets a 404 from every link. That is
  // what disqualified 2.5 as the *fallback* — a fallback has to be reachable by
  // every install or it isn't one — but it does not disqualify it as a
  // deliberate, last-listed choice made by someone whose key can still reach
  // it. Settings → Advanced → **Test models** is how to tell which kind of key
  // this is, and it reports the 404s per model instead of leaving them to be
  // inferred from a failed generation.
  //
  // Pro leads here, unlike the Flash-led chains above, because reaching Pro is
  // the entire reason for choosing this entry. Its free-tier allowance is far
  // tighter and it is slower, so the two Flash links behind it are doing real
  // work rather than padding out the chain.
  gemini25Pro(
    // Not '2.5': that id is already spoken for by an install that picked the
    // old second engine, and [byId] maps it to [geminiPrev] because it meant
    // "the generation below the default". This is a request for 2.5 *itself*,
    // which is a different thing to have asked for.
    id: '2.5-pro',
    label: 'Gemini 2.5 Pro',
    description: 'Older, and only for keys that used 2.5 before: 2.5 Pro, falling back through 2.5 Flash.',
    // No 2.5-flash-lite at the tail, for the reason given on the default
    // engine's [models]: the bar is on Lite models as a class, not on one id.
    models: ['gemini-2.5-pro', 'gemini-2.5-flash'],
    // The only engine here that takes one — see the note above, which is the
    // reason this entry exists at all.
    acceptsSampling: true,
    // 2.5 has no thinking *level*: it took an integer `thinkingBudget`, which
    // nothing in the app has ever set. Null, so `_adaptBody` sends no
    // `thinkingConfig` at all and the Listen generators' `thinking:` override
    // is ignored here rather than translated into a parameter 2.5 would reject.
    thinkingLevel: null,
  );

  const AiEngine({
    required this.id,
    required this.label,
    required this.description,
    required this.models,
    required this.acceptsSampling,
    required this.thinkingLevel,
  });

  /// Stored in settings. Deliberately a generation ('prev'), not a model id, so
  /// swapping which model a generation points at doesn't invalidate the setting
  /// — which has now happened twice, and both times cost nothing.
  final String id;
  final String label;
  final String description;

  /// Primary first, then each fallback in order.
  final List<String> models;

  String get primaryModel => models.first;

  /// [models] with the flagship moved to the back, for a caller whose work is
  /// **bookkeeping rather than writing**.
  ///
  /// Measured on this project's key on 2026-12-27, same request (eight words,
  /// three sentences each, `medium` thinking), timed end to end:
  ///
  /// | model                 | latency      | failures   |
  /// |-----------------------|--------------|------------|
  /// | `gemini-3.8-flash`    | 147s – 282s  | 2 of 6     |
  /// | `gemini-3.6-flash`    | 33s – 54s    | 0 of 2     |
  /// | `gemini-3.5-flash-lite` | 3.4s – 7.2s | fast 503s |
  ///
  /// The flagship was **4–8× slower than the model directly below it** and the
  /// only one that failed expensively: its 503s cost a 300s timeout where the
  /// Lite's cost 0.7s. On a 40-word list that is sixteen minutes against three
  /// and a half, for output that scored identically — every model named the
  /// right forms, honoured the avoid lists and dropped no sentences.
  ///
  /// So the flagship is kept as a last resort rather than dropped: if both
  /// models below it are down it is still the best answer available, and it
  /// costs nothing while they are up.
  ///
  /// A one-link chain is returned untouched, there being nothing to demote.
  ///
  /// This guard used to be `length < 3`, to stop a two-link chain leading with
  /// a Lite. With Lites now barred from every chain (see [models] on the
  /// default engine) that reason is gone, and the guard had become actively
  /// harmful: it would have returned the shortened `[3.8-flash, 3.6-flash]`
  /// untouched and put the flagship back in front, quietly undoing this.
  List<String> get workhorseChain => models.length < 2 ? models : [...models.skip(1), models.first];

  /// Whether `temperature` (and friends) may be sent.
  final bool acceptsSampling;

  /// `generationConfig.thinkingConfig.thinkingLevel`, or null where the model
  /// has no such control.
  final String? thinkingLevel;

  /// '2.5' is what an install that chose the old second engine still holds.
  /// It resolves to [geminiPrev] rather than to the [gemini3] default, because
  /// that choice meant "the generation below the newest" and still can — the
  /// models behind it changed, which is precisely what [id] is a generation
  /// rather than a model id for. Falling through to the default would instead
  /// move someone who deliberately stepped *down* onto the newest model.
  static AiEngine byId(String? id) => switch (id) {
    '2.5' => AiEngine.geminiPrev,
    _ => AiEngine.values.firstWhere((e) => e.id == id, orElse: () => AiEngine.gemini3),
  };
}
