// A user-authored list of words that generates its own Sentence Bank subject.
//
// This is the second thing in the app that turns words into sentences, and the
// two are deliberately separate. A `WordEntry` on the Active tab exists to feed
// *notifications*: it carries a start step, an active flag and a rolling count
// of sentences left to show, the tab caps the list at four, and its sentences
// reach the audio modes only after a notification for them has been tapped
// (the "Active words" subject is built from history). A word list exists to
// feed the *audio* modes: no cap, no schedule, nothing happens until the
// Generate button is pressed, and the output is a bank subject the Sentences
// and Listen pickers can select like any other.
//
// Stored per target language (its `tgt` text is language-specific), the same
// rule the Active Words store follows.

/// One word as the learner typed it, with the language they typed it in.
///
/// The language is **per word**, not per list: a learner collects words from
/// both sides — one they met in the target language, the next they wanted to
/// be able to say — and a per-list switch would force the list to be split by
/// an accident of where each word came from. It only tells the model how to
/// read the word; what comes back is always a full L2/L1 pair either way.
class WordListWord {
  final String text;

  /// The language [text] is written in, by name (never "known"/"target" — see
  /// the Style rule in CLAUDE.md).
  final String language;

  /// The word as the model normalized it, filled in by a generation: the target
  /// form and its known-language equivalent. Empty until then.
  final String normalizedTarget;
  final String normalizedKnown;

  const WordListWord({
    required this.text,
    required this.language,
    this.normalizedTarget = '',
    this.normalizedKnown = '',
  });

  WordListWord copyWith({String? text, String? language, String? normalizedTarget, String? normalizedKnown}) =>
      WordListWord(
        text: text ?? this.text,
        language: language ?? this.language,
        normalizedTarget: normalizedTarget ?? this.normalizedTarget,
        normalizedKnown: normalizedKnown ?? this.normalizedKnown,
      );

  Map<String, dynamic> toJson() => {
    'w': text,
    'lang': language,
    if (normalizedTarget.isNotEmpty) 'nt': normalizedTarget,
    if (normalizedKnown.isNotEmpty) 'nk': normalizedKnown,
  };

  factory WordListWord.fromJson(Map<String, dynamic> j) => WordListWord(
    text: j['w'] as String? ?? '',
    language: j['lang'] as String? ?? '',
    normalizedTarget: j['nt'] as String? ?? '',
    normalizedKnown: j['nk'] as String? ?? '',
  );
}

/// One generated sentence: both sides of the pair plus the form it drills.
///
/// [src] is the known-language sentence and is what the bank subject holds,
/// exactly as the Active words subject does — a bank subject's sentences are
/// source text and [tgt] is seeded into the translation cache, so a generated
/// list costs no translation call whichever language its words were typed in.
///
/// [form] is what makes a second round worth asking for: it is fed back as the
/// avoid-list, so "Generate more" produces forms the list does not already
/// have instead of the same three the model reaches for first.
class WordListSentence {
  /// The list word this sentence drills, as the learner typed it — the key the
  /// per-word grouping and the avoid-list are built on.
  final String word;
  final String src;
  final String tgt;
  final String form;

  const WordListSentence({required this.word, required this.src, required this.tgt, required this.form});

  Map<String, dynamic> toJson() => {'w': word, 's': src, 't': tgt, 'f': form};

  factory WordListSentence.fromJson(Map<String, dynamic> j) => WordListSentence(
    word: j['w'] as String? ?? '',
    src: j['s'] as String? ?? '',
    tgt: j['t'] as String? ?? '',
    form: j['f'] as String? ?? '',
  );
}

/// A named list of words and the sentences generated from them.
class WordList {
  final String id;

  /// Also the name of the bank subject it produces, which is why it has to be
  /// unique against the bank's own subjects.
  final String name;

  /// Sentences per word per round.
  final int perWord;

  /// The language [WordListSentence.src] is written in — stamped onto the
  /// generated subject and used as the seeding's source language. Recorded per
  /// list rather than read live, so changing Settings → Languages later cannot
  /// silently reinterpret sentences already generated.
  final String knownLanguage;

  final List<WordListWord> words;
  final List<WordListSentence> sentences;

  const WordList({
    required this.id,
    required this.name,
    required this.perWord,
    required this.knownLanguage,
    required this.words,
    required this.sentences,
  });

  WordList copyWith({
    String? name,
    int? perWord,
    String? knownLanguage,
    List<WordListWord>? words,
    List<WordListSentence>? sentences,
  }) => WordList(
    id: id,
    name: name ?? this.name,
    perWord: perWord ?? this.perWord,
    knownLanguage: knownLanguage ?? this.knownLanguage,
    words: words ?? this.words,
    sentences: sentences ?? this.sentences,
  );

  /// How many sentences [word] already has.
  int countFor(String word) => sentences.where((s) => s.word == word).length;

  /// The forms [word] has already been given, for the generator's avoid-list.
  List<String> formsFor(String word) => [
    for (final s in sentences)
      if (s.word == word && s.form.trim().isNotEmpty) s.form.trim(),
  ];

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'perWord': perWord,
    'known': knownLanguage,
    'words': [for (final w in words) w.toJson()],
    'sentences': [for (final s in sentences) s.toJson()],
  };

  factory WordList.fromJson(Map<String, dynamic> j) => WordList(
    id: j['id'] as String? ?? '',
    name: j['name'] as String? ?? '',
    perWord: (j['perWord'] as num?)?.toInt() ?? 3,
    knownLanguage: j['known'] as String? ?? '',
    words: [
      for (final e in (j['words'] as List? ?? const []))
        if (e is Map) WordListWord.fromJson(e.cast<String, dynamic>()),
    ],
    sentences: [
      for (final e in (j['sentences'] as List? ?? const []))
        if (e is Map) WordListSentence.fromJson(e.cast<String, dynamic>()),
    ],
  );
}

/// The meta subject every word list is filed under, so they read as one group
/// in the picker instead of being scattered through the bank's own subjects.
/// A meta subject is a pure group: checking it checks its children, which is
/// what makes "play only my words" one tap.
/// The meta subject every word list is filed under.
///
/// It holds **word lists and nothing else** — "Active words" is a separate
/// top-level leaf subject built from notification history, never a child of
/// this. It was called `My words` until 2026-12-27, which read as though it
/// covered that subject too, sitting as it does a row or two away in the same
/// sheet.
const String kWordListsGroup = 'My word lists';

/// What [kWordListsGroup] was called before 2026-12-27.
///
/// The group itself is rebuilt from the word-list store on every bank load and
/// is never persisted, and a meta is never selected, so it appears in neither
/// the selection nor the recency history. The one place its *name* is stored is
/// `sentenceBankSubjectImportance`, because a long-press on the group row sets
/// a weight that acts as a floor for its children — live, not decorative — so
/// renaming without carrying that entry over would silently un-weight the
/// lists. [SentenceBankService.loadSubjectImportance] moves it.
const String kWordListsGroupLegacy = 'My words';
