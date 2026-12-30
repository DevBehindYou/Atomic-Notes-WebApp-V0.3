import 'package:atomic_notes_webapp/platform/local_workspace_search.dart';

void main() {
  for (var i = 0; i < 8; i++) {
    extractInlineHashtags(['warmup #work']);
  }
  for (final size in [2000, 4000, 8000, 16000]) {
    final field = '${'a' * size} #work';
    final runs = <int>[];
    for (var i = 0; i < 3; i++) {
      final watch = Stopwatch()..start();
      final tags = extractInlineHashtags([field]);
      watch.stop();
      if (tags.length != 1 || !tags.contains('work')) {
        throw StateError('Expected one real tag');
      }
      runs.add(watch.elapsedMicroseconds);
    }
    runs.sort();
    print('$size-character word median_us=${runs[1]} samples_us=$runs');
  }
}
