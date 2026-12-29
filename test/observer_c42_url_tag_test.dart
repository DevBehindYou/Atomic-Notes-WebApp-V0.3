import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/platform/local_workspace_search.dart';
import 'package:flutter_test/flutter_test.dart';

LocalNoteRecord record(String id, String body) => LocalNoteRecord(
      id: id,
      kind: NoteKind.text,
      title: '',
      body: body,
      items: const [],
      pinned: false,
      important: false,
      deleted: false,
      createdAt: '2026-12-27T00:00:00.000Z',
      updatedAt: '2026-12-27T00:00:00.000Z',
      locked: false,
      unsupported: false,
      contentSig: id,
    );

void main() {
  test('tag search excludes ordinary links with slash and query fragments', () {
    final index = LocalWorkspaceSearchIndex.fromSnapshot(
      LocalNotesSnapshot([
        record('real-tag', 'Open the sprint (#work), then check the docs.'),
        record('path-fragment', 'https://example.test/guide/#work'),
        record('root-fragment', 'https://example.test/#work'),
        record('query-fragment', 'https://example.test/guide?sort=#work'),
        record('wrapped-fragment', '[guide](https://example.test/guide/#work)'),
        record('existing-control', 'https://example.test/guide#work'),
      ]),
      snapshotRevision: 1,
    );
    final ids = index
        .evaluate(const LocalSearchQuery(text: '#work'))
        .items
        .map((item) => item.id)
        .toList();
    expect(ids, ['real-tag']);
  });
}
