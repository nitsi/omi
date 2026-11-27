import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:omi/alfred/alfred_export_bootstrap.dart';
import 'package:omi/alfred/media_store_channel.dart';
import 'package:omi/alfred/recording_wav_exporter.dart';
import 'package:omi/providers/capture_provider.dart';

class _Store implements MediaStoreApi {
  @override
  Future<String> publishAudio(String srcPath, String displayName) async => 'published';
  @override
  Future<bool> isPublished(String displayName) async => false;
  @override
  Future<int> deletePending() async => 0;
  @override
  Future<int> sdkInt() async => 34;
}

class _Exporter extends RecordingWavExporter {
  _Exporter(String? Function() activeRecordingId, {this.startError})
      : super(
          store: _Store(),
          loadWals: () async => [],
          activeRecordingId: activeRecordingId,
          uid: () => 'u',
          docsDir: Directory.systemTemp,
          tmpDir: Directory.systemTemp,
        );

  final Object? startError;
  int starts = 0;

  @override
  Future<void> start() {
    starts++;
    return startError == null ? Future.value() : Future.error(startError!);
  }
}

class _Provider extends CaptureProvider {
  _Provider(this.id);
  final String? id;
  @override
  String? get activeRecordingId => id;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(resetAlfredWavExportForTest);

  test('startSwallowsErrorsAndIsIdempotent', () async {
    final a = _Provider('rec-a');
    final b = _Provider('rec-b');
    addTearDown(a.dispose);
    addTearDown(b.dispose);

    expect(
        () => startAlfredWavExportWith(a, isAndroid: true, create: (_) => throw StateError('boom')), returnsNormally);
    resetAlfredWavExportForTest();

    var creates = 0;
    late String? Function() boundId;
    _Exporter? made;
    RecordingWavExporter create(String? Function() id) {
      creates++;
      boundId = id;
      return made = _Exporter(id);
    }

    startAlfredWavExportWith(a, isAndroid: true, create: create);
    expect(boundId(), 'rec-a');
    startAlfredWavExportWith(b, isAndroid: true, create: create);
    await Future<void>.delayed(Duration.zero);
    expect(creates, 1);
    expect(made!.starts, 1);
    expect(boundId(), 'rec-b');
  });

  test('nonAndroidCreatesNothing', () {
    final a = _Provider('rec-a');
    addTearDown(a.dispose);
    var creates = 0;
    startAlfredWavExportWith(a, isAndroid: false, create: (id) {
      creates++;
      return _Exporter(id);
    });
    expect(creates, 0);
  });

  test('asyncStartErrorIsSwallowed', () async {
    final errors = <Object>[];
    final done = Completer<void>();
    runZonedGuarded(() async {
      final a = _Provider('rec-a');
      startAlfredWavExportWith(a, isAndroid: true, create: (id) => _Exporter(id, startError: StateError('async boom')));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      a.dispose();
      done.complete();
    }, (e, _) => errors.add(e));
    await done.future;
    expect(errors, isEmpty);
  });

  test('failedDirsLookupIsRetriedOnNextStart', () async {
    var calls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async {
      calls++;
      if (calls <= 2) throw PlatformException(code: 'io'); // both lookups of the first start fail
      return Directory.systemTemp.path;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), null));
    final a = _Provider('rec-a');
    addTearDown(a.dispose);
    var creates = 0;
    RecordingWavExporter create(String? Function() id, Directory docs, Directory tmp) {
      creates++;
      return _Exporter(id);
    }

    startAlfredWavExport(a, isAndroid: true, create: create);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(creates, 0);
    startAlfredWavExport(a, isAndroid: true, create: create);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(creates, 1);
  });
}
