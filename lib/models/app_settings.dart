import 'package:flutter/material.dart';

class AppSettings {
  // Books — Audio mode defaults (single source of truth; used by the
  // constructor, JSON fallback, and the Settings reset buttons).
  static const int kBooksRepeatCountDefault = 3;
  static const int kBooksSourcePauseSecDefault = 2;
  static const int kBooksRepeatDelaySecDefault = 3;
  static const int kBooksBetweenChunksPauseSecDefault = 3;

  // Sentence Bank — pause after every source repeat *except the first*, used
  // only while "repeat source between translations" is on. Its own default,
  // since the YAML bank has no key for it.
  static const int kSbNextSourcePauseSecDefault = 2;

  // Listen mode defaults (single source of truth: constructor, JSON fallback
  // and the tab's reset buttons all read these).
  static const int kListenSlowRatePctDefault = 60;
  static const int kListenMediumRatePctDefault = 80;
  static const int kListenFullRatePctDefault = 100;
  static const int kListenPauseAfterSlowSecDefault = 2;
  static const int kListenPauseAfterMediumSecDefault = 3;
  static const int kListenPauseBeforeNextSecDefault = 3;
  static const int kListenTextsPerRunDefault = 8;

  /// Ceiling on [listenTextsPerRun], mirroring `AiService._kMaxTextsPerRequest`.
  ///
  /// Above this a run needs a second request, and every request re-sends the
  /// whole ~20k-character vocabulary — which is what exhausted the free tier's
  /// per-minute token quota and made a 25-text run fail outright. Nothing is
  /// lost by capping here: a run already over-fetches `_kFetchBatch` (24) and
  /// banks the surplus, so asking for 8 delivers 8 *and* leaves 16 instant
  /// top-ups, while asking for more than 24 delivers them all at once, leaves
  /// no reserve, and costs an extra request. Lower is strictly better.
  static const int kListenTextsPerRunMax = 24;
  static const int kListenSentencesPerTextDefault = 2;
  static const int kListenStorySentencesDefault = 48;
  static const int kListenStoryPartSentencesDefault = 2;
  static const int kListenPauseAfterKnownSecDefault = 1;
  static const int kListenThirdPassRatePctDefault = 60;

  // Listen's Google-voice speed steps. The Google Translate endpoint has only
  // three paces (see [GoogleTtsSpeed]), so in that mode a pass picks one of
  // them instead of a percentage: 0 = Off, 1 = Slow, 2 = Medium, 3 = Fast.
  // Stored apart from the `…RatePct` fields on purpose — the two modes have
  // different value spaces, and overwriting one with the other would throw
  // away whichever tuning the user is not currently looking at.
  /// A target-voice id ([listenVoiceId], [sentenceBankTargetVoice]) meaning the
  /// Google Translate voice rather than an installed one. A sentinel inside the
  /// same field — not a second flag — so "natural" and "an installed voice"
  /// cannot both be set: one field holds one selection. It can never collide
  /// with a real id, which always carries the '__SEP__' locale separator.
  static const String kVoiceGoogle = '__google__';

  static const int kListenGoogleStepOff = 0;
  static const int kListenGoogleStepMax = 3;
  static const int kListenGoogleSlowStepDefault = 1; // Slow
  static const int kListenGoogleMediumStepDefault = 2; // Medium
  static const int kListenGoogleThirdStepDefault = 1; // Slow
  static const int kListenGoogleFullStepDefault = 3; // Fast
  static const int kListenPauseAfterThirdSecDefault = 2;

  String knownLanguage;
  String targetLanguage;
  Duration interval;
  bool showTranslation;
  bool useDarkMode;
  // Minutes paused before audio stops for real and the media service is torn
  // down. A paused session has to keep the service in the foreground (see
  // KatalavenoAudioHandler), and that is a wakelock the battery screen
  // notices. 0 = never stop on its own.
  int audioIdleStopMinutes;
  // Master switch for the whole Active-words feature, not merely its
  // notifications. Off, two things stop: nothing is scheduled (every pending
  // notification is cancelled and none is put back), and **no sentences are
  // generated** — adding a word and topping a word up are both refused, so the
  // feature makes no AI call at all. That second half is the point: a switch
  // that only silenced delivery would leave the generating half running, which
  // is the expensive part.
  //
  // Nothing is destroyed: the words, their sentences, the history and the
  // Predict queue stay exactly as they are, the global step counter stops
  // advancing (nothing is being shown, so no exposure is being spent), and
  // turning it back on carries on from where it stopped. Default true, so an
  // upgrade never goes quiet by itself.
  bool activeWordsEnabled;
  int simpleCount;
  int conjugatedCount;
  List<String> connectorWords;
  String aiApiKey; // Gemini key
  String aiEngineId; // which Gemini generation to call — see AiEngine
  TimeOfDay dndStartTime;
  TimeOfDay dndEndTime;
  bool useDnd;
  Map<String, String> languageNameCache;
  bool modeClean; // show full L2 sentence
  bool modeCloze; // show L2 with target word blanked
  bool modeReverse; // show L1 sentence as title

  // Listen mode. Rates are a percentage of the app's normal speech rate
  // (kSourceSpeechRate), so 100 = the same pace the other modes speak at.
  int listenSlowRatePct; // 1st pass — deliberately slow
  int listenMediumRatePct; // 2nd pass — closer to natural
  int listenFullRatePct; // final pass, after the translation
  int listenPauseAfterSlowSec; // gap after the slow pass
  int listenPauseAfterMediumSec; // gap after the faster pass (thinking time)
  int listenPauseBeforeNextSec; // gap before the next story
  int listenTextsPerRun; // how many texts one "Generate texts" press asks for, across all selected subjects
  int listenSentencesPerText; // rough length of each generated text
  int listenStorySentences; // total length of a generated long story, before it is split into parts
  int listenStoryPartSentences; // sentences per part of a long story — its own setting, not the micro-text one
  // The mood a story is written in ("suspense", "funny"). Remembered and
  // reused by automatic replacements — unlike the theme, which is content:
  // reusing that would largely rewrite the same story.
  String listenStoryMood;
  // Which language the last file loaded through Listen's ⋮ → Load story /
  // Load sentences was written in: true = the target language, false = the
  // known one. Remembered per dialog, because the two are used for different
  // things — a story is usually something found in the language being learned,
  // while a line-per-sentence list is usually written in the language you
  // already have. Both default to the **known** language: it is the harmless
  // way round to be wrong, since a file mislabelled as target gets "translated"
  // into the language it is already in, which is obvious at a glance, where the
  // reverse quietly produces a target-language text that is really a
  // translation of itself.
  bool listenImportStoryInTarget;
  bool listenImportSentencesInTarget;
  // How many words a generated text / story part may introduce that the
  // learner has never seen. Their own settings because the two are read
  // differently: a story reuses its new words, a short text never does.
  int listenNewWordsPerText;
  int listenNewWordsPerPart;
  // Whether a generator is seeded with the learner's own target-language
  // sentences instead of the known-language ones the bank is authored in.
  //
  // One setting for both generators, where the counts above are two: the
  // counts differ because a story and a micro-text are read differently, while
  // this is a fact about what the model can be told — and it is the same fact
  // for either. It exists because the budget was being overspent for a reason
  // no prompt could fix: given an English list, "a word the learner knows" is
  // a judgement about what the English would translate to, and the model has
  // to make it hundreds of times. Given the bank's cached translations it is a
  // lookup instead.
  //
  // **On by default since 2026-11-16.** It used to be off partly because a
  // fresh install has no translation cache to seed from — but that stopped
  // being a reason once `_fillTargetPool` began translating the gap before a
  // generation, so the switch now works on any install. What is left is the
  // real trade, and it is one-sided for learning: with it off, the vocabulary
  // ceiling is measured against a *known-language* list, which means the model
  // is not looking a word up but guessing what the English would translate to,
  // hundreds of times per text, with every incentive to rule that a word it
  // already wants is probably covered. The budget is then overspent whatever
  // number the learner picked, which makes the one control over difficulty
  // decorative. The cost is a slow first generation per subject (one request
  // per 30 uncached sentences), which the dialog states up front with the
  // missing count, and the fill is shared with the Sentences tab's own cache,
  // so nothing is paid for twice.
  bool listenSeedInTarget;
  // The Delete dialog's last-used boxes. Titles default off: they are what
  // keeps new stories from repeating old ones, rarely part of starting over.
  bool listenDeleteTexts;
  bool listenDeleteStories;
  bool listenDeleteTitles;
  int listenGoogleSlowStep; // 1st pass, as a [GoogleTtsSpeed] step
  int listenGoogleMediumStep; // 2nd pass
  int listenGoogleThirdStep; // 3rd pass
  int listenGoogleFullStep; // final pass — never Off, so a text always has audio
  // The one voice for the target language: '' = automatic (the engine picks by
  // gender), [kVoiceGoogle] = the Google Translate voice, or a
  // 'name__SEP__locale' id. Single, like [listenKnownVoice] — Listen used to
  // rotate a list of them per text, but a phone typically installs one real
  // voice per language (Greek reports three entries that are all the same
  // speaker), so the rotation bought nothing and let incoherent combinations
  // like "natural plus local" be selected.
  String listenVoiceId;
  String listenKnownVoice; // known-language voice for the translation pass ('' = automatic)

  /// Whether Listen speaks the target language with the Google Translate voice.
  /// Derived, so it cannot disagree with [listenVoiceId].
  bool get listenUsesGoogleVoice => listenVoiceId == kVoiceGoogle;

  /// The same for the Sentence Bank's translation clips.
  bool get sentenceBankUsesGoogleVoice => sentenceBankTargetVoice == kVoiceGoogle;
  bool listenUseMediumPass; // play the 2nd (faster) target pass
  bool listenUseSlowAfterKnown; // the 3rd pass: target again after the translation, before the full-speed one
  // Play the known-language pass at all. On by default, since without it a
  // text you cannot yet decode has nothing to tell you what it meant.
  //
  // Off is **fluency practice** (Nation's fourth strand): material already
  // understood, at speed, in quantity, with the aim of making access
  // automatic rather than learning anything new. The translation is exactly
  // what has to go for that, because it is what saves the listener from
  // decoding — and decoding connected speech fast is the skill that
  // understanding a language in real time actually rests on. Worth knowing
  // which way round this is: *with* the pass is comprehension practice, and
  // without it is fluency practice. They are different exercises, not a
  // better and worse version of one.
  bool listenUseKnownPass;
  int listenThirdPassRatePct; // its own speed — not tied to the 1st pass
  int listenPauseAfterThirdSec; // and its own gap
  int listenPauseAfterKnownSec; // gap after the translation
  // How many times a generated text / a whole story may be heard before it is
  // retired from the bank. 0 = never — the default, because retiring deletes
  // generated material and must be something the user chose.
  int listenMaxPlaysPerText;
  int listenMaxPlaysPerStory;

  // Bottom-nav destinations the user has switched off (AppTab ids). Stored as
  // the *hidden* set, not the visible one, so a tab added in a later version
  // shows up by default instead of silently missing.
  List<String> hiddenTabIds;

  /// Off on a fresh install. Stored as *hidden* ids rather than visible ones so
  /// a tab added in a later version still shows up by default — which is also
  /// why this default only applies when nothing has been stored yet: once the
  /// user has been to Settings → Tabs, their list is what counts.
  static const List<String> kHiddenTabIdsDefault = ['predict', 'books'];

  // Sentence Bank settings
  String sentenceBankUrl; // URL to fetch sentence_bank.yaml (empty = use bundled asset)
  String sentenceBankVoiceGender; // 'male' | 'female' (fallback when no explicit source voice)
  String sentenceBankSourceVoice; // chosen source-language TTS voice "namelocale" ('' = auto)
  // The Sentence Bank's *translation* voice, same three states as
  // [listenVoiceId]: '' = automatic, [kVoiceGoogle] = natural, or a
  // 'name__SEP__locale' id. Kept separate from Listen's so the two tabs can
  // differ; it replaces a hard-coded "Greek always uses Google" rule that no
  // setting could reach.
  String sentenceBankTargetVoice;
  bool sentenceBankSpeakSource; // in auto mode, speak the source sentence before the translation
  int? sentenceBankTtsRepeatCountOverride; // overrides tts_repeat_count from YAML (null = use YAML value)
  int? sentenceBankSourcePauseOverride; // overrides auto_source_pause from YAML (null = use YAML value)
  int? sentenceBankTtsRepeatDelayOverride; // overrides tts_repeat_delay from YAML (null = use YAML value)
  bool sentenceBankShuffle; // randomize sentence order within subject
  bool sentenceBankRepeatSourceBetween; // also replay the source before every target repeat (off by default)
  int sentenceBankNextSourcePauseSec; // pause after the 2nd+ source repeat (only with the above on)
  bool sentenceBankTargetFirst; // for ~half the sentences, play the target language before the source
  // On those target-first sentences only, play the target clip once more after
  // the source one, so the sentence can be re-heard knowing what it meant.
  bool sentenceBankTargetAfterSource;
  // Sentences mode's target-language pace, as a percentage of
  // [kSourceSpeechRate] — so 100 is the pace every other mode speaks at, and
  // the default changes nothing.
  //
  // It exists for **fluency practice**, which wants the target language at or
  // above normal speed: understanding speech in real time is mostly a matter of
  // decoding it fast enough, and that is trained by processing easy material
  // quickly rather than hard material slowly. Nothing in the app could ask for
  // that before — the Sentence Bank spoke at one fixed rate — and Listen's
  // per-pass percentages could only be reached by configuring four of its five
  // passes off, which is a long way round to a speed dial. The **known**
  // language keeps the fixed rate: it is the language you already have, where
  // pace buys nothing.
  int sentenceBankTargetRatePct;
  // The same choice for the natural voice, which quantizes its own `ttsspeed`
  // into three buckets and so is set by name (1 slow / 2 medium / 3 normal)
  // rather than by percentage. Stored *beside* the percentage rather than
  // instead of it, exactly as Listen does, so switching voices back restores
  // the percentage untouched. There is no Off: something has to be spoken.
  int sentenceBankTargetGoogleStep;
  bool sentenceBankPrepareAudio; // pre-build audio clips after loading, so Play is instant (on by default)

  // Books mode (Phase 3 audio playback). All times in seconds.
  String booksChunkUnit; // 'sentence' | 'paragraph'
  int booksRepeatCount; // times each side (source + target) is repeated
  int booksSourcePauseSec; // pause between source and target TTS
  int booksRepeatDelaySec; // pause between repeats of the same side
  int booksBetweenChunksPauseSec; // pause after target before the next chunk
  bool booksForceShortSentences; // split sentence chunks further on inner punctuation (off by default)
  // Selected TTS voice keyed by BCP-47 locale (e.g. 'en-US', 'el-GR'). The
  // voice value is the flutter_tts voice name as returned by getVoices().
  Map<String, String> booksVoiceByLocale;

  AppSettings({
    required this.knownLanguage,
    required this.targetLanguage,
    required this.interval,
    required this.showTranslation,
    required this.useDarkMode,
    this.audioIdleStopMinutes = 10,
    this.activeWordsEnabled = true,
    required this.simpleCount,
    required this.conjugatedCount,
    required this.connectorWords,
    required this.aiApiKey,
    this.aiEngineId = '3.x',
    required this.dndStartTime,
    required this.dndEndTime,
    required this.useDnd,
    required this.languageNameCache,
    required this.modeClean,
    required this.modeCloze,
    required this.modeReverse,
    required this.sentenceBankUrl,
    required this.sentenceBankVoiceGender,
    this.sentenceBankSourceVoice = '',
    this.sentenceBankTargetVoice = '',
    required this.sentenceBankSpeakSource,
    this.sentenceBankTtsRepeatCountOverride,
    this.sentenceBankSourcePauseOverride,
    this.sentenceBankTtsRepeatDelayOverride,
    required this.sentenceBankShuffle,
    this.sentenceBankRepeatSourceBetween = false,
    this.sentenceBankNextSourcePauseSec = kSbNextSourcePauseSecDefault,
    this.listenSlowRatePct = kListenSlowRatePctDefault,
    this.listenMediumRatePct = kListenMediumRatePctDefault,
    this.listenFullRatePct = kListenFullRatePctDefault,
    this.listenPauseAfterSlowSec = kListenPauseAfterSlowSecDefault,
    this.listenPauseAfterMediumSec = kListenPauseAfterMediumSecDefault,
    this.listenPauseBeforeNextSec = kListenPauseBeforeNextSecDefault,
    this.listenTextsPerRun = kListenTextsPerRunDefault,
    this.listenSentencesPerText = kListenSentencesPerTextDefault,
    this.listenStorySentences = kListenStorySentencesDefault,
    this.listenStoryPartSentences = kListenStoryPartSentencesDefault,
    this.listenStoryMood = '',
    this.listenImportStoryInTarget = false,
    this.listenImportSentencesInTarget = false,
    this.listenNewWordsPerText = 2,
    this.listenNewWordsPerPart = 2,
    this.listenSeedInTarget = true,
    this.listenDeleteTexts = true,
    this.listenDeleteStories = true,
    this.listenDeleteTitles = false,
    this.listenGoogleSlowStep = kListenGoogleSlowStepDefault,
    this.listenGoogleMediumStep = kListenGoogleMediumStepDefault,
    this.listenGoogleThirdStep = kListenGoogleThirdStepDefault,
    this.listenGoogleFullStep = kListenGoogleFullStepDefault,
    this.listenVoiceId = '',
    this.listenKnownVoice = '',
    this.listenUseMediumPass = true,
    this.listenUseSlowAfterKnown = true,
    this.listenUseKnownPass = true,
    this.listenThirdPassRatePct = kListenThirdPassRatePctDefault,
    this.listenPauseAfterThirdSec = kListenPauseAfterThirdSecDefault,
    this.listenPauseAfterKnownSec = kListenPauseAfterKnownSecDefault,
    this.listenMaxPlaysPerText = 0,
    this.listenMaxPlaysPerStory = 0,
    this.hiddenTabIds = kHiddenTabIdsDefault,
    this.sentenceBankTargetFirst = true,
    this.sentenceBankTargetAfterSource = true,
    this.sentenceBankTargetRatePct = 100,
    this.sentenceBankTargetGoogleStep = kListenGoogleStepMax,
    this.sentenceBankPrepareAudio = true,
    this.booksChunkUnit = 'sentence',
    this.booksRepeatCount = kBooksRepeatCountDefault,
    this.booksSourcePauseSec = kBooksSourcePauseSecDefault,
    this.booksRepeatDelaySec = kBooksRepeatDelaySecDefault,
    this.booksBetweenChunksPauseSec = kBooksBetweenChunksPauseSecDefault,
    this.booksForceShortSentences = false,
    Map<String, String>? booksVoiceByLocale,
  }) : booksVoiceByLocale = booksVoiceByLocale ?? <String, String>{};

  AppSettings copyWith({
    String? knownLanguage,
    String? targetLanguage,
    Duration? interval,
    bool? showTranslation,
    bool? useDarkMode,
    int? audioIdleStopMinutes,
    bool? activeWordsEnabled,
    int? simpleCount,
    int? conjugatedCount,
    List<String>? connectorWords,
    String? aiApiKey,
    String? aiEngineId,
    TimeOfDay? dndStartTime,
    TimeOfDay? dndEndTime,
    bool? useDnd,
    Map<String, String>? languageNameCache,
    bool? modeClean,
    bool? modeCloze,
    bool? modeReverse,
    String? sentenceBankUrl,
    String? sentenceBankVoiceGender,
    String? sentenceBankSourceVoice,
    String? sentenceBankTargetVoice,
    bool? sentenceBankSpeakSource,
    Object? sentenceBankTtsRepeatCountOverride = _keep,
    Object? sentenceBankSourcePauseOverride = _keep,
    Object? sentenceBankTtsRepeatDelayOverride = _keep,
    bool? sentenceBankShuffle,
    bool? sentenceBankRepeatSourceBetween,
    int? sentenceBankNextSourcePauseSec,
    int? listenSlowRatePct,
    int? listenMediumRatePct,
    int? listenFullRatePct,
    int? listenPauseAfterSlowSec,
    int? listenPauseAfterMediumSec,
    int? listenPauseBeforeNextSec,
    int? listenTextsPerRun,
    int? listenSentencesPerText,
    int? listenStorySentences,
    int? listenStoryPartSentences,
    String? listenStoryMood,
    bool? listenImportStoryInTarget,
    bool? listenImportSentencesInTarget,
    int? listenNewWordsPerText,
    int? listenNewWordsPerPart,
    bool? listenSeedInTarget,
    bool? listenDeleteTexts,
    bool? listenDeleteStories,
    bool? listenDeleteTitles,
    int? listenGoogleSlowStep,
    int? listenGoogleMediumStep,
    int? listenGoogleThirdStep,
    int? listenGoogleFullStep,
    String? listenVoiceId,
    String? listenKnownVoice,
    bool? listenUseMediumPass,
    bool? listenUseSlowAfterKnown,
    bool? listenUseKnownPass,
    int? listenThirdPassRatePct,
    int? listenPauseAfterThirdSec,
    int? listenPauseAfterKnownSec,
    int? listenMaxPlaysPerText,
    int? listenMaxPlaysPerStory,
    List<String>? hiddenTabIds,
    bool? sentenceBankTargetFirst,
    bool? sentenceBankTargetAfterSource,
    int? sentenceBankTargetRatePct,
    int? sentenceBankTargetGoogleStep,
    bool? sentenceBankPrepareAudio,
    String? booksChunkUnit,
    int? booksRepeatCount,
    int? booksSourcePauseSec,
    int? booksRepeatDelaySec,
    int? booksBetweenChunksPauseSec,
    bool? booksForceShortSentences,
    Map<String, String>? booksVoiceByLocale,
  }) {
    return AppSettings(
      knownLanguage: knownLanguage ?? this.knownLanguage,
      targetLanguage: targetLanguage ?? this.targetLanguage,
      interval: interval ?? this.interval,
      showTranslation: showTranslation ?? this.showTranslation,
      useDarkMode: useDarkMode ?? this.useDarkMode,
      audioIdleStopMinutes: audioIdleStopMinutes ?? this.audioIdleStopMinutes,
      activeWordsEnabled: activeWordsEnabled ?? this.activeWordsEnabled,
      simpleCount: simpleCount ?? this.simpleCount,
      conjugatedCount: conjugatedCount ?? this.conjugatedCount,
      connectorWords: connectorWords ?? this.connectorWords,
      aiApiKey: aiApiKey ?? this.aiApiKey,
      aiEngineId: aiEngineId ?? this.aiEngineId,
      dndStartTime: dndStartTime ?? this.dndStartTime,
      dndEndTime: dndEndTime ?? this.dndEndTime,
      useDnd: useDnd ?? this.useDnd,
      languageNameCache: languageNameCache ?? this.languageNameCache,
      modeClean: modeClean ?? this.modeClean,
      modeCloze: modeCloze ?? this.modeCloze,
      modeReverse: modeReverse ?? this.modeReverse,
      sentenceBankUrl: sentenceBankUrl ?? this.sentenceBankUrl,
      sentenceBankVoiceGender: sentenceBankVoiceGender ?? this.sentenceBankVoiceGender,
      sentenceBankSourceVoice: sentenceBankSourceVoice ?? this.sentenceBankSourceVoice,
      sentenceBankTargetVoice: sentenceBankTargetVoice ?? this.sentenceBankTargetVoice,
      sentenceBankSpeakSource: sentenceBankSpeakSource ?? this.sentenceBankSpeakSource,
      sentenceBankTtsRepeatCountOverride: identical(sentenceBankTtsRepeatCountOverride, _keep)
          ? this.sentenceBankTtsRepeatCountOverride
          : sentenceBankTtsRepeatCountOverride as int?,
      sentenceBankSourcePauseOverride: identical(sentenceBankSourcePauseOverride, _keep)
          ? this.sentenceBankSourcePauseOverride
          : sentenceBankSourcePauseOverride as int?,
      sentenceBankTtsRepeatDelayOverride: identical(sentenceBankTtsRepeatDelayOverride, _keep)
          ? this.sentenceBankTtsRepeatDelayOverride
          : sentenceBankTtsRepeatDelayOverride as int?,
      sentenceBankShuffle: sentenceBankShuffle ?? this.sentenceBankShuffle,
      sentenceBankRepeatSourceBetween: sentenceBankRepeatSourceBetween ?? this.sentenceBankRepeatSourceBetween,
      sentenceBankNextSourcePauseSec: sentenceBankNextSourcePauseSec ?? this.sentenceBankNextSourcePauseSec,
      listenSlowRatePct: listenSlowRatePct ?? this.listenSlowRatePct,
      listenMediumRatePct: listenMediumRatePct ?? this.listenMediumRatePct,
      listenFullRatePct: listenFullRatePct ?? this.listenFullRatePct,
      listenPauseAfterSlowSec: listenPauseAfterSlowSec ?? this.listenPauseAfterSlowSec,
      listenPauseAfterMediumSec: listenPauseAfterMediumSec ?? this.listenPauseAfterMediumSec,
      listenPauseBeforeNextSec: listenPauseBeforeNextSec ?? this.listenPauseBeforeNextSec,
      listenTextsPerRun: listenTextsPerRun ?? this.listenTextsPerRun,
      listenSentencesPerText: listenSentencesPerText ?? this.listenSentencesPerText,
      listenStorySentences: listenStorySentences ?? this.listenStorySentences,
      listenStoryPartSentences: listenStoryPartSentences ?? this.listenStoryPartSentences,
      listenStoryMood: listenStoryMood ?? this.listenStoryMood,
      listenImportStoryInTarget: listenImportStoryInTarget ?? this.listenImportStoryInTarget,
      listenImportSentencesInTarget: listenImportSentencesInTarget ?? this.listenImportSentencesInTarget,
      listenNewWordsPerText: listenNewWordsPerText ?? this.listenNewWordsPerText,
      listenNewWordsPerPart: listenNewWordsPerPart ?? this.listenNewWordsPerPart,
      listenSeedInTarget: listenSeedInTarget ?? this.listenSeedInTarget,
      listenDeleteTexts: listenDeleteTexts ?? this.listenDeleteTexts,
      listenDeleteStories: listenDeleteStories ?? this.listenDeleteStories,
      listenDeleteTitles: listenDeleteTitles ?? this.listenDeleteTitles,
      listenGoogleSlowStep: listenGoogleSlowStep ?? this.listenGoogleSlowStep,
      listenGoogleMediumStep: listenGoogleMediumStep ?? this.listenGoogleMediumStep,
      listenGoogleThirdStep: listenGoogleThirdStep ?? this.listenGoogleThirdStep,
      listenGoogleFullStep: listenGoogleFullStep ?? this.listenGoogleFullStep,
      listenVoiceId: listenVoiceId ?? this.listenVoiceId,
      listenKnownVoice: listenKnownVoice ?? this.listenKnownVoice,
      listenUseMediumPass: listenUseMediumPass ?? this.listenUseMediumPass,
      listenUseSlowAfterKnown: listenUseSlowAfterKnown ?? this.listenUseSlowAfterKnown,
      listenUseKnownPass: listenUseKnownPass ?? this.listenUseKnownPass,
      listenThirdPassRatePct: listenThirdPassRatePct ?? this.listenThirdPassRatePct,
      listenPauseAfterThirdSec: listenPauseAfterThirdSec ?? this.listenPauseAfterThirdSec,
      listenPauseAfterKnownSec: listenPauseAfterKnownSec ?? this.listenPauseAfterKnownSec,
      listenMaxPlaysPerText: listenMaxPlaysPerText ?? this.listenMaxPlaysPerText,
      listenMaxPlaysPerStory: listenMaxPlaysPerStory ?? this.listenMaxPlaysPerStory,
      hiddenTabIds: hiddenTabIds ?? this.hiddenTabIds,
      sentenceBankTargetFirst: sentenceBankTargetFirst ?? this.sentenceBankTargetFirst,
      sentenceBankTargetAfterSource: sentenceBankTargetAfterSource ?? this.sentenceBankTargetAfterSource,
      sentenceBankTargetRatePct: sentenceBankTargetRatePct ?? this.sentenceBankTargetRatePct,
      sentenceBankTargetGoogleStep: sentenceBankTargetGoogleStep ?? this.sentenceBankTargetGoogleStep,
      sentenceBankPrepareAudio: sentenceBankPrepareAudio ?? this.sentenceBankPrepareAudio,
      booksChunkUnit: booksChunkUnit ?? this.booksChunkUnit,
      booksRepeatCount: booksRepeatCount ?? this.booksRepeatCount,
      booksSourcePauseSec: booksSourcePauseSec ?? this.booksSourcePauseSec,
      booksRepeatDelaySec: booksRepeatDelaySec ?? this.booksRepeatDelaySec,
      booksBetweenChunksPauseSec: booksBetweenChunksPauseSec ?? this.booksBetweenChunksPauseSec,
      booksForceShortSentences: booksForceShortSentences ?? this.booksForceShortSentences,
      booksVoiceByLocale: booksVoiceByLocale ?? Map.of(this.booksVoiceByLocale),
    );
  }

  static const Object _keep = Object();

  Map<String, dynamic> toJson() => {
    'knownLanguage': knownLanguage,
    'targetLanguage': targetLanguage,
    'intervalSeconds': interval.inSeconds,
    'showTranslation': showTranslation,
    'useDarkMode': useDarkMode,
    'audioIdleStopMinutes': audioIdleStopMinutes,
    'activeWordsEnabled': activeWordsEnabled,
    'simpleCount': simpleCount,
    'conjugatedCount': conjugatedCount,
    'connectorWords': connectorWords,
    'aiApiKey': aiApiKey,
    'aiEngineId': aiEngineId,
    'dndStartMinutes': dndStartTime.hour * 60 + dndStartTime.minute,
    'dndEndMinutes': dndEndTime.hour * 60 + dndEndTime.minute,
    'useDnd': useDnd,
    'languageNameCache': languageNameCache,
    'modeClean': modeClean,
    'modeCloze': modeCloze,
    'modeReverse': modeReverse,
    'sentenceBankUrl': sentenceBankUrl,
    'sentenceBankVoiceGender': sentenceBankVoiceGender,
    'sentenceBankSourceVoice': sentenceBankSourceVoice,
    'sentenceBankTargetVoice': sentenceBankTargetVoice,
    'sentenceBankSpeakSource': sentenceBankSpeakSource,
    'sentenceBankTtsRepeatCountOverride': sentenceBankTtsRepeatCountOverride,
    'sentenceBankSourcePauseOverride': sentenceBankSourcePauseOverride,
    'sentenceBankTtsRepeatDelayOverride': sentenceBankTtsRepeatDelayOverride,
    'sentenceBankShuffle': sentenceBankShuffle,
    'sentenceBankRepeatSourceBetween': sentenceBankRepeatSourceBetween,
    'sentenceBankNextSourcePauseSec': sentenceBankNextSourcePauseSec,
    'listenSlowRatePct': listenSlowRatePct,
    'listenMediumRatePct': listenMediumRatePct,
    'listenFullRatePct': listenFullRatePct,
    'listenPauseAfterSlowSec': listenPauseAfterSlowSec,
    'listenPauseAfterMediumSec': listenPauseAfterMediumSec,
    'listenPauseBeforeNextSec': listenPauseBeforeNextSec,
    'listenTextsPerRun': listenTextsPerRun,
    'listenSentencesPerText': listenSentencesPerText,
    'listenStorySentences': listenStorySentences,
    'listenStoryPartSentences': listenStoryPartSentences,
    'listenStoryMood': listenStoryMood,
    'listenImportStoryInTarget': listenImportStoryInTarget,
    'listenImportSentencesInTarget': listenImportSentencesInTarget,
    'listenNewWordsPerText': listenNewWordsPerText,
    'listenNewWordsPerPart': listenNewWordsPerPart,
    'listenSeedInTargetV2': listenSeedInTarget,
    'listenDeleteTexts': listenDeleteTexts,
    'listenDeleteStories': listenDeleteStories,
    'listenDeleteTitles': listenDeleteTitles,
    'listenGoogleSlowStep': listenGoogleSlowStep,
    'listenGoogleMediumStep': listenGoogleMediumStep,
    'listenGoogleThirdStep': listenGoogleThirdStep,
    'listenGoogleFullStep': listenGoogleFullStep,
    'listenVoiceId': listenVoiceId,
    'listenKnownVoice': listenKnownVoice,
    'listenUseMediumPass': listenUseMediumPass,
    'listenUseSlowAfterKnown': listenUseSlowAfterKnown,
    'listenUseKnownPass': listenUseKnownPass,
    'listenThirdPassRatePct': listenThirdPassRatePct,
    'listenPauseAfterThirdSec': listenPauseAfterThirdSec,
    'listenPauseAfterKnownSec': listenPauseAfterKnownSec,
    'listenMaxPlaysPerText': listenMaxPlaysPerText,
    'listenMaxPlaysPerStory': listenMaxPlaysPerStory,
    'hiddenTabIds': hiddenTabIds,
    'sentenceBankTargetFirstV2': sentenceBankTargetFirst,
    'sentenceBankTargetAfterSource': sentenceBankTargetAfterSource,
    'sentenceBankTargetRatePct': sentenceBankTargetRatePct,
    'sentenceBankTargetGoogleStep': sentenceBankTargetGoogleStep,
    'sentenceBankPrepareAudio': sentenceBankPrepareAudio,
    'booksChunkUnit': booksChunkUnit,
    'booksRepeatCount': booksRepeatCount,
    'booksSourcePauseSec': booksSourcePauseSec,
    'booksRepeatDelaySec': booksRepeatDelaySec,
    'booksBetweenChunksPauseSec': booksBetweenChunksPauseSec,
    'booksForceShortSentences': booksForceShortSentences,
    'booksVoiceByLocale': booksVoiceByLocale,
  };

  /// The Sentence Bank's translation voice for an install that predates the
  /// setting, preserving what that install was *already doing*.
  ///
  /// Before this existed, the choice was a hard-coded `{'el'}` set: a Greek
  /// target always went to the Google voice and everything else was
  /// synthesized. So a Greek install migrates to [kVoiceGoogle] and any other
  /// to Automatic — otherwise upgrading would silently move a Greek learner
  /// *off* the better voice they have been listening to, which is the same
  /// unasked-for change as moving someone onto it.
  static String _readSbTargetVoice(Map<String, dynamic> json) {
    final direct = json['sentenceBankTargetVoice'] as String?;
    if (direct != null) return direct;
    // Compared by name, not by locale: 'Greek' is the only language that maps
    // to 'el', and the alternative is importing the TTS service into a model.
    final lang = json['targetLanguage'] as String? ?? 'Greek';
    return lang == 'Greek' ? kVoiceGoogle : '';
  }

  /// Resolves the single target voice from any shape an install may hold.
  ///
  /// Three predecessors, newest first: the `listenVoiceId` this build writes;
  /// the short-lived `listenTargetUseGoogleTts` flag; and `listenVoiceIds`, the
  /// rotating list. A list holding *every* installed voice meant "let the
  /// engine choose", which is what '' now means, so only a list of exactly one
  /// carries a deliberate choice worth keeping.
  static String _readListenVoiceId(Map<String, dynamic> json) {
    final direct = json['listenVoiceId'] as String?;
    if (direct != null) return direct;
    if (json['listenTargetUseGoogleTts'] as bool? ?? false) return kVoiceGoogle;
    final legacy = (json['listenVoiceIds'] as List?)?.cast<String>() ?? const [];
    return legacy.length == 1 ? legacy.first : '';
  }

  factory AppSettings.fromJson(Map<String, dynamic> json) {
    final startM = (json['dndStartMinutes'] as int?) ?? (22 * 60);
    final endM = (json['dndEndMinutes'] as int?) ?? (6 * 60);
    final rawCache = json['languageNameCache'];
    final cache = (rawCache is Map) ? rawCache.map((k, v) => MapEntry(k.toString(), v.toString())) : <String, String>{};
    final appSettings = AppSettings(
      knownLanguage: json['knownLanguage'] as String? ?? 'English',
      targetLanguage: json['targetLanguage'] as String? ?? 'Greek',
      interval: Duration(seconds: (json['intervalSeconds'] as int?) ?? 3600),
      showTranslation: json['showTranslation'] as bool? ?? false,
      useDarkMode: json['useDarkMode'] as bool? ?? true,
      audioIdleStopMinutes: json['audioIdleStopMinutes'] as int? ?? 10,
      activeWordsEnabled: json['activeWordsEnabled'] as bool? ?? true,
      simpleCount: json['simpleCount'] as int? ?? 3,
      conjugatedCount: json['conjugatedCount'] as int? ?? 20,
      connectorWords: (json['connectorWords'] as List?)?.cast<String>() ?? <String>[],
      aiApiKey: json['aiApiKey'] as String? ?? '',
      aiEngineId: json['aiEngineId'] as String? ?? '3.x',
      dndStartTime: TimeOfDay(hour: startM ~/ 60, minute: startM % 60),
      dndEndTime: TimeOfDay(hour: endM ~/ 60, minute: endM % 60),
      useDnd: json['useDnd'] as bool? ?? true,
      languageNameCache: cache,
      modeClean: json['modeClean'] as bool? ?? true,
      modeCloze: json['modeCloze'] as bool? ?? true,
      modeReverse: json['modeReverse'] as bool? ?? true,
      sentenceBankUrl: json['sentenceBankUrl'] as String? ?? '',
      sentenceBankVoiceGender: json['sentenceBankVoiceGender'] as String? ?? 'female',
      sentenceBankSourceVoice: json['sentenceBankSourceVoice'] as String? ?? '',
      sentenceBankTargetVoice: _readSbTargetVoice(json),
      sentenceBankSpeakSource: json['sentenceBankSpeakSource'] as bool? ?? true,
      // Migration: if the new override key is absent, fall back to the
      // pre-override `sentenceBankTtsRepeatCount` value so the user's choice
      // is preserved across the upgrade.
      sentenceBankTtsRepeatCountOverride: json.containsKey('sentenceBankTtsRepeatCountOverride')
          ? json['sentenceBankTtsRepeatCountOverride'] as int?
          : json['sentenceBankTtsRepeatCount'] as int?,
      sentenceBankSourcePauseOverride: json['sentenceBankSourcePauseOverride'] as int?,
      sentenceBankTtsRepeatDelayOverride: json['sentenceBankTtsRepeatDelayOverride'] as int?,
      sentenceBankShuffle: json['sentenceBankShuffle'] as bool? ?? true,
      sentenceBankRepeatSourceBetween: json['sentenceBankRepeatSourceBetween'] as bool? ?? false,
      sentenceBankNextSourcePauseSec: (json['sentenceBankNextSourcePauseSec'] as int?) ?? kSbNextSourcePauseSecDefault,
      listenSlowRatePct: (json['listenSlowRatePct'] as int?) ?? kListenSlowRatePctDefault,
      listenMediumRatePct: (json['listenMediumRatePct'] as int?) ?? kListenMediumRatePctDefault,
      listenFullRatePct: (json['listenFullRatePct'] as int?) ?? kListenFullRatePctDefault,
      listenPauseAfterSlowSec: (json['listenPauseAfterSlowSec'] as int?) ?? kListenPauseAfterSlowSecDefault,
      listenPauseAfterMediumSec: (json['listenPauseAfterMediumSec'] as int?) ?? kListenPauseAfterMediumSecDefault,
      listenPauseBeforeNextSec: (json['listenPauseBeforeNextSec'] as int?) ?? kListenPauseBeforeNextSecDefault,
      // `listenTextsPerSubject` was the per-subject count before one run
      // started covering every selected subject at once.
      // Clamped, not merely defaulted: the dialog used to allow 30, so an
      // install can have a stored value this build must not honour.
      listenTextsPerRun:
          (((json['listenTextsPerRun'] as int?) ??
                  (json['listenTextsPerSubject'] as int?) ??
                  kListenTextsPerRunDefault))
              .clamp(1, kListenTextsPerRunMax),
      listenSentencesPerText: (json['listenSentencesPerText'] as int?) ?? kListenSentencesPerTextDefault,
      listenStorySentences: (json['listenStorySentences'] as int?) ?? kListenStorySentencesDefault,
      listenStoryPartSentences: (json['listenStoryPartSentences'] as int?) ?? kListenStoryPartSentencesDefault,
      listenStoryMood: json['listenStoryMood'] as String? ?? '',
      listenImportStoryInTarget: json['listenImportStoryInTarget'] as bool? ?? false,
      listenImportSentencesInTarget: json['listenImportSentencesInTarget'] as bool? ?? false,
      listenNewWordsPerText: json['listenNewWordsPerText'] as int? ?? 2,
      listenNewWordsPerPart: json['listenNewWordsPerPart'] as int? ?? 2,
      // New key, so an install that stored the old default takes the new one
      // once (same one-time migration as `sentenceBankTargetFirstV2`). One
      // consequence to expect rather than debug: `_reserveSigFor` records the
      // seed language, so any banked reserve written from the known-language
      // pool is now *ignored* — correctly, since those texts are exactly the
      // ones that overspent the budget. They are not deleted, and unticking
      // the box brings them back.
      listenSeedInTarget: json['listenSeedInTargetV2'] as bool? ?? true,
      listenDeleteTexts: json['listenDeleteTexts'] as bool? ?? true,
      listenDeleteStories: json['listenDeleteStories'] as bool? ?? true,
      listenDeleteTitles: json['listenDeleteTitles'] as bool? ?? false,
      // Clamped: an out-of-range step would index past the label list.
      listenGoogleSlowStep: ((json['listenGoogleSlowStep'] as int?) ?? kListenGoogleSlowStepDefault).clamp(
        kListenGoogleStepOff,
        kListenGoogleStepMax,
      ),
      listenGoogleMediumStep: ((json['listenGoogleMediumStep'] as int?) ?? kListenGoogleMediumStepDefault).clamp(
        kListenGoogleStepOff,
        kListenGoogleStepMax,
      ),
      listenGoogleThirdStep: ((json['listenGoogleThirdStep'] as int?) ?? kListenGoogleThirdStepDefault).clamp(
        kListenGoogleStepOff,
        kListenGoogleStepMax,
      ),
      // Floor of 1, not 0: the final pass is what guarantees a text has audio
      // at all, so it has no Off.
      listenGoogleFullStep: ((json['listenGoogleFullStep'] as int?) ?? kListenGoogleFullStepDefault).clamp(
        kListenGoogleStepOff + 1,
        kListenGoogleStepMax,
      ),
      listenVoiceId: _readListenVoiceId(json),
      listenKnownVoice: json['listenKnownVoice'] as String? ?? '',
      listenUseMediumPass: json['listenUseMediumPass'] as bool? ?? true,
      listenUseSlowAfterKnown: json['listenUseSlowAfterKnown'] as bool? ?? true,
      listenUseKnownPass: json['listenUseKnownPass'] as bool? ?? true,
      listenThirdPassRatePct: json['listenThirdPassRatePct'] as int? ?? kListenThirdPassRatePctDefault,
      listenPauseAfterThirdSec: json['listenPauseAfterThirdSec'] as int? ?? kListenPauseAfterThirdSecDefault,
      listenPauseAfterKnownSec: json['listenPauseAfterKnownSec'] as int? ?? kListenPauseAfterKnownSecDefault,
      listenMaxPlaysPerText: json['listenMaxPlaysPerText'] as int? ?? 0,
      listenMaxPlaysPerStory: json['listenMaxPlaysPerStory'] as int? ?? 0,
      hiddenTabIds: (json['hiddenTabIds'] as List?)?.cast<String>() ?? kHiddenTabIdsDefault,
      // Read under a **new key**, so that an install which stored the old
      // default takes the new one once and only once. Hearing the known
      // language first and the target second is a presentation, not an
      // exercise: the meaning arrives before the learner can attempt it, which
      // is the weakest use of a repetition. Target-first makes the same clip
      // pair a test — and this being a ~50/50 per-sentence split (see
      // `_isTargetFirst`), the other half stays source-first and tests
      // *production* of the same sentence instead, which is the harder
      // direction and worth having. There is no migration flag and nothing is
      // written back: the absence of the key *is* the signal, and the moment
      // the switch is touched the new key is stored and respected for good.
      sentenceBankTargetFirst: json['sentenceBankTargetFirstV2'] as bool? ?? true,
      sentenceBankTargetAfterSource: json['sentenceBankTargetAfterSource'] as bool? ?? true,
      // No key rename and no migration: both defaults are what the Sentence
      // Bank already did, so an upgrade keeps its exact pace until asked.
      sentenceBankTargetRatePct: (json['sentenceBankTargetRatePct'] as int?)?.clamp(30, 150) ?? 100,
      sentenceBankTargetGoogleStep:
          (json['sentenceBankTargetGoogleStep'] as int?)?.clamp(kListenGoogleStepOff + 1, kListenGoogleStepMax) ??
          kListenGoogleStepMax,
      sentenceBankPrepareAudio: json['sentenceBankPrepareAudio'] as bool? ?? true,
      booksChunkUnit: json['booksChunkUnit'] as String? ?? 'sentence',
      booksRepeatCount: (json['booksRepeatCount'] as int?) ?? kBooksRepeatCountDefault,
      booksSourcePauseSec: (json['booksSourcePauseSec'] as int?) ?? kBooksSourcePauseSecDefault,
      booksRepeatDelaySec: (json['booksRepeatDelaySec'] as int?) ?? kBooksRepeatDelaySecDefault,
      booksBetweenChunksPauseSec: (json['booksBetweenChunksPauseSec'] as int?) ?? kBooksBetweenChunksPauseSecDefault,
      booksForceShortSentences: json['booksForceShortSentences'] as bool? ?? false,
      booksVoiceByLocale:
          (json['booksVoiceByLocale'] as Map?)?.map((k, v) => MapEntry(k.toString(), v.toString())) ??
          <String, String>{},
    );
    return appSettings;
  }

  static AppSettings defaults() {
    return AppSettings(
      knownLanguage: 'English',
      targetLanguage: 'Greek',
      interval: const Duration(hours: 3),
      showTranslation: false,
      useDarkMode: true,
      activeWordsEnabled: true,
      simpleCount: 3,
      conjugatedCount: 20,
      connectorWords: [],
      aiApiKey: '',
      dndStartTime: TimeOfDay(hour: 22, minute: 0),
      dndEndTime: TimeOfDay(hour: 6, minute: 0),
      useDnd: true,
      languageNameCache: <String, String>{},
      modeClean: true,
      modeCloze: true,
      modeReverse: true,
      sentenceBankUrl: '',
      sentenceBankVoiceGender: 'female',
      // A fresh install speaks the language being learned with the natural
      // voice: it is markedly clearer than a typical installed voice, and it
      // degrades to an installed one by itself when offline or when a text is
      // too long for one request. The constructor default stays '' so this
      // choice lives in exactly one visible place, and [fromJson] keeps '' so
      // an upgrade is never moved onto a cloud voice silently.
      listenVoiceId: kVoiceGoogle,
      sentenceBankTargetVoice: kVoiceGoogle,
      sentenceBankSpeakSource: true,
      sentenceBankShuffle: true,
      sentenceBankTargetFirst: true,
      sentenceBankTargetAfterSource: true,
      sentenceBankPrepareAudio: true,
    );
  }
}
