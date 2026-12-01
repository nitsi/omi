import 'dart:async';

/// Roll back download receipts, ACK pruning and progress-based read ownership.
const ringDrainRecoveryEnabled = !bool.fromEnvironment('OMI_RING_DRAIN_RECOVERY_OFF');

/// The reader owns first-data / DATA-silence cancellation. Elapsed total time
/// cannot abandon an active transfer or its pending disk/index transactions.
Future<bool> waitForRingRead(Future<bool> completion) =>
    ringDrainRecoveryEnabled ? completion : completion.timeout(const Duration(minutes: 30));

/// Decode every complete packed frame before stamping a durable ring range.
/// Zero bytes are padding. A nonzero overrun cannot become an empty-record
/// proof or authorize reclaim of samples that were never written to the WAL.
List<List<int>> decodeCustodyRingAudio(List<int> payload) {
  final frames = <List<int>>[];
  var offset = 0;
  var padded = false;
  while (offset < payload.length) {
    final size = payload[offset++];
    if (size == 0) {
      padded = true;
      continue;
    }
    final end = offset + size;
    if (end > payload.length) {
      // Pendant firmware fills the fixed 440-byte slot with frames and leaves the remainder
      // unpadded, so the last bytes read as a frame that overruns the slot (observed: seq 31849,
      // five 0xb8 Opus frames, then a "63-byte" 0xc0 tail with 58 bytes left). Those bytes are
      // not audio. Drop such a tail only when it directly follows complete frames; a nonzero
      // byte after zero padding, or a record with no complete frame, is still refused.
      if (frames.isNotEmpty && !padded) break;
      throw const FormatException('Incomplete packed ring frame');
    }
    frames.add(payload.sublist(offset, end));
    offset = end;
  }
  return frames;
}
