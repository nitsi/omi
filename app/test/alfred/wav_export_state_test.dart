import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:omi/alfred/wav_export_state.dart';

final _now = DateTime.fromMillisecondsSinceEpoch(1800000000 * 1000);

void main() {
  late Directory dir;
  late File file;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('wav_export_state_test');
    file = File('${dir.path}/alfred/wav_export_state.json');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  test('missingFileIsFirstRunNoCutoff', () async {
    final s = await WavExportState.load(file, now: _now);
    expect(s.exported, isEmpty);
    expect(s.intent, isNull);
    expect(s.cutoff, isNull);
    expect(s.retry, isEmpty);
    expect(file.existsSync(), isFalse);
  });

  test('corruptFileSetsPersistedCutoff', () async {
    file.parent.createSync(recursive: true);
    file.writeAsStringSync('{not json');
    final s = await WavExportState.load(file, now: _now);
    expect(s.exported, isEmpty);
    expect(s.cutoff, _now);

    final later = _now.add(const Duration(days: 1));
    final again = await WavExportState.load(file, now: later);
    expect(again.cutoff, _now);
  });

  test('wrongShapeJsonIsTreatedAsCorrupt', () async {
    file.parent.createSync(recursive: true);
    file.writeAsStringSync('{"exported": 7}');
    final s = await WavExportState.load(file, now: _now);
    expect(s.exported, isEmpty);
    expect(s.cutoff, _now);
  });

  test('roundTripAllFields', () async {
    final s = await WavExportState.load(file, now: _now);
    s.exported.addAll({'a.bin', 'b.bin'});
    s.intent = const ExportIntent('omi_x.wav', ['a.bin', 'c.bin']);
    s.cutoff = _now.subtract(const Duration(hours: 3));
    s.recordFailure('omi_y.wav', _now);
    s.recordFailure('omi_y.wav', _now);
    await s.save(file);

    final r = await WavExportState.load(file, now: _now.add(const Duration(days: 9)));
    expect(r.exported, {'a.bin', 'b.bin'});
    expect(r.intent!.name, 'omi_x.wav');
    expect(r.intent!.memberBasenames, ['a.bin', 'c.bin']);
    expect(r.cutoff, _now.subtract(const Duration(hours: 3)));
    expect(r.retry.keys, ['omi_y.wav']);
    expect(r.retry['omi_y.wav']!.attempts, 2);
    expect(r.retry['omi_y.wav']!.nextAt, _now.add(const Duration(minutes: 5)));
  });

  test('roundTripNullIntentAndCutoff', () async {
    final s = await WavExportState.load(file, now: _now);
    s.exported.add('a.bin');
    await s.save(file);
    final r = await WavExportState.load(file, now: _now);
    expect(r.exported, {'a.bin'});
    expect(r.intent, isNull);
    expect(r.cutoff, isNull);
  });

  test('saveIsAtomic', () async {
    final s = await WavExportState.load(file, now: _now);
    s.exported.add('a.bin');
    await s.save(file);
    s.exported.add('b.bin');
    await s.save(file);
    expect(File('${file.path}.tmp').existsSync(), isFalse);
    expect(file.parent.listSync().map((e) => e.uri.pathSegments.last), ['wav_export_state.json']);
    final r = await WavExportState.load(file, now: _now);
    expect(r.exported, {'a.bin', 'b.bin'});
  });

  test('pruneKeepsOnlyOnDisk', () async {
    final s = await WavExportState.load(file, now: _now);
    s.exported.addAll({'a.bin', 'b.bin', 'c.bin'});
    s.prune({'b.bin', 'z.bin'});
    expect(s.exported, {'b.bin'});
  });

  test('backoffSchedule', () async {
    final s = await WavExportState.load(file, now: _now);
    const name = 'omi_n.wav';
    expect(s.retryDue(name, _now), isTrue);
    const delays = [
      Duration(minutes: 1),
      Duration(minutes: 5),
      Duration(minutes: 30),
      Duration(hours: 2),
      Duration(hours: 2),
    ];
    for (var i = 0; i < delays.length; i++) {
      s.recordFailure(name, _now);
      expect(s.retry[name]!.attempts, i + 1);
      expect(s.retry[name]!.nextAt, _now.add(delays[i]));
    }
    final nextAt = s.retry[name]!.nextAt;
    expect(s.retryDue(name, nextAt.subtract(const Duration(seconds: 1))), isFalse);
    expect(s.retryDue(name, nextAt), isTrue);
    s.clearRetry(name);
    expect(s.retry, isEmpty);
    expect(s.retryDue(name, _now), isTrue);
  });

  test('dropStaleRetriesKeepsOnlyCurrent', () async {
    final s = await WavExportState.load(file, now: _now);
    s.recordFailure('omi_a.wav', _now);
    s.recordFailure('omi_b.wav', _now);
    s.recordFailure('omi_c.wav', _now);
    s.dropStaleRetries({'omi_b.wav', 'omi_new.wav'});
    expect(s.retry.keys, ['omi_b.wav']);
  });
}
