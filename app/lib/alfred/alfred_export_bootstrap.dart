import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'package:omi/alfred/media_store_channel.dart';
import 'package:omi/alfred/recording_wav_exporter.dart';
import 'package:omi/backend/preferences.dart';
import 'package:omi/providers/capture_provider.dart';
import 'package:omi/services/services.dart';
import 'package:omi/services/wals/wal_syncs.dart';
import 'package:omi/utils/logger.dart';

// Starts the Android WAV exporter that copies phone-held recordings to Recordings/OMI.
// Wired from capture composition; failures are logged and never reach Omi's capture path.
// One exporter per process; the provider is composed twice (lib/main.dart), so later calls only rebind.
RecordingWavExporter? _exporter;
CaptureProvider? _provider;
Future<(Directory, Directory)>? _dirs;

/// Spec 01 start hook. Fire-and-forget; never throws into Omi. [isAndroid] and [create] are test seams.
void startAlfredWavExport(
  CaptureProvider provider, {
  bool? isAndroid,
  RecordingWavExporter Function(String? Function() activeRecordingId, Directory docs, Directory tmp) create =
      _defaultCreate,
}) {
  try {
    if (!(isAndroid ?? Platform.isAndroid)) return;
    // A shared future keeps the calls' continuations in call order, so the latest provider wins.
    final dirs =
        _dirs ??= Future.wait([getApplicationDocumentsDirectory(), getTemporaryDirectory()]).then((d) => (d[0], d[1]));
    dirs.then((d) {
      startAlfredWavExportWith(provider, isAndroid: true, create: (id) => create(id, d.$1, d.$2));
    }).catchError((Object e) {
      if (identical(_dirs, dirs)) _dirs = null; // the next composition call looks the directories up again
      Logger.debug('WAV export not started: $e');
    });
  } catch (e) {
    Logger.debug('WAV export not started: $e');
  }
}

RecordingWavExporter _defaultCreate(String? Function() activeRecordingId, Directory docs, Directory tmp) {
  final wal = ServiceManager.instance().wal;
  final exporter = RecordingWavExporter(
    store: MediaStoreChannel(),
    loadWals: () => (wal.getSyncs() as WalSyncs).getAllWals(),
    activeRecordingId: activeRecordingId,
    uid: () => SharedPreferencesUtil().uid,
    docsDir: docs,
    tmpDir: tmp,
  );
  wal.subscribe(exporter, exporter);
  return exporter;
}

@visibleForTesting
void startAlfredWavExportWith(
  CaptureProvider provider, {
  required bool isAndroid,
  required RecordingWavExporter Function(String? Function() activeRecordingId) create,
}) {
  try {
    if (!isAndroid) return;
    _provider = provider;
    if (_exporter != null) return;
    final exporter = _exporter = create(() => _provider?.activeRecordingId);
    exporter.start().catchError((Object e) {
      Logger.debug('WAV export start failed: $e');
    });
  } catch (e) {
    Logger.debug('WAV export not started: $e');
  }
}

@visibleForTesting
void resetAlfredWavExportForTest() {
  _exporter?.dispose();
  _exporter = null;
  _provider = null;
  _dirs = null;
}
