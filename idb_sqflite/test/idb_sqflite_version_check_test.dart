@TestOn('vm')
library;

import 'package:idb_sqflite/idb_sqflite.dart';
import 'package:path/path.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;
import 'package:test/test.dart';

/// The look at whether another connection upgraded the database: once a transaction,
/// however many stores it uses, and an upgrade is still found.
void main() {
  ffi.sqfliteFfiInit();
  final statements = <String>[];
  // The logger is sqflite's way to see each statement; it is marked experimental.
  // ignore: experimental_member_use
  final logged = SqfliteDatabaseFactoryLogger(
    ffi.databaseFactoryFfiNoIsolate,
    options: SqfliteLoggerOptions(
      type: SqfliteDatabaseFactoryLoggerType.all,
      log: (event) {
        if (event is SqfliteLoggerSqlEvent) statements.add(event.sql);
      },
    ),
  );
  final factory = getIdbFactorySqflite(logged);
  var dbIndex = 0;

  setUpAll(() async {
    await logged.setDatabasesPath(
      join('.dart_tool', 'idb_sqflite', 'test', 'version_check'),
    );
  });

  Future<Database> open(String name, {int version = 1}) => factory.open(
    name,
    version: version,
    onUpgradeNeeded: (e) {
      for (final store in ['a', 'b', 'c']) {
        if (!e.database.objectStoreNames.contains(store)) {
          e.database.createObjectStore(store);
        }
      }
    },
  );

  int versionLooks() =>
      statements.where((sql) => sql.contains('FROM __version')).length;

  test(
    'is made once in a transaction that uses three stores, and once in each transaction',
    () async {
      final name = 'once_${dbIndex++}.db';
      await factory.deleteDatabase(name);
      final db = await open(name);
      statements.clear();
      final txn = db.transaction(['a', 'b', 'c'], idbModeReadWrite);
      await txn.objectStore('a').put(1, 'k');
      await txn.objectStore('b').put(2, 'k');
      await txn.objectStore('c').put(3, 'k');
      // A second handle on a store already used.
      expect(await txn.objectStore('a').getObject('k'), 1);
      await txn.completed;
      expect(versionLooks(), 1);

      final read = db.transaction(['a', 'b'], idbModeReadOnly);
      expect(await read.objectStore('a').getObject('k'), 1);
      expect(await read.objectStore('b').getObject('k'), 2);
      await read.completed;
      expect(versionLooks(), 2);
      db.close();
    },
  );

  test(
    'still finds an upgrade by another connection, at the first store a transaction uses',
    () async {
      final name = 'upgraded_${dbIndex++}.db';
      await factory.deleteDatabase(name);
      final first = await open(name);
      // Another connection, as another process would, upgrades the file.
      // A connection of its own (sqflite hands back the same one for a path).
      final raw = await ffi.databaseFactoryFfiNoIsolate.openDatabase(
        join(await logged.getDatabasesPath(), name),
        options: ffi.OpenDatabaseOptions(singleInstance: false),
      );
      await raw.execute('UPDATE __version SET value = 2');
      await raw.close();
      final txn = first.transaction(['a', 'b'], idbModeReadWrite);
      Object? error;
      try {
        await txn.objectStore('a').put(1, 'k');
      } catch (e) {
        error = e;
      }
      try {
        await txn.completed;
      } catch (_) {}
      // Found: the transaction fails at its first store. (What it fails with is a
      // null check, not the StateError meant: making the onVersionChange event reads
      // `database.versionChangeTransaction!`, which is null outside an upgrade. That
      // is so before this change too, and is left for a change of its own.)
      expect(error, isNotNull);
      first.close();
    },
  );
}
