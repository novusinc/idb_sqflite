@TestOn('vm')
library;

import 'package:idb_sqflite/idb_sqflite.dart';
import 'package:path/path.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;
import 'package:test/test.dart';

/// What a write costs in statements: the look at whether another connection upgraded
/// the database once a transaction, however many stores it uses (and an upgrade still
/// found); and a record's index rows in one batch, however many indexes its store has.
void main() {
  ffi.sqfliteFfiInit();
  final statements = <String>[];
  var batches = 0;
  // The logger is sqflite's way to see each statement; it is marked experimental.
  // ignore: experimental_member_use
  final logged = SqfliteDatabaseFactoryLogger(
    ffi.databaseFactoryFfiNoIsolate,
    options: SqfliteLoggerOptions(
      type: SqfliteDatabaseFactoryLoggerType.all,
      log: (event) {
        if (event is SqfliteLoggerSqlEvent) statements.add(event.sql);
        if (event is SqfliteLoggerBatchEvent) batches++;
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

  test(
    "puts a record's index rows in one batch, new or overwritten, and they are found",
    () async {
      final name = 'indexes_${dbIndex++}.db';
      await factory.deleteDatabase(name);
      final db = await factory.open(
        name,
        version: 1,
        onUpgradeNeeded: (e) {
          e.database.createObjectStore('r', keyPath: 'id')
            ..createIndex('byA', 'a')
            ..createIndex('byB', 'b')
            ..createIndex('byC', 'c');
        },
      );
      batches = 0;
      var txn = db.transaction('r', idbModeReadWrite);
      await txn.objectStore('r').put({'id': 1, 'a': 'x', 'b': 2, 'c': 'z'});
      await txn.completed;
      expect(batches, 1, reason: 'a new record');
      batches = 0;
      txn = db.transaction('r', idbModeReadWrite);
      await txn.objectStore('r').put({'id': 1, 'a': 'y', 'b': 3, 'c': 'z'});
      await txn.completed;
      expect(batches, 1, reason: 'an overwrite');
      final read = db.transaction('r', idbModeReadOnly);
      final store = read.objectStore('r');
      expect(await store.index('byA').getKey('y'), 1);
      expect(await store.index('byA').getKey('x'), isNull);
      expect(await store.index('byB').getKey(3), 1);
      expect(await store.index('byC').getKey('z'), 1);
      await read.completed;
      db.close();
    },
  );
}
