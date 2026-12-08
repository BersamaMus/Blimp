import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// On Windows, settings are kept in one JSON file. If the PC loses power or
/// crashes while it's being saved, it can be left empty or full of zeros, and
/// from then on every attempt to read settings fails, so Blimp never gets as
/// far as looking for music and loads forever. This checks the file before
/// anything reads it and, if it can't be read, puts it aside as
/// `shared_preferences.json.broken` (kept in case it can be recovered), so
/// Blimp starts with its default settings instead.
///
/// Android keeps settings its own way, which doesn't break like this.
Future<void> repairSettingsFile() async {
  if (!Platform.isWindows) return;
  try {
    final dir = await getApplicationSupportDirectory();
    await setAsideIfBroken(File('${dir.path}/shared_preferences.json'));
  } on Object {
    // Couldn't check: carry on, as before this check existed.
  }
}

/// Renames [file] to end in `.broken` if it isn't a readable settings file,
/// and says whether it did. An earlier broken copy is kept: this one gets the
/// time added to its name.
@visibleForTesting
Future<bool> setAsideIfBroken(File file) async {
  if (!await file.exists()) return false;
  try {
    if (json.decode(await file.readAsString()) is Map) return false;
  } on Exception {
    // Not text, or not JSON: broken.
  }
  var aside = File('${file.path}.broken');
  if (await aside.exists()) aside = File('${file.path}.broken-${DateTime.now().millisecondsSinceEpoch}');
  await file.rename(aside.path);
  return true;
}
