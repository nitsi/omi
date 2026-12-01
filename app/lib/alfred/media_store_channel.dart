import 'package:flutter/services.dart';

/// Android MediaStore publisher (`com.omi/media_store`). Faked in unit tests.
abstract class MediaStoreApi {
  /// Returns `published` or `alreadyPublished`.
  Future<String> publishAudio(String srcPath, String displayName);
  Future<bool> isPublished(String displayName);
  Future<int> deletePending();
  Future<int> sdkInt();
}

class MediaStoreChannel implements MediaStoreApi {
  static const _channel = MethodChannel('com.omi/media_store');

  @override
  Future<String> publishAudio(String srcPath, String displayName) async =>
      (await _channel.invokeMethod<String>('publishAudio', {'srcPath': srcPath, 'displayName': displayName}))!;

  @override
  Future<bool> isPublished(String displayName) async =>
      (await _channel.invokeMethod<bool>('isPublished', {'displayName': displayName}))!;

  @override
  Future<int> deletePending() async => (await _channel.invokeMethod<int>('deletePending'))!;

  @override
  Future<int> sdkInt() async => (await _channel.invokeMethod<int>('sdkInt'))!;
}
