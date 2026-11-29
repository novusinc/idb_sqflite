@TestOn('vm')
library;

import 'dart:math';

import 'package:idb_sqflite/idb_sqflite.dart';
// ignore: implementation_imports
import 'package:idb_sqflite/src/sqflite_database.dart';
// ignore: implementation_imports
import 'package:idb_sqflite/src/sqflite_object_store.dart';
// ignore: implementation_imports
import 'package:idb_sqflite/src/sqflite_query.dart';
import 'package:path/path.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;
import 'package:test/test.dart';

/// A range of a composite key is written as row values, `(k1, k2) >= (?, ?)`,
/// when the sqlite supports them (3.15), and as `(k1 > ?) OR (k1 = ? AND ...)`
/// when it does not. The two must select the same records in the same order,
/// as IndexedDB does, and the row values must be what lets sqlite seek.
void main() {
  ffi.sqfliteFfiInit();
  var sqfliteFactory = ffi.databaseFactoryFfiNoIsolate;
  var factory = getIdbFactorySqflite(sqfliteFactory);
  var dbIndex = 0;

  /// The sql the logged factory ran, statements of batches included.
  var sqlRun = <String>[];
  var loggedFactory = getIdbFactorySqflite(
    // ignore: experimental_member_use
    SqfliteDatabaseFactoryLogger(
      sqfliteFactory,
      options: SqfliteLoggerOptions(
        log: (event) {
          if (event is SqfliteLoggerSqlEvent) {
            sqlRun.add(event.sql);
          } else if (event is SqfliteLoggerBatchEvent) {
            sqlRun.addAll(event.operations.map((operation) => operation.sql));
          }
        },
      ),
    ),
  );

  /// The sql [action] runs.
  Future<List<String>> sqlOf(Future<void> Function() action) async {
    sqlRun = [];
    await action();
    return sqlRun;
  }

  setUpAll(() async {
    await sqfliteFactory.setDatabasesPath(
      join('.dart_tool', 'idb_sqflite', 'test', 'range'),
    );
  });

  /// The same stores and records in every database: an object store with one
  /// key `r` and indexes of one, two and three columns, a store with a
  /// composite primary key `p`, and a `child` store with a composite primary
  /// key joined to a `parent`.
  ///
  /// [rowValues] null lets the database probe its sqlite, a value decides.
  Future<Database> openDb(
    IdbFactory idbFactory, {
    bool? rowValues,
    bool doubles = false,
  }) async {
    var name = 'range_${dbIndex++}.db';
    await idbFactory.deleteDatabase(name);
    var db = await idbFactory.open(
      name,
      version: 1,
      onUpgradeNeeded: (e) {
        var r = e.database.createObjectStore('r', keyPath: 'id');
        r.createIndex('i1', 'a');
        r.createIndex('i2', ['a', 'b']);
        r.createIndex('i3', ['a', 'b', 'c']);
        var p = e.database.createObjectStore('p', keyPath: ['a', 'b']);
        p.createIndex('n', 'n');
        e.database.createObjectStore('parent', keyPath: 'id');
        var child = e.database.createObjectStore('child', keyPath: ['a', 'b']);
        child.createIndex('parentId', 'parentId');
      },
    );
    if (rowValues != null) {
      (db as IdbDatabaseSqflite).supportsRowValues = rowValues;
    }
    var random = Random(5);
    var txn = db.transaction(['r', 'p', 'parent', 'child'], idbModeReadWrite);
    var seen = <String>{};
    for (var i = 0; i < 500; i++) {
      var a = _pickA(random, doubles);
      var b = _pickB(random, doubles);
      var c = random.nextInt(6);
      await txn.objectStore('r').put({'id': i, 'a': a, 'b': b, 'c': c});
      if (seen.add('$a|$b|${a.runtimeType}|${b.runtimeType}')) {
        await txn.objectStore('p').put({'a': a, 'b': b, 'n': i % 17});
        await txn.objectStore('child').put({
          'a': a,
          'b': b,
          'parentId': random.nextInt(25),
        });
      }
    }
    for (var i = 0; i < 25; i++) {
      await txn.objectStore('parent').put({'id': i, 'name': 'parent $i'});
    }
    await txn.completed;
    return db;
  }

  /// Random ranges, bounds shorter, as long as and longer than the key,
  /// sharing their start or not, open or closed, one or two sided.
  List<(String, KeyRange?)> randomRanges(int seed, int count, bool doubles) {
    var random = Random(seed);
    var targets = ['i1', 'i2', 'i3', 'p'];
    var ranges = <(String, KeyRange?)>[];
    while (ranges.length < count) {
      var target = targets[random.nextInt(targets.length)];
      var columns = {'i1': 1, 'i2': 2, 'i3': 3, 'p': 2}[target]!;
      try {
        var kind = random.nextInt(10);
        KeyRange? range;
        if (kind == 0) {
          range = null;
        } else if (kind == 1) {
          range = KeyRange.lowerBound(
            columns == 1
                ? _pickA(random, doubles)
                : _bound(random, columns, null, doubles),
            random.nextBool(),
          );
        } else if (kind == 2) {
          range = KeyRange.upperBound(
            columns == 1
                ? _pickA(random, doubles)
                : _bound(random, columns, null, doubles),
            random.nextBool(),
          );
        } else if (columns == 1) {
          range = KeyRange.bound(
            _pickA(random, doubles),
            _pickA(random, doubles),
            random.nextBool(),
            random.nextBool(),
          );
        } else {
          var lower = _bound(random, columns, null, doubles);
          range = KeyRange.bound(
            lower,
            _bound(random, columns, lower, doubles),
            random.nextBool(),
            random.nextBool(),
          );
        }
        ranges.add((target, range));
      } on Object {
        // A range whose lower bound is above its upper one is refused.
      }
    }
    return ranges;
  }

  /// What every way of reading a [range] of [target] gives, as text.
  Future<List<String>> readAll(
    Database db,
    String target,
    KeyRange? range,
  ) async {
    var txn = db.transaction(target == 'p' ? 'p' : 'r', idbModeReadOnly);
    var store = txn.objectStore(target == 'p' ? 'p' : 'r');
    var index = target == 'p' ? null : store.index(target);
    var results = <String>[];
    Future<String> cursor(String direction, {required bool keysOnly}) async {
      var out = <String>[];
      if (keysOnly) {
        var cursors = index != null
            ? index.openKeyCursor(
                range: range,
                direction: direction,
                autoAdvance: true,
              )
            : store.openKeyCursor(
                range: range,
                direction: direction,
                autoAdvance: true,
              );
        await for (var c in cursors) {
          out.add('${c.key}|${c.primaryKey}');
        }
      } else {
        var cursors = index != null
            ? index.openCursor(
                range: range,
                direction: direction,
                autoAdvance: true,
              )
            : store.openCursor(
                range: range,
                direction: direction,
                autoAdvance: true,
              );
        await for (var c in cursors) {
          out.add('${c.key}|${c.primaryKey}');
        }
      }
      return out.join(';');
    }

    results.add(
      (await (index != null ? index.getAll(range) : store.getAll(range)))
          .map((e) => (e as Map).values.join(','))
          .join(';'),
    );
    results.add(
      (await (index != null ? index.getAll(range, 3) : store.getAll(range, 3)))
          .map((e) => (e as Map).values.join(','))
          .join(';'),
    );
    results.add(
      (await (index != null
              ? index.getAllKeys(range)
              : store.getAllKeys(range)))
          .join(';'),
    );
    results.add(
      '${await (index != null ? index.count(range) : store.count(range))}',
    );
    results.add(await cursor(idbDirectionNext, keysOnly: false));
    results.add(await cursor(idbDirectionPrev, keysOnly: false));
    results.add(await cursor(idbDirectionNext, keysOnly: true));
    results.add(await cursor(idbDirectionPrev, keysOnly: true));
    await txn.completed;
    return results;
  }

  group('probe', () {
    test(
      'a database probes its sqlite once, for a range of a composite key',
      () async {
        var db = await openDb(factory);
        var sqfliteDb = db as IdbDatabaseSqflite;
        expect(sqfliteDb.supportsRowValues, isNull);

        // Nothing to decide for a key of one column, or for no range at all.
        var txn = db.transaction('r', idbModeReadOnly);
        await txn.objectStore('r').index('i1').getAll(KeyRange.bound('a', 'z'));
        await txn.objectStore('r').index('i2').getAll();
        await txn.completed;
        expect(sqfliteDb.supportsRowValues, isNull);

        txn = db.transaction('r', idbModeReadOnly);
        await txn
            .objectStore('r')
            .index('i2')
            .getAll(KeyRange.bound(['files', 0], ['files', 9]));
        await txn.completed;
        expect(
          sqfliteDb.supportsRowValues,
          isTrue,
          reason: 'the sqlite under the tests has row values (3.15)',
        );
        db.close();
      },
    );

    test('a decision made for the database is not probed again', () async {
      var db = await openDb(factory, rowValues: false);
      var txn = db.transaction('r', idbModeReadOnly);
      await txn
          .objectStore('r')
          .index('i2')
          .getAll(KeyRange.bound(['files', 0], ['files', 9]));
      await txn.completed;
      expect((db as IdbDatabaseSqflite).supportsRowValues, isFalse);
      db.close();
    });
  });

  group('sql', () {
    SqfliteSelectQuery query(KeyRange range, {required bool rowValues}) {
      var query = SqfliteSelectQuery(
        ['pk'],
        'r__i3__j',
        ['k1', 'k2', 'k3'],
        range,
        idbDirectionNext,
        compositeKey: true,
      )..rowValues = rowValues;
      query.buildParameters();
      return query;
    }

    test('row values compare the columns of a bound together', () {
      var q = query(
        KeyRange.bound(['a', 1, 2], ['a', 3, 4], false, true),
        rowValues: true,
      );
      expect(
        q.sqlWhere,
        '((k1, k2, k3) >= (?, ?, ?)) AND ((k1, k2, k3) < (?, ?, ?))',
      );
      expect(q.sqlWhereArgs, ['a', 1, 2, 'a', 3, 4]);
    });

    test('a bound with fewer values than the key compares those columns', () {
      var q = query(KeyRange.bound(['a', 1], ['b', 3]), rowValues: true);
      // Shorter than the key: a key that starts with the bound is after it.
      expect(q.sqlWhere, '((k1, k2) >= (?, ?)) AND ((k1, k2) < (?, ?))');
      expect(q.sqlWhereArgs, ['a', 1, 'b', 3]);
    });

    test('a bound of one value is a plain comparison either way', () {
      var q = query(KeyRange.bound(['a'], ['b']), rowValues: true);
      expect(q.sqlWhere, '(k1 >= ?) AND (k1 < ?)');
    });

    test('without row values the expansion is written, as before', () {
      var q = query(KeyRange.bound(['a', 1], ['a', 3]), rowValues: false);
      // Shorter than the key (three columns): a key that starts with the
      // upper bound is after it, so the last column is compared strictly.
      expect(
        q.sqlWhere,
        '((k1 > ?) OR (k1 = ? AND (k2 >= ?))) AND '
        '((k1 < ?) OR (k1 = ? AND (k2 < ?)))',
      );
      expect(q.sqlWhereArgs, ['a', 'a', 1, 'a', 'a', 3]);
    });
  });

  group('plan', () {
    test(
      'a range of a composite key is one index seek, sorted by the index',
      () async {
        var db = await openDb(factory);
        var sqfliteDb = db as IdbDatabaseSqflite;
        // Probe.
        var txn = db.transaction('r', idbModeReadOnly);
        await txn
            .objectStore('r')
            .index('i2')
            .getAll(KeyRange.bound(['files', 0], ['files', 9]));
        await txn.completed;
        if (sqfliteDb.supportsRowValues != true) {
          markTestSkipped('this sqlite has no row values');
          return;
        }
        for (var range in [
          KeyRange.bound(['files', 0], ['files', 9]),
          KeyRange.lowerBound(['files', 0]),
          KeyRange.upperBound(['files', 9]),
          KeyRange.bound(['a', 0], ['z', 9]),
        ]) {
          var q = SqfliteSelectQuery(
            ['pk'],
            'r__i2__j',
            ['k1', 'k2'],
            range,
            idbDirectionNext,
            limit: 5,
            compositeKey: true,
          )..rowValues = true;
          q.buildParameters();
          var plan = await sqfliteDb.sqlDb!.rawQuery(
            'EXPLAIN QUERY PLAN SELECT pk FROM r__i2__j WHERE ${q.sqlWhere} '
            'ORDER BY k1, k2, pk LIMIT 5',
            q.sqlWhereArgs,
          );
          var details = plan.map((row) => row['detail'].toString()).toList();
          var reason = 'range $range, got $details';
          expect(
            details.any((detail) => detail.contains('MULTI-INDEX OR')),
            isFalse,
            reason: 'a union of index lookups reads the whole range, $reason',
          );
          expect(
            details.any((detail) => detail.startsWith('SEARCH r__i2 ')),
            isTrue,
            reason: 'the index table must be searched, $reason',
          );
          expect(
            details.any((detail) => detail == 'USE TEMP B-TREE FOR ORDER BY'),
            isFalse,
            reason: 'the order must come from the index, $reason',
          );
        }
        db.close();
      },
    );
  });

  group('the sql that runs', () {
    const rowValuesSql = '(k1, k2) >= (?, ?)';
    const expansionSql = '(k1 > ?) OR (k1 = ? AND (k2 >= ?))';

    test('a read, a delete and a join write the range as row values', () async {
      var db = await openDb(loggedFactory);
      var read = await sqlOf(() async {
        var txn = db.transaction('r', idbModeReadOnly);
        await txn
            .objectStore('r')
            .index('i2')
            .getAll(KeyRange.bound(['files', 0], ['icons', 9]), 5);
        await txn.completed;
      });
      expect(read.where((sql) => sql.contains(rowValuesSql)), isNotEmpty);
      expect(read.where((sql) => sql.contains(expansionSql)), isEmpty);

      var delete = await sqlOf(() async {
        var txn = db.transaction('p', idbModeReadWrite);
        await txn
            .objectStore('p')
            .delete(KeyRange.bound(['files', 2], ['icons', 7]));
        await txn.completed;
      });
      expect(
        delete.where(
          (sql) =>
              sql.startsWith('DELETE') && sql.contains('(pk1, pk2) >= (?, ?)'),
        ),
        isNotEmpty,
        reason: 'the records and their index rows are deleted by the range',
      );

      var join = await sqlOf(() async {
        var txn = db.transaction(['child', 'parent'], idbModeReadOnly);
        var child = txn.objectStore('child') as IdbObjectStoreSqflite;
        await child.joinedRowList(
          joinStoreName: 'parent',
          joinKeyPath: 'parentId',
          range: KeyRange.bound(['files', 0], ['icons', 9]),
          limit: 5,
        );
        await txn.completed;
      });
      expect(
        join.where(
          (sql) => sql.contains('JOIN') && sql.contains('(pk1, pk2) >= (?, ?)'),
        ),
        isNotEmpty,
      );
      db.close();
    });

    test(
      'where row values are not supported the expansion is written',
      () async {
        var db = await openDb(loggedFactory, rowValues: false);
        var read = await sqlOf(() async {
          var txn = db.transaction('r', idbModeReadOnly);
          await txn
              .objectStore('r')
              .index('i2')
              .getAll(KeyRange.bound(['files', 0], ['icons', 9]), 5);
          await txn.completed;
        });
        expect(read.where((sql) => sql.contains(expansionSql)), isNotEmpty);
        expect(read.where((sql) => sql.contains(rowValuesSql)), isEmpty);

        var delete = await sqlOf(() async {
          var txn = db.transaction('p', idbModeReadWrite);
          await txn
              .objectStore('p')
              .delete(KeyRange.bound(['files', 2], ['icons', 7]));
          await txn.completed;
        });
        expect(delete.where((sql) => sql.contains('(pk1, pk2) >=')), isEmpty);
        var join = await sqlOf(() async {
          var txn = db.transaction(['child', 'parent'], idbModeReadOnly);
          var child = txn.objectStore('child') as IdbObjectStoreSqflite;
          await child.joinedRowList(
            joinStoreName: 'parent',
            joinKeyPath: 'parentId',
            range: KeyRange.bound(['files', 0], ['icons', 9]),
            limit: 5,
          );
          await txn.completed;
        });
        expect(join.where((sql) => sql.contains('(pk1, pk2) >=')), isEmpty);
        expect(join.where((sql) => sql.contains('JOIN')), isNotEmpty);
        db.close();
      },
    );
  });

  group('same records', timeout: const Timeout(Duration(minutes: 3)), () {
    test(
      'row values, the expansion and the memory implementation agree',
      () async {
        var withRowValues = await openDb(factory);
        var withExpansion = await openDb(factory, rowValues: false);
        var memory = await openDb(newIdbFactoryMemory());
        var ranges = randomRanges(11, 120, false);
        for (var (target, range) in ranges) {
          var reason = '$target $range';
          var expected = await readAll(memory, target, range);
          expect(
            await readAll(withRowValues, target, range),
            expected,
            reason: 'row values, $reason',
          );
          expect(
            await readAll(withExpansion, target, range),
            expected,
            reason: 'expansion, $reason',
          );
        }
        expect((withRowValues as IdbDatabaseSqflite).supportsRowValues, isTrue);
        withRowValues.close();
        withExpansion.close();
        memory.close();
      },
    );

    test('negative numbers and doubles agree between the two ways', () async {
      var withRowValues = await openDb(factory, doubles: true);
      var withExpansion = await openDb(
        factory,
        rowValues: false,
        doubles: true,
      );
      for (var (target, range) in randomRanges(23, 80, true)) {
        expect(
          await readAll(withRowValues, target, range),
          await readAll(withExpansion, target, range),
          reason: '$target $range',
        );
      }
      withRowValues.close();
      withExpansion.close();
    });
  });

  group('delete a range', () {
    test('removes the same records and their index rows either way', () async {
      var ranges = [
        KeyRange.bound(['files', 2], ['icons', 7]),
        KeyRange.lowerBound(['zzz', 0], true),
        KeyRange.upperBound([2, 3]),
        KeyRange.bound(['files', 0], ['files', 4], true, true),
      ];
      var remaining = <List<String>>[];
      for (var rowValues in [null, false]) {
        var db = await openDb(factory, rowValues: rowValues);
        var txn = db.transaction('p', idbModeReadWrite);
        for (var range in ranges) {
          await txn.objectStore('p').delete(range);
        }
        await txn.completed;
        txn = db.transaction('p', idbModeReadOnly);
        var store = txn.objectStore('p');
        var keys = (await store.getAllKeys()).map((e) => '$e').toList();
        // The index follows the store: no row left behind, none missing.
        expect(await store.index('n').count(), keys.length);
        expect(
          (await store.index('n').getAllKeys()).map((e) => '$e').toSet(),
          keys.toSet(),
        );
        await txn.completed;
        remaining.add(keys);
        expect(
          (db as IdbDatabaseSqflite).supportsRowValues,
          rowValues ?? isTrue,
          reason: 'the delete decides like a read',
        );
        db.close();
      }
      expect(remaining[0], remaining[1]);
      expect(remaining[0], isNotEmpty);
    });
  });

  group('join', () {
    test(
      'a join over a range of a composite key gives the same rows',
      () async {
        var results = <List<String>>[];
        var ranges = <KeyRange?>[
          null,
          KeyRange.bound(['files', 0], ['files', 9]),
          KeyRange.lowerBound(['icons', 3]),
          KeyRange.upperBound([2, 5], true),
          KeyRange.bound(['a', 0], ['zzz', 9]),
        ];
        for (var rowValues in [null, false]) {
          var db = await openDb(factory, rowValues: rowValues);
          var out = <String>[];
          for (var range in ranges) {
            for (var direction in [idbDirectionNext, idbDirectionPrev]) {
              var txn = db.transaction(['child', 'parent'], idbModeReadOnly);
              var child = txn.objectStore('child') as IdbObjectStoreSqflite;
              var rows = await child.joinedRowList(
                joinStoreName: 'parent',
                joinKeyPath: 'parentId',
                range: range,
                direction: direction,
                limit: 7,
              );
              await txn.completed;
              expect(rows, isNotNull, reason: 'the join runs natively');
              out.add(
                rows!
                    .map(
                      (r) =>
                          '${r.primaryKey}|${r.joinKey}|${r.joinedPrimaryKey}',
                    )
                    .join(';'),
              );
            }
          }
          results.add(out);
          db.close();
        }
        expect(results[0], results[1]);
        expect(results[0].any((r) => r.isNotEmpty), isTrue);
      },
    );
  });
}

Object _pickA(Random random, bool doubles) {
  var values = <Object>['files', 'icons', 'zzz', 1, 2, 3];
  if (doubles) values.addAll([-1, 2.5, -0.5, 'é']);
  return values[random.nextInt(values.length)];
}

Object _pickB(Random random, bool doubles) {
  if (random.nextInt(10) == 0) return ['x', 'y'][random.nextInt(2)];
  if (doubles && random.nextInt(8) == 0) return (random.nextInt(24) - 12) / 4;
  return random.nextInt(12) - (doubles ? 2 : 0);
}

/// A bound of the key columns, mostly as many values as columns, sharing its
/// start with [like] most of the time.
List<Object> _bound(
  Random random,
  int columns,
  List<Object>? like,
  bool doubles,
) {
  var length = random.nextInt(10) < 8
      ? columns
      : 1 + random.nextInt(columns + 1 > 3 ? 3 : columns + 1);
  var out = <Object>[];
  for (var i = 0; i < length; i++) {
    if (like != null && i < like.length && random.nextInt(10) < 9) {
      out.add(like[i]);
    } else {
      out.add(
        i == 0
            ? _pickA(random, doubles)
            : (i == 1 ? _pickB(random, doubles) : random.nextInt(6)),
      );
    }
  }
  return out;
}
