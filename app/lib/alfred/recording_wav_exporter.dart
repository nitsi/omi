import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:disk_space_2/disk_space_2.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'package:omi/alfred/media_store_channel.dart';
import 'package:omi/alfred/recording_export_planner.dart';
import 'package:omi/alfred/wav_export_state.dart';
import 'package:omi/backend/schema/bt_device/bt_device.dart';
import 'package:omi/backend/schema/conversation.dart';
import 'package:omi/services/wals/wal.dart';
import 'package:omi/services/wals/wal_interfaces.dart';
import 'package:omi/utils/audio/wal_wav_worker.dart';
import 'package:omi/utils/audio/wav_combiner.dart';
import 'package:omi/utils/logger.dart';

// Periodically decodes settled phone WALs and publishes them as WAVs in Recordings/OMI.
// Persists what it exported so restarts resume without duplicates.
typedef DecodeMember = Future<String?> Function(WalWavWorkItem item);

const kTickSeconds = 60;

/// Batches whose decoded audio is shorter than this are not published.
const kMinExportSeconds = 1;

/// Copies phone-held recordings to `Recordings/OMI/` as WAVs (spec 01, Tick/Sweep/State).
class RecordingWavExporter implements IWalServiceListener {
  RecordingWavExporter({
    required MediaStoreApi store,
    required Future<List<Wal>> Function() loadWals,
    required String? Function() activeRecordingId,
    required String Function() uid,
    required Directory docsDir,
    required Directory tmpDir,
    DecodeMember? decode,
    DateTime Function()? clock,
    Future<int?> Function()? freeBytes,
  })  : _store = store,
        _loadWals = loadWals,
        _activeRecordingId = activeRecordingId,
        _uid = uid,
        _docsDir = docsDir,
        _scratch = Directory(p.join(tmpDir.path, 'alfred-export')),
        _decode = decode ?? ((item) => compute(decodeWalWorkItemInIsolate, item).then((r) => r.path)),
        _clock = clock ?? DateTime.now,
        _freeBytes = freeBytes ?? (() => _diskFree(docsDir));

  final MediaStoreApi _store;
  final Future<List<Wal>> Function() _loadWals;
  final String? Function() _activeRecordingId;
  final String Function() _uid;
  final Directory _docsDir;
  final Directory _scratch;
  final DecodeMember _decode;
  final DateTime Function() _clock;
  final Future<int?> Function() _freeBytes;

  late final File _stateFile = File(p.join(_docsDir.path, 'alfred', 'wav_export_state.json'));
  WavExportState? _state;
  Future<void>? _starting;
  Future<void>? _initializing;
  Future<bool>? _sweeping;
  Timer? _timer;
  DateTime? _prunedAt;
  bool _dirty = false;
  bool _deferred = false;

  bool get isRunning => _timer?.isActive ?? false;

  static Future<int?> _diskFree(Directory dir) async {
    final mb = await DiskSpace.getFreeDiskSpaceForPath(dir.path);
    return mb != null && mb.isFinite && mb >= 0 ? (mb * 1024 * 1024).floor() : null;
  }

  /// Idempotent; never throws. Below API 31 (or if `sdkInt` fails) nothing runs this process;
  /// any later startup failure is retried by the next tick, so nothing is parked forever.
  Future<void> start() => _starting ??= _start();

  Future<void> _start() async {
    try {
      if (await _store.sdkInt() < 31) return;
    } catch (e) {
      Logger.debug('WAV export disabled this run: $e');
      return;
    }
    _timer = Timer.periodic(const Duration(seconds: kTickSeconds), (_) => tick());
    await _init();
  }

  /// Single-flight: a tick can land while a slow init (resume can export) is still running.
  Future<void> _init() => _initializing ??= _initOnce().whenComplete(() => _initializing = null);

  Future<void> _initOnce() async {
    try {
      final state = await WavExportState.load(_stateFile, now: _clock());
      await _prune(state);
      await _resume(state);
      await _store.deletePending();
      if (await _scratch.exists()) await _scratch.delete(recursive: true);
      await _scratch.create(recursive: true);
      await state.save(_stateFile);
      _state = state;
      _dirty = true;
    } catch (e) {
      Logger.debug('WAV export start failed, retrying next tick: $e');
      _state = null;
    }
  }

  Future<void> _prune(WavExportState state) async {
    final onDisk = <String>{};
    for (final name in state.exported) {
      final path = await Wal.getFilePath(name);
      if (path != null && await File(path).exists()) onDisk.add(name);
    }
    state.prune(onDisk);
    _prunedAt = _clock();
  }

  /// Spec Sweep, startup step 1.
  Future<void> _resume(WavExportState state) async {
    final intent = state.intent;
    if (intent == null) return;
    if (await _store.isPublished(intent.name)) {
      _commit(state, intent.memberBasenames, intent.name);
      return;
    }
    final byName = {
      for (final w in await _loadWals())
        if (w.filePath != null) basenameOf(w): w
    };
    final members = <Wal>[];
    for (final name in intent.memberBasenames) {
      final w = byName[name];
      final path = w == null ? null : await Wal.getFilePath(w.filePath);
      if (path == null || !await File(path).exists()) {
        state.intent = null; // (c): its pending row goes with the deletePending that follows
        return;
      }
      members.add(w!);
    }
    await _exportBatch(state, ExportBatch(members));
  }

  /// The timer body. Sweeps only when something can have changed.
  Future<void> tick() async {
    final state = _state;
    if (state == null) {
      if (_timer != null) await _init(); // a retry tick only starts; the next one sweeps
      return;
    }
    // A tick overlapping an in-flight sweep leaves the flags alone: that sweep's WAL
    // snapshot predates them, so clearing `dirty` here would lose the wakeup.
    if (_sweeping != null) return;
    final now = _clock();
    final retryDue = state.retry.values.any((e) => !e.nextAt.isAfter(now));
    if (!(_dirty || _deferred || retryDue)) return;
    if (_uid().isEmpty) return; // flags stay set, so sign-in sweeps without a new event
    // Cleared before the sweep, so events during it (and a partial publish) re-arm it.
    _dirty = false;
    try {
      _deferred = await sweepOnce();
    } catch (e) {
      Logger.debug('WAV export sweep failed: $e');
      _deferred = true;
    }
  }

  /// Single-flight. Returns whether a group was skipped for a reason that time can clear.
  Future<bool> sweepOnce() {
    final state = _state;
    if (state == null || _uid().isEmpty) return Future.value(false);
    return _sweeping ??= _sweep(state).whenComplete(() => _sweeping = null);
  }

  Future<bool> _sweep(WavExportState state) async {
    var now = _clock();
    if (_prunedAt == null || now.difference(_prunedAt!) >= const Duration(hours: 24)) await _prune(state);

    final wals = await _loadWals();
    final facts = <String, FileFacts>{};
    for (final w in wals) {
      if (w.filePath == null || w.filePath!.isEmpty || w.filePath!.endsWith('.ring-empty')) continue;
      if (w.storage != WalStorage.disk) continue; // mem, sdcard and flashPage are not phone files
      final name = basenameOf(w);
      if (state.exported.contains(name) || facts.containsKey(name)) continue;
      final stat = await File((await Wal.getFilePath(w.filePath))!).stat();
      facts[name] =
          stat.type == FileSystemEntityType.notFound ? const FileFacts(false, null) : FileFacts(true, stat.modified);
    }
    final plan = planExports(
      wals: wals,
      exportedBasenames: state.exported,
      facts: facts,
      activeRecordingId: _activeRecordingId(),
      partFileMtimes: await _partFileMtimes(),
      now: now,
      cutoff: state.cutoff,
    );
    // The planner drops a group whose only rows are still in memory without deferring it;
    // nothing guarantees a WAL event when they flush, so keep sweeping.
    var deferred = plan.hasTimeDeferred || wals.any((w) => w.storage == WalStorage.mem);
    state.dropStaleRetries({for (final b in plan.batches) b.name});

    for (final batch in plan.batches) {
      now = _clock();
      if (!state.retryDue(batch.name, now)) continue;
      final free = await _freeBytes();
      if (free == null || !diskGuardPasses(free, await _guardSeconds(batch))) {
        deferred = true;
        break;
      }
      await _exportBatch(state, batch);
    }
    await state.save(_stateFile);
    return deferred;
  }

  /// Opus expands ~8–10× to PCM and `wal.seconds` can be 0, so size from the larger of
  /// the duration estimate and 8× the members' bytes, expressed in seconds for the guard.
  Future<int> _guardSeconds(ExportBatch batch) async {
    var bytes = 0;
    for (final w in batch.members) {
      final f = File((await Wal.getFilePath(w.filePath))!);
      if (await f.exists()) bytes += await f.length();
    }
    return max(batch.seconds, (bytes * 8 / kPcmBytesPerSecondEstimate).ceil());
  }

  Future<List<DateTime>> _partFileMtimes() async {
    final out = <DateTime>[];
    await for (final e in _docsDir.list(followLinks: false)) {
      final name = p.basename(e.path);
      if (e is File && name.startsWith('audio_omibatch') && name.endsWith('.bin.part')) {
        out.add((await e.stat()).modified);
      }
    }
    return out;
  }

  /// Spec Sweep, per batch. Retries are keyed by the planner's [batch] name.
  Future<void> _exportBatch(WavExportState state, ExportBatch batch) async {
    var published = false;
    try {
      state.intent = ExportIntent(batch.name, [for (final w in batch.members) basenameOf(w)]);
      await state.save(_stateFile);
      await _scratch.create(recursive: true);

      final parts = <File>[];
      final ok = <Wal>[];
      for (final w in batch.members) {
        final part = await _decodeMember(w);
        if (part != null) {
          parts.add(part);
          ok.add(w);
        }
      }
      if (ok.isEmpty) {
        state.recordFailure(batch.name, _clock());
        return;
      }

      final name = exportName(ok);
      final members = [for (final w in ok) basenameOf(w)];
      state.intent = ExportIntent(name, members);
      await state.save(_stateFile);
      final wav = await WavCombiner.combineWavFiles(parts, p.join(_scratch.path, name));
      // Free the parts before publish copies the WAV, so peak scratch is the WAV alone.
      for (final f in parts) {
        try {
          await f.delete();
        } catch (_) {} // the finally sweep below retries it
      }
      final meta = await WavCombiner.getMetadata(wav);
      final bytesPerSecond = meta.sampleRate * meta.channels * meta.bitsPerSample ~/ 8;
      // Under a second is a blip, not a recording: mark it done without publishing.
      if (meta.dataSize >= bytesPerSecond * kMinExportSeconds) {
        await _store.publishAudio(wav.path, name); // published or alreadyPublished: both are done
      }
      published = true;
      _commit(state, members, batch.name);
      if (ok.length < batch.members.length) _dirty = true; // the residual is its own batch next tick
    } catch (e) {
      Logger.debug('WAV export of ${batch.name} failed: $e');
      state.recordFailure(batch.name, _clock());
    } finally {
      if (!published) {
        state.intent = null;
        try {
          await _store.deletePending();
        } catch (_) {}
      }
      try {
        if (await _scratch.exists()) {
          await for (final e in _scratch.list()) {
            await e.delete(recursive: true);
          }
        }
      } catch (_) {}
      await state.save(_stateFile);
    }
  }

  /// A member counts as decoded only if its part is a readable WAV, since
  /// `combineWavFiles` silently skips unreadable parts.
  Future<File?> _decodeMember(Wal w) async {
    try {
      final isOpus = w.codec.isOpusSupported();
      final path = await _decode(WalWavWorkItem.decode(
        walId: w.id,
        inputPath: await Wal.getFilePath(w.filePath),
        memoryFrames: const [],
        tempDirectory: _scratch.path,
        isOpus: isOpus,
        sampleRate: w.sampleRate,
        channels: w.channel,
        bitsPerSample: isOpus || w.codec == BleAudioCodec.pcm16 ? 16 : 8,
      ));
      if (path == null) return null;
      await WavCombiner.getMetadata(File(path));
      return File(path);
    } catch (e) {
      Logger.debug('WAV export could not decode ${w.filePath}: $e');
      return null;
    }
  }

  void _commit(WavExportState state, List<String> members, String retryName) {
    state.exported.addAll(members);
    state.intent = null;
    state.clearRetry(retryName);
  }

  @override
  void onStatusChanged(WalServiceStatus status) => _dirty = true;

  @override
  void onWalUpdated() => _dirty = true;

  @override
  void onWalSynced(Wal wal, {ServerConversation? conversation}) => _dirty = true;

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
