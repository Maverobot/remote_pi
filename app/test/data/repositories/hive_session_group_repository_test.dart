import 'dart:io';

import 'package:app/data/local/boxes.dart';
import 'package:app/data/repositories/hive_session_group_repository.dart';
import 'package:app/domain/entities/session_group.dart';
import 'package:app/domain/repositories/session_group_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

const _a = (key: (epk: 'a', roomId: 'same'), name: 'project', machine: 'Mac');
const _b = (key: (epk: 'b', roomId: 'same'), name: 'project', machine: 'Linux');
const _other = (
  key: (epk: 'b', roomId: 'other'),
  name: 'other',
  machine: 'Linux',
);

void main() {
  late Directory dir;
  late HiveSessionGroupRepository repo;
  final boxes = LocalBoxes();

  Future<void> reopen() async {
    await Hive.close();
    await LocalBoxes.initForTest(dir.path);
    repo = HiveSessionGroupRepository(boxes);
  }

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('session_groups_');
    await LocalBoxes.initForTest(dir.path);
  });
  setUp(() async {
    await boxes.sessionGroupsBox().clear();
    repo = HiveSessionGroupRepository(boxes);
  });
  tearDownAll(() async {
    await Hive.close();
    await dir.delete(recursive: true);
  });

  test(
    'overlapping saves across Hive compaction keep the newest snapshot',
    () async {
      await repo.create('one', const []);
      await repo.create('two', const []);
      // 2 creates + 59 renames leave the box one write short of Hive's
      // default compaction (more than 60 deleted entries), so the two
      // overlapping puts below are the ones that trigger it.
      for (var i = 0; i < 59; i++) {
        await repo.rename(repo.snapshot.groups.first.id, 'one $i');
      }
      final [one, two] = repo.snapshot.groups;
      // Two moves submitted back to back, without awaiting the first.
      final first = repo.assign(one.id, _a);
      final second = repo.assign(two.id, _other);
      await Future.wait([first, second]);
      int count(int id) => repo.persistedSnapshot.groups
          .firstWhere((g) => g.id == id)
          .members
          .length;
      expect([count(one.id), count(two.id)], [1, 1]);
      await reopen();
      expect([count(one.id), count(two.id)], [1, 1]);
    },
  );

  test('out-of-range ids are dropped so allocated ids stay unique', () async {
    await boxes.sessionGroupsBox().put('groups', {
      'next_id': 9223372036854775807,
      'groups': [
        {'id': 42, 'name': 'keep', 'members': []},
        {'id': 9223372036854775807, 'name': 'corrupt', 'members': []},
        {'id': 41, 'name': 'also', 'members': []},
      ],
    });
    await reopen();
    expect(repo.snapshot.groups.map((g) => g.id), [42, 41]);
    await repo.create('new', const []);
    final ids = repo.snapshot.groups.map((g) => g.id).toList();
    expect(ids.toSet(), hasLength(ids.length));
    expect(ids.last, 43);
    await repo.assign(42, _a);
    expect(
      repo.snapshot.groups.where((g) => g.members.any((m) => m.key == _a.key)),
      hasLength(1),
    );
  });

  test(
    'empty store has no groups or dismissals and needs no migration',
    () async {
      expect(repo.snapshot.groups, isEmpty);
      expect(repo.snapshot.dismissed, isEmpty);
      await repo.reconcile({'a'}, {_a.key: _a});
      expect(boxes.sessionGroupsBox().isEmpty, isTrue);
    },
  );

  test(
    'partial Hive data preserves valid groups and repairs stale ids',
    () async {
      await boxes.sessionGroupsBox().put('groups', {
        'next_id': 2,
        'groups': [
          null,
          {'id': 'bad', 'name': 'ignored'},
          {'id': 42, 'name': '  ', 'members': []},
          {'id': 3, 'name': 'invalid', 'members': 'bad'},
          {
            'id': 9,
            'name': 'First',
            'members': [
              4,
              {'epk': 1, 'room_id': 'same'},
              {'epk': 'a', 'room_id': ''},
              {'epk': 'a', 'room_id': 'same', 'name': 'saved'},
            ],
          },
          {'id': 9, 'name': 'duplicate'},
          {
            'id': 2,
            'name': 'Second',
            'members': [
              {'epk': 'a', 'room_id': 'same'},
              {'epk': 'b', 'room_id': 'same', 'machine': 42},
            ],
          },
        ],
      });
      await reopen();
      expect(repo.snapshot.dismissed, isEmpty);
      expect(repo.snapshot.groups.map((group) => group.name), [
        'First',
        'Second',
      ]);
      expect(repo.snapshot.groups.first.members.single, (
        key: _a.key,
        name: 'saved',
        machine: '',
      ));
      expect(repo.snapshot.groups.last.members.single, (
        key: _b.key,
        name: '',
        machine: '',
      ));
      await repo.create('Third', []);
      expect(repo.snapshot.groups.last.id, 10);
    },
  );

  test('malformed dismissal rows do not discard valid identities', () async {
    await boxes.sessionGroupsBox().put('groups', {
      'dismissed': {
        'bad': false,
        'project': [
          null,
          {'epk': 'a'},
          {'epk': 'a', 'room_id': 'same'},
        ],
      },
    });
    await reopen();
    expect(repo.snapshot.nextId, 1);
    expect(repo.snapshot.groups, isEmpty);
    expect(repo.snapshot.dismissed, {
      'project': {_a.key},
    });
  });

  test(
    'HiveError rolls back to the last completed write even if the box closed',
    () async {
      final before = repo.snapshot;
      final write = repo.create('Saved', [_a]);
      expect(repo.persistedSnapshot, same(before));
      await write;
      final saved = repo.snapshot;
      await boxes.sessionGroupsBox().close();
      try {
        await expectLater(
          repo.rename(saved.groups.single.id, 'Lost'),
          throwsA(
            isA<SessionGroupSaveException>().having(
              (e) => e.cause,
              'cause',
              isA<HiveError>(),
            ),
          ),
        );
        expect(repo.snapshot, same(saved));
        expect(repo.persistedSnapshot, same(saved));
      } finally {
        await reopen();
      }
      expect(repo.snapshot.groups.single.name, 'Saved');
    },
  );

  test(
    'standalone empty group persists and accepts drops after restart',
    () async {
      await repo.create('Empty', []);
      await reopen();
      final group = repo.snapshot.groups.single;
      expect(group.members, isEmpty);
      await repo.assign(group.id, _a);
      await reopen();
      expect(repo.snapshot.groups.single.members, [_a]);
    },
  );

  test(
    'ordered creation, rename, assign, move, remove and delete survive reopen',
    () async {
      await repo.create('first', [_a, _a]);
      final first = repo.snapshot.groups.single.id;
      await repo.assign(first, _b);
      await repo.assign(first, _a);
      await repo.rename(first, '  Renamed  ');
      await repo.create('second', [_other]);
      final second = repo.snapshot.groups.last.id;
      await reopen();
      expect(repo.snapshot.groups.map((g) => g.name), ['Renamed', 'second']);
      expect(repo.snapshot.groups.first.members, [_a, _b]);
      await repo.assign(second, _a);
      await reopen();
      expect(repo.snapshot.groups.first.members, [_b]);
      expect(repo.snapshot.groups.last.members, [_other, _a]);
      await repo.create('third', [_a, _b]);
      expect(repo.snapshot.groups.first.members, isEmpty);
      expect(repo.snapshot.groups[1].members, [_other]);
      await repo.remove(_b.key);
      await repo.delete(second);
      await reopen();
      expect(repo.snapshot.groups.map((g) => g.name), ['Renamed', 'third']);
      expect(repo.snapshot.groups.expand((g) => g.members), [_a]);
      expect(
        () => repo.snapshot.groups.first.members.add(_b),
        throwsUnsupportedError,
      );
    },
  );

  test(
    'refresh labels, keep absent rooms and prune revoked peers only',
    () async {
      await repo.create('project', [_a, _b, _other]);
      await repo.dismiss('project', [_a.key, _b.key]);
      const SessionMember updated = (
        key: (epk: 'a', roomId: 'same'),
        name: 'fresh',
        machine: 'Studio',
      );
      await repo.reconcile({'a', 'b'}, {_a.key: updated});
      await reopen();
      expect(repo.snapshot.groups.single.members, [updated, _b, _other]);
      expect(repo.snapshot.dismissed['project'], {_a.key, _b.key});
      final unchanged = repo.snapshot;
      await repo.reconcile({'a', 'b'}, {});
      expect(repo.snapshot, same(unchanged));
      await repo.reconcile({'a'}, {});
      await reopen();
      expect(repo.snapshot.groups.single.members, [updated]);
      expect(repo.snapshot.dismissed['project'], {_a.key});
      await repo.reconcile({}, {});
      await reopen();
      expect(repo.snapshot.groups.single.members, isEmpty);
      expect(repo.snapshot.dismissed, isEmpty);
    },
  );
}
