import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Saving a file by writing over it means a crash or power cut midway can
/// leave it cut short, empty or full of zeros. These write a new file beside
/// it, make sure it's on the disk, then swap it in, which happens all at once:
/// afterwards the file is either the old one or the new one, never half.
///
/// A crash can leave the new file behind, ending in `.tmp`. It does no harm,
/// and [removeLeftovers] clears old ones from the app's own folders.

var _count = 0;

/// A file of its own to write into, so two saves of the same file at once
/// don't write into each other.
File _tempFor(File file) => File('${file.path}.$pid-${_count++}.tmp');

/// Windows won't swap a file in while something else has it open for a
/// moment (another save of it, antivirus, the search indexer), so it's tried
/// again a few times, waiting a little longer each time.
const _attempts = 6;
const _wait = Duration(milliseconds: 20);

/// Saves [bytes] as [file]; see above. [temp] is where the new file is made,
/// for a folder that isn't the app's own, where a leftover should be one
/// file the next save replaces rather than one more each time.
Future<void> writeSafely(File file, List<int> bytes, {File? temp}) async {
  temp ??= _tempFor(file);
  try {
    await temp.writeAsBytes(bytes, flush: true);
    for (var attempt = 1; ; attempt++) {
      try {
        await temp.rename(file.path);
        return;
      } on FileSystemException {
        if (attempt == _attempts) rethrow;
        await Future<void>.delayed(_wait * attempt);
      }
    }
  } on Object {
    await _tryDelete(temp);
    rethrow;
  }
}

/// [writeSafely] for text, saved as UTF-8.
Future<void> writeStringSafely(File file, String text) => writeSafely(file, utf8.encode(text));

/// [writeStringSafely], for code that can't wait.
void writeStringSafelySync(File file, String text) {
  final temp = _tempFor(file);
  try {
    temp.writeAsStringSync(text, flush: true);
    for (var attempt = 1; ; attempt++) {
      try {
        temp.renameSync(file.path);
        return;
      } on FileSystemException {
        if (attempt == _attempts) rethrow;
        sleep(_wait * attempt);
      }
    }
  } on Object {
    try {
      temp.deleteSync();
    } on FileSystemException {
      // Never made.
    }
    rethrow;
  }
}

/// Removes `.tmp` files left in [dir] and the folders in it by saves a
/// crash cut off. Only ones over an hour old, so saves under way are left be.
Future<void> removeLeftovers(Directory dir) async {
  final cutoff = DateTime.now().subtract(const Duration(hours: 1));
  try {
    await for (final entry in dir.list(recursive: true, followLinks: false)) {
      if (entry is File && entry.path.endsWith('.tmp') && (await entry.lastModified()).isBefore(cutoff)) {
        await _tryDelete(entry);
      }
    }
  } on FileSystemException {
    // A folder that can't be looked in: tried again next launch.
  }
}

/// [removeLeftovers] for the app's own folders, where its saves go.
Future<void> removeAppLeftovers() async {
  try {
    await removeLeftovers(await getApplicationSupportDirectory());
    await removeLeftovers(await getApplicationCacheDirectory());
  } on Object {
    // No folders to look in (as in tests): nothing to clear.
  }
}

Future<void> _tryDelete(File file) async {
  try {
    await file.delete();
  } on FileSystemException {
    // Never made.
  }
}
