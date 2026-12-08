import 'dart:io';

import 'package:blimp/services/safe_write.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  late File file;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('blimp_safe_write_');
    file = File('${dir.path}/saved.json');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  test('makes the file, leaving nothing beside it', () async {
    await writeSafely(file, [1, 2, 3]);
    expect(file.readAsBytesSync(), [1, 2, 3]);
    expect(dir.listSync(), hasLength(1));
  });

  test('replaces a file that was there, shorter or longer', () async {
    file.writeAsStringSync('a much longer old file');
    await writeStringSafely(file, 'new');
    expect(file.readAsStringSync(), 'new');
    writeStringSafelySync(file, 'newer and longer than before');
    expect(file.readAsStringSync(), 'newer and longer than before');
    expect(dir.listSync(), hasLength(1));
  });

  test('saves text as UTF-8', () async {
    await writeStringSafely(file, 'Sigur Rós – Ágætis byrjun');
    expect(file.readAsStringSync(), 'Sigur Rós – Ágætis byrjun');
  });

  test('saves of the same file at once all finish whole', () async {
    await Future.wait([for (var i = 0; i < 20; i++) writeStringSafely(file, '$i' * 1000)]);
    expect(file.readAsStringSync(), matches(RegExp(r'^(\d+)\1*$')));
    expect(dir.listSync(), hasLength(1));
  });

  test('leaves the old file as it was when the new one cannot be saved', () async {
    file.writeAsStringSync('old');
    final missing = File('${dir.path}/no such folder/saved.json');
    await expectLater(writeStringSafely(missing, 'new'), throwsA(isA<FileSystemException>()));
    expect(file.readAsStringSync(), 'old');
    expect(dir.listSync(), hasLength(1));
  });

  test('can be given where to make the new file, which goes once it is swapped in', () async {
    final temp = File('${file.path}.blimp-saving');
    await writeSafely(file, [7], temp: temp);
    expect(file.readAsBytesSync(), [7]);
    expect(temp.existsSync(), isFalse);
  });

  test('clears old leftovers, in folders too, and leaves the rest', () async {
    final old = DateTime.now().subtract(const Duration(hours: 2));
    final nested = Directory('${dir.path}/waveforms')..createSync();
    final oldTop = File('${dir.path}/saved.json.1-0.tmp')..writeAsStringSync('x');
    final oldNested = File('${nested.path}/12_200.1-3.tmp')..writeAsStringSync('x');
    oldTop.setLastModifiedSync(old);
    oldNested.setLastModifiedSync(old);
    // A save still going on.
    final fresh = File('${dir.path}/other.json.1-4.tmp')..writeAsStringSync('x');
    // Not a leftover, however old.
    final kept = File('${nested.path}/12_200')..writeAsStringSync('x');
    kept.setLastModifiedSync(old);

    await removeLeftovers(dir);

    expect(oldTop.existsSync(), isFalse);
    expect(oldNested.existsSync(), isFalse);
    expect(fresh.existsSync(), isTrue);
    expect(kept.existsSync(), isTrue);
  });
}
