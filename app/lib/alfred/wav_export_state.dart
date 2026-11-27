import 'dart:convert';
import 'dart:io';

/// A batch whose publish started; written before publishing so a crash can be
/// reconciled on the next launch.
class ExportIntent {
  final String name;
  final List<String> memberBasenames;
  const ExportIntent(this.name, this.memberBasenames);
}

class RetryEntry {
  final int attempts;
  final DateTime nextAt;
  const RetryEntry(this.attempts, this.nextAt);
}

const _backoff = [Duration(minutes: 1), Duration(minutes: 5), Duration(minutes: 30), Duration(hours: 2)];

/// Persisted exporter state. Identity strings are WAL file basenames.
class WavExportState {
  final Set<String> exported;
  ExportIntent? intent;
  DateTime? cutoff;
  final Map<String, RetryEntry> retry; // keyed by batch name

  WavExportState({Set<String>? exported, this.intent, this.cutoff, Map<String, RetryEntry>? retry})
      : exported = exported ?? {},
        retry = retry ?? {};

  /// Missing file: first run, no cutoff. Unparsable file: empty state with
  /// `cutoff = now`, persisted so the next load keeps the same cutoff.
  static Future<WavExportState> load(File file, {required DateTime now}) async {
    if (!await file.exists()) return WavExportState();
    try {
      return _fromJson(jsonDecode(await file.readAsString()) as Map<String, dynamic>);
    } catch (_) {
      final s = WavExportState(cutoff: now);
      await s.save(file);
      return s;
    }
  }

  static WavExportState _fromJson(Map<String, dynamic> j) {
    final i = j['intent'] as Map<String, dynamic>?;
    final c = j['cutoff'] as int?;
    return WavExportState(
      exported: (j['exported'] as List).cast<String>().toSet(),
      intent: i == null ? null : ExportIntent(i['name'] as String, (i['members'] as List).cast<String>()),
      cutoff: c == null ? null : DateTime.fromMicrosecondsSinceEpoch(c),
      retry: (j['retry'] as Map<String, dynamic>).map((k, v) {
        final e = v as Map<String, dynamic>;
        return MapEntry(k, RetryEntry(e['attempts'] as int, DateTime.fromMicrosecondsSinceEpoch(e['nextAt'] as int)));
      }),
    );
  }

  Map<String, dynamic> _toJson() => {
        'exported': exported.toList(),
        'intent': intent == null ? null : {'name': intent!.name, 'members': intent!.memberBasenames},
        'cutoff': cutoff?.microsecondsSinceEpoch,
        'retry': retry.map((k, v) => MapEntry(k, {'attempts': v.attempts, 'nextAt': v.nextAt.microsecondsSinceEpoch})),
      };

  /// Atomic: writes `<file>.tmp`, then renames it over [file].
  Future<void> save(File file) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(_toJson()), flush: true);
    await tmp.rename(file.path);
  }

  void prune(Set<String> basenamesStillOnDisk) => exported.retainWhere(basenamesStillOnDisk.contains);

  void recordFailure(String name, DateTime now) {
    final attempts = (retry[name]?.attempts ?? 0) + 1;
    final delay = _backoff[attempts <= _backoff.length ? attempts - 1 : _backoff.length - 1];
    retry[name] = RetryEntry(attempts, now.add(delay));
  }

  bool retryDue(String name, DateTime now) {
    final e = retry[name];
    return e == null || !e.nextAt.isAfter(now);
  }

  void clearRetry(String name) => retry.remove(name);

  void dropStaleRetries(Set<String> currentBatchNames) => retry.removeWhere((k, _) => !currentBatchNames.contains(k));
}
