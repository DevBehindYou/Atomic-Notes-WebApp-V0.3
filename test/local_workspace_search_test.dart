import 'dart:convert';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/platform/local_note_document.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/platform/local_workspace_search.dart';
import 'package:atomic_notes_webapp/platform/local_workspace_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

LocalNoteRecord _note({
  required String id,
  NoteKind kind = NoteKind.text,
  String title = '',
  String body = '',
  List<LocalTodoItem> items = const <LocalTodoItem>[],
  bool pinned = false,
  bool important = false,
  bool deleted = false,
  bool locked = false,
  bool unsupported = false,
  String updatedAt = '2026-12-27T01:00:00.000Z',
}) =>
    LocalNoteRecord(
      id: id,
      kind: kind,
      title: title,
      body: body,
      items: items,
      pinned: pinned,
      important: important,
      deleted: deleted,
      createdAt: '2026-12-27T00:00:00.000Z',
      updatedAt: updatedAt,
      locked: locked,
      unsupported: unsupported,
      contentSig: 'sig_$id',
    );

final class _FakeSearchStore implements LocalNotesStore {
  _FakeSearchStore(Iterable<LocalNoteRecord> initial) {
    for (final n in initial) {
      records[n.id] = n;
    }
  }

  final Map<String, LocalNoteRecord> records = <String, LocalNoteRecord>{};
  int writeCalls = 0;
  int deleteCalls = 0;

  @override
  Future<LocalNotesSnapshot> readSnapshot() async =>
      LocalNotesSnapshot(records.values.toList());

  @override
  Future<LocalNotesSnapshot> createNote(LocalNoteDraft draft) async {
    writeCalls++;
    final now = nextLocalTimestampUtc();
    records[draft.id] = _note(
      id: draft.id,
      kind: draft.kind,
      title: draft.title,
      body: draft.body,
      items: draft.items,
      pinned: draft.pinned,
      important: draft.important,
      updatedAt: now,
    );
    return readSnapshot();
  }

  @override
  Future<LocalNotesSnapshot> updateNote({
    required LocalNoteRecord expected,
    required LocalNoteDraft draft,
  }) async {
    writeCalls++;
    records[expected.id] = _note(
      id: expected.id,
      kind: expected.kind,
      title: draft.title,
      body: draft.body,
      items: draft.items,
      pinned: draft.pinned,
      important: draft.important,
      updatedAt: nextLocalTimestampUtc(priorIso: expected.updatedAt),
    );
    return readSnapshot();
  }

  @override
  Future<LocalNotesSnapshot> deleteNote({
    required LocalNoteRecord expected,
  }) async {
    deleteCalls++;
    records[expected.id] = _note(
      id: expected.id,
      kind: expected.kind,
      title: expected.title,
      body: expected.body,
      items: expected.items,
      pinned: expected.pinned,
      important: expected.important,
      deleted: true,
      updatedAt: nextLocalTimestampUtc(priorIso: expected.updatedAt),
    );
    return readSnapshot();
  }

  @override
  void close() {}
}

void main() {
  group('Pure search & hashtag derivation (C42)', () {
    test(
        'matches title, body, checklist text with whitespace, Unicode, and punctuation',
        () {
      final snap = LocalNotesSnapshot(<LocalNoteRecord>[
        _note(
          id: 'n1',
          title: 'Budget Q4',
          body: 'Line one\n   café   crème\tv2.1-beta',
        ),
        _note(
          id: 'n2',
          kind: NoteKind.todo,
          title: 'Travel',
          items: const <LocalTodoItem>[
            LocalTodoItem(text: 'Pack 日本語 dictionary', done: true),
            LocalTodoItem(text: 'Verify C# adapter', done: false),
          ],
        ),
      ]);
      final index = LocalWorkspaceSearchIndex.fromSnapshot(
        snap,
        snapshotRevision: 1,
      );

      expect(
        index.evaluate(const LocalSearchQuery(text: '  CAFÉ   CRÈME  ')).items,
        hasLength(1),
      );
      expect(
        index
            .evaluate(const LocalSearchQuery(text: 'one café'))
            .items
            .single
            .id,
        'n1',
      );
      expect(
        index
            .evaluate(const LocalSearchQuery(text: 'v2.1-beta'))
            .items
            .single
            .id,
        'n1',
      );
      expect(
        index.evaluate(const LocalSearchQuery(text: '日本語')).items.single.id,
        'n2',
      );
      expect(
        index.evaluate(const LocalSearchQuery(text: 'c#')).items.single.id,
        'n2',
      );
    });

    test(
        'hashtag extraction obeys boundaries, prefix match, and excludes false positives',
        () {
      final tags = extractInlineHashtags(<String>[
        'Plan #Work and #workshop today (#Alpha) "#q4-2026" #café_1',
        'Ignore foo#work, https://example.com/p#work, ## heading, #, C# notes',
      ]);
      expect(
        tags,
        containsAll(<String>{'work', 'workshop', 'alpha', 'q4-2026', 'café_1'}),
      );
      expect(tags, isNot(contains('heading')));

      final snap = LocalNotesSnapshot(<LocalNoteRecord>[
        _note(id: 'tag-exact', title: 'Standup', body: 'Agenda #Work'),
        _note(id: 'tag-prefix', title: 'Lab', body: 'Notes #workshop'),
        _note(id: 'plain-word', title: 'Homework', body: 'No tag here'),
        _note(
            id: 'embedded',
            title: 'Link',
            body: 'https://x.test/a#work foo#work'),
        _note(id: 'heading', title: 'Doc', body: '## work heading'),
      ]);
      final index = LocalWorkspaceSearchIndex.fromSnapshot(
        snap,
        snapshotRevision: 1,
      );

      final ids = index
          .evaluate(const LocalSearchQuery(text: '#wor'))
          .items
          .map((n) => n.id)
          .toSet();
      expect(ids, <String>{'tag-exact', 'tag-prefix'});

      // Combined hashtag + plain term uses AND semantics.
      final combined = index
          .evaluate(const LocalSearchQuery(text: '#work agenda'))
          .items
          .map((n) => n.id)
          .toList();
      expect(combined, <String>['tag-exact']);

      // Bare '#' fails closed to empty matches.
      expect(index.evaluate(const LocalSearchQuery(text: '#')).items, isEmpty);
      expect(index.evaluate(const LocalSearchQuery(text: '##')).items, isEmpty);
    });

    test(
        'excludes URL fragments from hashtags while keeping (#work), prefixes, and link text search',
        () {
      final snap = LocalNotesSnapshot(<LocalNoteRecord>[
        _note(
          id: 'real-tag',
          body: 'Open the sprint (#work), then check the docs.',
        ),
        _note(
          id: 'real-prefix',
          body: 'See https://example.test/guide/#work (#workshop)',
        ),
        _note(
          id: 'path-fragment',
          body: 'https://example.test/guide/#work',
        ),
        _note(
          id: 'root-fragment',
          body: 'https://example.test/#work',
        ),
        _note(
          id: 'query-fragment',
          body: 'https://example.test/guide?sort=#work',
        ),
        _note(
          id: 'wrapped-fragment',
          body: '[guide](https://example.test/guide/#work)',
        ),
        _note(
          id: 'wrapped-adjacent-tag',
          body: '[guide](https://example.test/guide/#other)(#work)',
        ),
        _note(
          id: 'paren-url-fragment',
          body: 'https://en.wikipedia.org/wiki/Foo_(bar)#work',
        ),
        _note(
          id: 'www-fragment',
          body: 'www.example.test/guide/#work',
        ),
        _note(
          id: 'mailto-fragment',
          body: 'mailto:person@example.test#work',
        ),
        _note(
          id: 'proto-rel-fragment',
          body: '//cdn.example.test/guide/#work',
        ),
        _note(
          id: 'existing-control',
          body: 'https://example.test/guide#work',
        ),
      ]);
      final index = LocalWorkspaceSearchIndex.fromSnapshot(
        snap,
        snapshotRevision: 1,
      );

      final tagIds = index
          .evaluate(const LocalSearchQuery(text: '#work'))
          .items
          .map((n) => n.id)
          .toList();
      expect(
        tagIds,
        <String>['real-prefix', 'real-tag', 'wrapped-adjacent-tag'],
      );

      // Ordinary substring search over links still finds URL notes intact.
      final linkTextIds = index
          .evaluate(const LocalSearchQuery(text: 'guide/#work'))
          .items
          .map((n) => n.id)
          .toSet();
      expect(
        linkTextIds,
        <String>{
          'path-fragment',
          'proto-rel-fragment',
          'real-prefix',
          'wrapped-fragment',
          'www-fragment',
        },
      );
      expect(
        index
            .evaluate(const LocalSearchQuery(text: 'sort=#work'))
            .items
            .map((n) => n.id)
            .toList(),
        <String>['query-fragment'],
      );
    });

    test(
        'handles uppercase URL prefixes, Unicode whitespace boundaries, and long words linearly',
        () {
      expect(
        extractInlineHashtags(<String>['WWW.example.test/path/#work']),
        isEmpty,
      );
      expect(
        extractInlineHashtags(
          <String>['MAILTO:user@example.test?subject=#work'],
        ),
        isEmpty,
      );
      expect(
        extractInlineHashtags(<String>['HTTPS://example.test/guide/#work']),
        isEmpty,
      );
      for (final sep in const <String>[
        '\u2003',
        '\u2028',
        '\u202f',
        '\u3000'
      ]) {
        expect(
          extractInlineHashtags(
            <String>['https://example.test/guide/#fragment$sep#work'],
          ),
          <String>{'work'},
          reason:
              'Expected #work after U+${sep.codeUnitAt(0).toRadixString(16)}',
        );
      }
      final longWord = '${'a' * 16000} #work';
      expect(extractInlineHashtags(<String>[longWord]), <String>{'work'});
    });

    test(
        'combines All/Notes/To-dos/Pinned/Important with stable tie-break ordering',
        () {
      const sameTs = '2026-12-27T01:00:00.000Z';
      final snap = LocalNotesSnapshot(<LocalNoteRecord>[
        _note(id: 'b', title: 'Text B', updatedAt: sameTs),
        _note(id: 'a', title: 'Text A', updatedAt: sameTs),
        _note(
          id: 'p2',
          title: 'Pinned B',
          pinned: true,
          important: true,
          updatedAt: sameTs,
        ),
        _note(
          id: 'p1',
          kind: NoteKind.todo,
          title: 'Pinned Todo',
          pinned: true,
          important: true,
          updatedAt: sameTs,
        ),
      ]);
      final index = LocalWorkspaceSearchIndex.fromSnapshot(
        snap,
        snapshotRevision: 1,
      );

      expect(
        index
            .evaluate(const LocalSearchQuery())
            .items
            .map((n) => n.id)
            .toList(),
        <String>['p1', 'p2', 'a', 'b'],
      );
      expect(
        index
            .evaluate(const LocalSearchQuery(filter: LocalNoteFilter.notes))
            .items
            .map((n) => n.id)
            .toList(),
        <String>['p2', 'a', 'b'],
      );
      expect(
        index
            .evaluate(
              const LocalSearchQuery(
                filter: LocalNoteFilter.todos,
                pinnedOnly: true,
                importantOnly: true,
              ),
            )
            .items
            .map((n) => n.id)
            .toList(),
        <String>['p1'],
      );
    });

    test(
        'excludes tombstones, locked, and unsupported notes from search, tags, and filtered counts',
        () {
      final snap = LocalNotesSnapshot(<LocalNoteRecord>[
        _note(id: 'live', title: 'Public', body: 'match #visible'),
        _note(id: 'tomb', title: 'match #secret', deleted: true),
        _note(id: 'lock', title: 'match #secret', body: 'match', locked: true),
        _note(
          id: 'unsup',
          title: 'U' * (kLocalMaxTitleLength + 5),
          body: 'match #secret',
          unsupported: true,
        ),
      ]);
      final index = LocalWorkspaceSearchIndex.fromSnapshot(
        snap,
        snapshotRevision: 1,
      );

      // Unfiltered preserves locked/unsupported placeholders, hides tombstone.
      expect(
        index.evaluate(const LocalSearchQuery()).items.map((n) => n.id).toSet(),
        <String>{'live', 'lock', 'unsup'},
      );
      // Filtered/search excludes locked & unsupported completely.
      expect(
        index
            .evaluate(const LocalSearchQuery(text: 'match'))
            .items
            .map((n) => n.id)
            .toList(),
        <String>['live'],
      );
      expect(
        index.evaluate(const LocalSearchQuery(text: '#secret')).items,
        isEmpty,
      );
      expect(
        index
            .evaluate(const LocalSearchQuery(filter: LocalNoteFilter.notes))
            .items
            .map((n) => n.id)
            .toList(),
        <String>['live'],
      );
    });

    test('monotonic freshness guard rejects stale query and snapshot results',
        () {
      final fresh = LocalSearchResult.empty(
        queryRevision: 3,
        snapshotRevision: 2,
      );
      expect(
        shouldApplySearchResult(
          candidate: fresh,
          currentQueryRevision: 3,
          currentSnapshotRevision: 2,
        ),
        isTrue,
      );
      expect(
        shouldApplySearchResult(
          candidate: LocalSearchResult.empty(
            queryRevision: 2,
            snapshotRevision: 2,
          ),
          currentQueryRevision: 3,
          currentSnapshotRevision: 2,
        ),
        isFalse,
      );
      expect(
        shouldApplySearchResult(
          candidate: LocalSearchResult.empty(
            queryRevision: 5,
            snapshotRevision: 1,
          ),
          currentQueryRevision: 3,
          currentSnapshotRevision: 2,
        ),
        isFalse,
      );
    });

    test('handles repeatable 100-note mixed corpus cleanly', () {
      final corpus = <LocalNoteRecord>[
        for (var i = 0; i < 100; i++)
          _note(
            id: 'c-${i.toString().padLeft(3, '0')}',
            kind: i % 3 == 0 ? NoteKind.todo : NoteKind.text,
            title: 'Corpus note $i ${i % 5 == 0 ? "#alpha" : "#beta"}',
            body: 'Paragraph ' * 40 + (i % 7 == 0 ? ' #workshop' : ''),
            items: i % 3 == 0
                ? <LocalTodoItem>[
                    for (var j = 0; j < 10; j++)
                      LocalTodoItem(text: 'Task $j #item$j', done: j.isEven),
                  ]
                : const <LocalTodoItem>[],
            pinned: i % 10 == 0,
            important: i % 4 == 0,
          ),
      ];
      final snap = LocalNotesSnapshot(corpus);
      final buildSw = Stopwatch()..start();
      final index = LocalWorkspaceSearchIndex.fromSnapshot(
        snap,
        snapshotRevision: 1,
      );
      buildSw.stop();
      final querySw = Stopwatch()..start();
      final res = index.evaluate(
        const LocalSearchQuery(
          text: '#work',
          filter: LocalNoteFilter.all,
        ),
      );
      querySw.stop();
      expect(res.items.length, greaterThan(0));
      // Record timing for handoff evidence without asserting fragile CI limits.
      // ignore: avoid_print
      print(
        'C42_CORPUS_100 build_us=${buildSw.elapsedMicroseconds} query_us=${querySw.elapsedMicroseconds} matches=${res.items.length}',
      );
    });
  });

  group('Search & filter widget flows (C42)', () {
    testWidgets(
        'filters, reset, zero writes, draft preservation across resize, and keyboard focus safety',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final store = _FakeSearchStore(<LocalNoteRecord>[
        _note(
          id: 't1',
          title: 'Alpha spec',
          body: 'Detailed notes #work',
          pinned: true,
        ),
        _note(
          id: 't2',
          kind: NoteKind.todo,
          title: 'Packing',
          items: const <LocalTodoItem>[
            LocalTodoItem(text: 'USB cable #travel', done: false),
          ],
          important: true,
        ),
        _note(id: 'lock1', title: 'SECRET', body: '#work', locked: true),
      ]);

      await tester.pumpWidget(
        LocalWorkspaceApp(storeFactory: () async => store),
      );
      await tester.pumpAndSettle();

      // Open Alpha spec and leave an unsaved draft.
      await tester.tap(find.text('Alpha spec'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Body'),
        'Unsaved draft stays alive',
      );

      await tester.tap(find.byTooltip('Browse notes'));
      await tester.pumpAndSettle();
      // Filter by #work -> hides Packing & lock1, keeps unsaved draft intact.
      await tester.enterText(
        find.widgetWithText(TextField, 'Search notes'),
        '#work',
      );
      await tester.pumpAndSettle();
      expect(find.text('RESULTS (1)'), findsOneWidget);
      expect(find.text('Packing'), findsNothing);
      expect(find.text('Locked note'), findsNothing);
      expect(find.text('Unsaved draft stays alive'), findsOneWidget);

      // Resize wide -> narrow -> wide with active filter keeps unsaved draft.
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();
      expect(find.text('Unsaved draft stays alive'), findsOneWidget);
      tester.view.physicalSize = const Size(1280, 800);
      await tester.pumpAndSettle();
      expect(find.text('Unsaved draft stays alive'), findsOneWidget);

      // Switch to To-dos while #work is active -> No matching notes + Reset button.
      await tester.tap(find.widgetWithText(ChoiceChip, 'To-dos'));
      await tester.pumpAndSettle();
      expect(find.text('No matching notes.'), findsOneWidget);
      expect(find.text('Reset search and filters'), findsOneWidget);

      // Escape closes dirty draft -> Discard -> focus returns safely to search field.
      await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ElevatedButton, 'Discard'));
      await tester.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'c42-search');

      // ArrowDown / Home / End inside search field do not steal focus to cards.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.end);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'c42-search');

      // Reset restores all rows; zero writes performed by search/filters.
      await tester.ensureVisible(find.text('Reset search and filters'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reset search and filters'));
      await tester.pumpAndSettle();
      expect(find.text('NOTES (3)'), findsOneWidget);
      expect(store.writeCalls, 0);
      expect(store.deleteCalls, 0);

      // External update + Refresh reflects updated result immediately.
      store.records['t2'] = _note(
        id: 't2',
        kind: NoteKind.todo,
        title: 'Packing updated #work',
        items: const <LocalTodoItem>[
          LocalTodoItem(text: 'USB cable', done: false),
        ],
        important: true,
        updatedAt: '2026-12-27T02:00:00.000Z',
      );
      await tester.tap(find.widgetWithText(OutlinedButton, 'Refresh'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Search notes'),
        '#work',
      );
      await tester.pumpAndSettle();
      expect(find.text('RESULTS (2)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'narrow 360px at 1.6x text scale renders search & filters without overflow',
        (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
      });

      final store = _FakeSearchStore(<LocalNoteRecord>[
        _note(id: '1', title: 'Short memo', body: 'ok #work'),
      ]);
      await tester.pumpWidget(
        LocalWorkspaceApp(storeFactory: () async => store),
      );
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, 'Search notes'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'All'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'Notes'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'To-dos'), findsOneWidget);
      expect(find.byType(FilterChip), findsNothing);
      await tester.ensureVisible(find.byTooltip('Filter notes'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Filter notes').hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('Filter notes'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(FilterChip, 'Pinned'), findsOneWidget);
      expect(find.widgetWithText(FilterChip, 'Important'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    test(
        'rich-document:v2 projection indexes prose/checklist/tags without raw JSON/base64',
        () {
      const tinyJpeg =
          '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q==';
      final mixedBody = jsonEncode(<String, Object>{
        'v': 2,
        'tags': <String>['Alpha'],
        'blocks': <Map<String, Object>>[
          <String, Object>{
            'text': 'Visible prose #inlineTag',
            'checklist': false,
            'done': false,
            'styles': <List<int>>[
              <int>[0, 7, LocalNoteTextStyle.bold],
            ],
          },
          <String, Object>{
            'text': 'Pack charger',
            'checklist': true,
            'done': true,
            'styles': <Object>[],
          },
          <String, Object>{
            'text': '',
            'checklist': false,
            'done': false,
            'styles': <Object>[],
            'image': tinyJpeg,
          },
        ],
      });
      final mixedRec = _note(
        id: 'mixed-1',
        title: 'Mixed demo',
        body: mixedBody,
        items: const <LocalTodoItem>[
          LocalTodoItem(text: kLocalRichFormatMarker),
        ],
      );
      final badFuture = _note(
        id: 'future-v3',
        title: 'Future secret',
        body: '{"v":3,"tags":["hidden"],"blocks":[]}',
        items: const <LocalTodoItem>[
          LocalTodoItem(text: 'atomic-notes:rich-document:v3'),
        ],
        unsupported: true,
      );
      final idx = LocalWorkspaceSearchIndex.fromSnapshot(
        LocalNotesSnapshot(<LocalNoteRecord>[mixedRec, badFuture]),
        snapshotRevision: 1,
      );

      // Explicit tag, inline hashtag, prose, and checklist all match.
      for (final q in <String>['#alpha', '#inlin', 'visible', 'charger']) {
        expect(
          idx
              .evaluate(LocalSearchQuery(text: q, queryRevision: 1))
              .items
              .map((r) => r.id),
          <String>['mixed-1'],
          reason: 'Expected mixed-1 for query $q',
        );
      }
      // Raw JSON keys, markers, base64, placeholder "[Image]", and malformed v3 never match.
      for (final q in <String>[
        'checklist',
        'styles',
        'blocks',
        'rich-document',
        '/9j/4aaq',
        '[image]',
        'hidden',
        'future',
      ]) {
        expect(
          idx.evaluate(LocalSearchQuery(text: q, queryRevision: 2)).items,
          isEmpty,
          reason: 'Must not match raw/protected token $q',
        );
      }
      // Mixed matches both Notes and To-dos filters; malformed v3 matches neither.
      expect(
        idx
            .evaluate(const LocalSearchQuery(filter: LocalNoteFilter.notes))
            .items
            .map((r) => r.id),
        <String>['mixed-1'],
      );
      expect(
        idx
            .evaluate(const LocalSearchQuery(filter: LocalNoteFilter.todos))
            .items
            .map((r) => r.id),
        <String>['mixed-1'],
      );
    });

    test(
        'R5 explicit emoji and combining Unicode tags match displayed label with active filters without weakening inline boundaries',
        () {
      final rocketBody = jsonEncode(<String, Object>{
        'v': 2,
        'tags': <String>['🚀', 'किं', 'e\u0301'],
        'blocks': <Map<String, Object>>[
          <String, Object>{
            'text': 'Launch notes',
            'checklist': false,
            'done': false,
            'styles': <Object>[],
          },
          <String, Object>{
            'text': 'Verify deck',
            'checklist': true,
            'done': false,
            'styles': <Object>[],
          },
        ],
      });
      final rocketNote = _note(
        id: 'explicit-emoji',
        title: 'Release',
        body: rocketBody,
        items: const <LocalTodoItem>[
          LocalTodoItem(text: kLocalRichFormatMarker),
        ],
        pinned: true,
        important: true,
      );
      final proseEmojiOnly = _note(
        id: 'prose-emoji',
        title: 'No tag',
        body: 'Just a 🚀 and https://example.test/#🚀 in prose #!',
      );
      final idx = LocalWorkspaceSearchIndex.fromSnapshot(
        LocalNotesSnapshot(<LocalNoteRecord>[rocketNote, proseEmojiOnly]),
        snapshotRevision: 1,
      );

      for (final q in <String>['#🚀', '#किं', '#e\u0301']) {
        expect(
          idx
              .evaluate(
                LocalSearchQuery(
                  text: q,
                  filter: LocalNoteFilter.todos,
                  pinnedOnly: true,
                  importantOnly: true,
                ),
              )
              .items
              .map((r) => r.id),
          <String>['explicit-emoji'],
          reason: 'Expected explicit-emoji for $q',
        );
        expect(
          idx
              .evaluate(
                LocalSearchQuery(text: q, filter: LocalNoteFilter.notes),
              )
              .items
              .map((r) => r.id),
          <String>['explicit-emoji'],
        );
      }

      // Inline boundaries and bare/invalid hashtags remain excluded.
      for (final bad in <String>['#', '##', '#!', '#🔥']) {
        expect(
          idx.evaluate(LocalSearchQuery(text: bad)).items,
          isEmpty,
          reason: 'Expected zero matches for $bad',
        );
      }
    });
  });
}
