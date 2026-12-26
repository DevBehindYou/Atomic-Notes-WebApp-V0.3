import 'local_notes_store.dart';

Future<LocalNotesStore> openLocalNotesStore() async {
  throw const LocalStoreException(LocalStoreFailure.unavailable);
}
