# Changes made for Blimp

This is shared_preferences_windows 2.4.1 (BSD licence, see LICENSE), the part
of shared_preferences that keeps settings on Windows, in
`shared_preferences.json` in the app support folder. It's copied in to change
how that file is saved. The app's `pubspec.yaml` swaps it in with
`dependency_overrides`. The lines marked "Blimp" are the changes:

- Settings were saved by writing over the file itself. If the PC crashed or
  lost power partway, the file could be left empty or full of zeros, and every
  setting, favourite, playlist and the play history were lost; Blimp then
  couldn't read its settings at all and loaded forever. Now they're written to
  `shared_preferences.json.tmp`, flushed to disk, and swapped in with a rename,
  so the file always holds either the old settings or the new ones
  (`_writePreferences` in `lib/shared_preferences_windows.dart`). Windows
  won't swap a file in while something else has it open for a moment
  (antivirus, the search indexer), so the swap is tried up to six times,
  waiting a little longer each time.

- Two tests for this at the end of
  `test/legacy_shared_preferences_windows_test.dart`. Run them with
  `flutter test` in this folder.

Blimp also checks the file at startup and puts aside one it can't read
(`lib/services/settings_repair.dart`), for files damaged before this change.

The example app isn't copied.
