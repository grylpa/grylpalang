import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show FilteringTextInputFormatter, rootBundle;
import 'package:flutter_email_sender/flutter_email_sender.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:yaml/yaml.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_settings.dart';
import '../models/sentence_bank.dart';
import 'markdown_doc_screen.dart';
import '../services/auto_playlist_controller.dart';
import '../services/katalaveno_audio_handler.dart';
import '../services/google_translate_tts.dart';
import '../services/retrieval_gap.dart';
import '../services/sentence_bank_service.dart';
import '../services/tts_synth_service.dart';
import '../widgets/voice_picker.dart';
import '../state/app_state.dart';
import '../widgets.dart';
import '../models/app_tab.dart';
import '../models/word_list.dart';
import 'word_lists_screen.dart';

/// Speech rate passed to flutter_tts for source-clip synthesis.
///
/// flutter_tts normalises this to 0.0–1.0 on both Android and iOS, where
/// **0.5 is the engine's default (native) rate**. 1.0 is roughly double speed
/// (unintelligible) and 0.0 is stopped — it is *not* a multiplier. Values below
/// 0.5 ask the engine to time-stretch, which can add artefacts on some voices.
/// Adjust here while experimenting; the synth cache invalidates automatically
/// when this value changes.

/// Name of the auto-generated subject that mirrors the active-words notification
/// history into the Sentence Bank.
const String kActiveWordsSubject = 'Active words';

/// Maps a canonical English language name to a BCP-47 locale code for TTS.

class SentenceBankTab extends StatefulWidget {
  const SentenceBankTab({super.key});

  @override
  State<SentenceBankTab> createState() => _SentenceBankTabState();
}

class _SentenceBankTabState extends State<SentenceBankTab> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  final _tts = FlutterTts();
  final _googleTts = GoogleTranslateTts();
  late final _preview = VoicePreview(yieldAudio: _autoPlaylist.pause);
  final _autoPlaylist = AutoPlaylistController();
  StreamSubscription<int>? _autoOrdinalSub;
  List<String> _autoTranslations = [];
  bool _autoPreparing = false;
  // True once playback has begun for the build in progress. The queue keeps
  // filling after the first sentence starts, and the status line must say so.
  bool _autoStarted = false;
  int _prepDone = 0;
  int _prepTotal = 0;
  // Signature of the last built playlist; if unchanged we resume instead of
  // rebuilding (avoids the "Preparing audio…" delay on every play).
  String? _preparedSig;
  // Signature (subject/order/target language) the cached _autoTranslations were
  // computed for — so a voice change reuses them instead of re-translating.
  String? _translationsSig;
  // Languages where flutter_tts gives flat/wrong intonation for questions.
  // For these, we prefer the Google Translate audio endpoint.

  SentenceBank? _bank;
  String? _loadError;
  bool _loading = true;

  // Multi-selection of subjects (checkbox picker). Sentences played are the
  // de-duplicated union of all selected subjects (leaf + meta).
  final Set<String> _selectedSubjects = {};
  int _sentenceIndex = 0;
  List<String> _sortedSubjectNames = [];
  // Per-subject repeat multiplier (long-press a subject to set 2–5). Absent = 1.
  Map<String, int> _importance = {};
  // Per-sentence repeat multiplier (long-press a sentence in the picker), keyed
  // by SbSentence.spoken. Absent = 1.
  Map<String, int> _sentenceImportance = {};
  // "Mastered" sentences (by SbSentence.spoken key) hidden from play via the
  // subject picker's per-sentence checkboxes. Loaded per target language.
  Set<String> _excluded = {};

  String? _sourceSentence;
  String? _translatedSentence;
  bool _showTranslation = false;
  bool _translating = false;

  // Batch translation progress for the current subject.
  int _batchDone = 0;
  int _batchTotal = 0;
  int _batchAttempt = 0; // 0 = first pass; >0 = auto-retry of rate-limited leftovers
  bool _batchRunning = false;

  // The single in-flight full-subject translation pass and its (order-
  // independent) signature. The background prefetch (translateAllUncached) and
  // the playlist build (translateBatch) both funnel through _withTranslationPass
  // so the same subject is never translated by two overlapping passes — which
  // wasted API calls and (before the cache mutex) could clobber results.
  Future<void>? _translationPass;
  String? _translationPassSig;

  // Guards the background "upgrade sentences translated by the weaker model"
  // pass so it never runs two at once.
  bool _upgradeRunning = false;
  // How many sentences ahead of the current one the upgrader scans each tick.
  static const int _kUpgradeLookAhead = 30;

  // Auto-mode (driven by the native playlist in AutoPlaylistController).
  bool _autoMode = false;
  bool _ttsPlaying = false; // tracks the manual single-sentence speaker button

  late SentenceBankService _service;
  int _lastReloadToken = -1;
  int _lastHistoryRevision = -1;
  bool _lastShuffle = false;
  // Signature of the playback-affecting settings; when it changes while auto
  // mode is running we rebuild the playlist so the change takes effect live.
  String _lastAutoCfg = '';
  bool _initialized = false;
  // Bumped to abandon an in-flight streaming playlist build; a build that finds
  // the token changed stops appending and leaves the UI alone.
  int _buildToken = 0;

  // When shuffle is on, this holds the permuted sentence indices.
  // _sentenceIndex is then a position within this list, not a raw sentence index.
  List<int>? _shuffledOrder;

  @override
  void initState() {
    super.initState();
    _tts.setCompletionHandler(_onTtsComplete);
    _tts.setCancelHandler(() {
      if (!mounted) return;
      setState(() => _ttsPlaying = false);
    });
    // Manual single-clip playback (speaker button) finishes → re-enable it.
    // Auto playback loops, so it never reaches `completed`.
    _autoPlaylist.playerStateStream.listen((s) {
      if (s.processingState == ProcessingState.completed && mounted && !_autoMode) {
        setState(() => _ttsPlaying = false);
      }
    });
    // Persistent media-control binding for this tab. Stays in the stack for the
    // life of the State so Bluetooth play/pause/skip work whether or not auto
    // mode is currently running. Book Reader's session binds on top of this
    // while it's active and pops off when it ends, restoring this fallback.
    _bindMediaControls();
    // Lets a system Play reach this tab when the user is *looking* at it, even
    // though another tab may hold the buttons.
    katalavenoAudio.registerStarter(AppTab.sentences.id, this, _mediaPlay);
  }

  /// Registers this tab's media-control handlers. Called at init (so Bluetooth
  /// Play can start auto mode from cold) and again whenever playback starts —
  /// `bind` moves an existing owner to the top of the handler's stack, which is
  /// how "the session that last started playing owns the buttons" is enforced
  /// once another tab (Listen, Book Reader) has bound too.
  /// The progress line while a playlist is being built and nothing plays yet.
  String get _prepLabel => _prepTotal > 0 ? 'Preparing audio… $_prepDone/$_prepTotal' : 'Preparing audio…';

  /// The auto-mode status line.
  ///
  /// The queue goes on filling *after* the first sentence starts playing, so
  /// "Preparing audio…" must never stand in place of "playing" — a preparing
  /// message that sits there while sound is coming out reads as a hung build.
  /// Once playback has begun the build becomes a suffix instead.
  String get _autoStatusLabel {
    if (!_autoPreparing) return 'Auto mode — playing';
    if (!_autoStarted) return _prepLabel;
    return _prepTotal > 0 ? 'Auto mode — playing · building $_prepDone/$_prepTotal' : 'Auto mode — playing';
  }

  /// What a system Play does on this tab. Shared by the media binding and the
  /// starter registered for cold Plays, so the two can't drift.
  Future<void> _mediaPlay() async {
    if (!_autoMode && _currentSentences().isNotEmpty) await _startAuto();
  }

  void _bindMediaControls() {
    katalavenoAudio.bind(
      owner: this,
      onPlay: _mediaPlay,
      hasSession: () => _autoMode && _autoPlaylist.isLoaded,
      onPause: () async {
        if (_autoMode) _stopAuto();
      },
      onStop: () async {
        if (_autoMode) _stopAuto();
      },
      onSkipNext: () async {
        if (_autoMode) _autoNext();
      },
      onSkipPrev: () async {
        if (_autoMode) _autoPrevious();
      },
      onSessionLost: _onSessionLost,
    );
  }

  /// Another screen claimed the shared player. Stand down locally — the queue
  /// in the player is theirs now — but never call stop() here: that would kill
  /// the audio they just started.
  void _onSessionLost() {
    // Abandon any in-flight streaming render; it would append into their queue.
    _buildToken++;
    _autoOrdinalSub?.cancel();
    _autoOrdinalSub = null;
    _autoPlaylist.detach();
    if (_autoMode) _saveAutoPosition();
    _preparedSig = null; // our playlist is no longer the one loaded
    if (!mounted) return;
    setState(() {
      _autoMode = false;
      _autoPreparing = false;
      _autoStarted = false;
      _ttsPlaying = false;
    });
  }

  // Completion of the manual single-sentence speaker button (flutter_tts).
  // Auto mode no longer uses this — it's driven entirely by the native playlist.
  void _onTtsComplete() {
    if (!mounted) return;
    setState(() => _ttsPlaying = false);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialized) {
      _initialized = true;
      final appState = context.read<AppState>();
      _lastReloadToken = appState.sentenceBankReloadToken;
      _lastHistoryRevision = appState.historyRevision;
      _initService();
    }
  }

  Future<void> _initService() async {
    final prefs = SharedPreferencesAsync();
    _service = SentenceBankService(prefs);
    await _loadBank();
  }

  Future<void> _loadBank() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final appState = context.read<AppState>();
      final url = appState.settings.sentenceBankUrl;
      final shuffle = appState.settings.sentenceBankShuffle;
      final bank = await _service.loadBank(url: url, targetLang: appState.settings.targetLanguage);
      if (!mounted) return;

      // Inject the "Active words" subject from notification history (and seed its
      // known translations) before computing the subject list, so it shows in the
      // picker and is translated/cache-hit without any AI call.
      await _injectActiveWords(bank, appState);
      if (!mounted) return;

      appState.updateSentenceBankYamlSourcePause(bank.autoSourcePause);
      appState.updateSentenceBankYamlTtsRepeatDelay(bank.ttsRepeatDelay);
      appState.updateSentenceBankYamlTtsRepeatCount(bank.ttsRepeatCount);
      _importance = await _service.loadSubjectImportance();
      _sentenceImportance = await _service.loadSentenceImportance();
      _excluded = await _service.loadExcludedSentences(appState.settings.targetLanguage);
      final sorted = await _service.sortedSubjects(bank.subjectNames, groups: _metaGroupsOf(bank));
      // Restore the selection: keep the in-memory set (validated against the new
      // bank) if any, else the persisted set, else default to the first subject.
      final available = bank.subjectNames.toSet();
      Set<String> selection;
      if (_selectedSubjects.isNotEmpty) {
        selection = _selectedSubjects.where(available.contains).toSet();
      } else {
        final saved = await _service.loadSelectedSubjects();
        selection = {...?saved}.where(available.contains).toSet();
      }
      // Meta subjects are pure groups now — selecting one means selecting its
      // children. Expand any meta left in a selection saved by an older build
      // (or still in memory) so it keeps playing the same sentences.
      for (final name in selection.toList()) {
        final sub = bank.subjects[name];
        if (sub is MetaSubject) {
          selection.remove(name);
          selection.addAll([
            for (final r in sub.subjectRefs)
              if (bank.subjects[r] is LeafSubject) r,
          ]);
        }
      }
      if (selection.isEmpty && sorted.isNotEmpty) {
        selection = {sorted.firstWhere((n) => bank.subjects[n] is! MetaSubject, orElse: () => sorted.first)};
      }
      if (!mounted) return;
      final preserving = setEquals(selection, _selectedSubjects);

      setState(() {
        _bank = bank;
        _rebuildSentLang(bank);
        _sortedSubjectNames = sorted;
        _loading = false;
        _selectedSubjects
          ..clear()
          ..addAll(selection);
        if (!preserving) {
          _sentenceIndex = 0;
          _translatedSentence = null;
          _showTranslation = false;
        }
        if (shuffle)
          _generateShuffledOrder();
        else
          _shuffledOrder = null;
        _sourceSentence = _currentSource();
      });

      // Restore the resume sentence (by text) only when the selection changed.
      if (!preserving) {
        await _service.saveSelectedSubjects(selection.toList());
        final resume = await _service.loadResumeSentence(_selectionSig());
        if (!mounted) return;
        setState(() {
          _seekToSentence(resume);
          _sourceSentence = _currentSource();
        });
      }
      _loadCachedTranslationForCurrent();

      _startBatchTranslation();

      final warning = _service.lastFetchWarning;
      if (warning != null && mounted) lpSnack(context, warning, 6000);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadError = e.toString();
        _loading = false;
      });
    }
  }

  /// New candidate active-words pairs taken from the current notification
  /// history: source = known-language text (l1), translation = target-language
  /// text (l2). De-duplicated by source, newest-first. These are fed into the
  /// persistent Active Words store (which accumulates beyond history's own cap).
  List<({String src, String tgt})> _historyActiveWordCandidates(AppState appState) {
    final seen = <String>{};
    final out = <({String src, String tgt})>[];
    for (final entry in appState.history) {
      for (final s in entry.sentences) {
        final l1 = s.l1.trim();
        final l2 = s.l2.trim();
        if (l1.isEmpty || l2.isEmpty || !seen.add(l1)) continue;
        out.add((src: l1, tgt: l2));
      }
    }
    return out;
  }

  /// Builds the "Active words" subject from the persistent store (merging in any
  /// new history sentences first) and seeds its known translations into the
  /// cache, so it shows in the picker and is cache-hit without any AI call.
  Future<void> _injectActiveWords(SentenceBank bank, AppState appState) async {
    final sourceLang = bank.language;
    final targetLang = appState.settings.targetLanguage;
    if (sourceLang.toLowerCase() == targetLang.toLowerCase()) return;

    final stored = await _service.addActiveWords(
      incoming: _historyActiveWordCandidates(appState),
      targetLang: targetLang,
    );
    if (stored.isEmpty) {
      bank.subjects.remove(kActiveWordsSubject);
      return;
    }
    // These sentences are each word's `l1`, which is written in the *known*
    // language — not necessarily the bank's. Stamping it is what stops them
    // being spoken by the bank language's voice and cached under its key; the
    // seeding below has to agree, or the entries it writes are never found.
    final activeLang = _activeWordsLanguage(appState);
    bank.subjects[kActiveWordsSubject] = LeafSubject(
      name: kActiveWordsSubject,
      sentences: [for (final e in stored) e.src],
      language: activeLang,
    );
    await _service.seedTranslations(
      pairs: {for (final e in stored) e.src: e.tgt},
      sourceLang: activeLang,
      targetLang: targetLang,
    );
  }

  /// The language the Active Words sentences are in: the known language, or the
  /// bank's where that is unset.
  String _activeWordsLanguage(AppState appState) {
    final known = appState.settings.knownLanguage.trim();
    return known.isEmpty ? (_bank?.language ?? 'English') : known;
  }

  /// On a history change, adds the new history sentences to the persistent
  /// Active Words store (capped, oldest evicted) and refreshes only that
  /// subject. Existing active words are kept even after they leave history.
  Future<void> _refreshActiveWords() async {
    final bank = _bank;
    if (bank == null || !mounted) return;
    final appState = context.read<AppState>();
    final sourceLang = bank.language;
    final targetLang = appState.settings.targetLanguage;
    if (sourceLang.toLowerCase() == targetLang.toLowerCase()) return;

    final stored = await _service.addActiveWords(
      incoming: _historyActiveWordCandidates(appState),
      targetLang: targetLang,
    );
    if (!mounted) return;

    final existing = bank.subjects[kActiveWordsSubject];
    final oldSentences = existing is LeafSubject ? existing.sentences : const <String>[];
    final newSentences = [for (final e in stored) e.src];
    if (listEquals(oldSentences, newSentences)) return; // nothing actually changed

    // Seed only the entries that are new since last time.
    final oldSet = oldSentences.toSet();
    final newPairs = <String, String>{
      for (final e in stored)
        if (!oldSet.contains(e.src)) e.src: e.tgt,
    };
    if (newPairs.isNotEmpty) {
      await _service.seedTranslations(
        pairs: newPairs,
        sourceLang: _activeWordsLanguage(appState),
        targetLang: targetLang,
      );
    }
    if (!mounted) return;

    final wasSelected = _selectedSubjects.contains(kActiveWordsSubject);
    // Capture the sentence currently in view so we can stay on it even though
    // newer entries are prepended (which shifts indices).
    final preservedSrc = wasSelected ? _currentSource() : null;

    setState(() {
      if (newSentences.isEmpty) {
        bank.subjects.remove(kActiveWordsSubject);
        if (wasSelected) {
          _selectedSubjects.remove(kActiveWordsSubject);
          _sentenceIndex = 0;
          _translatedSentence = null;
          _showTranslation = false;
          _shuffledOrder = null;
        }
      } else {
        bank.subjects[kActiveWordsSubject] = LeafSubject(
          name: kActiveWordsSubject,
          sentences: newSentences,
          language: _activeWordsLanguage(appState),
        );
        if (wasSelected) {
          // Rebuild any shuffle order for the new length, then land back on the
          // sentence the user was viewing (by text), or the first if it's gone.
          if (_shuffledOrder != null) _generateShuffledOrder();
          final raw = preservedSrc == null ? -1 : newSentences.indexOf(preservedSrc);
          if (_shuffledOrder != null) {
            final pos = raw >= 0 ? _shuffledOrder!.indexOf(raw) : -1;
            _sentenceIndex = pos >= 0 ? pos : 0;
          } else {
            _sentenceIndex = raw >= 0 ? raw : 0;
          }
        }
      }
      // The subject was just replaced, so its sentences' languages have to be
      // re-registered — a stale map would read the new entries as the bank's.
      _rebuildSentLang(bank);
      _sourceSentence = _currentSource();
    });

    final sorted = await _service.sortedSubjects(bank.subjectNames, groups: _metaGroupsOf(bank));
    if (mounted) setState(() => _sortedSubjectNames = sorted);

    // If Active words is selected but not actively auto-playing, drop the cached
    // playlist so the next manual Play rebuilds with the new sentences. We avoid
    // touching a live auto session — it'll pick the changes up on its next start.
    if (wasSelected && !_autoMode) {
      _preparedSig = null;
      _translationsSig = null;
    }
  }

  /// The source language of the sentences whose subject declares one of its
  /// own, keyed by [SbSentence.spoken]. **Only the exceptions are stored**, so a
  /// bank written in one language — which is nearly every bank — keeps this
  /// empty and every lookup falls straight through to the bank's own language.
  final Map<String, String> _sentLang = {};

  /// The language a sentence is written in. Two forms because half the call
  /// sites hold the raw bank entry and half hold the spoken form already.
  String _langOfSpoken(String spoken) => _sentLang[spoken] ?? _bank?.language ?? 'English';

  String _langOf(String raw) => _langOfSpoken(SbSentence.spoken(raw));

  /// Rebuilds [_sentLang] from [bank]. A meta subject re-walks its children, so
  /// a sentence can be visited twice — first owner wins, which is the same
  /// dedup policy [_expandSentences] uses.
  void _rebuildSentLang(SentenceBank bank) {
    _sentLang.clear();
    for (final name in bank.subjectNames) {
      for (final (sent, lang) in bank.sentencesWithLangFor(name)) {
        if (lang == bank.language) continue;
        _sentLang.putIfAbsent(SbSentence.spoken(sent), () => lang);
      }
    }
  }

  /// The chosen source voice, but only for the bank's **own** language.
  ///
  /// `sentenceBankSourceVoice` is one voice id, picked from the voices of one
  /// language, so handing it to a sentence in another language would ask the
  /// engine for a Spanish line in a voice that only speaks English. A subject
  /// that declares its own language therefore falls back to '' — automatic,
  /// which [TtsSynthService] resolves per locale and so always matches.
  String _srcVoiceFor(String sentenceLang, String chosen) => sentenceLang == (_bank?.language ?? '') ? chosen : '';

  /// [spoken] grouped by source language: language → the indices written in it.
  /// Every translator entry point takes **one** `sourceLang` for a whole list,
  /// so a mixed selection is one call per language, stitched back by index.
  Map<String, List<int>> _spokenByLanguage(List<String> spoken) {
    final out = <String, List<int>>{};
    for (var i = 0; i < spoken.length; i++) {
      (out[_langOfSpoken(spoken[i])] ??= <int>[]).add(i);
    }
    return out;
  }

  /// The distinct source languages in the current selection, in bank order.
  /// Used by the settings sheet, which can name a language in its labels only
  /// while the selection has exactly one.
  List<String> _selectionLanguages() {
    final bank = _bank;
    if (bank == null) return const [];
    final out = <String>[];
    for (final name in bank.subjectNames) {
      if (!_selectedSubjects.contains(name)) continue;
      for (final (_, lang) in bank.sentencesWithLangFor(name)) {
        if (!out.contains(lang)) out.add(lang);
      }
    }
    return out;
  }

  /// The de-duplicated union of every selected subject's sentences, in stable
  /// bank order (so positions/shuffle stay consistent regardless of selection
  /// order). A sentence shared by a leaf and a meta that includes it appears once.
  List<String> _currentSentences() => _expandSentences().sentences;

  /// [_currentSentences] plus the round boundaries behind it.
  ///
  /// A sentence can earn several copies of itself in one pass (its own `N,`
  /// prefix, or its subject's importance). Those copies are emitted in
  /// **rounds** — every sentence once, then every sentence that earns a second
  /// copy, and so on — rather than stacked next to each other as they used to
  /// be. Same sentences and the same total length, but a favored sentence's
  /// three copies land a whole pass apart instead of back to back, and
  /// spreading a fixed number of repetitions out is about the most consistently
  /// replicated result in the memory literature. Three in a row is the
  /// arrangement worth least of all: the 2nd and 3rd are heard while the 1st is
  /// still in mind, so neither is a retrieval — it is one exposure billed three
  /// times. Round 0 is still plain bank order, so with shuffle off the first
  /// pass through a subject reads exactly as it is written.
  ///
  /// `roundStarts` holds the index each round begins at, which is what lets
  /// [_generateShuffledOrder] randomize *within* a round and so keep this
  /// spacing instead of undoing it.
  ({List<String> sentences, List<int> roundStarts}) _expandSentences() {
    final bank = _bank;
    if (bank == null || _selectedSubjects.isEmpty) return (sentences: <String>[], roundStarts: <int>[]);
    final seen = <String>{};
    // Each kept sentence paired with the number of copies it earns.
    final picked = <(String, int)>[];
    // A meta is a pure group and is never itself selected, so its own importance
    // would otherwise be dead. Instead it acts as a *floor* for each of its
    // children — consistent with the rest of the chain, importance never
    // compounds, the larger value simply wins.
    final metaFloor = <String, int>{};
    for (final n in bank.subjectNames) {
      final sub = bank.subjects[n];
      if (sub is! MetaSubject) continue;
      final mi = _importance[n] ?? 1;
      if (mi <= 1) continue;
      for (final r in sub.subjectRefs) {
        if ((metaFloor[r] ?? 1) < mi) metaFloor[r] = mi;
      }
    }
    for (final name in bank.subjectNames) {
      if (!_selectedSubjects.contains(name)) continue;
      // A favored subject drills its sentences more often.
      final own = _importance[name] ?? 1;
      final floor = metaFloor[name] ?? 1;
      final importance = own > floor ? own : floor;
      for (final s in bank.sentencesFor(name)) {
        final key = SbSentence.spoken(s);
        // Skip "mastered" sentences the user un-checked in the picker.
        if (_excluded.contains(key)) continue;
        // Dedup accidental leaf/meta overlap on the raw entry (first selected
        // owner wins), then emit the sentence that many times.
        if (seen.add(s)) {
          // A sentence's own importance *replaces* its `N,` prefix (it's the
          // more specific, user-set value); with none set, the `N,` prefix
          // stands. That result never compounds with the subject's importance —
          // the larger of the two wins.
          final base = _sentenceImportance[key] ?? SbSentence.repeatCount(s);
          final reps = importance > base ? importance : base;
          picked.add((s, reps < 1 ? 1 : reps));
        }
      }
    }
    // Round r holds every sentence earning more than r copies. The loop stops
    // on the first round that adds nothing, so its length follows the largest
    // repeat count without having to be told it.
    final out = <String>[];
    final starts = <int>[];
    for (var round = 0; ; round++) {
      final before = out.length;
      for (final (s, reps) in picked) {
        if (reps > round) out.add(s);
      }
      if (out.length == before) break;
      starts.add(before);
    }
    return (sentences: out, roundStarts: starts);
  }

  /// Order-independent signature of the current selection — used as the key for
  /// position persistence and the translation-pass coalescer.
  String _selectionSig() => (_selectedSubjects.toList()..sort()).join('§');

  /// Persists the currently-viewed sentence (by text) as the resume point for
  /// this selection. Resume is remembered by sentence, never by index.
  void _saveResume() {
    final src = _currentSource();
    if (src != null && _selectedSubjects.isNotEmpty) {
      _service.saveResumeSentence(_selectionSig(), src);
    }
  }

  /// Moves the playhead to [sentence] (matched by text) if it's in the current
  /// list, honouring any active shuffle order. No-op if not found.
  void _seekToSentence(String? sentence) {
    if (sentence == null) return;
    final sents = _currentSentences();
    final raw = sents.indexOf(sentence);
    if (raw < 0) return;
    final order = _shuffledOrder;
    if (order != null) {
      final p = order.indexOf(raw);
      _sentenceIndex = p >= 0 ? p : 0;
    } else {
      _sentenceIndex = raw;
    }
  }

  /// The leaf children of meta [name] that actually exist in [bank].
  static List<String> _childrenOf(SentenceBank bank, String name) {
    final sub = bank.subjects[name];
    if (sub is! MetaSubject) return const [];
    return [
      for (final r in sub.subjectRefs)
        if (bank.subjects[r] is LeafSubject) r,
    ];
  }

  /// The child subjects of meta [name] that actually exist in the bank.
  List<String> _metaChildren(String name) {
    final bank = _bank;
    return bank == null ? const [] : _childrenOf(bank, name);
  }

  /// Every meta subject mapped to its children, for
  /// [SentenceBankService.sortedSubjects] — which needs them because a group is
  /// never selected in its own right and so has no recency of its own.
  ///
  /// Takes the bank rather than reading `_bank`, since the load path sorts
  /// before it has assigned it.
  static Map<String, List<String>> _metaGroupsOf(SentenceBank bank) => {
    for (final n in bank.subjectNames)
      if (bank.subjects[n] is MetaSubject) n: _childrenOf(bank, n),
  };

  /// Every selectable subject — meta subjects are pure groups (never selected
  /// themselves; selecting one selects its children), so they're excluded.
  List<String> get _selectableSubjects => [
    for (final n in _bank?.subjectNames ?? const <String>[])
      if (_bank!.subjects[n] is! MetaSubject) n,
  ];

  /// Short summary of the selection for the picker button.
  String _selectionSummary() {
    final bank = _bank;
    if (bank == null || _selectedSubjects.isEmpty) return 'none';
    if (_selectedSubjects.length >= _selectableSubjects.length) return 'All';
    if (_selectedSubjects.length == 1) return _selectedSubjects.first;
    return '${_selectedSubjects.length} selected';
  }

  String? _currentSource() {
    final sents = _currentSentences();
    if (sents.isEmpty) return null;
    final order = _shuffledOrder;
    if (order != null && order.isNotEmpty) {
      return sents[order[_sentenceIndex % order.length]];
    }
    return sents[_sentenceIndex % sents.length];
  }

  void _generateShuffledOrder() {
    final expanded = _expandSentences();
    final sents = expanded.sentences;
    final starts = expanded.roundStarts;
    if (sents.isEmpty) {
      _shuffledOrder = null;
      return;
    }
    // Shuffled **within each round**, never across them. A plain shuffle of the
    // whole expanded list would throw away the spacing [_expandSentences] just
    // built, and could deal a favored sentence's copies next to each other by
    // chance — which is the one arrangement there is no reason to ever want.
    // Within a round the order is still fully random, and every sentence is
    // still heard once before any sentence is heard twice.
    final indices = <int>[];
    for (var r = 0; r < starts.length; r++) {
      final from = starts[r];
      final to = r + 1 < starts.length ? starts[r + 1] : sents.length;
      final round = List.generate(to - from, (i) => from + i)..shuffle();
      // A round *boundary* is the one place two copies of one sentence can
      // still land next to each other, and the rounds that can do it are the
      // thin late ones, which hold only the most-favored sentences — so one of
      // them can close a round and open the next. Moving that first pick to the
      // back of its own round costs nothing and is the only adjacency the round
      // structure doesn't already rule out. It cannot cascade: if the moved
      // sentence now ends this round, the next round's own check sees it and
      // rotates away from it in turn. A round of one is the single case left
      // with nowhere to move to, which needs a sentence repeated strictly more
      // often than every other in the selection.
      if (indices.isNotEmpty && round.length > 1 && sents[round.first] == sents[indices.last]) {
        round.add(round.removeAt(0));
      }
      indices.addAll(round);
    }
    _shuffledOrder = indices;
  }

  /// Applies a new subject selection: resets position/shuffle, persists the set,
  /// restores any saved position for that combination, and (re)translates.
  Future<void> _applySelection(Set<String> sel) async {
    _stopAuto();
    final shuffle = context.read<AppState>().settings.sentenceBankShuffle;
    setState(() {
      _selectedSubjects
        ..clear()
        ..addAll(sel);
      _sentenceIndex = 0;
      if (shuffle)
        _generateShuffledOrder();
      else
        _shuffledOrder = null;
      _sourceSentence = _currentSource();
      _translatedSentence = null;
      _showTranslation = false;
      _batchDone = 0;
      _batchTotal = 0;
      _batchAttempt = 0;
    });
    await _service.saveSelectedSubjects(sel.toList());
    // Record each selected subject (by name) in the recency list so the picker
    // shows recently-used subjects first.
    for (final name in sel) {
      await _service.recordSubjectSelected(name);
    }
    if (!mounted) return;
    if (_bank != null) {
      final sorted = await _service.sortedSubjects(_bank!.subjectNames, groups: _metaGroupsOf(_bank!));
      if (mounted) setState(() => _sortedSubjectNames = sorted);
    }
    // Restore the resume sentence (by text) for this exact selection.
    final resume = await _service.loadResumeSentence(_selectionSig());
    if (!mounted) return;
    setState(() {
      _seekToSentence(resume);
      _sourceSentence = _currentSource();
    });
    _loadCachedTranslationForCurrent();
    _startBatchTranslation();
  }

  /// Opens the multi-select subject picker (bottom sheet with a "Check all" row
  /// and a checkbox per subject). Applies the new selection on close if changed.
  Future<void> _openSubjectPicker() async {
    final bank = _bank;
    if (bank == null) return;
    final all = _sortedSubjectNames;
    // Word-list subjects are shown **only** inside their [kWordListsGroup]
    // group, not
    // also as top-level rows. Every subject is normally listed flat with the
    // meta groups expandable over them, which for the bank's own groups is
    // right (a subject can belong to several, and it existed before any group
    // did) — but a word list exists only because it is a word list, so the
    // second row is pure duplication: the same name, the same checkbox, twice
    // in one sheet. The filter is on display alone; selection, the counts and
    // "Check all" still work on every leaf.
    final grouped = _metaChildren(kWordListsGroup).toSet();
    final rowNames = [
      for (final n in all)
        if (!grouped.contains(n)) n,
    ];
    final targetLang = context.read<AppState>().settings.targetLanguage;
    final working = {..._selectedSubjects};
    // Per-sentence "mastered" exclusions the sheet mutates; committed on Done.
    final workingExcluded = {..._excluded};
    // Which leaf subjects are expanded to show their per-sentence checkboxes.
    final expanded = <String>{};
    // Long-pressing a row edits importance (mutates `_importance` directly); if
    // any changed we rebuild on Done even when the checkbox selection didn't.
    var importanceChanged = false;

    // Distinct (display, spokenKey) rows for a leaf subject, in bank order.
    List<(String, String)> leafRows(String name) {
      final seen = <String>{};
      final rows = <(String, String)>[];
      for (final s in bank.sentencesFor(name)) {
        final k = SbSentence.spoken(s);
        if (seen.add(k)) rows.add((SbSentence.display(s), k));
      }
      return rows;
    }

    final result = await showModalBottomSheet<Set<String>>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        return StatefulBuilder(
          builder: (ctx, setSheet) {
            // Metas are groups, not selections — count/act on leaves only.
            final selectable = [
              for (final n in all)
                if (bank.subjects[n] is! MetaSubject) n,
            ];
            final allChecked = working.length >= selectable.length && selectable.isNotEmpty;
            return SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                    child: Row(
                      children: [
                        Text('Select subjects', style: Theme.of(ctx).textTheme.titleMedium),
                        const Spacer(),
                        Text('${working.length}/${selectable.length}', style: Theme.of(ctx).textTheme.labelMedium),
                      ],
                    ),
                  ),
                  CheckboxListTile(
                    dense: true,
                    title: const Text('Check all'),
                    // true = all, false = none, null = some (indeterminate dash).
                    value: allChecked ? true : (working.isEmpty ? false : null),
                    tristate: true,
                    onChanged: (_) => setSheet(() {
                      if (allChecked) {
                        working.clear();
                      } else {
                        working
                          ..clear()
                          ..addAll(selectable);
                      }
                    }),
                  ),
                  const Divider(height: 1),
                  Flexible(
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: rowNames.length,
                      itemBuilder: (_, i) {
                        final name = rowNames[i];
                        final isMeta = bank.subjects[name] is MetaSubject;
                        final imp = _importance[name] ?? 1;
                        // Leaf subjects expand to per-sentence checkboxes; the
                        // parent is tristate (full/partial/off) derived from how
                        // many of its sentences are excluded. Meta subjects keep a
                        // plain whole-subject checkbox (no expansion).
                        final rows = isMeta ? const <(String, String)>[] : leafRows(name);
                        final excludedCount = isMeta ? 0 : rows.where((r) => workingExcluded.contains(r.$2)).length;
                        // A meta is a pure group: never selected itself, its
                        // checkbox derives from how many children are selected,
                        // and it plays exactly what its children are configured
                        // to play (including their un-checked sentences).
                        final kids = isMeta ? _metaChildren(name) : const <String>[];
                        final kidsOn = kids.where(working.contains).length;
                        final isOn = isMeta ? kidsOn > 0 : working.contains(name);
                        final bool? parentValue = isMeta
                            ? (kidsOn == 0 ? false : (kidsOn >= kids.length ? true : null))
                            : (!isOn
                                  ? false
                                  : (excludedCount == 0 ? true : (excludedCount >= rows.length ? false : null)));
                        final isExpanded = expanded.contains(name);

                        // Selecting a subject selects every sentence in it;
                        // deselecting deselects them all. Children are therefore
                        // never "checked" under an unselected parent — see the
                        // child `value` below, which ands in `isOn`.
                        void toggleParent() => setSheet(() {
                          if (isMeta) {
                            // All children on → clear them; otherwise select all.
                            if (kidsOn >= kids.length) {
                              working.removeAll(kids);
                            } else {
                              working.addAll(kids);
                            }
                            return;
                          }
                          // Leaf: full → off; partial/off → full (SDK-manager
                          // group toggle). "Full" means selected with nothing
                          // excluded.
                          final isFull = isOn && excludedCount == 0;
                          if (isFull) {
                            working.remove(name);
                          } else {
                            working.add(name);
                            for (final r in rows) workingExcluded.remove(r.$2);
                          }
                        });

                        void toggleExpanded() => setSheet(() {
                          if (isExpanded) {
                            expanded.remove(name);
                          } else {
                            expanded.add(name);
                          }
                        });

                        // A plain ListTile (not CheckboxListTile) so the row and
                        // the checkbox have separate actions: tapping the row
                        // expands/collapses the sentence list, and only the
                        // checkbox changes the selection. Meta rows have nothing
                        // to expand, so tapping them toggles selection.
                        final tile = ListTile(
                          dense: true,
                          onTap: toggleExpanded,
                          // Long-press to weight this subject (drill it more often).
                          onLongPress: () async {
                            final changed = await _pickImportance(name);
                            if (changed) {
                              importanceChanged = true;
                              setSheet(() {});
                            }
                          },
                          leading: Icon(
                            isMeta ? Icons.folder_outlined : Icons.list_alt_outlined,
                            color: scheme.primary,
                          ),
                          title: Row(
                            children: [
                              Expanded(child: Text(name, overflow: TextOverflow.ellipsis)),
                              // Only meaningful while the subject is on — an off
                              // subject shows all its sentences as unchecked.
                              if (isOn && excludedCount > 0)
                                Padding(
                                  padding: const EdgeInsets.only(left: 8),
                                  child: Text(
                                    '−$excludedCount',
                                    style: TextStyle(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w700),
                                  ),
                                ),
                              if (imp > 1)
                                Padding(
                                  padding: const EdgeInsets.only(left: 8),
                                  child: Text(
                                    '×$imp',
                                    style: TextStyle(color: scheme.primary, fontWeight: FontWeight.w700),
                                  ),
                                ),
                            ],
                          ),
                          // Checkbox stays on the right for this row and for the
                          // sentence rows below, so every checkbox in the sheet
                          // lines up on the same edge. The caret is a plain
                          // indicator — the whole row is the tap target.
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(isExpanded ? Icons.expand_less : Icons.expand_more, color: scheme.onSurfaceVariant),
                              Checkbox(value: parentValue, tristate: !isMeta, onChanged: (_) => toggleParent()),
                            ],
                          ),
                        );

                        if (!isExpanded) return tile;
                        if (isMeta) {
                          // Expanded meta: one level only — its child subjects,
                          // each a plain checkbox (no further expansion). The
                          // checkbox is the child's own selection, so the child's
                          // top-level row stays in sync automatically.
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              tile,
                              for (final child in kids)
                                Padding(
                                  padding: const EdgeInsets.only(left: 32),
                                  child: ListTile(
                                    dense: true,
                                    onTap: () => setSheet(() {
                                      if (working.contains(child)) {
                                        working.remove(child);
                                      } else {
                                        working.add(child);
                                      }
                                    }),
                                    onLongPress: () async {
                                      final changed = await _pickImportance(child);
                                      if (changed) {
                                        importanceChanged = true;
                                        setSheet(() {});
                                      }
                                    },
                                    leading: Icon(Icons.list_alt_outlined, color: scheme.primary),
                                    title: Row(
                                      children: [
                                        Expanded(child: Text(child, overflow: TextOverflow.ellipsis)),
                                        if ((_importance[child] ?? 1) > 1)
                                          Padding(
                                            padding: const EdgeInsets.only(left: 8),
                                            child: Text(
                                              '×${_importance[child]}',
                                              style: TextStyle(color: scheme.primary, fontWeight: FontWeight.w700),
                                            ),
                                          ),
                                      ],
                                    ),
                                    trailing: Checkbox(
                                      value: working.contains(child),
                                      onChanged: (v) => setSheet(() {
                                        if (v == true) {
                                          working.add(child);
                                        } else {
                                          working.remove(child);
                                        }
                                      }),
                                    ),
                                  ),
                                ),
                              const Divider(height: 1),
                            ],
                          );
                        }
                        // Expanded leaf: parent + a checkbox per sentence.
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            tile,
                            for (final r in rows)
                              Padding(
                                padding: const EdgeInsets.only(left: 32),
                                child: GestureDetector(
                                  // Long-press a sentence to weight it on its own
                                  // (same 1-5 scale as a subject).
                                  onLongPress: () async {
                                    final changed = await _pickSentenceImportance(r.$2, r.$1);
                                    if (changed) {
                                      importanceChanged = true;
                                      setSheet(() {});
                                    }
                                  },
                                  child: CheckboxListTile(
                                    dense: true,
                                    // An unselected subject shows every sentence
                                    // unchecked, so the parent checkbox reads as
                                    // "select/deselect all children".
                                    value: isOn && !workingExcluded.contains(r.$2),
                                    onChanged: (v) => setSheet(() {
                                      if (v == true) {
                                        workingExcluded.remove(r.$2);
                                        // Checking any sentence re-marks the subject.
                                        // If it was off, its other sentences were
                                        // showing as unchecked — make that real so
                                        // only this one turns on.
                                        if (!isOn) {
                                          for (final x in rows) {
                                            if (x.$2 != r.$2) workingExcluded.add(x.$2);
                                          }
                                          working.add(name);
                                        }
                                      } else {
                                        workingExcluded.add(r.$2);
                                        // All sentences excluded → subject turns off.
                                        if (rows.every((x) => workingExcluded.contains(x.$2))) {
                                          working.remove(name);
                                        }
                                      }
                                    }),
                                    title: Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            r.$1,
                                            style: Theme.of(ctx).textTheme.bodyMedium,
                                            maxLines: 3,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                        if ((_sentenceImportance[r.$2] ?? 1) > 1)
                                          Padding(
                                            padding: const EdgeInsets.only(left: 8),
                                            child: Text(
                                              '\u00d7${_sentenceImportance[r.$2]}',
                                              style: TextStyle(color: scheme.primary, fontWeight: FontWeight.w700),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            const Divider(height: 1),
                          ],
                        );
                      },
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(8),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton(onPressed: () => Navigator.of(ctx).pop(working), child: const Text('Done')),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );

    if (result == null || !mounted) return;
    final selectionChanged = !setEquals(result, _selectedSubjects);
    final excludedChanged = !setEquals(workingExcluded, _excluded);
    if (selectionChanged || importanceChanged || excludedChanged) {
      // Importance and exclusions affect the sentence list length but not the
      // selection signature, so drop the cached playlist/translations to force a
      // rebuild.
      if (importanceChanged || excludedChanged) {
        _preparedSig = null;
        _translationsSig = null;
      }
      if (excludedChanged) {
        _excluded = {...workingExcluded};
        await _service.saveExcludedSentences(targetLang, _excluded);
      }
      await _applySelection(result);
    }
  }

  /// Long-press importance editor for a subject (1–5). Persists and updates
  /// [_importance]; returns true if the value actually changed.
  Future<bool> _pickImportance(String name) async {
    final result = await _showImportanceDialog(
      title: name,
      current: _importance[name] ?? 1,
      blurb: 'How often should this subject’s sentences appear in the mix? 1 = regular, 5 = most important.',
    );
    if (result == null) return false;
    final old = _importance[name] ?? 1;
    if (result == old) return false;
    await _service.setSubjectImportance(name, result);
    if (result <= 1) {
      _importance.remove(name);
    } else {
      _importance[name] = result;
    }
    return true;
  }

  /// Long-press importance editor for a single sentence, keyed by its spoken
  /// form. Returns true if the value actually changed.
  Future<bool> _pickSentenceImportance(String key, String display) async {
    final result = await _showImportanceDialog(
      title: display,
      current: _sentenceImportance[key] ?? 1,
      blurb:
          'How often should this sentence appear in the mix? 1 = regular, 5 = most important. '
          'It never stacks with the subject’s importance — the larger of the two wins.',
    );
    if (result == null) return false;
    final old = _sentenceImportance[key] ?? 1;
    if (result == old) return false;
    await _service.setSentenceImportance(key, result);
    if (result <= 1) {
      _sentenceImportance.remove(key);
    } else {
      _sentenceImportance[key] = result;
    }
    return true;
  }

  /// Shared 1–5 importance picker. Returns the chosen value, or null if cancelled.
  Future<int?> _showImportanceDialog({required String title, required int current, required String blurb}) async {
    return showDialog<int>(
      context: context,
      builder: (ctx) {
        var value = current;
        return StatefulBuilder(
          builder: (ctx, setD) => AlertDialog(
            title: Text('Importance — $title', maxLines: 2, overflow: TextOverflow.ellipsis),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(blurb, style: Theme.of(ctx).textTheme.bodySmall),
                const SizedBox(height: 16),
                Center(
                  child: SegmentedButton<int>(
                    segments: const [
                      ButtonSegment(value: 1, label: Text('1')),
                      ButtonSegment(value: 2, label: Text('2')),
                      ButtonSegment(value: 3, label: Text('3')),
                      ButtonSegment(value: 4, label: Text('4')),
                      ButtonSegment(value: 5, label: Text('5')),
                    ],
                    selected: {value},
                    showSelectedIcon: false,
                    onSelectionChanged: (sel) => setD(() => value = sel.first),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
              FilledButton(onPressed: () => Navigator.pop(ctx, value), child: const Text('Set')),
            ],
          ),
        );
      },
    );
  }

  Future<void> _loadCachedTranslationForCurrent() async {
    final src = _sourceSentence;
    if (src == null || _bank == null) return;
    final state = context.read<AppState>();
    final cached = await _service.getCached(
      sentence: SbSentence.spoken(src),
      sourceLang: _langOf(src),
      targetLang: state.settings.targetLanguage,
    );
    if (!mounted) return;
    if (cached != null) setState(() => _translatedSentence = cached);
  }

  /// Order-independent signature of the current subject's translation work. The
  /// background prefetch translates the subject unordered; the playlist build
  /// translates the same set in play order — both share this sig so they
  /// recognise they'd be doing the same work.
  String _subjectTransSig(String targetLang) => '${_selectionSig()}|$_lastReloadToken|$targetLang';

  /// Registers [body] as the single in-flight translation pass for [sig]. If a
  /// pass for the same sig is already running, awaits it and skips [body]
  /// (returns true — the caller's work is already covered). Otherwise runs
  /// [body] and returns false.
  Future<bool> _withTranslationPass(String sig, Future<void> Function() body) async {
    if (_translationPassSig == sig && _translationPass != null) {
      await _translationPass;
      return true;
    }
    final completer = Completer<void>();
    _translationPass = completer.future;
    _translationPassSig = sig;
    try {
      await body();
      return false;
    } finally {
      completer.complete();
      if (identical(_translationPass, completer.future)) {
        _translationPass = null;
        _translationPassSig = null;
      }
    }
  }

  Future<void> _startBatchTranslation() async {
    if (_batchRunning || _bank == null) return;
    final sentences = _currentSentences();
    if (sentences.isEmpty) return;

    final state = context.read<AppState>();
    final targetLang = state.settings.targetLanguage;
    final apiKey = state.settings.aiApiKey;
    if (apiKey.trim().isEmpty) return;

    setState(() {
      _batchRunning = true;
      _batchDone = 0;
      _batchTotal = 0;
      _batchAttempt = 0;
    });

    // Set when every sentence translated cleanly, so the audio pre-build below
    // never synthesizes a clip from an untranslated (source-text) fallback.
    var allTranslated = false;
    try {
      // If the playlist build is already translating this subject, this awaits
      // it and skips — no second concurrent pass.
      await _withTranslationPass(_subjectTransSig(targetLang), () async {
        // One pass per source language: the translator takes a single
        // `sourceLang` per call, and the selection may mix languages now that a
        // loaded file can declare its own. Progress is offset by the groups
        // already finished, so the counter stays monotonic — the *total* grows
        // as each group reveals how much of it was uncached, which cannot be
        // known up front. With one language (nearly always) this is one call
        // and one counter, exactly as before.
        final spoken = [for (final s in sentences) SbSentence.spoken(s)];
        var failed = 0;
        var doneBase = 0;
        var totalBase = 0;
        for (final group in _spokenByLanguage(spoken).entries) {
          failed += await _service.translateAllUncached(
            sentences: [for (final i in group.value) spoken[i]],
            sourceLang: group.key,
            targetLang: targetLang,
            apiKey: apiKey,
            onProgress: (done, total, attempt) {
              if (!mounted) return;
              setState(() {
                _batchDone = doneBase + done;
                _batchTotal = totalBase + total;
                _batchAttempt = attempt;
              });
              _loadCachedTranslationForCurrent();
            },
          );
          doneBase = _batchDone;
          totalBase = _batchTotal;
        }
        allTranslated = failed == 0;
        if (failed > 0 && mounted) {
          lpSnack(
            context,
            "$failed sentence${failed == 1 ? '' : 's'} couldn't be translated yet — tap Translate again to retry.",
            6000,
          );
        }
      });
    } catch (e) {
      if (mounted) lpSnack(context, e.toString().replaceFirst('Exception: ', ''), 5000);
    } finally {
      if (mounted) {
        setState(() {
          _batchRunning = false;
          _batchDone = 0;
          _batchTotal = 0;
          _batchAttempt = 0;
        });
        _loadCachedTranslationForCurrent();
      }
    }
    if (allTranslated) await _maybePrepareAudio();
  }

  /// Pre-builds the audio clips for the current subject right after its
  /// translations land, so the first Play is instant instead of showing the
  /// "preparing" progress. Same work the voice picker does, just triggered
  /// automatically; skipped while auto mode is already running (it owns the
  /// playlist) and when the user turns the setting off.
  Future<void> _maybePrepareAudio() async {
    if (!mounted || _autoMode || _autoPreparing) return;
    if (!context.read<AppState>().settings.sentenceBankPrepareAudio) return;
    if (_currentSentences().isEmpty) return;
    try {
      await _buildOrResumePlaylist(play: false);
    } catch (_) {
      // Best-effort warm-up: a failure here just means Play prepares as before.
    }
  }

  /// Background quality pass: starting at the current sentence, scans the next
  /// [_kUpgradeLookAhead] sentences and re-translates — with the primary model
  /// only — any whose cached translation came from the weaker lite fallback (or
  /// predates model tracking). Upgrades land in the cache; the on-screen text
  /// refreshes if the current sentence is among them, and audio picks them up on
  /// the next playlist build. Best-effort and silent: a rate-limit just ends the
  /// run early and it retries on the next sentence advance.
  Future<void> _upgradeAheadInBackground() async {
    if (_upgradeRunning || _bank == null || !mounted) return;
    final state = context.read<AppState>();
    final apiKey = state.settings.aiApiKey;
    final targetLang = state.settings.targetLanguage;
    if (apiKey.trim().isEmpty) return;

    final sents = _currentSentences();
    if (sents.isEmpty) return;
    final order = _shuffledOrder;
    final span = order?.length ?? sents.length;
    // The look-ahead window in play order, starting at the *next* sentence — the
    // current one is already built/playing (its upgrade wouldn't reach the live
    // audio anyway), and the manual Re-translate button covers it on demand. The
    // `span - 1` cap keeps the window from wrapping back onto the current one.
    final window = <String>[];
    for (var k = 0; k < _kUpgradeLookAhead && k < span - 1; k++) {
      final pos = _sentenceIndex + 1 + k;
      final idx = order != null ? order[pos % order.length] : pos % sents.length;
      if (idx >= 0 && idx < sents.length) window.add(SbSentence.spoken(sents[idx]));
    }
    if (window.isEmpty) return;

    _upgradeRunning = true;
    try {
      // Asked per source language, and a group already in the target language
      // is skipped rather than translated into itself — which is what the
      // single up-front `sourceLang == targetLang` return used to cover.
      final needing = <String>[];
      for (final group in _spokenByLanguage(window).entries) {
        if (group.key.toLowerCase() == targetLang.toLowerCase()) continue;
        needing.addAll(
          await _service.sentencesNeedingUpgrade(
            sentences: [for (final i in group.value) window[i]],
            sourceLang: group.key,
            targetLang: targetLang,
          ),
        );
      }
      for (final s in needing) {
        if (!mounted) return;
        try {
          final t = await _service.translate(
            sentence: s,
            sourceLang: _langOfSpoken(s),
            targetLang: targetLang,
            apiKey: apiKey,
            force: true,
          );
          if (!mounted) return;
          // If we just upgraded the sentence currently on screen, refresh it.
          final curSpoken = _sourceSentence == null ? null : SbSentence.spoken(_sourceSentence!);
          if (t.trim() != s.trim() && s == curSpoken && _showTranslation) {
            setState(() => _translatedSentence = t);
          }
        } on TranslationException {
          // Rate-limited / quota — stop now, resume on the next advance.
          break;
        } catch (_) {
          // Skip this one; keep going with the rest of the window.
        }
      }
    } finally {
      _upgradeRunning = false;
    }
  }

  void _reshuffleAvoidingCurrent() {
    final order = _shuffledOrder;
    if (order == null || order.length < 2) {
      _generateShuffledOrder();
      return;
    }
    final currentSentIdx = order[_sentenceIndex % order.length];
    _generateShuffledOrder();
    final newOrder = _shuffledOrder!;
    if (newOrder.first == currentSentIdx) {
      // Swap first with a random other position to avoid repeating the same sentence.
      final swapPos = 1 + (DateTime.now().millisecondsSinceEpoch % (newOrder.length - 1)).toInt();
      final tmp = newOrder[0];
      newOrder[0] = newOrder[swapPos];
      newOrder[swapPos] = tmp;
    }
  }

  void _nextSentence() {
    final sents = _currentSentences();
    if (sents.isEmpty) return;
    final wrapping = _shuffledOrder != null && (_sentenceIndex + 1) >= sents.length;
    if (wrapping) _reshuffleAvoidingCurrent();
    final newIndex = wrapping ? 0 : (_sentenceIndex + 1) % sents.length;
    setState(() {
      _sentenceIndex = newIndex;
      _sourceSentence = _currentSource();
      _translatedSentence = null;
      _showTranslation = false;
    });
    _loadCachedTranslationForCurrent();
    unawaited(_upgradeAheadInBackground());
    _saveResume();
  }

  void _previousSentence() {
    final sents = _currentSentences();
    if (sents.isEmpty) return;
    final newIndex = (_sentenceIndex - 1 + sents.length) % sents.length;
    setState(() {
      _sentenceIndex = newIndex;
      _sourceSentence = _currentSource();
      _translatedSentence = null;
      _showTranslation = false;
    });
    _loadCachedTranslationForCurrent();
    unawaited(_upgradeAheadInBackground());
    _saveResume();
  }

  void _autoPrevious() {
    if (!_autoMode || !mounted) return;
    // When the playlist failed to load (catastrophic prep failure), the
    // controller's previous() no-ops — fall back to manual sentence nav so the
    // user can still move forward/back without having to stop auto mode.
    if (_autoPlaylist.isLoaded) {
      _autoPlaylist.previous();
    } else {
      _previousSentence();
    }
  }

  void _autoNext() {
    if (!_autoMode || !mounted) return;
    if (_autoPlaylist.isLoaded) {
      _autoPlaylist.next();
    } else {
      _nextSentence();
    }
  }

  Future<String?> _getTranslation() async {
    final src = _sourceSentence;
    if (src == null) return null;
    if (_translatedSentence != null) return _translatedSentence;

    final state = context.read<AppState>();
    final sourceLang = _langOf(src);
    final targetLang = state.settings.targetLanguage;
    final apiKey = state.settings.aiApiKey;

    setState(() => _translating = true);
    try {
      final t = await _service.translate(
        sentence: SbSentence.spoken(src),
        sourceLang: sourceLang,
        targetLang: targetLang,
        apiKey: apiKey,
      );
      if (!mounted) return null;
      setState(() {
        _translatedSentence = t;
        _translating = false;
      });
      return t;
    } catch (e) {
      if (!mounted) return null;
      setState(() => _translating = false);
      lpSnack(context, e.toString().replaceFirst('Exception: ', ''), 5000);
      return null;
    }
  }

  Future<void> _onTranslateButton() async {
    // If the translation is already on screen, the button re-translates *just
    // this sentence* (repairs a bad cached translation) — no batch, no other
    // sentences touched.
    if (_showTranslation && _translatedSentence != null) {
      await _retranslateCurrent();
      return;
    }
    if (!_batchRunning) _startBatchTranslation();
    await _getTranslation();
    if (!mounted) return;
    setState(() => _showTranslation = true);
  }

  /// Forces a fresh AI translation of the currently-viewed sentence, overwriting
  /// its cached entry. Only this one sentence is affected.
  Future<void> _retranslateCurrent() async {
    final src = _sourceSentence;
    if (src == null || _bank == null) return;
    final state = context.read<AppState>();
    final apiKey = state.settings.aiApiKey;
    if (apiKey.trim().isEmpty) {
      lpSnack(context, 'Set your AI API key in Settings first.', 4000);
      return;
    }
    setState(() => _translating = true);
    final spokenSrc = SbSentence.spoken(src);
    try {
      final t = await _service.translate(
        sentence: spokenSrc,
        sourceLang: _langOfSpoken(spokenSrc),
        targetLang: state.settings.targetLanguage,
        apiKey: apiKey,
        force: true,
      );
      if (!mounted) return;
      // If the model echoed the source back (quota/failure), keep what we had.
      if (t.trim() == spokenSrc.trim()) {
        setState(() => _translating = false);
        lpSnack(context, 'Could not re-translate right now — try again later.', 4000);
        return;
      }
      setState(() {
        _translatedSentence = t;
        _translating = false;
        _showTranslation = true;
      });
      // Invalidate the auto-mode caches so returning to Play rebuilds with the
      // new translation + audio instead of resuming the stale playlist. The
      // synth cache is keyed by translation text, so only this one new clip is
      // missing — the rebuild is otherwise all cache hits and quick.
      _preparedSig = null;
      _translationsSig = null;
      // Keep the in-memory ordered list consistent too, in case it's reused
      // before a full rebuild.
      final ordIdx = _orderedIndexOf(src);
      if (ordIdx != null && ordIdx < _autoTranslations.length) {
        _autoTranslations[ordIdx] = t;
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _translating = false);
      lpSnack(context, e.toString().replaceFirst('Exception: ', ''), 5000);
    }
  }

  /// Index of [sentence] within the current play-ordered sentence list (the same
  /// ordering `_autoTranslations` follows), or null if not found.
  int? _orderedIndexOf(String sentence) {
    final sents = _currentSentences();
    final order = _shuffledOrder;
    for (var o = 0; o < sents.length; o++) {
      final idx = order != null ? order[o % order.length] : o;
      if (idx >= 0 && idx < sents.length && sents[idx] == sentence) return o;
    }
    return null;
  }

  // ── TTS ───────────────────────────────────────────────────────────────────

  Future<void> _speakTranslation() async {
    if (!ttsSupported()) {
      lpSnack(context, 'TTS is not available on this platform.', 4000);
      return;
    }
    final translation = await _getTranslation();
    if (translation == null || !mounted) return;

    final settings = context.read<AppState>().settings;
    try {
      setState(() => _ttsPlaying = true);
      await _tts.stop();
      // Use the exact same clip the playlist would — same voice, same backend —
      // so the manual speaker and auto mode always sound identical.
      final path = await _ensureClipFile(
        translation,
        settings.targetLanguage,
        settings.sentenceBankVoiceGender,
        preferVoice: settings.sentenceBankUsesGoogleVoice ? '' : settings.sentenceBankTargetVoice,
        natural: settings.sentenceBankUsesGoogleVoice,
        // The pace too, or the manual speaker would stop matching the playlist
        // the moment the speed was changed — and would synthesize a second clip
        // of the same sentence to do it, since the cache is keyed by rate.
        ratePct: settings.sentenceBankTargetRatePct,
        googleStep: settings.sentenceBankTargetGoogleStep,
      );
      await _autoPlaylist.playSingle(path);
      _preparedSig = null; // single playback clears the loaded playlist
    } catch (e) {
      if (!mounted) return;
      setState(() => _ttsPlaying = false);
      lpSnack(context, 'Audio playback failed.', 4000);
    }
  }

  // ── Auto mode ─────────────────────────────────────────────────────────────

  Future<void> _startAuto() async {
    if (_currentSentences().isEmpty) return;
    setState(() => _autoMode = true);
    // Re-push this tab's binding so the lockscreen/Bluetooth buttons drive
    // *this* session, even if Listen or the Book Reader played more recently.
    _bindMediaControls();
    await _buildOrResumePlaylist(play: true);
  }

  /// Resumes the loaded playlist if nothing changed; otherwise (re)builds every
  /// clip file and the native playlist. When [play] is false it builds but does
  /// not start playback — used by the voice picker so generation happens at
  /// selection time and the next Play is instant.
  /// Serializes playlist builds. Clip synthesis drives a single shared TTS
  /// engine and writes cache files keyed by content, so two overlapping passes
  /// would cancel each other's in-flight synthesis (`_tts.stop()`) and race on
  /// the same WAV paths. This happens for real now that audio is pre-built after
  /// loading: pressing Play mid-warm-up would start a second pass. Instead the
  /// second caller awaits the running build, then falls through — by which point
  /// the signature matches and it takes the cheap resume/play path.
  Future<void>? _playlistBuild;

  Future<void> _buildOrResumePlaylist({required bool play}) async {
    // Tell any in-flight streaming build to stand down *before* awaiting it,
    // so a settings or subject change doesn't sit through the whole render of
    // the playlist it just invalidated.
    _buildToken++;
    final inFlight = _playlistBuild;
    if (inFlight != null) {
      // A failed warm-up must not fail the user's Play — swallow and continue,
      // which rebuilds whatever the aborted pass left missing.
      try {
        await inFlight;
      } catch (_) {}
      if (!mounted) return;
    }
    final build = _runPlaylistBuild(play: play);
    _playlistBuild = build;
    try {
      await build;
    } finally {
      if (identical(_playlistBuild, build)) _playlistBuild = null;
    }
  }

  /// Coin flip deciding whether [spoken] plays target-language-first. Derived
  /// from the sentence's own content hash rather than `Random`, so a sentence
  /// keeps the same direction across playlist rebuilds, resumes and app
  /// restarts (a re-roll on every rebuild would make the order jump around
  /// mid-session). SHA-1's low bit is an even 50/50 split across sentences, and
  /// unlike alternating by position it isn't a pattern the ear can predict.
  static bool _isTargetFirst(String spoken) => sha1.convert(utf8.encode(spoken)).bytes.last.isEven;

  Future<void> _runPlaylistBuild({required bool play}) async {
    final token = _buildToken;
    final sents = _currentSentences();
    if (sents.isEmpty) return;
    final state = context.read<AppState>();
    final settings = state.settings;
    final order = _shuffledOrder;
    final ordered = [for (var o = 0; o < sents.length; o++) sents[order != null ? order[o % order.length] : o]];
    // What actually gets spoken/translated (hints dropped, options collapsed,
    // `N,` prefix removed). `ordered` keeps the raw text for display/identity.
    final orderedSpoken = [for (final r in ordered) SbSentence.spoken(r)];

    final sig = [
      _selectionSig(),
      _lastReloadToken,
      order?.join(','),
      settings.targetLanguage,
      _bank?.language,
      settings.sentenceBankSpeakSource,
      settings.sentenceBankSourceVoice,
      settings.sentenceBankTargetVoice,
      settings.sentenceBankVoiceGender,
      state.sentenceBankResolvedTtsRepeatCount,
      settings.sentenceBankSourcePauseOverride ?? _bank?.autoSourcePause,
      settings.sentenceBankTtsRepeatDelayOverride ?? _bank?.ttsRepeatDelay,
      _bank?.autoPostTtsDelay,
      settings.sentenceBankRepeatSourceBetween,
      settings.sentenceBankNextSourcePauseSec,
      settings.sentenceBankTargetFirst,
      settings.sentenceBankTargetAfterSource,
      // Both change what every clip sounds like, so the playlist cannot be
      // resumed across a change to either.
      settings.sentenceBankTargetRatePct,
      settings.sentenceBankTargetGoogleStep,
    ].join('¦');

    // `isLoaded` only says *this* controller built a playlist — the player is
    // shared, so after another tab (Listen, Book Reader) has played, the queue
    // in the player is theirs and our clip indices point into it. Seeking into
    // that produced silence, which is what "I can't hear Sentences any more"
    // was. Ownership is the missing half of the check.
    if (sig == _preparedSig && _autoPlaylist.isLoaded && katalavenoAudio.isActiveSession(this)) {
      _autoOrdinalSub ??= _autoPlaylist.currentOrdinalStream.listen(_onAutoOrdinal);
      // `_autoMode` is re-checked (as the full build does via `autoPlay:`)
      // because this call may have waited on an in-flight build — the user could
      // have pressed Stop in the meantime, and it must not start playing anyway.
      if (play && _autoMode) await _autoPlaylist.resumeAt(_sentenceIndex);
      return;
    }

    setState(() {
      _autoPreparing = true;
      _autoStarted = false;
      _prepDone = 0;
      _prepTotal = 0;
    });
    try {
      // Translations depend only on subject/order/target language — not the
      // voice — so reuse the in-memory set across voice changes instead of
      // re-hitting the translator.
      final translationsSig = [_selectionSig(), _lastReloadToken, order?.join(','), settings.targetLanguage].join('¦');
      List<String> translations;
      if (translationsSig == _translationsSig && _autoTranslations.length == ordered.length) {
        translations = _autoTranslations;
      } else {
        // One call per source language, stitched back by index so the result
        // stays aligned with `orderedSpoken` whatever order the groups ran in.
        Future<List<String>> doBatch() async {
          final groups = _spokenByLanguage(orderedSpoken);
          if (groups.length <= 1) {
            return _service.translateBatch(
              sentences: orderedSpoken,
              sourceLang: groups.isEmpty ? _bank!.language : groups.keys.first,
              targetLang: settings.targetLanguage,
              apiKey: settings.aiApiKey,
            );
          }
          final out = List<String>.filled(orderedSpoken.length, '');
          for (final group in groups.entries) {
            final idx = group.value;
            final res = await _service.translateBatch(
              sentences: [for (final i in idx) orderedSpoken[i]],
              sourceLang: group.key,
              targetLang: settings.targetLanguage,
              apiKey: settings.aiApiKey,
            );
            for (var k = 0; k < idx.length; k++) out[idx[k]] = res[k];
          }
          return out;
        }

        // Coalesce with any in-flight background prefetch for this subject so we
        // don't run two translation passes at once. If a prefetch pass was
        // already running, it has now finished and cached everything, so the
        // doBatch() below is pure cache hits (no API calls).
        late List<String> fetched;
        final coalesced = await _withTranslationPass(_subjectTransSig(settings.targetLanguage), () async {
          fetched = await doBatch();
        });
        translations = coalesced ? await doBatch() : fetched;
        if (!mounted) return;
        _autoTranslations = translations;
        // Only mark this set reusable if every sentence actually translated;
        // otherwise leave it unset so the failed ones retry on the next build.
        final anyFailed = [
          for (var i = 0; i < ordered.length; i++) translations[i].trim() == orderedSpoken[i].trim(),
        ].any((f) => f);
        _translationsSig = anyFailed ? null : translationsSig;
      }

      // Pre-render every clip to a file so the native playlist survives lock:
      // translation per target language, gendered/voiced source per source language.
      final speakSource = settings.sentenceBankSpeakSource;
      final gender = settings.sentenceBankVoiceGender;
      final sourceVoice = settings.sentenceBankSourceVoice;
      // The translation voice. `natural` is never used for a *failed*
      // translation, whose clip is the source text in the source language.
      final naturalTarget = settings.sentenceBankUsesGoogleVoice;
      final targetVoice = naturalTarget ? '' : settings.sentenceBankTargetVoice;
      final translationPaths = List<String>.filled(translations.length, '');
      final sourcePaths = List<String?>.filled(translations.length, null);
      // Two-pass: a cheap cache-existence probe first (in parallel), so the
      // streaming loop below only synthesises what is genuinely missing.
      await Future.wait([
        for (var o = 0; o < translations.length; o++)
          () async {
            final failed = translations[o].trim() == orderedSpoken[o].trim();
            final srcLang = _langOfSpoken(orderedSpoken[o]);
            final clipLang = failed ? srcLang : settings.targetLanguage;
            final cached = await _cachedClipFile(
              translations[o],
              clipLang,
              gender,
              preferVoice: failed ? _srcVoiceFor(srcLang, sourceVoice) : targetVoice,
              natural: naturalTarget && !failed,
            );
            if (cached != null) translationPaths[o] = cached;
            if (speakSource) {
              // Never natural: the source is the language already known.
              sourcePaths[o] = await _cachedClipFile(
                orderedSpoken[o],
                srcLang,
                gender,
                preferVoice: _srcVoiceFor(srcLang, sourceVoice),
              );
            }
          }(),
      ]);
      // Progress counts *ordinals appended to the queue*, not clips
      // synthesised. Counting synthesis meant a fully cached subject showed
      // "0/0" — which read as a stuck build while the queue was in fact being
      // assembled, and for a large subject that takes real time.
      if (mounted) setState(() => _prepTotal = translations.length);
      var failureCount = 0;
      if (!mounted || token != _buildToken) return;

      _autoOrdinalSub?.cancel();
      _autoOrdinalSub = _autoPlaylist.currentOrdinalStream.listen(_onAutoOrdinal);

      // Streamed, not built up front. Rendering every clip before the first
      // sound meant a long silence in which nothing is playing — so there is no
      // media foreground service and no wakelock, and locking the screen
      // suspends the isolate and stalls the build indefinitely. Playing the
      // first sentence as soon as it's ready starts the service that keeps the
      // isolate rendering the rest, which is what makes a pocketed phone work.
      await _autoPlaylist.beginDynamic(
        ordinalCount: translations.length,
        repeatCount: state.sentenceBankResolvedTtsRepeatCount,
        sourcePauseSec: settings.sentenceBankSourcePauseOverride ?? _bank?.autoSourcePause ?? 1,
        nextSourcePauseSec: settings.sentenceBankNextSourcePauseSec,
        repeatDelaySec: settings.sentenceBankTtsRepeatDelayOverride ?? _bank?.ttsRepeatDelay ?? 1,
        postDelaySec: _bank?.autoPostTtsDelay ?? 2,
        // When on, replay the source before every target repeat (source between
        // targets) instead of speaking the source once up front.
        alternate: settings.sentenceBankSpeakSource && settings.sentenceBankRepeatSourceBetween,
        // Only reaches the flipped sentences, so it is passed whenever both
        // switches are on and the controller decides per sentence.
        targetAfterSource: settings.sentenceBankTargetFirst && settings.sentenceBankTargetAfterSource,
        loop: true,
        // The gap between the two languages is the exercise, so it is sized to
        // the sentence rather than left at the one second the bank format
        // defaults to — long enough to attempt the meaning, and to say the
        // sentence back, which is what a walk has spare capacity for. The
        // user's own setting stays the floor.
        gapFactor: kGapFactorSentence,
        gapCapSec: kGapCapSentence,
      );

      final flips = settings.sentenceBankTargetFirst ? [for (final t in orderedSpoken) _isTargetFirst(t)] : null;
      var started = false;
      final from = _sentenceIndex.clamp(0, translations.length - 1);
      for (var k = 0; k < translations.length; k++) {
        if (!mounted || token != _buildToken) return;
        // Built from the resume position and wrapping around, so playback can
        // start on the sentence the user left off at rather than at the top.
        // appendChunk records the ordinal per clip, so next/previous don't care
        // that the queue was assembled out of order.
        final o = (from + k) % translations.length;
        final failed = translations[o].trim() == orderedSpoken[o].trim();
        final srcLang = _langOfSpoken(orderedSpoken[o]);
        final clipLang = failed ? srcLang : settings.targetLanguage;

        if (translationPaths[o].isEmpty) {
          try {
            translationPaths[o] = await _ensureClipFile(
              translations[o],
              clipLang,
              gender,
              preferVoice: failed ? _srcVoiceFor(srcLang, sourceVoice) : targetVoice,
              natural: naturalTarget && !failed,
              // Not applied to a sentence whose translation failed: that clip is
              // the *source* language standing in for a missing translation, and
              // the target's pace has no business setting its pace.
              ratePct: failed ? 100 : settings.sentenceBankTargetRatePct,
              googleStep: settings.sentenceBankTargetGoogleStep,
            );
          } catch (_) {
            // Even after Google→local fallback this one couldn't be produced —
            // leave the path empty so the ordinal is skipped entirely.
            translationPaths[o] = '';
            failureCount++;
          }
        }
        if (speakSource && sourcePaths[o] == null) {
          sourcePaths[o] = await _ensureClipFileOrNull(
            orderedSpoken[o],
            srcLang,
            gender,
            preferVoice: _srcVoiceFor(srcLang, sourceVoice),
          );
        }
        if (!mounted || token != _buildToken) return;

        await _autoPlaylist.appendChunk(
          ord: o,
          text: translations[o],
          sourcePath: sourcePaths[o],
          translationPath: translationPaths[o],
          flip: flips != null && o < flips.length && flips[o],
        );
        if (mounted && token == _buildToken) setState(() => _prepDone = k + 1);

        if (!started && translationPaths[o].isNotEmpty) {
          // Synthesizing source clips drives the flutter_tts engine, which
          // holds Android audio focus. If it isn't released before the playlist
          // player starts (e.g. prep finished while the screen was locked),
          // playback begins silently — the symptom that "stop then play" used
          // to clear. Release it explicitly so the player wins focus first try.
          try {
            await _tts.stop();
          } catch (_) {}
          if (play && _autoMode) await _autoPlaylist.playDynamic();
          started = true;
          if (mounted) setState(() => _autoStarted = true);
        }
        // The user pressed Stop mid-render. Unlike Listen's pause, this calls
        // player.stop(), so appending into the queue afterwards is not
        // something to rely on — abandon the build and let the next Play
        // rebuild. The clips rendered so far stay cached, so that is cheap.
        if (play && started && !_autoMode) return;
      }

      if (!mounted || token != _buildToken) return;
      if (failureCount > 0) {
        lpSnack(context, '$failureCount sentence(s) could not be synthesized — skipping them.', 4000);
      }
      // Only now, with every ordinal appended: marking it resumable earlier
      // would let a later Play pick up a partial queue whose tail never renders.
      _preparedSig = sig;
      if (mounted) setState(() => _autoPreparing = false);
    } catch (e) {
      if (!mounted) return;
      // Keep auto mode on so the user can recover by pressing next (which now
      // falls back to manual sentence nav when no playlist is loaded) — they
      // shouldn't have to fish the phone out of their pocket to press stop.
      setState(() {
        _autoPreparing = false;
      });
      lpSnack(context, 'Could not prepare audio.', 4000);
    }
  }

  void _onAutoOrdinal(int ord) {
    if (!mounted) return;
    setState(() {
      _sentenceIndex = ord;
      _sourceSentence = _currentSource();
      _translatedSentence = ord < _autoTranslations.length ? _autoTranslations[ord] : null;
      _showTranslation = true;
    });
    // Remember the resume sentence as auto mode advances (in-pocket sessions).
    _saveResume();
    // As playback advances, upgrade any lite-translated sentences in the window
    // ahead so they're flash-quality on the next time through the subject.
    unawaited(_upgradeAheadInBackground());
  }

  void _stopAuto() {
    _tts.stop();
    _autoOrdinalSub?.cancel();
    _autoOrdinalSub = null;
    _autoPlaylist.stop();
    _saveAutoPosition();
    // Persistent media binding stays so a tap on Play (Bluetooth / lockscreen)
    // can restart auto mode after a stop.
    setState(() {
      _autoMode = false;
      _autoPreparing = false;
      _autoStarted = false;
      _ttsPlaying = false;
    });
  }

  void _saveAutoPosition() {
    _saveResume();
  }

  String _ttsLangCode(String languageName) {
    final locale = localeForLanguage(languageName);
    return (locale ?? 'en').toLowerCase().split(RegExp('[-_]')).first;
  }

  /// Produces a playable audio file for [text] in [languageName].
  ///
  /// [natural] asks for the Google Translate voice, which handles question
  /// intonation that a typical offline voice flattens. It is passed only for
  /// *translation* clips, and only when the user selected it: the source
  /// language is always synthesized on-device, since it is the language they
  /// already know and a network round trip buys nothing there. This used to be
  /// a hard-coded `{'el'}` set, which meant Greek always went to Google — and a
  /// Greek-language *bank* sent its source clips there too.
  ///
  /// On transient failure (the unofficial endpoint rate-limits or errors and
  /// the result isn't cached) it falls back to local synthesis — worse
  /// intonation but still audible, far better than skipping the sentence.
  /// Throws only if every backend fails.
  /// [ratePct] and [googleStep] set the pace, and both default to what this
  /// method always did — so the known-language clip, which passes neither,
  /// keeps the one fixed rate the whole app speaks at.
  Future<String> _ensureClipFile(
    String text,
    String languageName,
    String gender, {
    String preferVoice = '',
    bool natural = false,
    int ratePct = 100,
    int googleStep = AppSettings.kListenGoogleStepMax,
  }) async {
    final code = _ttsLangCode(languageName);
    var pct = ratePct;
    if (natural) {
      try {
        return await _googleTts.ensureFile(text, code, speed: GoogleTtsSpeed.forStep(googleStep));
      } catch (_) {
        // Fall through to local synthesis below — at the percentage closest to
        // the bucket that was asked for, so a transient endpoint failure
        // doesn't quietly change the pace on top of changing the voice.
        pct = GoogleTtsSpeed.fallbackPctForStep(googleStep);
      }
    }
    return TtsSynthService.instance.synthToFile(
      text,
      langCode: code,
      locale: localeForLanguage(languageName),
      voiceId: preferVoice,
      gender: gender,
      // The synth cache is keyed by rate, so 100 is byte-identical to the key
      // every clip already cached under and costs no re-synthesis.
      rate: (kSourceSpeechRate * pct / 100).clamp(0.05, 2.0),
    );
  }

  /// Like [_ensureClipFile] but returns null instead of throwing — used for the
  /// optional source clip so one failure just drops that source.
  Future<String?> _ensureClipFileOrNull(
    String text,
    String languageName,
    String gender, {
    String preferVoice = '',
    bool natural = false,
  }) async {
    try {
      return await _ensureClipFile(text, languageName, gender, preferVoice: preferVoice, natural: natural);
    } catch (_) {
      return null;
    }
  }

  /// Returns the cached clip path for [text] if it already exists on disk; null
  /// otherwise. Never synthesizes or hits Google. Used to pre-classify the prep
  /// loop's work so the progress bar reflects actual misses instead of marching
  /// through every ordinal (cache hits and all).
  Future<String?> _cachedClipFile(
    String text,
    String languageName,
    String gender, {
    String preferVoice = '',
    bool natural = false,
  }) async {
    try {
      final code = _ttsLangCode(languageName);
      if (natural) {
        // Awaited so a failure lands in this function's catch instead of
        // escaping as an unhandled async error.
        return await _googleTts.cachedFile(text, code);
      }
      return await TtsSynthService.instance.cachedPath(text, langCode: code, voiceId: preferVoice, gender: gender);
    } catch (_) {
      return null;
    }
  }

  @override
  void dispose() {
    katalavenoAudio.unregisterStarter(AppTab.sentences.id, this);
    katalavenoAudio.unbind(this);
    // The tab can be disposed mid-playback — the user hid it in Settings → Tabs
    // — and the player is the shared handler's, so it would otherwise keep
    // playing this subject with nobody left to control it.
    if (_autoMode) {
      _saveAutoPosition();
      _autoPlaylist.stop();
    }
    _tts.stop();
    _autoOrdinalSub?.cancel();
    _autoPlaylist.dispose();
    // Its own player, not the shared one — nothing else will release it.
    _preview.dispose();
    super.dispose();
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    super.build(context);

    final reloadToken = context.select<AppState, int>((s) => s.sentenceBankReloadToken);
    if (reloadToken != _lastReloadToken && !_loading) {
      _lastReloadToken = reloadToken;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadBank();
      });
    }

    // History changed (e.g. a new active word's notification was tapped) →
    // refresh just the "Active words" subject, incrementally.
    final historyRevision = context.select<AppState, int>((s) => s.historyRevision);
    if (historyRevision != _lastHistoryRevision && !_loading) {
      _lastHistoryRevision = historyRevision;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _refreshActiveWords();
      });
    }

    final shuffle = context.select<AppState, bool>((s) => s.settings.sentenceBankShuffle);
    if (shuffle != _lastShuffle) {
      _lastShuffle = shuffle;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() {
          _sentenceIndex = 0;
          if (shuffle)
            _generateShuffledOrder();
          else
            _shuffledOrder = null;
          _sourceSentence = _currentSource();
          _translatedSentence = null;
          _showTranslation = false;
        });
        // The play order is part of the playlist signature — rebuild so the
        // change takes effect while auto mode is running.
        if (_autoMode) _buildOrResumePlaylist(play: true);
      });
    }

    // Apply playback-affecting setting changes (speak-source, voice, gender,
    // target language, repeat count, pauses) live while auto mode is running.
    // The sig check inside _buildOrResumePlaylist no-ops if nothing relevant
    // actually changed.
    final autoCfg = context.select<AppState, String>(
      (s) => [
        s.settings.sentenceBankSpeakSource,
        s.settings.sentenceBankSourceVoice,
        s.settings.sentenceBankTargetVoice,
        s.settings.sentenceBankVoiceGender,
        s.settings.targetLanguage,
        s.sentenceBankResolvedTtsRepeatCount,
        s.settings.sentenceBankSourcePauseOverride,
        s.settings.sentenceBankTtsRepeatDelayOverride,
        s.settings.sentenceBankRepeatSourceBetween,
        s.settings.sentenceBankNextSourcePauseSec,
        s.settings.sentenceBankTargetFirst,
        s.settings.sentenceBankTargetAfterSource,
      ].join('¦'),
    );
    if (autoCfg != _lastAutoCfg) {
      _lastAutoCfg = autoCfg;
      if (_autoMode) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _autoMode) _buildOrResumePlaylist(play: true);
        });
      }
    }

    if (_loading) return const Center(child: CircularProgressIndicator());

    if (_loadError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, size: 48),
              const SizedBox(height: 12),
              Text('Failed to load sentence bank:\n$_loadError', textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton.icon(onPressed: _loadBank, icon: const Icon(Icons.refresh), label: const Text('Retry')),
            ],
          ),
        ),
      );
    }

    final bank = _bank!;
    final settings = context.select<AppState, ({String targetLang, int repeatCount})>(
      (s) => (targetLang: s.settings.targetLanguage, repeatCount: s.sentenceBankResolvedTtsRepeatCount),
    );

    return Padding(
      // Tight right padding so the ⋮ overflow hugs the right edge like an app-bar
      // action (the subject field takes the rest of the width).
      padding: const EdgeInsets.fromLTRB(12, 12, 4, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Top row: subject picker + the ⋮ options menu (always available; the
          // menu's own "Voice" item is what depends on TTS support).
          Row(
            children: [
              Expanded(child: _buildSubjectPicker(bank)),
              // Gap so the ⋮ reads as a right-anchored action, not part of the
              // subject field's own trailing ▼.
              const SizedBox(width: 12),
              _buildVoiceButton(),
            ],
          ),
          SizedBox(height: 20),
          const SizedBox(height: 4),
          // Sentence cards scroll in available space.
          Expanded(child: SingleChildScrollView(child: _buildSentenceCard(settings.targetLang))),
          const SizedBox(height: 10),
          // Controls always at the same vertical position.
          _buildControls(settings.repeatCount),
        ],
      ),
    );
  }

  Widget _buildSubjectPicker(SentenceBank bank) {
    return InputDecorator(
      decoration: const InputDecoration(
        labelText: 'Subjects',
        border: OutlineInputBorder(),
        contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      ),
      child: InkWell(
        onTap: _autoMode ? null : _openSubjectPicker,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  _selectionSummary(),
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: _autoMode ? Theme.of(context).disabledColor : null),
                ),
              ),
              Icon(Icons.arrow_drop_down, color: _autoMode ? Theme.of(context).disabledColor : null),
            ],
          ),
        ),
      ),
    );
  }

  /// The ⋮ overflow menu (anchored dropdown below the button) gathering every
  /// Sentence Bank option: voice, settings, cloud URL, on-device file loading,
  /// and file management. Uses the app-wide themed (bordered) popup surface.
  Widget _buildVoiceButton() {
    PopupMenuItem<String> item(String v, IconData icon, String label, {bool enabled = true}) => PopupMenuItem<String>(
      value: v,
      enabled: enabled,
      child: Row(children: [Icon(icon), const SizedBox(width: 12), Text(label)]),
    );
    return PopupMenuButton<String>(
      enabled: !_autoMode,
      tooltip: 'Sentence bank options',
      position: PopupMenuPosition.under,
      // `child` (not `icon`) so the glyph isn't centered inside a 48px tap box —
      // it sits flush against the right edge.
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 12),
        child: Icon(Icons.more_vert, color: _autoMode ? Theme.of(context).disabledColor : null),
      ),
      onSelected: (v) {
        switch (v) {
          case 'voice':
            _showVoicePicker();
          case 'settings':
            _showSbSettingsSheet();
          case 'url':
            _showUrlDialog();
          case 'load':
            _importDeviceFile();
          case 'manage':
            _showManageFilesSheet();
          case 'words':
            _openWordLists();
          case 'format':
            _openFormatGuide();
          case 'template':
            _emailStarterTemplate();
          case 'export':
            _emailSelectedSentences();
        }
      },
      itemBuilder: (ctx) => [
        if (ttsSupported()) item('voice', Icons.record_voice_over_outlined, 'Voices'),
        item('settings', Icons.tune, 'Settings'),
        // Second, under Settings: word lists are where material is *made*, and
        // the rest of this menu is about material that arrives from somewhere
        // else — a URL, a device file, the files already loaded. Sitting below
        // those it read as another import path.
        item('words', Icons.spellcheck, 'Word lists'),
        item('url', Icons.link, 'Sentence bank URL'),
        item('load', Icons.upload_file, 'Load file from device'),
        item('manage', Icons.folder_open, 'Manage loaded files'),
        item('format', Icons.help_outline, 'Sentence bank format'),
        item('template', Icons.email_outlined, 'Email starter template'),
        // Greyed rather than hidden when nothing is selected: an item that
        // comes and goes makes the menu's other rows move under the finger.
        item('export', Icons.forward_to_inbox, 'Email selected sentences', enabled: _selectedSubjects.isNotEmpty),
      ],
    );
  }

  /// Opens the Word lists screen and reloads the bank if anything changed
  /// there, since a generation adds (or a delete removes) a subject.
  Future<void> _openWordLists() async {
    final bank = _bank;
    final ownSubjects = _metaChildren(kWordListsGroup).toSet();
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => WordListsScreen(
          // The word lists' own subjects are excluded — they are in the bank
          // precisely because they are word lists, and the screen checks a
          // name against the other lists itself. Leaving them in would refuse
          // every rename, including one that keeps the name.
          reservedNames: [
            for (final n in bank?.subjectNames ?? const <String>[])
              if (n != kWordListsGroup && !ownSubjects.contains(n)) n,
          ],
        ),
      ),
    );
    if (changed == true && mounted) context.read<AppState>().triggerSentenceBankReload();
  }

  /// Opens the bundled sentence-bank format guide (Markdown).
  void _openFormatGuide() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            const MarkdownDocScreen(title: 'Sentence bank format', assetPath: 'assets/docs/sentence_bank_format.md'),
      ),
    );
  }

  /// Writes the bundled starter template to a temp file and opens an email with
  /// it attached (matches the app's other email flows). The user can then send
  /// it to themselves, edit it, and re-load it via "Load file from device".
  Future<void> _emailStarterTemplate() async {
    try {
      const asset = 'assets/docs/sentence_bank_template.yml';
      final data = await rootBundle.loadString(asset);
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/sentence_bank_template.yml');
      await file.writeAsString(data);
      final mail = Email(
        subject: 'Katalaveno — sentence bank starter template',
        body:
            'Attached is a starter sentence_bank.yml. Edit it, then load it in '
            'the app via the Sentences tab ⋮ menu → "Load file from device" '
            '(or host it publicly and set its URL). The ⋮ → "Sentence bank '
            'format" guide explains every option.',
        attachmentPaths: [file.path],
      );
      await FlutterEmailSender.send(mail);
    } catch (e) {
      if (mounted) lpSnack(context, 'Could not open email: $e', 5000);
    }
  }

  /// Quotes a subject name or sentence for YAML. Everything goes out
  /// double-quoted rather than bare because bank text freely contains ':',
  /// '#', quotes and leading '-', each of which either changes what a plain
  /// scalar parses as or makes the file invalid outright. Backslash is escaped
  /// first, or it would re-escape the escapes added after it.
  static String _yamlScalar(String s) =>
      '"${s.replaceAll('\\', r'\\').replaceAll('"', r'\"').replaceAll('\n', r'\n')}"';

  /// Writes the selected subjects out as a sentence-bank YAML and opens an
  /// email with it attached, with no recipient — the user picks who gets it.
  ///
  /// The file carries **only** `subjects:` → `sentences:`: none of the
  /// bank-level option scalars (`language`, the auto-mode delays, the TTS
  /// repeat counts, `override_local`), and no `includes:` groups. The flat
  /// shape costs nothing to produce, because a meta subject is never itself
  /// selectable — selecting one selects its children — so every selected
  /// subject is already a leaf and every sentence lands under the subject that
  /// owns it.
  ///
  /// Two deliberate choices about *which* text goes out. Sentences are
  /// exported **as authored**, inline directives included (`3, …`, `(hint)`,
  /// `a/b`): the export is the material handed onward as input to something
  /// else, so it has to be what was written rather than a flattened rendering
  /// of it — [SbSentence.display] and [SbSentence.spoken] can both be derived
  /// from the raw text and neither can be reversed back into it. That it also
  /// happens to re-load through "Load file from device" unchanged is a
  /// consequence, not the reason. And sentences the user has un-checked as
  /// mastered are left out, since the menu offers to send what is *in play*,
  /// which is the same set the picker counts.
  Future<void> _emailSelectedSentences() async {
    final bank = _bank;
    if (bank == null || _selectedSubjects.isEmpty) {
      lpSnack(context, 'Select at least one subject first', 3000);
      return;
    }
    try {
      final buf = StringBuffer('subjects:\n');
      var sentenceCount = 0;
      var subjectCount = 0;
      // Bank order, not selection order, so the same selection always exports
      // the same file.
      for (final name in bank.subjectNames) {
        if (!_selectedSubjects.contains(name)) continue;
        final subject = bank.subjects[name];
        if (subject is! LeafSubject) continue;
        final kept = [
          for (final s in subject.sentences)
            if (!_excluded.contains(SbSentence.spoken(s))) s,
        ];
        if (kept.isEmpty) continue;
        buf.writeln('  ${_yamlScalar(name)}:');
        // Carried only where the subject declares one of its own: the export
        // holds no bank-level `language:`, so a subject that inherited it would
        // come back as whatever bank it is loaded into — while one that
        // declared its own would silently lose it.
        if (subject.language != null) buf.writeln('    language: ${_yamlScalar(subject.language!)}');
        buf.writeln('    sentences:');
        for (final s in kept) {
          buf.writeln('      - ${_yamlScalar(s)}');
          sentenceCount++;
        }
        subjectCount++;
      }
      if (sentenceCount == 0) {
        lpSnack(context, 'Nothing to send — the selected subjects are empty', 4000);
        return;
      }
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/katalaveno_sentences.yml');
      await file.writeAsString(buf.toString());
      final plural = sentenceCount == 1 ? 'sentence' : 'sentences';
      // Describes the payload and stops there. No instructions for loading it
      // back into the app: the export's job is to get the material *out*, as
      // input to whatever comes next — another tool, a hand edit, a plain-text
      // file — and re-importing it is one possible use among those, not the
      // point. Telling the recipient how to load it would misdescribe what they
      // have been sent.
      final mail = Email(
        subject: 'Katalaveno — $sentenceCount $plural',
        body:
            '$sentenceCount $plural across $subjectCount '
            '${subjectCount == 1 ? 'subject' : 'subjects'}, attached as YAML: '
            'a `subjects` map, each subject holding its own list of sentences.',
        attachmentPaths: [file.path],
      );
      await FlutterEmailSender.send(mail);
    } catch (e) {
      if (mounted) lpSnack(context, 'Could not open email: $e', 5000);
    }
  }

  /// Sentence Bank settings (moved out of the main Settings screen): auto-mode
  /// timing overrides, speak-source options, shuffle, and cache maintenance.
  Future<void> _showSbSettingsSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Consumer<AppState>(
          builder: (ctx, state, _) {
            final s = state.settings;
            // Every label names its language rather than its role: "source"
            // beside the target's own name reads as two unrelated things. The
            // name is the *selection's* language — a bank's declared
            // `language:` is free to differ from [AppSettings.knownLanguage],
            // and a loaded file may declare its own on top of that.
            //
            // A selection spanning several languages has no single name, so
            // the labels fall back to the role word **source** — the one case
            // where it is the more correct of the two, since what the label
            // then means really is "whichever language that sentence is in"
            // rather than any one language. The note below names the languages
            // actually in play, so nothing is left to be guessed.
            final langs = _selectionLanguages();
            final mixed = langs.length > 1;
            final sourceLang = mixed ? 'the source' : (langs.isEmpty ? (_bank?.language ?? 'English') : langs.first);
            final textStyle = Theme.of(ctx).textTheme.bodyMedium;
            return SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Sentence Bank settings', style: Theme.of(ctx).textTheme.titleMedium),
                  if (mixed)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        'Your selection mixes ${langs.join(', ')}, so the settings below '
                        'say "the source" where they would otherwise name its language.',
                        style: Theme.of(ctx).textTheme.bodySmall,
                      ),
                    ),
                  const SizedBox(height: 4),
                  // Target-language pace. Two different controls behind one row,
                  // because the natural voice has only three paces of its own
                  // while an installed voice takes any percentage — the same
                  // split Listen's pass cards make, and for the same reason.
                  if (s.sentenceBankUsesGoogleVoice)
                    _sbStepper(
                      ctx,
                      label: '${s.targetLanguage} speed',
                      suffix: '',
                      min: AppSettings.kListenGoogleStepOff + 1,
                      max: AppSettings.kListenGoogleStepMax,
                      current: s.sentenceBankTargetGoogleStep,
                      yamlValue: AppSettings.kListenGoogleStepMax,
                      resetLabel: 'normal',
                      valueWidth: 72,
                      display: (v) => switch (v) {
                        1 => 'Slow',
                        2 => 'Medium',
                        _ => 'Normal',
                      },
                      onSet: (v) => state.saveSettingsOnly(s.copyWith(sentenceBankTargetGoogleStep: v)),
                      onReset: () => state.saveSettingsOnly(
                        s.copyWith(sentenceBankTargetGoogleStep: AppSettings.kListenGoogleStepMax),
                      ),
                    )
                  else
                    _sbStepper(
                      ctx,
                      label: '${s.targetLanguage} speed',
                      suffix: '%',
                      min: 30,
                      max: 150,
                      step: 5,
                      current: s.sentenceBankTargetRatePct,
                      yamlValue: 100,
                      resetLabel: 'normal',
                      valueWidth: 56,
                      onSet: (v) => state.saveSettingsOnly(s.copyWith(sentenceBankTargetRatePct: v)),
                      onReset: () => state.saveSettingsOnly(s.copyWith(sentenceBankTargetRatePct: 100)),
                    ),
                  _sbStepper(
                    ctx,
                    label: 'Pause after $sourceLang',
                    suffix: 's',
                    min: 0,
                    current: s.sentenceBankSourcePauseOverride ?? state.sentenceBankYamlSourcePause,
                    yamlValue: state.sentenceBankYamlSourcePause,
                    onSet: (v) => state.saveSettingsOnly(s.copyWith(sentenceBankSourcePauseOverride: v)),
                    onReset: () => state.saveSettingsOnly(s.copyWith(sentenceBankSourcePauseOverride: null)),
                  ),
                  _sbStepper(
                    ctx,
                    label: 'Repeat ${s.targetLanguage}',
                    suffix: '×',
                    min: 1,
                    max: 10,
                    current: s.sentenceBankTtsRepeatCountOverride ?? state.sentenceBankYamlTtsRepeatCount,
                    yamlValue: state.sentenceBankYamlTtsRepeatCount,
                    onSet: (v) => state.saveSettingsOnly(s.copyWith(sentenceBankTtsRepeatCountOverride: v)),
                    onReset: () => state.saveSettingsOnly(s.copyWith(sentenceBankTtsRepeatCountOverride: null)),
                  ),
                  _sbStepper(
                    ctx,
                    label: 'Delay between repeats',
                    suffix: 's',
                    min: 0,
                    current: s.sentenceBankTtsRepeatDelayOverride ?? state.sentenceBankYamlTtsRepeatDelay,
                    yamlValue: state.sentenceBankYamlTtsRepeatDelay,
                    onSet: (v) => state.saveSettingsOnly(s.copyWith(sentenceBankTtsRepeatDelayOverride: v)),
                    onReset: () => state.saveSettingsOnly(s.copyWith(sentenceBankTtsRepeatDelayOverride: null)),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('Speak $sourceLang', style: textStyle),
                    value: s.sentenceBankSpeakSource,
                    onChanged: (v) => state.saveSettingsOnly(s.copyWith(sentenceBankSpeakSource: v)),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('Repeat $sourceLang before each ${s.targetLanguage}', style: textStyle),
                    value: s.sentenceBankRepeatSourceBetween,
                    onChanged: s.sentenceBankSpeakSource
                        ? (v) => state.saveSettingsOnly(s.copyWith(sentenceBankRepeatSourceBetween: v))
                        : null,
                  ),
                  // Only meaningful while the source repeats, so it appears
                  // with the switch that creates those extra source plays.
                  if (s.sentenceBankSpeakSource && s.sentenceBankRepeatSourceBetween)
                    _sbStepper(
                      ctx,
                      label: 'Pause after repeats of $sourceLang',
                      suffix: 's',
                      min: 0,
                      current: s.sentenceBankNextSourcePauseSec,
                      yamlValue: AppSettings.kSbNextSourcePauseSecDefault,
                      resetLabel: 'default',
                      onSet: (v) => state.saveSettingsOnly(s.copyWith(sentenceBankNextSourcePauseSec: v)),
                      onReset: () => state.saveSettingsOnly(
                        s.copyWith(sentenceBankNextSourcePauseSec: AppSettings.kSbNextSourcePauseSecDefault),
                      ),
                    ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('Sometimes ${s.targetLanguage} first', style: textStyle),
                    subtitle: Text(
                      'For about half the sentences, play the ${s.targetLanguage} audio before the '
                      '$sourceLang instead of after — so you try to understand it first.',
                      style: Theme.of(ctx).textTheme.bodySmall,
                    ),
                    value: s.sentenceBankTargetFirst,
                    onChanged: s.sentenceBankSpeakSource
                        ? (v) => state.saveSettingsOnly(s.copyWith(sentenceBankTargetFirst: v))
                        : null,
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('Then ${s.targetLanguage} again', style: textStyle),
                    subtitle: Text(
                      'On those sentences only, play the ${s.targetLanguage} once more after the '
                      '$sourceLang — so you can listen again knowing what it meant.',
                      style: Theme.of(ctx).textTheme.bodySmall,
                    ),
                    value: s.sentenceBankTargetAfterSource,
                    onChanged: s.sentenceBankSpeakSource && s.sentenceBankTargetFirst
                        ? (v) => state.saveSettingsOnly(s.copyWith(sentenceBankTargetAfterSource: v))
                        : null,
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('Shuffle sentence order', style: textStyle),
                    value: s.sentenceBankShuffle,
                    onChanged: (v) => state.saveSettingsOnly(s.copyWith(sentenceBankShuffle: v)),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('Prepare audio after loading', style: textStyle),
                    subtitle: Text(
                      'Builds the spoken clips as soon as a subject is translated, so Play '
                      'starts instantly. Turn off to save battery and storage.',
                      style: Theme.of(ctx).textTheme.bodySmall,
                    ),
                    value: s.sentenceBankPrepareAudio,
                    onChanged: (v) => state.saveSettingsOnly(s.copyWith(sentenceBankPrepareAudio: v)),
                  ),
                  const Divider(height: 24),
                  Text('Maintenance', style: Theme.of(ctx).textTheme.titleSmall),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        icon: const Icon(Icons.translate_outlined),
                        label: const Text('Clear translations'),
                        onPressed: () async {
                          final ok = await showYesNoDialog(
                            ctx,
                            title: 'Clear translations?',
                            message:
                                'Discards every cached translation. They\'ll be re-generated on demand, '
                                'which uses the AI service again.',
                          );
                          if (ok != true) return;
                          await state.clearSentenceBankTranslationCache();
                          state.triggerSentenceBankReload();
                          if (mounted) lpSnack(context, 'Translation cache cleared — re-translating…', 3000);
                        },
                      ),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.volume_off_outlined),
                        label: const Text('Clear audio cache'),
                        onPressed: () async {
                          final ok = await showYesNoDialog(
                            ctx,
                            title: 'Clear audio cache?',
                            message:
                                'Deletes cached spoken-audio clips. They\'ll be re-synthesized/re-fetched '
                                'the next time they play.',
                          );
                          if (ok != true) return;
                          await state.clearGoogleTtsAudioCache();
                          await state.clearOnDeviceSynthCache();
                          if (mounted) lpSnack(context, 'Audio cache cleared.', 3000);
                        },
                      ),
                    ],
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _sbStepper(
    BuildContext ctx, {
    required String label,
    required String suffix,
    required int current,
    required int yamlValue,
    required int min,
    int? max,
    int step = 1,
    // Replaces the '$current$suffix' readout, for a value whose meaning is a
    // name rather than a number ("Medium" for a speed bucket).
    String Function(int)? display,
    // Widened for those names, which don't fit the numeric box.
    double valueWidth = 40,
    // What the reset button restores — a YAML bank value for most rows, a
    // built-in default for the settings that have no YAML key.
    String resetLabel = 'YAML value',
    required void Function(int) onSet,
    required VoidCallback onReset,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(child: Text(label, style: Theme.of(ctx).textTheme.bodyMedium)),
          IconButton(icon: const Icon(Icons.remove), onPressed: current <= min ? null : () => onSet(current - step)),
          SizedBox(
            width: valueWidth,
            child: Text(
              display?.call(current) ?? '$current$suffix',
              textAlign: TextAlign.center,
              style: Theme.of(ctx).textTheme.titleMedium,
            ),
          ),
          IconButton(
            icon: const Icon(Icons.add),
            onPressed: (max != null && current >= max) ? null : () => onSet(current + step),
          ),
          IconButton(
            icon: const Icon(Icons.restart_alt),
            tooltip: 'Reset to $resetLabel (${display?.call(yamlValue) ?? '$yamlValue$suffix'})',
            onPressed: current == yamlValue ? null : onReset,
          ),
        ],
      ),
    );
  }

  Future<void> _showUrlDialog() async {
    final state = context.read<AppState>();
    final ctrl = TextEditingController(text: state.settings.sentenceBankUrl);
    // A full-screen dialog (not an AlertDialog) so the field has the whole width
    // and the Scaffold resizes cleanly for the keyboard — a small centered dialog
    // gets cramped once the keyboard covers half the screen, especially on short
    // devices.
    final save = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        fullscreenDialog: true,
        builder: (ctx) => Scaffold(
          appBar: AppBar(
            leading: IconButton(
              icon: const Icon(Icons.close),
              tooltip: 'Cancel',
              onPressed: () => Navigator.pop(ctx, false),
            ),
            title: const Text('Sentence bank URL'),
            actions: [TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save & reload'))],
          ),
          body: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Host your own sentence_bank.yaml (GitHub Gist, Dropbox, …) and paste '
                    'its raw URL.',
                    style: Theme.of(ctx).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  // Wraps the URL across lines so the whole value is visible
                  // without horizontal scrolling; newlines are stripped so it
                  // stays logically a single URL.
                  TextField(
                    controller: ctrl,
                    autofocus: true,
                    keyboardType: TextInputType.url,
                    minLines: 1,
                    maxLines: 6,
                    inputFormatters: [FilteringTextInputFormatter.deny(RegExp(r'[\n\r]'))],
                    decoration: tfDecor(context).copyWith(hintText: 'https://…'),
                  ),
                  const SizedBox(height: 12),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: () => ctrl.clear(),
                      icon: const Icon(Icons.clear),
                      label: const Text('Clear'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (save == true && mounted) {
      await state.saveSettingsOnly(state.settings.copyWith(sentenceBankUrl: ctrl.text.trim()));
      state.triggerSentenceBankReload();
      if (mounted) lpSnack(context, 'Sentence bank reloading…', 3000);
    }
    ctrl.dispose();
  }

  /// Picks a .yml/.yaml/.txt file from device storage and adds it to the bank.
  /// yml → Katalaveno format; txt → one subject (named after the file) whose
  /// sentences are the file's non-blank lines. Files stay on-device only.
  Future<void> _importDeviceFile() async {
    const group = XTypeGroup(label: 'Sentences', extensions: ['yml', 'yaml', 'txt']);
    XFile? picked;
    try {
      picked = await openFile(acceptedTypeGroups: [group]);
    } catch (_) {
      if (mounted) lpSnack(context, 'Could not open the file picker.', 4000);
      return;
    }
    if (picked == null || !mounted) return;

    final name = picked.name; // basename with extension
    final dot = name.lastIndexOf('.');
    final ext = dot >= 0 ? name.substring(dot + 1).toLowerCase() : '';
    final stem = dot >= 0 ? name.substring(0, dot) : name;

    String content;
    try {
      content = await picked.readAsString();
    } catch (_) {
      if (mounted) lpSnack(context, 'Could not read the file.', 4000);
      return;
    }

    Map<String, dynamic> map;
    // The language the file's sentences are in. A YAML that declares its own
    // `language:` is believed; everything else is asked, prefilled with the
    // bank's — so accepting the prefill reproduces exactly what loading a file
    // did before this question existed.
    String? declared;
    if (ext == 'txt') {
      final lines = [for (final l in content.split('\n')) l.trim()].where((l) => l.isNotEmpty).toList();
      if (lines.isEmpty) {
        if (mounted) lpSnack(context, 'That text file has no sentences.', 4000);
        return;
      }
      map = {
        'subjects': {
          stem: {'sentences': lines},
        },
      };
    } else {
      try {
        final parsed = loadYaml(content);
        if (parsed is! Map || parsed['subjects'] is! Map) {
          if (mounted) lpSnack(context, 'Not a valid Katalaveno YAML (missing "subjects").', 5000);
          return;
        }
        // Round-trip through JSON to turn immutable Yaml* nodes into plain maps.
        final subjects = (jsonDecode(jsonEncode(parsed['subjects'])) as Map).cast<String, dynamic>();
        if (subjects.isEmpty) {
          if (mounted) lpSnack(context, 'That YAML has no subjects.', 4000);
          return;
        }
        map = {'subjects': subjects};
        final own = parsed['language'];
        if (own is String && own.trim().isNotEmpty) declared = own.trim();
      } catch (e) {
        if (mounted) lpSnack(context, 'YAML error: ${e.toString().split('\n').first}', 5000);
        return;
      }
    }

    // Asked once per file, not per subject: a file is written in one language
    // in practice, and a subject that declares its own is left alone.
    if (declared == null) {
      declared = await _askFileLanguage(name);
      if (declared == null || !mounted) return; // cancelled
    }
    final subs = map['subjects'] as Map;
    for (final entry in subs.entries) {
      final v = entry.value;
      // Leaves only — a meta subject owns no sentences of its own, and its
      // children carry their languages themselves.
      if (v is Map && v['sentences'] is List && v['language'] == null) v['language'] = declared;
    }

    await _service.addDeviceFile(name, map);
    await _loadBank();
    if (mounted) lpSnack(context, 'Loaded "$name" ($declared).', 3000);
  }

  /// Asks which language a loaded file's sentences are written in.
  ///
  /// By **name**, typed, and prefilled with the bank's own language: these are
  /// free-text language names everywhere else in the app (Settings → Languages
  /// is a text field too), and the one thing the app must not do is guess. A
  /// file in the wrong language is translated *from* the wrong language, spoken
  /// by the wrong voice, and cached under a key that claims it is something it
  /// is not — none of which announces itself as a mistake.
  Future<String?> _askFileLanguage(String fileName) async {
    final fallback = _bank?.language ?? 'English';
    final ctrl = TextEditingController(text: fallback);
    final answer = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Which language is it in?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'The sentences in "$fileName" — not what they will be translated '
              'into. This sets the voice that reads them and the language they '
              'are translated from.',
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              autofocus: true,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(labelText: 'Language', border: OutlineInputBorder()),
              onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('Load')),
        ],
      ),
    );
    ctrl.dispose();
    if (answer == null) return null;
    return answer.isEmpty ? fallback : answer;
  }

  String _deviceFileSummary(Map<String, dynamic> map) {
    final subs = (map['subjects'] as Map?) ?? const {};
    var sentences = 0;
    final langs = <String>{};
    for (final v in subs.values) {
      if (v is Map && v['sentences'] is List) {
        sentences += (v['sentences'] as List).length;
        final l = v['language'];
        if (l is String && l.trim().isNotEmpty) langs.add(l.trim());
      }
    }
    // The language is listed because it is the one property of a loaded file
    // that cannot be seen by reading the file: it was answered in a dialog.
    final lang = langs.length == 1 ? ' · ${langs.first}' : (langs.isEmpty ? '' : ' · ${langs.join(', ')}');
    return '${subs.length} subject${subs.length == 1 ? '' : 's'}, '
        '$sentences sentence${sentences == 1 ? '' : 's'}$lang';
  }

  Future<void> _showManageFilesSheet() async {
    var files = await _service.loadDeviceFiles();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Row(
                  children: [
                    Text('Loaded files', style: Theme.of(ctx).textTheme.titleMedium),
                    const Spacer(),
                    if (files.isNotEmpty)
                      TextButton(
                        onPressed: () async {
                          final ok = await showYesNoDialog(
                            ctx,
                            title: 'Clear all loaded files?',
                            message:
                                'This removes every file you loaded from this device. It won\'t delete '
                                'the files themselves — you can load them again later.',
                          );
                          if (ok != true) return;
                          await _service.clearDeviceFiles();
                          await _loadBank();
                          setSheet(() => files = []);
                        },
                        child: const Text('Clear all'),
                      ),
                  ],
                ),
              ),
              if (files.isEmpty)
                const Padding(padding: EdgeInsets.all(24), child: Text('No files loaded from this device.'))
              else
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final f in files)
                        ListTile(
                          leading: const Icon(Icons.description_outlined),
                          title: Text(f.file, overflow: TextOverflow.ellipsis),
                          subtitle: Text(_deviceFileSummary(f.map)),
                          trailing: IconButton(
                            icon: const Icon(Icons.delete_outline),
                            tooltip: 'Remove',
                            onPressed: () async {
                              final ok = await showYesNoDialog(
                                ctx,
                                title: 'Remove ${f.file}?',
                                message: 'This unloads the file from the sentence bank. You can load it again later.',
                              );
                              if (ok != true) return;
                              await _service.removeDeviceFile(f.file);
                              await _loadBank();
                              final updated = await _service.loadDeviceFiles();
                              setSheet(() => files = updated);
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  /// Voice picker for both of the bank's languages at once.
  ///
  /// The same sheet Listen uses, so the two tabs cannot drift apart. The
  /// natural voice is offered for the *translation* language only — the source
  /// is the language already known, where an installed voice is good enough and
  /// a network round trip buys nothing.
  Future<void> _showVoicePicker() async {
    final s = context.read<AppState>().settings;
    final sourceLang = _bank?.language ?? 'English';
    final targetByLocale = await TtsSynthService.instance.voicesByLocale(_ttsLangCode(s.targetLanguage));
    final sourceByLocale = await TtsSynthService.instance.voicesByLocale(_ttsLangCode(sourceLang));
    if (!mounted) return;

    final result = await showModalBottomSheet<VoiceChoice>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => VoicePickerSheet(
        targetLang: s.targetLanguage,
        targetBlurb: 'Speaks the translation. One voice only.',
        otherLang: sourceLang,
        otherBlurb: _sentLang.isEmpty
            ? 'Speaks the sentence you read. One voice only.'
            : 'Speaks the sentence you read. One voice only — a loaded file in '
                  'another language uses that language\'s automatic voice.',
        targetByLocale: targetByLocale,
        otherByLocale: sourceByLocale,
        initialTarget: s.sentenceBankTargetVoice,
        initialOther: s.sentenceBankSourceVoice,
        onPreviewVoice: (key, lang, {locale = '', voiceName = ''}) => _preview.voice(
          key,
          lang,
          locale: locale,
          voiceName: voiceName,
          gender: s.sentenceBankVoiceGender,
          onError: _previewFailed,
        ),
        onPreviewNatural: (key) => _preview.natural(key, s.targetLanguage, onError: _previewFailed),
        onStopPreview: _preview.stop,
      ),
    );

    await _tts.stop();
    // The sheet is gone; a preview still sounding would outlive its own button.
    await _preview.stop();
    if (result == null || !mounted) return;
    await _selectVoiceAndGenerate(target: result.target, source: result.other);
  }

  void _previewFailed(Object e) {
    if (!mounted) return;
    lpSnack(context, 'Could not play that voice.', 3000);
  }

  /// Commits both voices ('' = automatic) and regenerates the audio immediately
  /// so the next Play is instant.
  Future<void> _selectVoiceAndGenerate({required String target, required String source}) async {
    final state = context.read<AppState>();
    await state.saveSettingsOnly(
      state.settings.copyWith(sentenceBankTargetVoice: target, sentenceBankSourceVoice: source),
    );
    _preparedSig = null; // force a rebuild with the new voices
    await _buildOrResumePlaylist(play: false);
    if (mounted) lpSnack(context, 'Voice ready.', 2500);
  }

  Widget _buildSentenceCard(String targetLang) {
    final src = _sourceSentence;
    if (src == null) return const Text('No sentences in this subject.', textAlign: TextAlign.center);

    final sents = _currentSentences();
    final total = sents.length;
    final idx = total > 0 ? (_sentenceIndex % total) + 1 : 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            if (_batchRunning && _batchTotal > 0)
              Text(
                '${_batchAttempt > 0 ? 'Retrying' : 'Translating'} $_batchDone/$_batchTotal…',
                style: Theme.of(context).textTheme.labelSmall,
              )
            else if (_batchRunning)
              Text('Preparing translations…', style: Theme.of(context).textTheme.labelSmall)
            else
              const SizedBox.shrink(),
            Text('$idx / $total', style: Theme.of(context).textTheme.labelSmall),
          ],
        ),

        // const SizedBox(height: 4),
        Card(
          elevation: 0,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(0, 0, 0, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  // This sentence's own language, not the bank's — a loaded
                  // file may be in another one.
                  _langOf(src),
                  style: Theme.of(
                    context,
                  ).textTheme.labelMedium?.copyWith(color: Theme.of(context).colorScheme.primary),
                ),
                const SizedBox(height: 8),
                Text(SbSentence.display(src), style: Theme.of(context).textTheme.titleMedium),
              ],
            ),
          ),
        ),

        if (_showTranslation) ...[
          const SizedBox(height: 6),
          Card(
            elevation: 0,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(0, 0, 0, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    targetLang,
                    style: Theme.of(
                      context,
                    ).textTheme.labelMedium?.copyWith(color: Theme.of(context).colorScheme.primary),
                  ),
                  const SizedBox(height: 8),
                  _translating
                      ? const SizedBox(height: 24, width: 24, child: CircularProgressIndicator(strokeWidth: 2))
                      // SelectableText so a long/malformed translation can be
                      // long-pressed and copied out (plain Text offers no copy).
                      : SelectableText(_translatedSentence ?? '', style: Theme.of(context).textTheme.titleMedium),
                ],
              ),
            ),
          ),
        ] else if (_translating) ...[
          const SizedBox(height: 6),
          const Center(child: CircularProgressIndicator()),
        ],
      ],
    );
  }

  Widget _navBtn({
    required IconData icon,
    required VoidCallback? onPressed,
    Color? backgroundColor,
    Color? foregroundColor,
  }) {
    return Expanded(
      child: FilledButton(
        onPressed: onPressed,
        style: FilledButton.styleFrom(
          backgroundColor: backgroundColor,
          foregroundColor: foregroundColor,
          // 1.5x the old 56. The extra height is taken out of the bottom
          // padding below, so the buttons grow downwards and nothing above
          // them shifts.
          minimumSize: const Size(0, 84),
          padding: EdgeInsets.zero,
        ),
        child: Icon(icon, size: 36),
      ),
    );
  }

  Widget _buildControls(int repeatCount) {
    final ttsOk = ttsSupported();

    final navRow = Row(
      children: [
        _navBtn(icon: Icons.skip_previous, onPressed: _autoMode ? _autoPrevious : _previousSentence),
        const SizedBox(width: 8),
        _navBtn(icon: Icons.skip_next, onPressed: _autoMode ? _autoNext : _nextSentence),
        const SizedBox(width: 8),
        _navBtn(
          icon: _autoMode ? Icons.stop_circle_outlined : Icons.play_circle_outline,
          onPressed: _autoMode ? _stopAuto : _startAuto,
          backgroundColor: _autoMode ? Theme.of(context).colorScheme.error : null,
          foregroundColor: _autoMode ? Theme.of(context).colorScheme.onError : null,
        ),
      ],
    );

    if (_autoMode) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(_autoStatusLabel, style: Theme.of(context).textTheme.bodySmall, textAlign: TextAlign.center),
          const SizedBox(height: 8),
          navRow,
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_autoPreparing) ...[
          Row(
            children: [
              const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: 12),
              Text(_prepLabel, style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
          const SizedBox(height: 12),
        ],
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                // Translating is an AI call: dead without a key, like every
                // other AI action in the app.
                onPressed: _batchRunning || !context.read<AppState>().hasAiKey ? null : _onTranslateButton,
                icon: (_translating || _batchRunning)
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.translate),
                label: Text(
                  _batchRunning && _batchTotal > 0
                      ? '${_batchAttempt > 0 ? 'Retrying' : 'Translating'} $_batchDone/$_batchTotal'
                      : (_showTranslation && _translatedSentence != null ? 'Re-translate' : 'Translate'),
                ),
              ),
            ),
            if (ttsOk) ...[
              const SizedBox(width: 8),
              IconButton(
                style: blueIconButtonStyle(context),
                tooltip: 'Speak translation',
                onPressed: _ttsPlaying ? null : _speakTranslation,
                icon: _ttsPlaying
                    ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.volume_up),
              ),
            ],
          ],
        ),
        const SizedBox(height: 24),
        navRow,
      ],
    );
  }
}
