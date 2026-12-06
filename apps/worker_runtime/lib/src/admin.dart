import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import 'common.dart';
import 'runtime_state.dart';

Future<void> backup(File source, File destination) async {
  await destination.create(exclusive: true);
  try {
    if (!Platform.isWindows) {
      final permissions = await Process.run('chmod', [
        '600',
        destination.absolute.path,
      ]);
      if (permissions.exitCode != 0)
        throw FileSystemException('Could not protect backup', destination.path);
    }
    final input = sqlite3.open(source.path);
    try {
      input.execute('PRAGMA busy_timeout=5000; PRAGMA query_only=ON');
      final output = sqlite3.open(destination.path);
      try {
        await input.backup(output, nPage: 128).drain<void>();
        if (output.select('PRAGMA integrity_check').single.values.single !=
            'ok') {
          throw const FormatException('Backup failed integrity check');
        }
      } finally {
        output.dispose();
      }
    } finally {
      input.dispose();
    }
  } catch (_) {
    await destination.delete();
    rethrow;
  }
}

Json metrics(RuntimeState state) => {
  'timings': state.db
      .select(
        'SELECT day,label,status,samples,round(1.0*duration_us/1000/samples,3) '
        'AS mean_ms FROM runtime_metrics ORDER BY day,label,status',
      )
      .map(Map<String, Object?>.of)
      .toList(),
  'jobs': {
    for (final row in state.db.select(
      'SELECT status,count(*) count FROM jobs GROUP BY status',
    ))
      string(row['status']): row['count'],
  },
  'hourlyProviderUnits': state.one(
    'SELECT coalesce(sum(units),0) used FROM effects WHERE started>?',
    [nowSeconds() - 3600],
  )!['used'],
};

void reconcile(RuntimeState state, String id, String contents) {
  state.transaction(() {
    final job = state.one(
      "SELECT step,dispatch_input FROM jobs WHERE id=? AND status='uncertain'",
      [id],
    );
    if (job == null || job['dispatch_input'] == null)
      throw const FormatException('No uncertain effect to reconcile');
    final value = jsonDecode(contents);
    if (encode(value).length > 65536)
      throw const FormatException('Response exceeds limit');
    state.db.execute(
      'UPDATE effects SET response=?,digest=? WHERE job=? AND step=? AND response IS NULL',
      [state.seal(value), job['dispatch_input'], id, job['step']],
    );
    if (state.db.updatedRows == 0)
      throw const FormatException('No pending effect');
    state.db.execute(
      "UPDATE jobs SET status='queued',error=NULL,code=NULL WHERE id=?",
      [id],
    );
  });
}
