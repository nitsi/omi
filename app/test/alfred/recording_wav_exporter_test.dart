import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:omi/alfred/media_store_channel.dart';
import 'package:omi/alfred/recording_export_planner.dart';
import 'package:omi/alfred/recording_wav_exporter.dart';
import 'package:omi/alfred/wav_export_state.dart';
import 'package:omi/backend/schema/bt_device/bt_device.dart';
import 'package:omi/services/wals/wal.dart';
import 'package:omi/utils/audio/pcm_wav_header.dart';
import 'package:omi/utils/audio/wal_wav_worker.dart';

const _t0 = 1790000000;

class FakeMediaStore implements MediaStoreApi {
  final rows = <String, String>{}; // name → published | pending
  final published = <String>[]; // every publishAudio call, in order
  int sdk = 34;
  int deletePendingCalls = 0;
  bool failPublish = false;
  int failDeletePending = 0; // throw on this many calls first
  final bytes = <String, List<int>>{}; // displayName → WAV bytes at publish time
  final siblings = <String, List<String>>{}; // displayName → files beside srcPath at publish time

  @override
  Future<String> publishAudio(String srcPath, String displayName) async {
    published.add(displayName);
    if (failPublish) throw PlatformException(code: 'io');
    if (!File(srcPath).existsSync()) throw StateError('missing source $srcPath');
    bytes[displayName] = File(srcPath).readAsBytesSync();
    siblings[displayName] = [for (final e in Directory(p.dirname(srcPath)).listSync()) p.basename(e.path)]..sort();
    if (rows[displayName] == 'published') return 'alreadyPublished';
    rows[displayName] = 'published';
    return 'published';
  }

  @override
  Future<bool> isPublished(String displayName) async => rows[displayName] == 'published';

  @override
  Future<int> deletePending() async {
    deletePendingCalls++;
    if (failDeletePending > 0) {
      failDeletePending--;
      throw PlatformException(code: 'io');
    }
    final before = rows.length;
    rows.removeWhere((_, v) => v == 'pending');
    return before - rows.length;
  }

  @override
  Future<int> sdkInt() async => sdk;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory docs;
  late Directory tmp;
  late FakeMediaStore store;
  late DateTime now;
  late List<Wal> wals;
  late int loadCalls;
  late String uid;
  late Future<int?> Function() free;
  late Set<String> nulls;
  late Set<String> throws;
  late List<String> decoded;
  late File fixture;
  late String? active;
  Completer<void>? gate;
  Completer<void>? decodeStarted;
  final exporters = <RecordingWavExporter>[];

  File stateFile() => File('${docs.path}/alfred/wav_export_state.json');
  Future<WavExportState> state() => WavExportState.load(stateFile(), now: now);

  Future<String?> fakeDecode(WalWavWorkItem item) async {
    final name = p.basename(item.inputPath!);
    decoded.add(name);
    decodeStarted?.complete();
    if (gate != null) await gate!.future;
    if (throws.contains(name)) throw StateError('corrupt $name');
    if (nulls.contains(name)) return null;
    // Like the real worker: output lands inside tempDirectory, which must already exist.
    return (await fixture.copy('${item.tempDirectory}/$name.wav')).path;
  }

  RecordingWavExporter make({bool realDecode = false}) {
    final e = RecordingWavExporter(
      store: store,
      loadWals: () async {
        loadCalls++;
        return wals;
      },
      activeRecordingId: () => active,
      uid: () => uid,
      docsDir: docs,
      tmpDir: tmp,
      decode: realDecode ? null : fakeDecode,
      clock: () => now,
      freeBytes: () => free(),
    );
    exporters.add(e);
    return e;
  }

  /// A phone-held WAL whose file exists, last modified [age] before `now`.
  Wal wal(int start, String file,
      {String? session,
      int seconds = 75,
      Duration age = const Duration(hours: 1),
      BleAudioCodec codec = BleAudioCodec.opus,
      List<int>? content}) {
    final f = File('${docs.path}/${p.basename(file)}')..writeAsBytesSync(content ?? List.filled(100, 1));
    f.setLastModifiedSync(now.subtract(age));
    return Wal(
      timerStart: _t0 + start,
      codec: codec,
      seconds: seconds,
      status: WalStatus.miss,
      storage: WalStorage.disk,
      recordingSessionId: session,
      filePath: file,
    );
  }

  Future<void> writeState(WavExportState s) => s.save(stateFile());

  setUp(() {
    docs = Directory.systemTemp.createTempSync('wav_exporter_docs');
    tmp = Directory.systemTemp.createTempSync('wav_exporter_tmp');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => docs.path);
    store = FakeMediaStore();
    now = DateTime(2026, 11, 1, 12);
    wals = [];
    loadCalls = 0;
    uid = 'owner';
    free = () async => 10 * 1024 * 1024 * 1024;
    nulls = {};
    gate = null;
    decodeStarted = null;
    throws = {};
    decoded = [];
    active = null;
    fixture = File('${tmp.path}/fixture.wav')
      ..writeAsBytesSync([
        // Exactly one second: the shortest batch that publishes.
        ...pcmWavHeader(sampleRate: 16000, channels: 1, bitsPerSample: 16, dataSize: 32000),
        ...List.filled(32000, 0),
      ]);
  });

  tearDown(() {
    for (final e in exporters) {
      e.dispose();
    }
    exporters.clear();
    docs.deleteSync(recursive: true);
    tmp.deleteSync(recursive: true);
  });

  test('deferredBatchExportsOnLaterTickWithoutEvents', () async {
    final t = now;
    wals = [wal(0, 'a.bin', age: Duration.zero)];
    final e = make();
    await e.start();
    now = t.add(const Duration(seconds: 60));
    await e.tick();
    expect(store.published, isEmpty);
    now = t.add(const Duration(seconds: 180));
    await e.tick();
    expect(store.published, [exportName(wals)]);
  });

  test('idleTickDoesNotSweep', () async {
    final e = make();
    await e.start();
    await e.tick(); // drains the startup dirty flag
    final before = loadCalls;
    await e.tick();
    expect(loadCalls, before);
  });

  test('exportedFileMissingFromMediaStoreIsNotRepublished', () async {
    wals = [wal(0, 'a.bin')];
    final first = make();
    await first.start();
    await first.tick();
    expect(store.published, hasLength(1));
    first.dispose();

    store.rows.clear(); // the backup app deleted the WAV
    final second = make();
    await second.start();
    await second.tick();
    expect(store.published, hasLength(1));
  });

  test('partialDecodeAcksOnlyDecodedMembers', () async {
    final a = wal(0, 'a.bin');
    final b = wal(75, 'b.bin');
    wals = [a, b];
    throws = {'b.bin'};
    final e = make();
    await e.start();
    await e.tick();
    expect(store.published, [
      exportName([a])
    ]);
    expect((await state()).exported, {'a.bin'});

    throws = {};
    decoded.clear();
    await e.tick(); // no listener event: the partial publish re-marked dirty
    expect(decoded, ['b.bin']);
    expect(store.published, [
      exportName([a]),
      exportName([b])
    ]);
    expect((await state()).exported, {'a.bin', 'b.bin'});
  });

  test('unreadablePartIsNotAcked', () async {
    final a = wal(0, 'a.bin');
    final b = wal(75, 'b.bin');
    wals = [a, b];
    final e = RecordingWavExporter(
      store: store,
      loadWals: () async => wals,
      activeRecordingId: () => null,
      uid: () => uid,
      docsDir: docs,
      tmpDir: tmp,
      decode: (item) async {
        if (p.basename(item.inputPath!) != 'b.bin') return fakeDecode(item);
        return (File('${item.tempDirectory}/b.wav')..writeAsStringSync('not a wav')).path;
      },
      clock: () => now,
      freeBytes: () => free(),
    );
    exporters.add(e);
    await e.start();
    await e.tick();
    expect(store.published, [
      exportName([a])
    ]);
    expect((await state()).exported, {'a.bin'});
  });

  test('resumeIntentAlreadyPublishedCommitsWithoutDecode', () async {
    wals = [wal(0, 'a.bin')];
    await writeState(WavExportState(intent: const ExportIntent('omi_x.wav', ['a.bin'])));
    store.rows['omi_x.wav'] = 'published';
    await make().start();
    final s = await state();
    expect(s.exported, {'a.bin'});
    expect(s.intent, isNull);
    expect(decoded, isEmpty);
    expect(store.published, isEmpty);
  });

  test('resumeIntentMembersPresentRepublishes', () async {
    final a = wal(0, '/stale/container/Documents/a.bin'); // getFilePath strips the stale prefix
    wals = [a];
    final name = exportName([a]);
    await writeState(WavExportState(intent: ExportIntent(name, const ['a.bin'])));
    store.rows[name] = 'pending';
    await make().start();
    expect(store.published, [name]);
    expect(store.rows[name], 'published');
    final s = await state();
    expect(s.exported, {'a.bin'});
    expect(s.intent, isNull);
  });

  test('resumeIntentMemberVanishedDropsIntentAndDeletesPending', () async {
    wals = [wal(0, 'a.bin')];
    await writeState(WavExportState(intent: const ExportIntent('omi_x.wav', ['a.bin', 'gone.bin'])));
    store.rows['omi_x.wav'] = 'pending';
    await make().start();
    expect(store.rows, isEmpty);
    expect(store.published, isEmpty);
    expect(decoded, isEmpty);
    final s = await state();
    expect(s.intent, isNull);
    expect(s.exported, isEmpty);
  });

  test('crashBetweenPublishAndCommitIsAlreadyPublished', () async {
    final a = wal(0, 'a.bin');
    wals = [a];
    store.rows[exportName([a])] = 'published';
    final e = make();
    await e.start();
    await e.tick();
    expect(decoded, ['a.bin']);
    expect(store.published, [
      exportName([a])
    ]);
    expect((await state()).exported, {'a.bin'});
  });

  test('backlogStopsWhenFreeSpaceDrops', () async {
    wals = [wal(0, 'a.bin', session: 'S1'), wal(5000, 'b.bin', session: 'S2')];
    var calls = 0;
    free = () async => calls++ == 0 ? 10 * 1024 * 1024 * 1024 : kReserveBytes - 1;
    final e = make();
    await e.start();
    expect(await e.sweepOnce(), isTrue);
    expect(store.published, hasLength(1));
  });

  test('diskGuardSizedFromFileBytesWhenSecondsIsZero', () async {
    final a = wal(0, 'a.bin', seconds: 0);
    File('${docs.path}/a.bin')
      ..writeAsBytesSync(List.filled(1024 * 1024, 1))
      ..setLastModifiedSync(now.subtract(const Duration(hours: 1)));
    wals = [a];
    free = () async => kReserveBytes + 1024 * 1024; // passes a 0-second guard, not an 8 MB PCM estimate
    final e = make();
    await e.start();
    expect(await e.sweepOnce(), isTrue);
    expect(store.published, isEmpty);
  });

  test('cutoffIsPassedToPlanner', () async {
    final fresh = wal(5000, 'new.bin', session: 'S2', age: const Duration(minutes: 10));
    wals = [wal(0, 'old.bin', session: 'S1'), fresh];
    await writeState(WavExportState(cutoff: now.subtract(const Duration(minutes: 30))));
    final e = make();
    await e.start();
    await e.tick();
    expect(store.published, [
      exportName([fresh])
    ]);
  });

  test('pruneAtStart', () async {
    wal(0, 'a.bin');
    await writeState(WavExportState(exported: {'a.bin', 'gone.bin'}));
    await make().start();
    expect((await state()).exported, {'a.bin'});
  });

  test('nothingDecodedSchedulesRetry', () async {
    final a = wal(0, 'a.bin');
    wals = [a];
    nulls = {'a.bin'};
    final e = make();
    await e.start();
    await e.tick();
    expect(store.published, isEmpty);
    final s = await state();
    expect(s.retry[exportName([a])]?.attempts, 1);
    expect(s.intent, isNull);
    expect(s.exported, isEmpty);
  });

  test('retryRespectsBackoff', () async {
    wals = [wal(0, 'a.bin')];
    nulls = {'a.bin'};
    final e = make();
    await e.start();
    await e.tick();
    expect(decoded, ['a.bin']);

    now = now.add(const Duration(seconds: 30));
    e.onWalUpdated();
    await e.tick();
    expect(decoded, ['a.bin'], reason: 'backoff not yet due');

    now = now.add(const Duration(seconds: 31));
    await e.tick(); // no event: the due retry alone triggers the sweep
    expect(decoded, ['a.bin', 'a.bin']);
  });

  test('skipsWhenUidEmpty', () async {
    wals = [wal(0, 'a.bin')];
    uid = '';
    final e = make();
    await e.start();
    await e.tick();
    expect(loadCalls, 0);
    expect(store.published, isEmpty);

    uid = 'owner';
    await e.tick(); // the startup dirty flag survived the signed-out tick
    expect(store.published, hasLength(1));
  });

  test('tickDuringInFlightSweepKeepsWakeup', () async {
    wals = [wal(0, 'a.bin')];
    final e = make();
    await e.start();
    gate = Completer<void>();
    decodeStarted = Completer<void>();
    final first = e.tick();
    await decodeStarted!.future; // the sweep's loadWals snapshot is taken
    e.onWalUpdated();
    final overlapping = e.tick(); // timer fires again mid-sweep
    gate!.complete();
    await Future.wait([first, overlapping]);
    final before = loadCalls;
    await e.tick(); // the mid-sweep event must still wake a sweep
    expect(loadCalls, before + 1);
  });

  test('singleFlight', () async {
    wals = [wal(0, 'a.bin')];
    final e = make();
    await e.start();
    final first = e.sweepOnce();
    final second = e.sweepOnce();
    expect(identical(first, second), isTrue);
    await Future.wait([first, second]);
    expect(loadCalls, 1);
    expect(store.published, hasLength(1));
  });

  test('growthExportsNewFile', () async {
    final a = wal(0, 'a.bin');
    final b = wal(75, 'b.bin');
    wals = [a, b];
    final e = make();
    await e.start();
    await e.tick();
    final c = wal(150, 'c.bin');
    wals = [a, b, c];
    e.onWalUpdated();
    await e.tick();
    expect(store.published, [
      exportName([a, b]),
      exportName([c])
    ]);
    expect(store.published.toSet(), hasLength(2));
  });

  test('shrinkWritesNothing', () async {
    final a = wal(0, 'a.bin');
    final b = wal(75, 'b.bin');
    wals = [a, b];
    final e = make();
    await e.start();
    await e.tick();
    wals = [a];
    e.onWalUpdated();
    await e.tick();
    expect(store.published, hasLength(1));
  });

  test('signOutSignInReExportsNothing', () async {
    final a = wal(0, 'a.bin');
    wals = [a];
    final e = make();
    await e.start();
    await e.tick();

    uid = '';
    wals = []; // sign-out retires the rows; the files stay
    e.onWalUpdated();
    await e.tick();
    uid = 'owner';
    wals = [a];
    e.onWalUpdated();
    await e.tick();
    expect(store.published, hasLength(1));
  });

  test('noopBelowApi31', () async {
    wals = [wal(0, 'a.bin')];
    store.sdk = 30;
    final e = make();
    await e.start();
    expect(e.isRunning, isFalse);
    await e.tick();
    expect(store.published, isEmpty);
    expect(loadCalls, 0);
  });

  test('runningOnApi31AndStartIsIdempotent', () async {
    final e = make();
    await Future.wait([e.start(), e.start()]);
    expect(e.isRunning, isTrue);
    expect(store.deletePendingCalls, 1);
    e.dispose();
    expect(e.isRunning, isFalse);
  });

  test('scratchCleanedOnFailure', () async {
    final a = wal(0, 'a.bin');
    wals = [a];
    store.failPublish = true;
    final e = make();
    await e.start();
    await e.tick();
    expect(Directory('${tmp.path}/alfred-export').listSync(), isEmpty);
    final s = await state();
    expect(s.intent, isNull);
    expect(s.exported, isEmpty);
    expect(s.retry[exportName([a])]?.attempts, 1);
  });

  test('memOnlyGroupKeepsSweepingWithoutEvents', () async {
    final row = Wal(timerStart: _t0, codec: BleAudioCodec.opus, seconds: 75, status: WalStatus.miss);
    wals = [row]; // storage defaults to mem: the planner skips it without deferring
    final e = make();
    await e.start();
    await e.tick();
    final flushed = wal(0, 'a.bin');
    wals = [flushed]; // flushed to disk with no listener event
    await e.tick();
    expect(store.published, [
      exportName([flushed])
    ]);
  });

  test('stateLoadFailureIsNoExportThisRun', () async {
    stateFile().parent.createSync(recursive: true);
    stateFile().writeAsStringSync('{not json');
    Directory('${stateFile().path}.tmp').createSync(); // the cutoff save cannot write
    wals = [wal(0, 'a.bin')];
    final e = make();
    await e.start();
    expect(e.isRunning, isTrue, reason: 'a failed start keeps retrying on the timer');
    await e.tick();
    expect(await e.sweepOnce(), isFalse);
    expect(store.published, isEmpty);
  });

  test('failedStartRetriesOnLaterTicks', () async {
    wals = [wal(0, 'a.bin')];
    store.failDeletePending = 1;
    final e = make();
    await e.start();
    expect(e.isRunning, isTrue);
    expect(await e.sweepOnce(), isFalse, reason: 'not started yet');
    await e.tick(); // re-runs start
    expect(store.published, isEmpty);
    expect(store.deletePendingCalls, 2);
    await e.tick();
    expect(store.published, [exportName(wals)]);
  });

  test('realDecoderConcatenatesPcm16Members', () async {
    // WAL framing: 4-byte little-endian length, then the frame payload.
    List<int> frames(List<List<int>> samples) => [
          for (final f in samples) ...[
            ...(ByteData(4)..setUint32(0, f.length * 2, Endian.little)).buffer.asUint8List(),
            ...Int16List.fromList(f).buffer.asUint8List(),
          ]
        ];
    final aSamples = [
      [1, -2, 300],
      [4000, -5000]
    ];
    final bSamples = [
      [7, 8],
      [-9, 10000, -11000, 12],
      List.filled(16000, 3), // one second, so the batch clears kMinExportSeconds
    ];
    final a = wal(0, 'a.bin', codec: BleAudioCodec.pcm16, content: frames(aSamples));
    final b = wal(75, 'b.bin', codec: BleAudioCodec.pcm16, content: frames(bSamples));
    wals = [a, b];
    final e = make(realDecode: true);
    await e.start();
    await e.tick();
    final name = exportName([a, b]);
    expect(store.published, [name]);
    final wav = Uint8List.fromList(store.bytes[name]!);
    final expected = Int16List.fromList([...aSamples.expand((f) => f), ...bSamples.expand((f) => f)]);
    expect(ByteData.sublistView(wav).getUint32(40, Endian.little), expected.lengthInBytes);
    expect(Int16List.sublistView(Uint8List.fromList(wav.sublist(44))), expected);
    expect((await state()).exported, {'a.bin', 'b.bin'});
  });

  test('activeRecordingUnderOneCutWaitsUntilItEnds', () async {
    // Settled but not idle: written 3 minutes ago, under one cut.
    final a = wal(0, 'a.bin', session: 'S1', age: const Duration(minutes: 3));
    wals = [a];
    active = 'S1';
    final e = make();
    await e.start();
    await e.tick();
    expect(loadCalls, 1, reason: 'the sweep ran');
    expect(store.published, isEmpty);
    active = null;
    await e.tick(); // no event: the active group deferred the sweep
    expect(store.published, [
      exportName([a])
    ]);
  });

  test('underOneSecondIsMarkedDoneWithoutPublishing', () async {
    fixture.writeAsBytesSync([
      ...pcmWavHeader(sampleRate: 16000, channels: 1, bitsPerSample: 16, dataSize: 31998),
      ...List.filled(31998, 0),
    ]);
    final a = wal(0, 'a.bin');
    wals = [a];
    final e = make();
    await e.start();
    await e.tick();
    expect(store.published, isEmpty);
    expect((await state()).exported, {'a.bin'});
    await e.tick();
    expect(decoded, ['a.bin'], reason: 'a skipped blip is not retried');
  });

  test('decodedPartsAreDeletedBeforePublish', () async {
    final a = wal(0, 'a.bin');
    final b = wal(75, 'b.bin');
    wals = [a, b];
    final e = make();
    await e.start();
    await e.tick();
    final name = exportName([a, b]);
    expect(store.siblings[name], [name]);
  });
}
