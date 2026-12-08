import 'dart:io';

import 'package:blimp/services/settings_repair.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  late File file;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('blimp_settings_');
    file = File('${dir.path}/shared_preferences.json');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  test('leaves readable settings alone', () async {
    file.writeAsStringSync('{"flutter.volume":0.5}');
    expect(await setAsideIfBroken(file), isFalse);
    expect(file.readAsStringSync(), '{"flutter.volume":0.5}');
  });

  test('does nothing when there are no settings yet', () async {
    expect(await setAsideIfBroken(file), isFalse);
    expect(dir.listSync(), isEmpty);
  });

  test('puts aside a file left full of zeros by a crash mid-save', () async {
    file.writeAsBytesSync(List.filled(4096, 0));
    expect(await setAsideIfBroken(file), isTrue);
    expect(file.existsSync(), isFalse);
    expect(File('${file.path}.broken').lengthSync(), 4096);
  });

  test('puts aside empty, cut-off and non-text files', () async {
    for (final bytes in [
      <int>[],
      '{"flutter.volume":0.'.codeUnits,
      [0xff, 0xfe, 0x00, 0xc3],
    ]) {
      file.writeAsBytesSync(bytes);
      expect(await setAsideIfBroken(file), isTrue);
      expect(file.existsSync(), isFalse);
    }
  });

  test('keeps an earlier broken copy', () async {
    File('${file.path}.broken').writeAsStringSync('older');
    file.writeAsStringSync('garbage');
    expect(await setAsideIfBroken(file), isTrue);
    expect(File('${file.path}.broken').readAsStringSync(), 'older');
    expect(dir.listSync().length, 2);
  });
}
