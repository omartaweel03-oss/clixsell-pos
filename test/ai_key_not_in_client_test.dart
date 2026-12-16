// The Gemini API key lives on the store server only. The phone APK and the desktop app talk to the store
// server; they must never contain the Gemini endpoint, the key header or anything that looks like a key.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Iterable<File> _sources(String dir, Set<String> exts) sync* {
  final d = Directory(dir);
  if (!d.existsSync()) return;
  for (final e in d.listSync(recursive: true)) {
    if (e is File && exts.any(e.path.endsWith) && !e.path.contains('${Platform.pathSeparator}build${Platform.pathSeparator}')) {
      yield e;
    }
  }
}

void main() {
  test('client code (Flutter lib/, Android project) never calls Gemini or holds a Google API key', () {
    final files = [
      ..._sources('lib', {'.dart'}),
      ..._sources('android', {'.kts', '.gradle', '.xml', '.kt', '.java', '.properties'}),
      ..._sources('windows/runner', {'.cpp', '.h', '.rc'}),
    ];
    expect(files, isNotEmpty);
    final keyLike = RegExp(r'AIza[0-9A-Za-z_\-]{30,}');
    for (final f in files) {
      final s = f.readAsStringSync();
      expect(s.contains('generativelanguage.googleapis.com'), isFalse, reason: '${f.path} calls Gemini directly');
      expect(s.toLowerCase().contains('x-goog-api-key'), isFalse, reason: '${f.path} sends a Google key header');
      expect(keyLike.hasMatch(s), isFalse, reason: '${f.path} contains something that looks like a Google API key');
      expect(s.contains('GEMINI_API_KEY'), isFalse, reason: '${f.path} reads a Gemini key');
    }
  });

  test('the phone uses the store server endpoint for photo identification', () {
    final hits = _sources('lib', {'.dart'}).where((f) => f.readAsStringSync().contains('/ai/identify'));
    expect(hits, isNotEmpty);
  });
}
