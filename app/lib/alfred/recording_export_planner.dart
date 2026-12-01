import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'package:omi/backend/schema/bt_device/bt_device.dart';
import 'package:omi/pages/conversations/recording_blocks.dart';
import 'package:omi/services/wals/wal.dart';

/// Pure decision logic for the WAV exporter (spec 01): which batches are ready
/// now, and whether a later tick must look again. No IO.

const kQuietSeconds = 120;
const kDrainCapHours = 24;
const kBatchCapSeconds = 7200;

/// While a recording is live, export its settled audio in cuts of this length.
const kActiveCutSeconds = 600;

/// A live recording with no new audio for this long (paused) exports everything settled.
const kActiveIdleMinutes = 5;
const kReserveBytes = 512 * 1024 * 1024;
const kPcmBytesPerSecondEstimate = 32000;

class FileFacts {
  final bool exists;
  final DateTime? mtime;
  const FileFacts(this.exists, this.mtime);
}

class ExportBatch {
  final String name;

  /// Oldest first.
  final List<Wal> members;
  final int seconds;
  ExportBatch(this.members)
      : name = exportName(members),
        seconds = members.fold(0, (sum, w) => sum + w.seconds);
}

class PlanResult {
  final List<ExportBatch> batches;
  final bool hasTimeDeferred;
  const PlanResult(this.batches, this.hasTimeDeferred);
}

/// Identity of a member. `Wal.id` collides on purpose, so it is never used.
String basenameOf(Wal wal) => p.basename(wal.filePath!);

bool diskGuardPasses(int freeBytes, int batchSeconds) =>
    freeBytes >= kReserveBytes + 3 * kPcmBytesPerSecondEstimate * batchSeconds;

String exportName(List<Wal> members) {
  final earliest = members.map((w) => w.timerStart).reduce((a, b) => a < b ? a : b);
  // Hand-formatted: DateFormat follows Intl.defaultLocale (set from the UI language in omi_theme.dart),
  // and the name must not change with it — retries and resume look batches up by name.
  String two(int v) => v.toString().padLeft(2, '0');
  final t = DateTime.fromMillisecondsSinceEpoch(earliest * 1000);
  final when = earliest <= 0
      ? 'undated'
      : '${t.year.toString().padLeft(4, '0')}-${two(t.month)}-${two(t.day)}_${two(t.hour)}-${two(t.minute)}-${two(t.second)}';
  final names = members.map(basenameOf).toList()..sort();
  final hash = sha256.convert(utf8.encode(names.join('\n'))).toString().substring(0, 16);
  return 'omi_${when}_$hash.wav';
}

bool _onDevice(Wal w) => w.storage == WalStorage.sdcard || w.storage == WalStorage.flashPage;

int _bitsPerSample(Wal w) => w.codec.isOpusSupported() || w.codec == BleAudioCodec.pcm16 ? 16 : 8;

/// Newest first; ties broken by path so shuffled input plans identically.
int _newestFirst(Wal a, Wal b) {
  final byStart = b.timerStart.compareTo(a.timerStart);
  return byStart != 0 ? byStart : (a.filePath ?? '').compareTo(b.filePath ?? '');
}

PlanResult planExports({
  required List<Wal> wals,
  required Set<String> exportedBasenames,
  required Map<String, FileFacts> facts,
  required String? activeRecordingId,
  required List<DateTime> partFileMtimes,
  required DateTime now,
  DateTime? cutoff,
}) {
  final sorted = [...wals]..sort(_newestFirst);

  final sessions = <String, List<Wal>>{};
  final undated = <List<Wal>>[];
  final rest = <Wal>[];
  for (final w in sorted) {
    final session = w.recordingSessionId;
    if (session != null) {
      (sessions[session] ??= []).add(w);
    } else if (w.timerStart <= 0) {
      undated.add([w]);
    } else {
      rest.add(w);
    }
  }
  final groups = <(List<Wal>, bool)>[
    for (final g in sessions.values) (g, false),
    for (final g in undated) (g, false),
    for (final b in groupRecordingBlocks(rest, joinDeviceCopies: true)) (b.wals, true),
  ];

  const quiet = Duration(seconds: kQuietSeconds);
  bool young(DateTime mtime, Duration window) => now.difference(mtime) < window;
  final partFileFresh = partFileMtimes.any((m) => young(m, quiet));

  final seen = <String>{};
  final batches = <ExportBatch>[];
  var hasTimeDeferred = false;
  for (final (group, isBlock) in groups) {
    final members = <Wal>[];
    for (final w in group) {
      final path = w.filePath;
      if (path == null || path.endsWith('.ring-empty') || _onDevice(w) || w.storage == WalStorage.mem) continue;
      final name = basenameOf(w);
      if (exportedBasenames.contains(name)) continue;
      final f = facts[name];
      if (f == null || !f.exists) continue;
      // ponytail: unknown mtime counts as old for quiet/drain, but never passes a cutoff.
      if (cutoff != null && (f.mtime == null || !f.mtime!.isAfter(cutoff))) continue;
      if (!seen.add(name)) continue;
      members.add(w);
    }
    if (members.isEmpty) continue;

    final mtimes = [for (final w in members) facts[basenameOf(w)]!.mtime].whereType<DateTime>();
    if (activeRecordingId != null && group.any((w) => w.recordingSessionId == activeRecordingId)) {
      // The live recording only ends on stop or disconnect; pausing keeps it open. Export its
      // settled files now: everything once the session has gone idle, else only full cuts.
      final settled = [
        for (final w in members)
          if (!young(facts[basenameOf(w)]!.mtime ?? now, quiet)) w
      ];
      final idle = !group.any((w) => w.storage == WalStorage.mem) &&
          !mtimes.any((m) => young(m, const Duration(minutes: kActiveIdleMinutes)));
      final cuts = _batch(settled.reversed, idle ? kBatchCapSeconds : kActiveCutSeconds);
      if (!idle && cuts.isNotEmpty && cuts.last.seconds < kActiveCutSeconds) cuts.removeLast();
      batches.addAll(cuts);
      hasTimeDeferred = true; // the session is still open, so more audio can arrive
      continue;
    }
    final deferred = group.any((w) => w.storage == WalStorage.mem) ||
        mtimes.any((m) => young(m, quiet)) ||
        (isBlock && partFileFresh) ||
        (isBlock && group.any(_onDevice) && mtimes.any((m) => young(m, const Duration(hours: kDrainCapHours))));
    if (deferred) {
      // A group's members are claimed even when deferred, so a duplicate row elsewhere cannot export them.
      hasTimeDeferred = true;
      continue;
    }

    batches.addAll(_batch(members.reversed, kBatchCapSeconds));
  }

  batches.sort((a, b) {
    final byStart = a.members.first.timerStart.compareTo(b.members.first.timerStart);
    return byStart != 0 ? byStart : a.name.compareTo(b.name);
  });
  return PlanResult(batches, hasTimeDeferred);
}

/// Splits [oldestFirst] into batches of at most [capSeconds], also cutting where the audio format changes.
List<ExportBatch> _batch(Iterable<Wal> oldestFirst, int capSeconds) {
  final out = <ExportBatch>[];
  var current = <Wal>[];
  var seconds = 0;
  for (final w in oldestFirst) {
    final formatChanges = current.isNotEmpty &&
        (w.sampleRate != current.last.sampleRate ||
            w.channel != current.last.channel ||
            _bitsPerSample(w) != _bitsPerSample(current.last));
    if (current.isNotEmpty && (formatChanges || seconds + w.seconds > capSeconds)) {
      out.add(ExportBatch(current));
      current = [];
      seconds = 0;
    }
    current.add(w);
    seconds += w.seconds;
  }
  if (current.isNotEmpty) out.add(ExportBatch(current));
  return out;
}
