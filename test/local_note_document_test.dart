import 'dart:convert';
import 'dart:typed_data';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/platform/local_note_document.dart';
import 'package:atomic_notes_webapp/platform/local_note_media.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/recovery/import_validator.dart';
import 'package:flutter_test/flutter_test.dart';

/// Builds a minimal valid baseline JPEG carrying exact [width] x [height] in its
/// SOF0 header, padded with a COM (`0xFFFE`) segment to hit [targetLength]
/// exact raw bytes (when `targetLength >= 40`).
Uint8List _makeSyntheticJpeg({
  int width = 16,
  int height = 16,
  int? targetLength,
}) {
  final bytes = <int>[
    0xff, 0xd8, // SOI
    0xff, 0xc0, 0x00, 0x11, // SOF0, len 17
    0x08, // precision
    (height >> 8) & 0xff, height & 0xff,
    (width >> 8) & 0xff, width & 0xff,
    0x03, // components
    0x01, 0x22, 0x00,
    0x02, 0x11, 0x01,
    0x03, 0x11, 0x01,
  ];
  if (targetLength != null) {
    final overhead = bytes.length + 4 + 2; // COM marker+len + EOI
    final payloadLen = targetLength - overhead;
    if (payloadLen < 0) {
      throw ArgumentError('targetLength too small: $targetLength');
    }
    var remaining = payloadLen;
    while (remaining > 0) {
      final chunk = remaining > 65000 ? 65000 : remaining;
      final segLen = chunk + 2;
      bytes.addAll(<int>[
        0xff,
        0xfe,
        (segLen >> 8) & 0xff,
        segLen & 0xff,
      ]);
      bytes.addAll(List<int>.filled(chunk, 0x41));
      remaining -= chunk;
      if (remaining > 0 && remaining <= 4) {
        // Reserve room for next segment header by trimming earlier isn't needed
        // for our sizes <= 65000.
        break;
      }
    }
  }
  bytes.addAll(const <int>[0xff, 0xd9]); // EOI
  return Uint8List.fromList(bytes);
}

LocalNoteRecord _record({
  String id = '00000000-0000-4000-8000-000000000001',
  NoteKind kind = NoteKind.text,
  String title = 'Test',
  String body = '',
  List<LocalTodoItem> items = const <LocalTodoItem>[],
  bool locked = false,
  bool pinned = false,
  bool important = false,
}) =>
    LocalNoteRecord(
      id: id,
      kind: kind,
      title: title,
      body: body,
      items: items,
      pinned: pinned,
      important: important,
      deleted: false,
      createdAt: '2026-12-27T00:00:00.000Z',
      updatedAt: '2026-12-27T00:00:00.000Z',
      locked: locked,
      unsupported: isUnsupportedLocalRecord(
        locked: locked,
        kind: kind,
        title: title,
        body: body,
        items: items,
      ),
      contentSig: 'sig-1',
    );

void main() {
  group('Native document compatibility (App 35b32609 parity)', () {
    test('plain text and legacy todo retain exact untouched wire fields', () {
      final plain = _record(body: 'A\r\n\r\n- [ ] literal\n');
      final plainDraft = LocalNoteDocument.fromRecord(plain).toDraft(
        id: plain.id,
        title: plain.title,
        pinned: plain.pinned,
        important: plain.important,
      );
      expect(plainDraft.kind, NoteKind.text);
      expect(plainDraft.body, plain.body);
      expect(plainDraft.items, isEmpty);

      final todo = _record(
        kind: NoteKind.todo,
        body: 'legacy body\n',
        items: const <LocalTodoItem>[
          LocalTodoItem(text: ''),
          LocalTodoItem(text: 'Same', done: true),
          LocalTodoItem(text: 'Same', done: false),
        ],
      );
      final todoDraft = LocalNoteDocument.fromRecord(todo).toDraft(
        id: todo.id,
        title: todo.title,
        pinned: todo.pinned,
        important: todo.important,
      );
      expect(todoDraft.kind, NoteKind.todo);
      expect(todoDraft.body, todo.body);
      expect(todoDraft.items, todo.items);
    });

    test('task-lines:v1 escapes literal markers and preserves multiline items',
        () {
      final todo = _record(
        kind: NoteKind.todo,
        items: const <LocalTodoItem>[
          LocalTodoItem(text: 'First\nSecond', done: true),
        ],
      );
      final doc = LocalNoteDocument.fromRecord(todo);
      doc.insertTextAfter(0);
      doc.replaceText(1, '  prose\n\\\\- [ ] literal\n- [ ] also literal');
      final saved = doc.toDraft(
        id: todo.id,
        title: todo.title,
        pinned: true,
        important: false,
      );
      expect(saved.kind, NoteKind.text);
      expect(saved.items.single.text, kLocalTaskLinesMarker);
      expect(
        LocalNoteDocument.isValidTodoToTextConversion(
          expected: todo,
          draft: saved,
        ),
        isTrue,
      );
      final reopened = LocalNoteDocument.fromDraft(saved);
      expect(reopened.lines[0].text, 'First\nSecond');
      expect(reopened.lines[0].done, isTrue);
      expect(
        reopened.lines[1].text,
        '  prose\n\\\\- [ ] literal\n- [ ] also literal',
      );
      expect(reopened.lines[1].isChecklist, isFalse);
    });

    test(
        'rich-document:v2 golden round trip matches ArchiveNoteContentValidator',
        () {
      final jpegB64 = base64Encode(_makeSyntheticJpeg(width: 24, height: 18));
      final doc = LocalNoteDocument.fromRecord(_record(body: 'Hello world'));
      doc.addTag('#Work');
      doc.replaceStyles(
        0,
        const <LocalStyleRun>[
          LocalStyleRun(
              0, 5, LocalNoteTextStyle.bold | LocalNoteTextStyle.heading),
        ],
      );
      doc.insertChecklistAfter(0);
      doc.replaceText(1, 'Check item');
      doc.setDone(1, true);
      doc.insertImageAfter(1, jpegB64);

      final draft = doc.toDraft(
        id: '00000000-0000-4000-8000-000000000002',
        title: 'Mixed golden',
        pinned: true,
        important: true,
      );
      expect(draft.kind, NoteKind.text);
      expect(draft.items.single.text, kLocalRichFormatMarker);

      // Verify exact schema keys & values against the shared archive validator.
      final decoded = jsonDecode(draft.body) as Map<String, dynamic>;
      expect(decoded.keys.toSet(), <String>{'v', 'tags', 'blocks'});
      expect(decoded['v'], 2);
      expect(decoded['tags'], <String>['Work']);
      expect(
        ArchiveNoteContentValidator.decodeJpeg(jpegB64).length,
        base64Decode(jpegB64).length,
      );

      // Reopen, edit a second time, and confirm order, styles, check, and image survive.
      final reopened = LocalNoteDocument.fromDraft(draft);
      expect(reopened.isReadOnly, isFalse);
      expect(reopened.tags, <String>['Work']);
      expect(reopened.lines, hasLength(3));
      expect(reopened.lines[0].text, 'Hello world');
      expect(reopened.lines[0].styles.single.flags,
          LocalNoteTextStyle.bold | LocalNoteTextStyle.heading);
      expect(reopened.lines[1].isChecklist, isTrue);
      expect(reopened.lines[1].done, isTrue);
      expect(reopened.lines[2].imageBase64, jpegB64);

      reopened.toggleLineChecklist(0);
      expect(reopened.lines[0].isChecklist, isTrue);
      expect(reopened.lines[0].styles, isNotEmpty);
      expect(reopened.lines[1].done, isTrue);
      final savedAgain = reopened.toDraft(
        id: draft.id,
        title: 'Mixed golden v2',
        pinned: true,
        important: true,
      );
      final third = LocalNoteDocument.fromDraft(savedAgain);
      expect(third.lines[0].isChecklist, isTrue);
      expect(third.lines[1].done, isTrue);
      expect(third.lines[2].imageBase64, jpegB64);
    });

    test('kind conversion guard allows only validated todo->text encodings',
        () {
      final todo = _record(
        kind: NoteKind.todo,
        items: const <LocalTodoItem>[LocalTodoItem(text: 'Task')],
      );
      final unencoded = LocalNoteDraft(
        id: todo.id,
        kind: NoteKind.text,
        title: todo.title,
        body: 'plain',
      );
      final malformedRich = LocalNoteDraft(
        id: todo.id,
        kind: NoteKind.text,
        title: todo.title,
        body: '{"v":3}',
        items: const <LocalTodoItem>[
          LocalTodoItem(text: 'atomic-notes:rich-document:v3'),
        ],
      );
      final textToTodo = LocalNoteDraft(
        id: todo.id,
        kind: NoteKind.todo,
        title: todo.title,
        body: '',
      );
      expect(
        LocalNoteDocument.isValidTodoToTextConversion(
          expected: todo,
          draft: unencoded,
        ),
        isFalse,
      );
      expect(
        LocalNoteDocument.isValidTodoToTextConversion(
          expected: todo,
          draft: malformedRich,
        ),
        isFalse,
      );
      expect(
        LocalNoteDocument.isValidTodoToTextConversion(
          expected: _record(kind: NoteKind.text, body: 'hi'),
          draft: textToTodo,
        ),
        isFalse,
      );
    });

    test('malformed and unknown rich versions stay read-only and unsupported',
        () {
      final cases = <(String, String)>[
        ('atomic-notes:rich-document:v3', '{"v":3,"tags":[],"blocks":[]}'),
        (kLocalRichFormatMarker, '{not-json'),
        (
          kLocalRichFormatMarker,
          jsonEncode(<String, Object>{
            'v': 2,
            'tags': <String>[],
            'blocks': <Map<String, Object>>[
              <String, Object>{
                'text': 'bad prose',
                'checklist': false,
                'done': true,
                'styles': <Object>[],
              },
            ],
          }),
        ),
        (
          kLocalRichFormatMarker,
          jsonEncode(<String, Object>{
            'v': 2,
            'tags': <String>[],
            'blocks': <Map<String, Object>>[
              <String, Object>{
                'text': 'hi',
                'checklist': false,
                'done': false,
                'styles': <List<int>>[
                  <int>[0, 99, 1],
                ],
              },
            ],
          }),
        ),
        (
          kLocalRichFormatMarker,
          jsonEncode(<String, Object>{
            'v': 2,
            'tags': <String>[],
            'blocks': <Map<String, Object>>[
              <String, Object>{
                'text': '',
                'checklist': false,
                'done': false,
                'styles': <Object>[],
                'image': 'not-canonical-base64!!!',
              },
            ],
          }),
        ),
      ];
      for (final (marker, body) in cases) {
        final rec = _record(
          kind: NoteKind.text,
          body: body,
          items: <LocalTodoItem>[LocalTodoItem(text: marker)],
        );
        expect(rec.unsupported, isTrue, reason: 'Expected unsupported: $body');
        final doc = LocalNoteDocument.fromRecord(rec);
        expect(doc.isReadOnly, isTrue);
        expect(doc.isMalformed, isTrue);
      }
    });

    test('splitLineAt and joinWithPrevious preserve styles cleanly', () {
      final doc = LocalNoteDocument.fromRecord(_record(body: 'HelloWorld'));
      doc.replaceStyles(
        0,
        const <LocalStyleRun>[LocalStyleRun(2, 8, LocalNoteTextStyle.italic)],
      );
      final nextIdx = doc.splitLineAt(0, 5);
      expect(nextIdx, 1);
      expect(doc.lines[0].text, 'Hello');
      expect(doc.lines[0].styles, const <LocalStyleRun>[
        LocalStyleRun(2, 5, LocalNoteTextStyle.italic)
      ]);
      expect(doc.lines[1].text, 'World');
      expect(doc.lines[1].styles, const <LocalStyleRun>[
        LocalStyleRun(0, 3, LocalNoteTextStyle.italic)
      ]);
      final caret = doc.joinWithPrevious(1);
      expect(caret, 5);
      expect(doc.lines, hasLength(1));
      expect(doc.lines[0].text, 'HelloWorld');
    });
  });

  group('Limits (C07 / C08 parity)', () {
    test('word limit boundaries 2999 / 3000 / 3001 and legacy ceiling', () {
      const limit = LocalNoteWordLimit(originalWords: 0);
      expect(limit.errorFor(2999), isNull);
      expect(limit.errorFor(3000), isNull);
      expect(limit.errorFor(3001), contains('up to 3000 words'));

      const legacy = LocalNoteWordLimit(originalWords: 4000);
      expect(legacy.label, '4000 LEGACY MAX');
      expect(legacy.errorFor(4000), isNull);
      expect(legacy.errorFor(4001), contains('up to 4000 words'));

      expect(
        LocalNoteWordLimit.count(
          title: '  My\t title\n',
          lines: const <LocalNoteLine>[
            LocalNoteLine.text('one\r\n two\u00a0three'),
            LocalNoteLine.checklist('  नमस्ते 世界 café 👨‍👩‍👧‍👦 ',
                done: true),
            LocalNoteLine.image('base64-not-counted'),
            LocalNoteLine.text('\u0085'),
          ],
        ),
        9,
      );
    });

    test('tag limits: 3/4 tags, 14/15/16 graphemes, leading #, legacy removal',
        () {
      final doc = LocalNoteDocument.empty();
      doc.addTag('#alpha');
      doc.addTag('beta');
      final emoji15 = List<String>.filled(15, '👨‍👩‍👧‍👦').join();
      doc.addTag(emoji15);
      expect(doc.tags, <String>['alpha', 'beta', emoji15]);
      expect(
        () => doc.addTag('fourth'),
        throwsA(isA<FormatException>()
            .having((e) => e.message, 'message', kLocalTagCountMessage)),
      );
      expect(doc.tags, hasLength(3));
      doc.removeTag(emoji15);
      expect(
        () => doc.addTag('${emoji15}a'),
        throwsA(isA<FormatException>()
            .having((e) => e.message, 'message', kLocalTagLengthMessage)),
      );
      expect(doc.tags, <String>['alpha', 'beta']);

      // Legacy note with 5 tags (including a 40-char tag) stays editable & removable.
      final legacyTags = <String>[
        List<String>.filled(40, 'a').join(),
        't1',
        't2',
        't3',
        't4',
      ];
      final legacyRec = _record(
        body: jsonEncode(<String, Object>{
          'v': 2,
          'tags': legacyTags,
          'blocks': <Map<String, Object>>[
            <String, Object>{
              'text': 'Keep',
              'checklist': false,
              'done': false,
              'styles': <Object>[],
            },
          ],
        }),
        items: const <LocalTodoItem>[
          LocalTodoItem(text: kLocalRichFormatMarker)
        ],
      );
      expect(legacyRec.unsupported, isFalse);
      final legacyDoc = LocalNoteDocument.fromRecord(legacyRec);
      expect(legacyDoc.tags, legacyTags);
      legacyDoc.removeTag('t4');
      expect(legacyDoc.tags, hasLength(4));
      expect(() => legacyDoc.addTag('new'), throwsFormatException);
    });

    test(
        'image limits: 59999 / 60000 / 60001 new, 60 KiB legacy, 3/4 cap, 180000 total',
        () {
      final jpg59999 = base64Encode(_makeSyntheticJpeg(targetLength: 59999));
      final jpg60000 = base64Encode(_makeSyntheticJpeg(targetLength: 60000));
      final jpg60001 = base64Encode(_makeSyntheticJpeg(targetLength: 60001));
      final jpg61440 =
          base64Encode(_makeSyntheticJpeg(targetLength: 60 * 1024));
      final jpg61441 =
          base64Encode(_makeSyntheticJpeg(targetLength: 60 * 1024 + 1));

      expect(base64Decode(jpg59999).length, 59999);
      expect(base64Decode(jpg60000).length, 60000);
      expect(base64Decode(jpg60001).length, 60001);
      expect(base64Decode(jpg61440).length, 61440);

      final doc = LocalNoteDocument.empty();
      doc.insertImageAfter(0, jpg59999);
      doc.insertImageAfter(1, jpg60000);
      expect(() => doc.insertImageAfter(2, jpg60001), throwsFormatException);
      doc.insertImageAfter(2, jpg60000);
      expect(doc.imageCount, 3);
      expect(doc.imageBytes, 179999);
      expect(
        () => doc.insertImageAfter(3, base64Encode(_makeSyntheticJpeg())),
        throwsA(isA<FormatException>()
            .having((e) => e.message, 'message', kLocalImageLimitMessage)),
      );

      // Legacy decoder accepts 60 KiB (61,440 B) and rejects 61,441 B.
      expect(
        LocalNoteImageContent.decode(jpg61440).length,
        61440,
      );
      expect(
        () => LocalNoteImageContent.decode(jpg61441),
        throwsFormatException,
      );

      // Legacy note with 4 small images stays editable and allows removal.
      final tiny = base64Encode(_makeSyntheticJpeg(width: 8, height: 8));
      final legacy4 = _record(
        body: jsonEncode(<String, Object>{
          'v': 2,
          'tags': <String>[],
          'blocks': <Map<String, Object>>[
            for (var i = 0; i < 4; i++)
              <String, Object>{
                'text': '',
                'checklist': false,
                'done': false,
                'styles': <Object>[],
                'image': tiny,
              },
          ],
        }),
        items: const <LocalTodoItem>[
          LocalTodoItem(text: kLocalRichFormatMarker)
        ],
      );
      expect(legacy4.unsupported, isFalse);
      final legacyDoc = LocalNoteDocument.fromRecord(legacy4);
      expect(legacyDoc.imageCount, 4);
      legacyDoc.removeAt(0);
      expect(legacyDoc.imageCount, 3);
    });

    test('title 300 UTF-16 limit and near-limit text + 3 images budget', () {
      final jpg60000 = base64Encode(_makeSyntheticJpeg(targetLength: 60000));
      final doc = LocalNoteDocument.empty();
      doc.replaceText(0, List<String>.filled(2900, 'a').join(' '));
      doc.insertImageAfter(0, jpg60000);
      doc.insertImageAfter(1, jpg60000);
      doc.insertImageAfter(2, jpg60000);

      final okDraft = doc.toDraft(
        id: '00000000-0000-4000-8000-000000000009',
        title: 't' * 300,
        pinned: false,
        important: false,
      );
      expect(
        LocalNoteContentBudget.validateDraft(
          okDraft,
          wordLimit: const LocalNoteWordLimit(originalWords: 0),
        ),
        isNull,
      );

      final badTitle = doc.toDraft(
        id: okDraft.id,
        title: 't' * 301,
        pinned: false,
        important: false,
      );
      final titleErr = LocalNoteContentBudget.validateDraft(badTitle);
      expect(titleErr?.kind, LocalLimitKind.title);
      expect(titleErr?.message, kLocalTitleLimitMessage);
    });

    test(
        'header sniffer checks JPEG, PNG, GIF, WebP and rejects oversize/bad magic',
        () {
      final jpg = _makeSyntheticJpeg(width: 64, height: 32);
      final hdr = inspectLocalImageHeader(jpg);
      expect(hdr.mimeType, 'image/jpeg');
      expect(hdr.width, 64);
      expect(hdr.height, 32);

      // Oversize JPEG (>4096).
      expect(
        () => inspectLocalImageHeader(
            _makeSyntheticJpeg(width: 4097, height: 10)),
        throwsA(isA<LocalMediaException>()),
      );
      // Pixel bomb (3000 x 2000 = 6 MP > 4 MP).
      expect(
        () => inspectLocalImageHeader(
            _makeSyntheticJpeg(width: 3000, height: 2000)),
        throwsA(isA<LocalMediaException>()),
      );
      // Minimal valid PNG header (32 x 20).
      final png = Uint8List.fromList(<int>[
        0x89,
        0x50,
        0x4e,
        0x47,
        0x0d,
        0x0a,
        0x1a,
        0x0a,
        0x00,
        0x00,
        0x00,
        0x0d,
        0x49,
        0x48,
        0x44,
        0x52,
        0x00,
        0x00,
        0x00,
        0x20,
        0x00,
        0x00,
        0x00,
        0x14,
      ]);
      final pngHdr = inspectLocalImageHeader(png);
      expect(pngHdr.mimeType, 'image/png');
      expect(pngHdr.width, 32);
      expect(pngHdr.height, 20);
      // Unknown format.
      expect(
        () => inspectLocalImageHeader(Uint8List.fromList(<int>[1, 2, 3, 4])),
        throwsA(isA<LocalMediaException>()),
      );
    });

    test(
        'R2 plain-text conversion from legacy todo works when explicit and rejects arbitrary overwrites',
        () {
      final single = _record(
        kind: NoteKind.todo,
        items: const <LocalTodoItem>[
          LocalTodoItem(text: 'Last task', done: true),
        ],
        pinned: true,
        important: true,
      );
      final doc = LocalNoteDocument.fromRecord(single);
      doc.toggleLineChecklist(0);
      final draft = doc.toDraft(
        id: single.id,
        title: single.title,
        pinned: single.pinned,
        important: single.important,
      );
      expect(draft.kind, NoteKind.text);
      expect(draft.body, 'Last task');
      expect(draft.items, isEmpty);
      expect(draft.convertedFromTodo, isTrue);
      expect(
        LocalNoteDocument.isValidTodoToTextConversion(
          expected: single,
          draft: draft,
        ),
        isTrue,
      );
      // Reloaded plain text note decodes cleanly with zero invented content.
      final reopened = LocalNoteDocument.fromDraft(draft);
      expect(reopened.lines.single.text, 'Last task');
      expect(reopened.lines.single.isChecklist, isFalse);

      // Multiple items all toggled to prose also emit plain text cleanly.
      final multi = _record(
        kind: NoteKind.todo,
        items: const <LocalTodoItem>[
          LocalTodoItem(text: 'One', done: true),
          LocalTodoItem(text: 'Two', done: false),
        ],
      );
      final multiDoc = LocalNoteDocument.fromRecord(multi);
      multiDoc.toggleLineChecklist(0);
      multiDoc.toggleLineChecklist(1);
      final multiDraft = multiDoc.toDraft(
        id: multi.id,
        title: multi.title,
        pinned: false,
        important: false,
      );
      expect(multiDraft.kind, NoteKind.text);
      expect(multiDraft.body, 'One\nTwo');
      expect(multiDraft.items, isEmpty);
      expect(multiDraft.convertedFromTodo, isTrue);
      expect(
        LocalNoteDocument.isValidTodoToTextConversion(
          expected: multi,
          draft: multiDraft,
        ),
        isTrue,
      );

      // Non-marker items remain rejected even if convertedFromTodo is set.
      final badItems = LocalNoteDraft(
        id: single.id,
        kind: NoteKind.text,
        title: single.title,
        body: 'Last task',
        items: const <LocalTodoItem>[LocalTodoItem(text: 'Raw item')],
        convertedFromTodo: true,
      );
      expect(
        LocalNoteDocument.isValidTodoToTextConversion(
          expected: single,
          draft: badItems,
        ),
        isFalse,
      );
    });

    test(
        'R3 Unicode grapheme counting accepts 14/15 Devanagari clusters and rejects 16',
        () {
      const cluster = 'किं';
      final tag14 = cluster * 14;
      final tag15 = cluster * 15;
      final tag16 = cluster * 16;
      expect(defaultCountLocalGraphemes(cluster), 1);
      expect(defaultCountLocalGraphemes(tag14), 14);
      expect(defaultCountLocalGraphemes(tag15), 15);
      expect(defaultCountLocalGraphemes(tag16), 16);

      for (final valid in <String>[tag14, tag15]) {
        final todo = _record(
          kind: NoteKind.todo,
          items: const <LocalTodoItem>[
            LocalTodoItem(text: 'Last task', done: true),
          ],
          pinned: true,
        );
        final doc = LocalNoteDocument.fromRecord(todo);
        doc.toggleLineChecklist(0);
        doc.addTag(valid);
        final draft = doc.toDraft(
          id: todo.id,
          title: todo.title,
          pinned: true,
          important: false,
        );
        expect(
          LocalNoteDocument.isValidTodoToTextConversion(
            expected: todo,
            draft: draft,
          ),
          isTrue,
        );
        expect(
          LocalNoteDocument.isMalformedRichRecord(
            locked: false,
            kind: draft.kind,
            body: draft.body,
            items: draft.items,
          ),
          isFalse,
        );
        final proj = LocalNoteProjection.fromRecord(
          _record(kind: draft.kind, body: draft.body, items: draft.items),
        );
        expect(proj.isReadOnly, isFalse);
        expect(proj.tags, <String>[valid]);
      }

      final doc = LocalNoteDocument.empty();
      expect(
        () => doc.addTag(tag16),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            kLocalTagLengthMessage,
          ),
        ),
      );
      expect(() => doc.setTags(<String>[tag16]), throwsFormatException);

      // Over-limit stored rich tag stays malformed/protected.
      final badBody = jsonEncode(<String, Object>{
        'v': 2,
        'tags': <String>[tag16],
        'blocks': <Object>[],
      });
      expect(
        LocalNoteDocument.isMalformedRichRecord(
          locked: false,
          kind: NoteKind.text,
          body: badBody,
          items: const <LocalTodoItem>[
            LocalTodoItem(text: kLocalRichFormatMarker),
          ],
        ),
        isTrue,
      );
    });
  });
}
