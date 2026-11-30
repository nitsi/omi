import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';

import 'package:omi/alfred/recording_export_planner.dart';
import 'package:omi/backend/schema/bt_device/bt_device.dart';
import 'package:omi/services/wals/wal.dart';

const _t0 = 1790000000;
final _now = DateTime.fromMillisecondsSinceEpoch(1800000000 * 1000);
final _old = _now.subtract(const Duration(hours: 30));

Wal _wal(
  int start,
  int seconds,
  String? file, {
  WalStorage storage = WalStorage.disk,
  WalStorage? originalStorage,
  String device = 'pendant-a',
  String? session,
  bool holdForUser = false,
  int sampleRate = 16000,
  bool absoluteStart = false,
}) =>
    Wal(
      timerStart: absoluteStart ? start : _t0 + start,
      codec: BleAudioCodec.opus,
      seconds: seconds,
      sampleRate: sampleRate,
      status: WalStatus.miss,
      storage: storage,
      originalStorage: originalStorage,
      device: device,
      recordingSessionId: session,
      holdForUser: holdForUser,
      filePath: file,
    );

/// Every named file exists with [mtime] unless overridden.
Map<String, FileFacts> _facts(List<Wal> wals, {DateTime? mtime, Map<String, FileFacts> overrides = const {}}) => {
      for (final w in wals)
        if (w.filePath != null) basenameOf(w): FileFacts(true, mtime ?? _old),
      ...overrides,
    };

PlanResult _plan(
  List<Wal> wals, {
  Set<String> exported = const {},
  Map<String, FileFacts>? facts,
  String? active,
  List<DateTime> parts = const [],
  DateTime? cutoff,
}) =>
    planExports(
      wals: wals,
      exportedBasenames: exported,
      facts: facts ?? _facts(wals),
      activeRecordingId: active,
      partFileMtimes: parts,
      now: _now,
      cutoff: cutoff,
    );

List<List<String>> _members(PlanResult r) => [
      for (final b in r.batches) [for (final w in b.members) basenameOf(w)]
    ];

void main() {
  test('newestFirstSortFromShuffledInput', () {
    final wals = [
      for (var i = 0; i < 6; i++) _wal(i * 75, 75, 'b$i.bin'),
      _wal(5000, 60, 'c.bin'),
      _wal(9000, 60, 's1.bin', session: 'S'),
      _wal(9100, 60, 's2.bin', session: 'S'),
    ];
    final sorted = _plan([...wals]..sort((a, b) => b.timerStart.compareTo(a.timerStart)));
    final shuffled = _plan([...wals]..shuffle(Random(1)));
    expect(_members(shuffled), _members(sorted));
    expect([for (final b in shuffled.batches) b.name], [for (final b in sorted.batches) b.name]);
    expect(sorted.batches, hasLength(3));
  });

  test('sessionGroupIsOneBatch', () {
    // Far apart in time: block grouping would split them, the session does not.
    final wals = [
      _wal(0, 60, 'a.bin', session: 'S'),
      _wal(1000, 60, 'b.bin', session: 'S'),
      _wal(5000, 60, 'c.bin', session: 'S'),
    ];
    final r = _plan(wals);
    expect(_members(r), [
      ['a.bin', 'b.bin', 'c.bin']
    ]);
    expect(r.batches.single.seconds, 180);
    expect(r.hasTimeDeferred, isFalse);
  });

  test('undatedWalsAreSeparateGroups', () {
    final wals = [
      _wal(0, 60, 'u1.bin', absoluteStart: true),
      _wal(0, 60, 'u2.bin', absoluteStart: true),
    ];
    final r = _plan(wals);
    expect(r.batches, hasLength(2));
    for (final b in r.batches) {
      expect(b.name, startsWith('omi_undated_'));
      expect(b.members, hasLength(1));
    }
  });

  group('blockGroupUsesJoinDeviceCopies', () {
    final copy = _wal(0, 180, 'copy.bin', originalStorage: WalStorage.sdcard);
    final onDevice = _wal(180, 180, null, storage: WalStorage.sdcard);

    test('young phone copy beside device-resident audio waits', () {
      final r = _plan([copy, onDevice], facts: _facts([copy], mtime: _now.subtract(const Duration(hours: 1))));
      expect(r.batches, isEmpty);
      expect(r.hasTimeDeferred, isTrue);
    });

    test('after the 24 h drain cap the phone copy exports alone', () {
      final r = _plan([copy, onDevice], facts: _facts([copy], mtime: _now.subtract(const Duration(hours: 25))));
      expect(_members(r), [
        ['copy.bin']
      ]);
    });

    test('without originalStorage the copy is its own block and is not held', () {
      final plain = _wal(0, 180, 'plain.bin');
      final r = _plan([plain, onDevice], facts: _facts([plain], mtime: _now.subtract(const Duration(hours: 1))));
      expect(_members(r), [
        ['plain.bin']
      ]);
    });
  });

  group('eligibility', () {
    test('holdForUser is included', () {
      expect(_members(_plan([_wal(0, 60, 'h.bin', holdForUser: true)])), [
        ['h.bin']
      ]);
    });

    test('sdcard and flashPage rows are not members', () {
      final wals = [
        _wal(0, 60, 'd.bin'),
        _wal(30, 60, 'sd.bin', storage: WalStorage.sdcard),
        _wal(40, 60, 'fp.bin', storage: WalStorage.flashPage),
      ];
      final members = _members(_plan(wals, facts: _facts(wals, mtime: _now.subtract(const Duration(hours: 30)))));
      expect(members.expand((m) => m), ['d.bin']);
    });

    test('a group with a mem member is deferred', () {
      final wals = [
        _wal(0, 60, 'd.bin', session: 'S'),
        _wal(60, 60, 'm.bin', session: 'S', storage: WalStorage.mem),
      ];
      final r = _plan(wals);
      expect(r.batches, isEmpty);
      expect(r.hasTimeDeferred, isTrue);
    });

    test('ring-empty markers and missing files are skipped', () {
      final wals = [
        _wal(0, 60, 'custody_empty_x.ring-empty'),
        _wal(1000, 60, 'gone.bin'),
        _wal(2000, 60, 'nofacts.bin'),
        _wal(3000, 60, 'ok.bin'),
      ];
      final facts = {
        'custody_empty_x.ring-empty': FileFacts(true, _old),
        'gone.bin': const FileFacts(false, null),
        'ok.bin': FileFacts(true, _old),
      };
      expect(_members(_plan(wals, facts: facts)).expand((m) => m), ['ok.bin']);
    });

    test('already exported basenames are skipped', () {
      final wals = [_wal(0, 60, 'a.bin'), _wal(60, 60, 'b.bin')];
      expect(_members(_plan(wals, exported: {'a.bin'})), [
        ['b.bin']
      ]);
    });
  });

  test('collidingWalIdsBothExported', () {
    final a = _wal(0, 60, 'one.bin');
    final b = _wal(0, 60, 'two.bin');
    expect(a.id, b.id);
    final members = _members(_plan([a, b])).expand((m) => m).toList()..sort();
    expect(members, ['one.bin', 'two.bin']);
  });

  test('duplicatePathRowsDecodedOnce', () {
    final r = _plan([_wal(0, 60, 'same.bin'), _wal(0, 60, 'same.bin')]);
    expect(_members(r), [
      ['same.bin']
    ]);
  });

  group('active recording', () {
    // 25 one-minute files, oldest first; the newest [youngCount] were written just now.
    List<Wal> live() => [for (var i = 0; i < 25; i++) _wal(i * 60, 60, 'f$i.bin', session: 'S')];
    Map<String, FileFacts> written(List<Wal> wals, {int youngCount = 0, Duration age = const Duration(minutes: 3)}) =>
        _facts(wals, overrides: {
          for (var i = 0; i < wals.length; i++)
            'f$i.bin': FileFacts(true, _now.subtract(i >= wals.length - youngCount ? Duration.zero : age)),
        });

    test('still recording: exports only full cuts of settled files', () {
      final wals = live();
      final r = _plan(wals, active: 'S', facts: written(wals, youngCount: 1));
      expect(_members(r), [
        [for (var i = 0; i < 10; i++) 'f$i.bin'],
        [for (var i = 10; i < 20; i++) 'f$i.bin'],
      ]);
      expect(r.hasTimeDeferred, isTrue);
    });

    test('a mem tail holds back the partial cut', () {
      final wals = [...live(), _wal(1500, 60, 'm.bin', session: 'S', storage: WalStorage.mem)];
      expect(_plan(wals, active: 'S', facts: written(live(), age: const Duration(hours: 1))).batches, hasLength(2));
    });

    test('paused (idle) exports every settled file', () {
      final wals = live();
      final r = _plan(wals, active: 'S', facts: written(wals, age: const Duration(minutes: 6)));
      expect(_members(r), [
        [for (var i = 0; i < 25; i++) 'f$i.bin']
      ]);
      expect(r.hasTimeDeferred, isTrue);
    });

    test('under one cut and not idle: nothing yet', () {
      final wals = [_wal(0, 60, 'a.bin', session: 'S'), _wal(60, 60, 'b.bin', session: 'S')];
      final r = _plan(wals, active: 'S', facts: _facts(wals, mtime: _now.subtract(const Duration(minutes: 3))));
      expect(r.batches, isEmpty);
      expect(r.hasTimeDeferred, isTrue);
      expect(_plan(wals, active: 'other').batches, hasLength(1));
    });
  });

  test('quietRule', () {
    final wals = [_wal(0, 60, 'a.bin'), _wal(60, 60, 'b.bin')];
    Map<String, FileFacts> facts(int ageSeconds) => {
          'a.bin': FileFacts(true, _old),
          'b.bin': FileFacts(true, _now.subtract(Duration(seconds: ageSeconds))),
        };
    final young = _plan(wals, facts: facts(119));
    expect(young.batches, isEmpty);
    expect(young.hasTimeDeferred, isTrue);
    final quiet = _plan(wals, facts: facts(121));
    expect(_members(quiet), [
      ['a.bin', 'b.bin']
    ]);
    expect(quiet.hasTimeDeferred, isFalse);
  });

  test('partFileRule', () {
    final block = _wal(0, 60, 'blk.bin');
    final session = _wal(10000, 60, 'ses.bin', session: 'S');
    final fresh = _plan([block, session], parts: [_now.subtract(const Duration(seconds: 30))]);
    expect(_members(fresh), [
      ['ses.bin']
    ]);
    expect(fresh.hasTimeDeferred, isTrue);
    final stale = _plan([block, session], parts: [_now.subtract(const Duration(minutes: 10))]);
    expect(_members(stale), [
      ['blk.bin'],
      ['ses.bin']
    ]);
    expect(stale.hasTimeDeferred, isFalse);
  });

  test('batchCapAndFormatSplit', () {
    final capped = _plan([
      _wal(0, 3000, 'a.bin', session: 'S'),
      _wal(3000, 3000, 'b.bin', session: 'S'),
      _wal(6000, 3000, 'c.bin', session: 'S'),
    ]);
    expect(_members(capped), [
      ['a.bin', 'b.bin'],
      ['c.bin']
    ]);
    expect([for (final b in capped.batches) b.seconds], [6000, 3000]);
    // The remainder is named by its own start time.
    expect(capped.batches[1].name, exportName([capped.batches[1].members.single]));

    final split = _plan([
      _wal(0, 60, 'a.bin', session: 'S'),
      _wal(60, 60, 'b.bin', session: 'S', sampleRate: 8000),
    ]);
    expect(_members(split), [
      ['a.bin'],
      ['b.bin']
    ]);
  });

  test('diskGuardFormula', () {
    const seconds = 3600;
    const boundary = kReserveBytes + 3 * kPcmBytesPerSecondEstimate * seconds;
    expect(diskGuardPasses(boundary, seconds), isTrue);
    expect(diskGuardPasses(boundary - 1, seconds), isFalse);
    expect(kReserveBytes, 512 * 1024 * 1024);
    expect(kPcmBytesPerSecondEstimate, 32000);
  });

  test('drainCapUsesFileMtime', () {
    // timerStart is old, mtime is young: mtime decides, and a fresh call (a restart) agrees.
    final copy = _wal(-100000, 180, 'copy.bin', originalStorage: WalStorage.sdcard);
    final onDevice = _wal(-99820, 180, null, storage: WalStorage.sdcard);
    PlanResult run(Duration age) => planExports(
          wals: [copy, onDevice],
          exportedBasenames: const {},
          facts: {'copy.bin': FileFacts(true, _now.subtract(age))},
          activeRecordingId: null,
          partFileMtimes: const [],
          now: _now,
        );
    expect(run(const Duration(hours: 23, minutes: 59)).batches, isEmpty);
    expect(run(const Duration(hours: 23, minutes: 59)).batches, isEmpty);
    expect(run(const Duration(hours: 24, minutes: 1)).batches, hasLength(1));
    expect(run(const Duration(hours: 24, minutes: 1)).batches, hasLength(1));
  });

  test('sessionBatchUndatedName', () {
    final r = _plan([
      _wal(0, 60, 'u.bin', session: 'S', absoluteStart: true),
      _wal(_t0, 60, 'd.bin', session: 'S', absoluteStart: true),
    ]);
    expect(r.batches.single.members, hasLength(2));
    expect(r.batches.single.name, startsWith('omi_undated_'));
  });

  test('cutoffExcludesOldFiles', () {
    final wals = [_wal(0, 60, 'old.bin'), _wal(100000, 60, 'new.bin')];
    final cutoff = _now.subtract(const Duration(hours: 10));
    final facts = {
      'old.bin': FileFacts(true, cutoff),
      'new.bin': FileFacts(true, cutoff.add(const Duration(seconds: 1))),
    };
    expect(_members(_plan(wals, facts: facts, cutoff: cutoff)), [
      ['new.bin']
    ]);
  });

  test('nameIsDeterministic', () {
    final a = _wal(0, 60, 'a.bin');
    final b = _wal(60, 60, 'b.bin');
    final name = exportName([a, b]);
    expect(exportName([b, a]), name);
    final t = DateTime.fromMillisecondsSinceEpoch(_t0 * 1000);
    String two(int v) => '$v'.padLeft(2, '0');
    final local = '${t.year}-${two(t.month)}-${two(t.day)}_${two(t.hour)}-${two(t.minute)}-${two(t.second)}';
    final hash = sha256.convert(utf8.encode('a.bin\nb.bin')).toString().substring(0, 16);
    expect(name, 'omi_${local}_$hash.wav');
    // The UI language must not change the name.
    Intl.defaultLocale = 'ar';
    addTearDown(() => Intl.defaultLocale = null);
    expect(exportName([a, b]), name);
    expect(RegExp(r'^omi_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}_[0-9a-f]{16}\.wav$').hasMatch(name), isTrue);
  });
}
