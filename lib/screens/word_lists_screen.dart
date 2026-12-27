import 'dart:math';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/app_settings.dart';
import '../models/word_list.dart';
import '../services/ai_service.dart';
import '../services/sentence_bank_service.dart';
import '../state/app_state.dart';
import '../widgets.dart';

/// Word lists: the learner's own words, turned into Sentence Bank subjects on
/// demand.
///
/// Pushed from the Sentences ⋮ menu rather than given a tab, the same call the
/// notification history screen makes: it is where material is *made*, visited
/// when a word is collected and not while studying, so it would spend one of
/// six destinations to sit idle. Pushing also means Back returns to the tab
/// that opened it.
///
/// Everything here is on demand. Nothing generates on a timer, nothing is
/// scheduled, and no notification is ever involved — that is the whole point of
/// the feature existing beside the Active tab rather than inside it.
/// Accented characters folded onto their bare letters, for comparing one form
/// of a word with another. Greek tonos and dialytika plus the Latin accents the
/// app's languages use; final sigma too, since it is the same letter.
///
/// Dart has no Unicode normalization, and a table is enough here: this decides
/// only whether two strings are *the same word*, never what is displayed.
const Map<String, String> _kBareLetters = {
  'ά': 'α',
  'έ': 'ε',
  'ή': 'η',
  'ί': 'ι',
  'ό': 'ο',
  'ύ': 'υ',
  'ώ': 'ω',
  'ϊ': 'ι',
  'ϋ': 'υ',
  'ΐ': 'ι',
  'ΰ': 'υ',
  'ς': 'σ',
  'á': 'a',
  'à': 'a',
  'â': 'a',
  'ä': 'a',
  'ã': 'a',
  'å': 'a',
  'é': 'e',
  'è': 'e',
  'ê': 'e',
  'ë': 'e',
  'í': 'i',
  'ì': 'i',
  'î': 'i',
  'ï': 'i',
  'ó': 'o',
  'ò': 'o',
  'ô': 'o',
  'ö': 'o',
  'õ': 'o',
  'ú': 'u',
  'ù': 'u',
  'û': 'u',
  'ü': 'u',
  'ñ': 'n',
  'ç': 'c',
  'ý': 'y',
  'ÿ': 'y',
};

String _foldWord(String s) => s.trim().toLowerCase().split('').map((c) => _kBareLetters[c] ?? c).join();

/// Whether two strings are the same word apart from case and accents.
bool _sameWordForm(String a, String b) => a.isNotEmpty && b.isNotEmpty && _foldWord(a) == _foldWord(b);

class WordListsScreen extends StatefulWidget {
  /// Subject names already in the bank. A list's name becomes a subject name,
  /// so one that collides would be merged into the bank's own subject by
  /// `_mergeBankMaps` — the sentences would play, filed under someone else's
  /// subject, and deleting the list would not take them away.
  final List<String> reservedNames;

  const WordListsScreen({super.key, required this.reservedNames});

  @override
  State<WordListsScreen> createState() => _WordListsScreenState();
}

class _WordListsScreenState extends State<WordListsScreen> {
  late final SentenceBankService _service = SentenceBankService(SharedPreferencesAsync());
  List<WordList> _lists = const [];
  bool _loading = true;

  /// Set by anything that changed a list, and returned to the caller so it can
  /// reload the bank only when there is a reason to.
  bool _changed = false;

  String get _targetLang => context.read<AppState>().settings.targetLanguage;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final lists = await _service.loadWordLists(_targetLang);
    if (!mounted) return;
    setState(() {
      _lists = lists;
      _loading = false;
    });
  }

  /// Names a new list may not take: the bank's own subjects plus the other
  /// lists, compared case-insensitively because two subjects differing only in
  /// case read as the same row in the picker.
  Set<String> _taken({String? except}) => {
    for (final n in widget.reservedNames) n.trim().toLowerCase(),
    for (final l in _lists)
      if (l.id != except) l.name.trim().toLowerCase(),
  };

  Future<void> _newList() async {
    final name = await _askName(initial: '');
    if (name == null || !mounted) return;
    final s = context.read<AppState>().settings;
    final list = WordList(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      name: name,
      perWord: 3,
      knownLanguage: s.knownLanguage.trim().isEmpty ? 'English' : s.knownLanguage.trim(),
      words: const [],
      sentences: const [],
    );
    final lists = await _service.saveWordList(_targetLang, list);
    if (!mounted) return;
    setState(() {
      _lists = lists;
      _changed = true;
    });
    await _openEditor(list);
  }

  Future<String?> _askName({required String initial, String? exceptId}) async {
    final ctrl = TextEditingController(text: initial);
    String? error;
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialog) => AlertDialog(
          title: const Text('List name'),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: InputDecoration(
              // The name is also the subject name, which is the only reason it
              // has to be unique — say so rather than only refusing.
              helperText: 'Shown as a subject in the Sentences picker',
              errorText: error,
            ),
            onSubmitted: (_) => Navigator.pop(ctx, ctrl.text.trim()),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            FilledButton(
              onPressed: () {
                final v = ctrl.text.trim();
                if (v.isEmpty) return setDialog(() => error = 'Give the list a name');
                if (_taken(except: exceptId).contains(v.toLowerCase())) {
                  return setDialog(() => error = 'A subject with that name already exists');
                }
                Navigator.pop(ctx, v);
              },
              child: const Text('OK'),
            ),
          ],
        ),
      ),
    );
    return (name == null || name.isEmpty) ? null : name;
  }

  Future<void> _openEditor(WordList list) async {
    final updated = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => WordListEditorScreen(
          listId: list.id,
          onRename: (id, current) => _askName(initial: current, exceptId: id),
        ),
      ),
    );
    if (updated == true) _changed = true;
    await _load();
  }

  Future<void> _delete(WordList list) async {
    final ok = await showYesNoDialog(
      context,
      title: 'Delete "${list.name}"?',
      message:
          'Its ${list.words.length} words and ${list.sentences.length} generated sentences are removed, and the '
          'subject disappears from the Sentences and Listen pickers. The words themselves can be typed again; the '
          'sentences would have to be generated again.',
    );
    if (ok != true || !mounted) return;
    final lists = await _service.removeWordList(_targetLang, list.id);
    if (!mounted) return;
    setState(() {
      _lists = lists;
      _changed = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final targetLang = context.select<AppState, String>((s) => s.settings.targetLanguage);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) Navigator.of(context).pop(_changed);
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Word lists')),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: _loading ? null : _newList,
          icon: const Icon(Icons.add),
          label: const Text('New list'),
        ),
        // The AI strip **floats** over the bottom of the content, as
        // MainScaffold mounts it — a pushed route covers the one mounted
        // there, so each of these screens needs its own. In a Column it is a
        // layout participant instead: it appears mid-generation, takes its
        // height out of the list and sits clipped against the screen edge.
        body: Stack(
          children: [
            Positioned.fill(child: _listBody(context, targetLang)),
            // SafeArea on this screen's own copy: MainScaffold's banner sits above a
            // bottom navigation bar, while these pushed screens have none, so
            // without it the pill is drawn into the system gesture bar.
            const Positioned(left: 0, right: 0, bottom: 0, child: SafeArea(top: false, child: AiActivityBanner())),
          ],
        ),
      ),
    );
  }

  Widget _listBody(BuildContext context, String targetLang) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Text(
            _lists.isEmpty
                ? 'Collect words you want to drill, then generate sentences from them. Each list becomes a subject '
                      'you can play in Sentences and Listen — nothing is scheduled and no notification is involved.'
                : 'Each list is a subject in the Sentences and Listen pickers, grouped under "$kWordListsGroup". '
                      'Sentences are in $targetLang.',
            // bodyMedium, not bodySmall: this is the one piece of prose on the
            // screen and it is read before anything has been made, where there
            // is no list to compete with it for height.
            style: Theme.of(context).textTheme.bodyMedium,
          ),
        ),
        Expanded(
          child: ListView.builder(
            // Room for the floating activity strip and the FAB over the tail.
            padding: const EdgeInsets.only(bottom: 96),
            itemCount: _lists.length,
            itemBuilder: (_, i) => _listCard(context, _lists[i]),
          ),
        ),
      ],
    );
  }

  Widget _listCard(BuildContext context, WordList l) {
    final missing = l.words.fold<int>(0, (a, w) => a + max(0, l.perWord - l.countFor(w.text)));
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: ListTile(
        leading: Icon(Icons.list_alt_outlined, color: Theme.of(context).colorScheme.primary),
        title: Text(l.name),
        subtitle: Text(
          '${l.words.length} words · ${l.sentences.length} sentences${missing > 0 ? ' · $missing to generate' : ''}',
        ),
        trailing: IconButton(tooltip: 'Delete list', icon: const Icon(Icons.delete), onPressed: () => _delete(l)),
        onTap: () => _openEditor(l),
      ),
    );
  }
}

/// One list: its words, how many sentences each gets, and the two Generate
/// buttons.
class WordListEditorScreen extends StatefulWidget {
  final String listId;

  /// Renaming is the owner's job — it is the only edit that has to be checked
  /// against every other list and against the bank's subjects.
  final Future<String?> Function(String id, String current) onRename;

  const WordListEditorScreen({super.key, required this.listId, required this.onRename});

  @override
  State<WordListEditorScreen> createState() => _WordListEditorScreenState();
}

class _WordListEditorScreenState extends State<WordListEditorScreen> {
  late final SentenceBankService _service = SentenceBankService(SharedPreferencesAsync());
  // One box per language rather than one box and a language switch. The word
  // itself says which language it is in, so choosing the box you type into is
  // the whole decision — the same shape the add-word panel uses, where the two
  // fields are the choice and exactly one of them is filled.
  final TextEditingController _knownCtrl = TextEditingController();
  final TextEditingController _targetCtrl = TextEditingController();

  WordList? _list;
  bool _loading = true;
  bool _changed = false;

  /// Non-null while a generation is running: the text under the buttons.
  String? _progress;
  bool _busy = false;

  /// At most this many sentences are asked for in one request. 24 is what the
  /// Listen generators settled on for the same reason — it is as much as a
  /// model reliably returns in one answer before the tail starts thinning —
  /// and it is the sentence count rather than the word count that matters,
  /// since a word at ×6 costs six sentences of the reply.
  static const int _kSentencesPerRequest = 24;

  /// How many requests may fail **in a row** before a generation gives up.
  ///
  /// One bad chunk is not a bad run — each request is independent and every
  /// earlier one is already saved — but two in a row is no longer about the
  /// words in them: a dead key, an exhausted quota or a model that is down
  /// refuses every chunk alike, and walking the rest only buys the same
  /// refusal several more times at up to eight minutes each.
  static const int _kMaxChunkFailures = 2;

  String get _targetLang => context.read<AppState>().settings.targetLanguage;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _knownCtrl.dispose();
    _targetCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final lists = await _service.loadWordLists(_targetLang);
    if (!mounted) return;
    setState(() {
      _list = lists.where((l) => l.id == widget.listId).firstOrNull;
      _loading = false;
    });
  }

  Future<void> _save(WordList next) async {
    await _service.saveWordList(_targetLang, next);
    if (!mounted) return;
    setState(() {
      _list = next;
      _changed = true;
    });
  }

  /// Empties the list of every generated sentence, keeping its words.
  ///
  /// The words' reported pair (`normalizedTarget` / `normalizedKnown`) is kept
  /// too: deleting sentences does not unlearn what the word *is*, so the rows
  /// go on reading `search  ·  ψάχνω` instead of reverting to a typed string
  /// and a dash — and the next generation then has the same starting point the
  /// last one had. With no sentences left the list contributes no bank subject,
  /// which is why this goes through `_save` like everything else: it sets
  /// `_changed`, and that is what makes the subject disappear from the Sentences
  /// and Listen pickers on the way back.
  Future<void> _clearSentences() async {
    final list = _list;
    if (list == null || list.sentences.isEmpty) return;
    final n = list.sentences.length;
    final ok = await showYesNoDialog(
      context,
      title: 'Delete generated sentences?',
      message:
          'All $n ${n == 1 ? 'sentence' : 'sentences'} in this list will be deleted. Its '
          '${list.words.length} ${list.words.length == 1 ? 'word stays' : 'words stay'}.',
    );
    if (ok != true || !mounted) return;
    await _save(list.copyWith(sentences: const []));
  }

  // ── Words ─────────────────────────────────────────────────────────────────

  /// Adds whatever is in [ctrl] as words written in [language].
  Future<void> _addTypedWords(String language, TextEditingController ctrl) async {
    final list = _list;
    if (list == null) return;
    final raw = ctrl.text;
    if (raw.trim().isEmpty) return;
    // Several words at once: split on commas, semicolons and newlines, so
    // "run, eat, sleep" is three words and a pasted column is however many
    // lines it has. No hint says so — the box takes one word perfectly well
    // and the separators are there for whoever reaches for them.
    final incoming = [
      for (final line in raw.split(RegExp(r'[\n,;]')))
        if (line.trim().isNotEmpty) line.trim(),
    ];
    final have = {for (final w in list.words) w.text.toLowerCase()};
    final added = <WordListWord>[];
    for (final w in incoming) {
      if (!have.add(w.toLowerCase())) continue;
      added.add(WordListWord(text: w, language: language));
    }
    ctrl.clear();
    if (added.isEmpty) return;
    await _save(list.copyWith(words: [...list.words, ...added]));
  }

  Future<void> _removeWord(WordListWord w) async {
    final list = _list;
    if (list == null) return;
    // Confirmed only when there is something to lose. A word that has been
    // generated for takes its sentences with it, which is not recoverable
    // without paying for them again; a word typed a moment ago and not yet
    // generated for costs one retype, and a dialog on every removal is friction
    // while a list is still being curated.
    final count = list.countFor(w.text);
    if (count > 0) {
      // Named as the row names it — the pair, not `w.text`. The typed string is
      // the grouping key and may be a transliteration (`psachno`) or an untoned
      // spelling, so a dialog titled with it can fail to match the row that was
      // just tapped, which is the one thing a confirmation has to do. A word
      // with sentences has been generated for by definition, so the pair exists;
      // `_wordTitle` falls back to the typed text anyway if it somehow does not.
      final ok = await showYesNoDialog(
        context,
        // On two lines and unquoted: the pair is long enough to wrap, and
        // wrapping mid-pair put `Delete "search  ·` on one line and `ψάχνω"?`
        // on the next, splitting the quoted phrase across the break. A forced
        // break after the verb makes the pair its own line whatever its length,
        // and with a line of its own it needs no quotes to be read as one
        // thing.
        title: 'Delete\n${_wordTitle(w, context.read<AppState>().settings)}?',
        message: 'Its $count generated ${count == 1 ? 'sentence' : 'sentences'} will also be deleted.',
      );
      if (ok != true || !mounted) return;
    }
    // Its sentences go with it: they drill a word the list no longer has, and
    // leaving them would keep them in the subject with no way to see why.
    await _save(
      list.copyWith(
        words: [
          for (final e in list.words)
            if (e.text != w.text) e,
        ],
        sentences: [
          for (final s in list.sentences)
            if (s.word != w.text) s,
        ],
      ),
    );
  }

  // ── Generation ────────────────────────────────────────────────────────────

  /// How many sentences each word still wants.
  ///
  /// [more] is the difference between the two buttons: *Generate* fills the
  /// gap, so adding five words to a finished list pays for those five only,
  /// while *Generate more* asks for another full round of every word — its
  /// existing forms going out as the avoid-list, which is what stops a second
  /// round being the first one again.
  Map<String, int> _needs({required bool more}) {
    final list = _list;
    if (list == null) return const {};
    final out = <String, int>{};
    for (final w in list.words) {
      final need = more ? list.perWord : list.perWord - list.countFor(w.text);
      if (need > 0) out[w.text] = need;
    }
    return out;
  }

  /// Whether a Generate press has only one possible meaning, so that no scope
  /// dialog is needed.
  ///
  /// It does, in two cases: nothing is missing (the press can only mean "a
  /// round for everyone"), or nothing is finished *and* every short word's gap
  /// is a whole round, which is what a list that has never been generated
  /// looks like — there the two scopes are the same request, and asking would
  /// offer a choice between two identical options. Comparing the maps rather
  /// than counting finished words is what gets the in-between cases right: a
  /// word sitting at 1 of 3 has a gap of 2 while a round would give it 3, so a
  /// list of only short words can still have two genuinely different answers.
  bool _scopeIsSettled(Map<String, int> gap, Map<String, int> round) =>
      gap.isEmpty || (gap.length == round.length && gap.keys.every((k) => gap[k] == round[k]));

  /// The single Generate button.
  ///
  /// One button, as each word's own ＋ is: from the learner's side the question
  /// is only ever "give this list more sentences", and the avoid-list goes out
  /// either way, so a top-up and an extra round both come back in forms the
  /// words do not already have. What the ＋ can settle by itself and this
  /// cannot is *scope* — with a list, "more" may mean the new words or all of
  /// them, and the two cost very different numbers of sentences. Hence the
  /// dialog, which is also the reason this is not simply "fill the gap, then
  /// press again for a round": that is two generations, two requests and two
  /// waits for an answer one question can settle.
  Future<void> _generatePressed(WordList list) async {
    final gap = _needs(more: false);
    final round = _needs(more: true);
    if (round.isEmpty) return;
    final answer = await _askGenerate(list, gap, round);
    if (answer == null || !mounted) return;
    // Deleting first has to mean *different* sentences, not the same ones
    // again — so the forms being deleted are read off the list before it is
    // emptied and handed to `_generate` as `alsoAvoid`. Without that the avoid
    // list goes out empty (it is derived from what the list currently holds)
    // and the model answers with the forms it reaches for first, which are
    // precisely the ones just thrown away.
    var alsoAvoid = const <String, List<String>>{};
    if (answer.clearFirst) {
      final current = _list;
      if (current != null) {
        alsoAvoid = {
          for (final w in current.words)
            if (current.formsFor(w.text).isNotEmpty) w.text: current.formsFor(w.text),
        };
        await _save(current.copyWith(sentences: const []));
      }
      if (!mounted) return;
    }
    await _generate(answer.needs, alsoAvoid: alsoAvoid);
  }

  /// Confirms a generation, and settles what it will ask for.
  ///
  /// **Every** press comes through here, including the ones with only one
  /// possible scope: a generation costs money and minutes, and this is where
  /// the number of sentences it is about to buy is stated — on the button that
  /// actually starts it.
  ///
  /// The delete-first box and the scope choice share one dialog because they
  /// are not independent: **ticking the box collapses the choice**. With the
  /// list emptied every word is short by a whole round, so "only what is
  /// missing" and "a round for every word" become the same request — so the
  /// options are hidden while it is ticked rather than left on screen offering
  /// two routes to one outcome.
  Future<({Map<String, int> needs, bool clearFirst})?> _askGenerate(
    WordList list,
    Map<String, int> gap,
    Map<String, int> round,
  ) {
    final have = list.sentences.length;
    final settled = _scopeIsSettled(gap, round);
    final fresh = {for (final w in list.words) w.text: list.perWord};
    final gapTotal = gap.values.fold<int>(0, (a, b) => a + b);
    final roundTotal = round.values.fold<int>(0, (a, b) => a + b);
    final newWords = gap.length;
    var clearFirst = false;
    // Where the choice is offered, the **cheaper** scope is what it opens on: a
    // press meant to top up the words just added must not be the one that pays
    // for a round of everything. Where it is not offered, `gap.isEmpty` is the
    // only reading left (nothing is missing, so the press means a round).
    var roundScope = gap.isEmpty;
    return showDialog<({Map<String, int> needs, bool clearFirst})>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final choosing = !settled && !clearFirst;
          final needs = clearFirst ? fresh : (roundScope ? round : gap);
          final total = needs.values.fold<int>(0, (a, b) => a + b);
          return AlertDialog(
            title: const Text('Generate sentences?'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // No box on a list that has nothing to delete.
                if (have > 0)
                  CheckboxListTile(
                    value: clearFirst,
                    onChanged: (v) => setLocal(() => clearFirst = v ?? false),
                    controlAffinity: ListTileControlAffinity.leading,
                    contentPadding: EdgeInsets.zero,
                    title: Text('Delete the $have ${have == 1 ? 'sentence' : 'sentences'} already here'),
                    // The promise that makes the box worth ticking: the forms
                    // being deleted are remembered across the delete and sent
                    // as the avoid list, so what comes back is new.
                    subtitle: const Text('The new ones come back in other forms, not the ones deleted'),
                  ),
                // Named for what each one *does*, not for which words it
                // touches: where every word is still short both options cover
                // the whole list, and the difference is topping up versus
                // another round.
                if (choosing) ...[
                  const SizedBox(height: 4),
                  _scopeOption(
                    ctx,
                    selected: !roundScope,
                    title: 'Only what is missing',
                    subtitle:
                        '$gapTotal ${gapTotal == 1 ? 'sentence' : 'sentences'} — brings $newWords '
                        '${newWords == 1 ? 'word' : 'words'} up to ${list.perWord}',
                    onTap: () => setLocal(() => roundScope = false),
                  ),
                  _scopeOption(
                    ctx,
                    selected: roundScope,
                    title: 'A round for all ${list.words.length} words',
                    subtitle: '$roundTotal sentences — ${list.perWord} more each, in forms they do not have yet',
                    onTap: () => setLocal(() => roundScope = true),
                  ),
                ],
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Cancel')),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop((needs: needs, clearFirst: clearFirst)),
                child: Text('Generate $total ${total == 1 ? 'sentence' : 'sentences'}'),
              ),
            ],
          );
        },
      ),
    );
  }

  /// One scope row: a radio drawn by hand, since `RadioListTile`'s own
  /// `groupValue`/`onChanged` are deprecated in this Flutter in favour of a
  /// `RadioGroup` ancestor, and this screen is held at a zero-new-warning
  /// baseline.
  Widget _scopeOption(
    BuildContext ctx, {
    required String title,
    required String subtitle,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(ctx).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_off,
              size: 20,
              color: selected ? scheme.primary : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: Theme.of(ctx).textTheme.titleSmall),
                  const SizedBox(height: 2),
                  Text(subtitle, style: Theme.of(ctx).textTheme.bodySmall),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// What one word's ＋ asks for: its gap if it has one, else another full
  /// round for it alone.
  ///
  /// The two readings collapse into one button on purpose — from the learner's
  /// side the question is only ever "give this word more sentences", and the
  /// avoid-list goes out either way, so a top-up and an extra round both come
  /// back in forms the word does not already have.
  Future<void> _generateForWord(WordListWord w) async {
    final list = _list;
    if (list == null) return;
    final gap = list.perWord - list.countFor(w.text);
    await _generate({w.text: gap > 0 ? gap : list.perWord});
  }

  /// Generates [needs]: how many sentences each named word is to be given.
  ///
  /// [alsoAvoid] carries forms that are **no longer in the list** but must still
  /// go out in each word's avoid list. Only the delete-then-generate path uses
  /// it, and it is the whole of what makes that path worth having: a word's
  /// avoid list is built from the forms it currently holds, so deleting its
  /// sentences empties it, and the model then returns the forms it reaches for
  /// first — the ones just deleted. Remembering them across the delete is what
  /// turns "start over" into new material rather than the same material again.
  ///
  /// Taking the map rather than a flag is what lets the two buttons and a
  /// single word's ＋ share one implementation — the chunking, the save-as-it-
  /// lands and the partial-failure handling are the fiddly parts, and a second
  /// copy of them for one word is how they drift.
  Future<void> _generate(Map<String, int> needs, {Map<String, List<String>> alsoAvoid = const {}}) async {
    final list = _list;
    if (list == null || _busy) return;
    final state = context.read<AppState>();
    final s = state.settings;
    if (!state.hasAiKey) {
      lpSnack(context, 'Add a Gemini API key in Settings first.', 4000);
      return;
    }
    if (needs.isEmpty) return;
    final total = needs.values.fold<int>(0, (a, b) => a + b);

    setState(() {
      _busy = true;
      _progress = 'Generating 0/$total';
    });

    var done = 0;
    var current = list;
    Object? failure;
    var failed = 0;
    var failedInARow = 0;

    // Per-word counts taken **before** the run, because `done` counts what the
    // model returned and not what the list actually gained. The two differ: a
    // sentence whose source line already exists is dropped by [_merge] (the bank
    // keys a subject on that line), and such a drop does not count towards the
    // word's quota — so a word asked for three could quietly gain two. That is
    // real and was reported from the field on 2026-12-27, a list of 14s and 15s
    // where every word should have reached 15. Measuring against the list
    // catches every cause at once — a dedup drop, a reply that came back short,
    // and a chunk that failed — rather than instrumenting each separately.
    int heldFor(WordList l, String word) => l.sentences.where((s) => s.word == word).length;
    final before = {for (final w in current.words) w.text: heldFor(current, w.text)};

    // Grouped by how many sentences each word needs, because the request takes
    // one count for every word in it; each group is then cut into requests of
    // at most [_kSentencesPerRequest] sentences' worth.
    final byNeed = <int, List<WordListWord>>{};
    for (final w in current.words) {
      final n = needs[w.text];
      if (n != null) byNeed.putIfAbsent(n, () => []).add(w);
    }

    outer:
    for (final entry in byNeed.entries) {
      final perWord = entry.key;
      final chunkSize = max(1, _kSentencesPerRequest ~/ perWord);
      for (var i = 0; i < entry.value.length; i += chunkSize) {
        final chunk = entry.value.sublist(i, min(i + chunkSize, entry.value.length));
        try {
          final produced = await AiService.generateSentencesForWords(
            apiKey: s.aiApiKey,
            // The language sent is the derived one, not the stored hint: a word
            // the app has already decided is in the other language must not be
            // described to the model as being in the box it was typed into.
            words: [
              for (final w in chunk)
                (
                  word: w.text,
                  language: _typedInTarget(w, s) ? s.targetLanguage : current.knownLanguage,
                  // The forms the list still holds, plus any handed in by a
                  // caller that has just deleted some — see [alsoAvoid].
                  avoid: {...current.formsFor(w.text), ...?alsoAvoid[w.text]}.toList(),
                ),
            ],
            perWord: perWord,
            knownLanguage: current.knownLanguage,
            targetLanguage: s.targetLanguage,
          );
          if (!mounted) return;
          current = _merge(current, produced, perWord: perWord);
          await _service.saveWordList(_targetLang, current);
          if (!mounted) return;
          done += produced.length;
          failedInARow = 0;
          setState(() {
            _list = current;
            _changed = true;
            _progress = 'Generating ${min(done, total)}/$total';
          });
        } catch (e) {
          // Whatever earlier chunks produced is already saved — a partial list
          // is worth keeping, and the words it missed are exactly the ones the
          // next Generate will ask for. **So the run carries on past this one
          // (2026-12-26).** It used to `break outer`, which let a single word
          // the model choked on cost the forty queued behind it — and which hit
          // a *top-up* hardest, since needs of 1, 2 and 3 make three groups and
          // so several requests where a fresh list makes one series, each extra
          // request another chance to end the lot. Only a failure that repeats
          // stops it; see [_kMaxChunkFailures].
          failure = e;
          failed++;
          failedInARow++;
          if (failedInARow >= _kMaxChunkFailures) break outer;
        }
      }
    }

    if (!mounted) return;
    setState(() {
      _busy = false;
      _progress = null;
    });
    // What the list really gained, and which words are still owed sentences.
    final added = current.sentences.length - list.sentences.length;
    var owed = 0;
    var shortWords = 0;
    for (final e in needs.entries) {
      final gained = heldFor(current, e.key) - (before[e.key] ?? 0);
      if (gained < e.value) {
        owed += e.value - gained;
        shortWords++;
      }
    }
    // Worth saying even when nothing failed, since this is the case that reads as
    // a bug: the request succeeded, no error was shown, and the counts simply do
    // not add up. The sentences are not lost — the next press asks for exactly
    // this gap — so the message says that rather than only naming the shortfall.
    final shortfall = shortWords == 0
        ? ''
        : ' — $shortWords ${shortWords == 1 ? 'word' : 'words'} still short by $owed; '
              'press Generate again to top up';

    if (failure == null) {
      lpSnack(
        context,
        'Added $added ${added == 1 ? 'sentence' : 'sentences'}$shortfall',
        shortWords == 0 ? 3000 : 6000,
      );
    } else if (done > 0) {
      // Both halves of a partial run, since either alone misleads: a bare error
      // hides sentences that were paid for and saved, and a bare count hides
      // that some words were left short.
      lpSnack(
        context,
        'Added $added ${added == 1 ? 'sentence' : 'sentences'} — '
        '$failed ${failed == 1 ? 'request' : 'requests'} failed: $failure',
        6000,
      );
    } else {
      lpSnack(context, '$failure', 6000);
    }
  }

  /// Folds a generation's results into [list]: new sentences appended (never a
  /// duplicate source line, which is the bank's own identity for a sentence and
  /// the translation cache's key), and each word's normalized pair recorded.
  WordList _merge(
    WordList list,
    List<({String word, String wordTarget, String wordKnown, String l2, String l1, String form})> produced, {
    required int perWord,
  }) {
    final seen = {for (final s in list.sentences) s.src};
    final addedPerWord = <String, int>{};
    final sentences = [...list.sentences];
    final normalized = <String, ({String target, String known})>{};
    for (final p in produced) {
      if (p.wordTarget.isNotEmpty) normalized[p.word] = (target: p.wordTarget, known: p.wordKnown);
      // A model that answers with more than it was asked for must not quietly
      // inflate the list past the count the learner set.
      final n = addedPerWord[p.word] ?? 0;
      if (n >= perWord) continue;
      if (!seen.add(p.l1)) continue;
      addedPerWord[p.word] = n + 1;
      sentences.add(WordListSentence(word: p.word, src: p.l1, tgt: p.l2, form: p.form));
    }
    return list.copyWith(
      sentences: sentences,
      words: [
        for (final w in list.words)
          if (normalized[w.text] != null)
            w.copyWith(normalizedTarget: normalized[w.text]!.target, normalizedKnown: normalized[w.text]!.known)
          else
            w,
      ],
    );
  }

  // ── UI ────────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final s = state.settings;
    final list = _list;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) Navigator.of(context).pop(_changed);
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(list?.name ?? 'Word list'),
          actions: [
            if (list != null)
              IconButton(
                tooltip: 'Rename',
                icon: const Icon(Icons.drive_file_rename_outline),
                onPressed: _busy
                    ? null
                    : () async {
                        final name = await widget.onRename(list.id, list.name);
                        if (name != null) await _save(list.copyWith(name: name));
                      },
              ),
            // The ⋮ carries the one action that is neither typing nor
            // generating: emptying the list of what it has generated. It is a
            // menu rather than a second app-bar glyph because a bare bin up
            // there, one tap from Rename, is the shape of an accident — and
            // Listen's own ⋮ → *Delete generated texts* is this exact action
            // under this exact name, down to the glyph.
            if (list != null)
              PopupMenuButton<String>(
                position: PopupMenuPosition.under,
                tooltip: 'Word list options',
                onSelected: (v) {
                  if (v == 'clear') _clearSentences();
                },
                itemBuilder: (ctx) => [
                  // Greyed rather than hidden when there is nothing to delete,
                  // the house pattern: a row that comes and goes moves the
                  // others under the finger.
                  PopupMenuItem<String>(
                    value: 'clear',
                    enabled: !_busy && list.sentences.isNotEmpty,
                    child: Row(
                      children: [
                        const Icon(Icons.delete_outline),
                        const SizedBox(width: 12),
                        Text('Delete generated sentences (${list.sentences.length})'),
                      ],
                    ),
                  ),
                ],
              ),
          ],
        ),
        bottomNavigationBar: list == null ? null : _footer(context, state, s, list),
        // Floating, not stacked in a Column — see WordListsScreen.build.
        body: Stack(
          children: [
            Positioned.fill(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : list == null
                  ? const Center(child: Text('This list no longer exists.'))
                  : _body(context, state, s, list),
            ),
            const Positioned(left: 0, right: 0, bottom: 0, child: AiActivityBanner()),
          ],
        ),
      ),
    );
  }

  /// One `Word in <language>` box with its own ＋.
  Widget _wordBox(BuildContext context, {required String language, required TextEditingController controller}) {
    return TextField(
      controller: controller,
      enabled: !_busy,
      minLines: 1,
      maxLines: 4,
      textInputAction: TextInputAction.done,
      decoration: InputDecoration(
        border: const OutlineInputBorder(),
        // The label carries the verb as well as the language, since it is the
        // only thing over the pair now — and the plural, since a field takes
        // several words separated by commas. A `labelText` rather than a
        // `hintText` on purpose: a hint disappears the moment you type, which
        // is exactly when "which box is this?" is worth answering.
        labelText: 'Add $language words',
        suffixIcon: IconButton(
          icon: const Icon(Icons.add),
          onPressed: _busy ? null : () => _addTypedWords(language, controller),
        ),
      ),
      onSubmitted: (_) => _addTypedWords(language, controller),
    );
  }

  /// `<label>: <word>` — the label muted, the word plain, a dash where that
  /// side is not known yet. The label is a language name, except for the
  /// open body's `Typed` line, which names no language precisely because the
  /// text on it may not be in either.
  Widget _wordLine(BuildContext context, String language, String value) {
    final scheme = Theme.of(context).colorScheme;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '$language: ',
            style: TextStyle(color: scheme.onSurfaceVariant),
          ),
          TextSpan(text: value.isEmpty ? '—' : value),
        ],
      ),
    );
  }

  /// The word as it should be *read* in [target] ? L2 : L1 — the form the
  /// generation reported, which is the only one of the two that is in that
  /// language at all.
  ///
  /// The typed text is the grouping key and nothing else, and is shown only
  /// until a generation has reported anything: someone without a Greek
  /// keyboard types `psachno`, someone else types Greek without the tonos, and
  /// neither belongs on a line labelled with a language name once the real
  /// pair is known. Before that first generation the typed word is all there
  /// is, so it stands on its own language's line (`_typedInTarget`) and the
  /// other side is a dash.
  ///
  /// The cost is that a **substitution is no longer visible here** — πάω
  /// reported back as πηγαίνω now simply reads as πηγαίνω. What guards against
  /// it is the prompt, which forbids swapping an L2 word for a synonym, a
  /// fuller variant or another headword; this row no longer second-guesses it.
  String _formFor(WordListWord w, AppSettings s, {required bool target}) {
    final reported = target ? w.normalizedTarget : w.normalizedKnown;
    if (reported.isNotEmpty) return reported;
    return _typedInTarget(w, s) == target ? w.text : '';
  }

  /// Which language a word is really written in.
  ///
  /// The box it was typed into is a **hint, not the answer**: the two boxes are
  /// identical and sit one above the other, so an English word in the Greek box
  /// is a one-tap mistake and nothing prevents it. What the generation reported
  /// is the evidence — if the typed text is one of the two forms it came back
  /// with, that is the language the word is in, whichever box it arrived
  /// through. Without this the word would sit under the wrong language forever,
  /// and now that the typed side is shown as typed it would be a Latin word on
  /// the Greek line with the real Greek demoted into brackets, which is how
  /// "search" presented itself.
  ///
  /// Only when the typed text matches *neither* form does the box stand — and
  /// that is exactly the substitution case, where the bracket belongs.
  bool _typedInTarget(WordListWord w, AppSettings s) {
    if (_sameWordForm(w.text, w.normalizedTarget)) return true;
    if (_sameWordForm(w.text, w.normalizedKnown)) return false;
    return w.language == s.targetLanguage;
  }

  /// What one word's ＋ will do, in words. It names no word, since the button
  /// lives inside that word's own row.
  String _addLabel(WordList list, WordListWord w) {
    final gap = list.perWord - list.countFor(w.text);
    final n = gap > 0 ? gap : list.perWord;
    return gap > 0
        ? 'Generate the $n missing ${n == 1 ? 'sentence' : 'sentences'}'
        : 'Generate $n more ${n == 1 ? 'sentence' : 'sentences'}, in new forms';
  }

  /// A closed row's first line: the word in both languages, known first — the
  /// same order the open body and the two input boxes use.
  ///
  /// Deliberately not the text the word was typed as, which is only the
  /// grouping key: someone without a Greek keyboard types a transliteration,
  /// someone else types Greek without the tonos, and neither names anything the
  /// learner will ever hear. Before the first generation there is no pair yet,
  /// so one side is empty and the row shows the typed word alone — which is
  /// all there is to show.
  String _wordTitle(WordListWord w, AppSettings s) {
    final parts = [
      for (final target in [false, true])
        if (_formFor(w, s, target: target).isNotEmpty) _formFor(w, s, target: target),
    ];
    return parts.isEmpty ? w.text : parts.join('  ·  ');
  }

  /// One generated sentence: the target line, its known-language translation,
  /// and the grammatical form it drills.
  Widget _sentenceRow(BuildContext context, WordListSentence sent) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(sent.tgt),
          Text(sent.src, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
          if (sent.form.isNotEmpty)
            Text(sent.form, style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.primary)),
        ],
      ),
    );
  }

  /// The pinned bottom bar: what the two buttons will do, the buttons, and
  /// whatever the current generation is reporting.
  ///
  /// It is the Scaffold's `bottomNavigationBar` rather than the tail of the
  /// scroll view, which is also what keeps the floating [AiActivityBanner]
  /// correct for free: the body is laid out above this bar, so the banner's
  /// `bottom: 0` is the bar's top edge, and the bar carries the bottom
  /// `SafeArea` the banner used to need.
  Widget _footer(BuildContext context, AppState state, AppSettings s, WordList list) {
    final scheme = Theme.of(context).colorScheme;
    final round = _needs(more: true);
    return Material(
      color: scheme.surface,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: scheme.outlineVariant)),
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_progress != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(
                      children: [
                        tinySpinner(scale: 0.5),
                        const SizedBox(width: 12),
                        Text(_progress!, style: Theme.of(context).textTheme.bodyMedium),
                      ],
                    ),
                  ),
                FilledButton.icon(
                  onPressed: _busy || round.isEmpty || !state.hasAiKey ? null : () => _generatePressed(list),
                  icon: const Icon(Icons.auto_awesome),
                  // No count here any more: every press opens the dialog, and
                  // the count depends on what is ticked in it — the dialog's
                  // own Generate button is where it can be live and true.
                  label: const Text('Generate sentences'),
                ),
                if (!state.hasAiKey)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      'Generating needs a Gemini API key — Settings → AI engine.',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.error),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, AppState state, AppSettings s, WordList list) {
    return ListView(
      // The tail clears the floating activity strip only — the Generate buttons
      // are pinned below the scroll view now, not at the end of it.
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 72),
      children: [
        // The sentences-per-word control, named as the learner says it: so
        // many sentences per word, each in a different form. The readout is
        // the bare number — the label already says what is being counted, so
        // an "×" in front of it only repeats the word "per". Built in the
        // same shape as every other stepper in the app (Listen's `_stepper`,
        // the Sentences sheet's `_sbStepper`, the Books reader's): plain −
        // and + either side of a fixed-width value, so the digit cannot shift
        // the buttons under the finger.
        //
        // `VisualDensity.compact` is the one place this row departs from the
        // sheets', and it is what the height actually is: an `IconButton` is a
        // 24px icon in 8px of padding, floored at `kMinInteractiveDimension`
        // (48) by `MaterialTapTargetSize.padded` — so beside a 24px label the
        // buttons alone contribute 24px of air, and no padding of ours is
        // involved. Compact takes the row to 40, which is still a comfortable
        // target for a value set once per list. 40 is the floor: below it this
        // stops being thumbable, and the remaining height is the tap target
        // rather than decoration.
        Row(
          children: [
            Expanded(child: Text('Sentences per word', style: Theme.of(context).textTheme.titleMedium)),
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.remove),
              onPressed: _busy || list.perWord <= 1 ? null : () => _save(list.copyWith(perWord: list.perWord - 1)),
            ),
            SizedBox(
              width: 40,
              child: Text(
                '${list.perWord}',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.add),
              onPressed: _busy || list.perWord >= 6 ? null : () => _save(list.copyWith(perWord: list.perWord + 1)),
            ),
          ],
        ),
        // No rule between this row and the boxes below it: the stepper and the
        // two word boxes are one band of controls at the head of the screen,
        // and a line across the middle of it was dividing them from each other
        // rather than from anything. 4px, not 0 — the compact `IconButton`
        // keeps 8px of its own padding under the glyphs, so this is only what
        // stops the label sitting on the first box's border.
        const SizedBox(height: 4),

        // One box per language: which box you type into *is* the language, so
        // there is no extra control to set and nothing to get wrong. Fill
        // either one — words from both end up in the same list, each
        // remembering the language it was typed in. There is no heading above
        // them: each box's own label says "Add <language> words", which is
        // what an "Add words" line over the pair was saying a second time.
        _wordBox(context, language: s.knownLanguage, controller: _knownCtrl),
        const SizedBox(height: 8),
        _wordBox(context, language: s.targetLanguage, controller: _targetCtrl),
        const SizedBox(height: 16),

        if (list.words.isNotEmpty) ...[
          Text('Words (${list.words.length})', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 4),
          // One collapsible per word, which is what folded the old second list
          // — a flat "Generated sentences" section at the foot of the screen —
          // into the word it belongs to. Closed, a row is the pair over its
          // count; open, it is the word's identity and every sentence it has.
          // Nothing on this screen now needs scrolling past to answer "what did
          // this word get", which was the whole reason the sentences were
          // grouped in the first place.
          for (final w in list.words)
            ExpansionTile(
              // Keyed by the word, so expanded state follows the row rather
              // than its position: without it, deleting a word collapses or
              // re-expands whichever one slides into its place.
              key: ValueKey(w.text),
              // Leading chevron, which is what frees `trailing` for the ＋.
              controlAffinity: ListTileControlAffinity.leading,
              tilePadding: const EdgeInsets.symmetric(horizontal: 4),
              childrenPadding: const EdgeInsets.fromLTRB(52, 0, 4, 12),
              expandedCrossAxisAlignment: CrossAxisAlignment.start,
              title: Text(_wordTitle(w, s)),
              subtitle: Text(
                list.countFor(w.text) == 0
                    ? 'no sentences yet'
                    : '${list.countFor(w.text)} ${list.countFor(w.text) == 1 ? 'sentence' : 'sentences'}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              // The Active tab's per-word ＋: the same widget in the same
              // colours (`IconButton.filledTonal` over `blueIconButtonStyle`),
              // in the same place — a row's trailing — only smaller, 36px
              // around an 18px glyph against that one's 48 and 24. Every other
              // per-word action in the app is a glyph in a trailing, and a
              // labelled button among the body's text lines was the one that
              // was not. What it will ask for is in the tooltip, which is the
              // only place a glyph can carry it; the gap it is offering to
              // fill is readable anyway from the subtitle's count against the
              // per-word number at the head of the screen.
              trailing: IconButton.filledTonal(
                style: blueIconButtonStyle(context),
                constraints: const BoxConstraints.tightFor(width: 36, height: 36),
                padding: EdgeInsets.zero,
                iconSize: 18,
                tooltip: _addLabel(list, w),
                icon: const Icon(Icons.add),
                onPressed: _busy || !state.hasAiKey ? null : () => _generateForWord(w),
              ),
              children: [
                // The bin sits at the right edge of this block, directly
                // under the closed row's ＋ and centred against the three
                // lines — the two per-word actions on one vertical line, which
                // is the Active row's arrangement turned on its side. The
                // tile's `childrenPadding` is 4 on the right rather than 8 so
                // that edge really is the ＋'s: the closed row is laid out
                // under `tilePadding`, which is 4.
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // The typed text has a home here and nowhere else: it
                          // is the grouping key and the thing the learner
                          // recognises, but it may be a transliteration or an
                          // untoned spelling, so it cannot stand on a line
                          // labelled with a language name.
                          _wordLine(context, 'Typed', w.text),
                          _wordLine(context, s.knownLanguage, _formFor(w, s, target: false)),
                          _wordLine(context, s.targetLanguage, _formFor(w, s, target: true)),
                        ],
                      ),
                    ),
                    IconButton(
                      // Plain against the ＋'s tonal fill, as the Active row's
                      // bin is: the filled one is the action being offered,
                      // and two filled circles would read as a pair of equals.
                      // Same 36/18 as the ＋, so they line up.
                      constraints: const BoxConstraints.tightFor(width: 36, height: 36),
                      padding: EdgeInsets.zero,
                      iconSize: 18,
                      tooltip: 'Delete word',
                      icon: const Icon(Icons.delete),
                      onPressed: _busy ? null : () => _removeWord(w),
                    ),
                  ],
                ),
                // The gap the ＋ used to provide between the identity lines and
                // the sentences; `_sentenceRow`'s own 4px is between sentences,
                // not before the first one.
                const SizedBox(height: 4),
                for (final sent in list.sentences)
                  if (sent.word == w.text) _sentenceRow(context, sent),
              ],
            ),
          const SizedBox(height: 16),
        ],
      ],
    );
  }
}
