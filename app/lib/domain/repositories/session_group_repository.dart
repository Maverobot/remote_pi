import 'package:app/domain/contracts/repository.dart';
import 'package:app/domain/entities/session_group.dart';

class SessionGroupSaveException implements Exception {
  const SessionGroupSaveException(this.cause);
  final Object cause;
}

/// Membership moves are a single local write, including a move to a new group.
abstract class SessionGroupRepository extends Repository {
  /// Includes pending edits so overlapping room updates build on them.
  SessionGroups get snapshot;

  /// Only completed writes may be published to Home.
  SessionGroups get persistedSnapshot;

  Future<void> save(SessionGroups next);

  Future<void> create(String name, Iterable<SessionMember> members) {
    final current = snapshot;
    final unique = {for (final member in members) member.key: member};
    final group = SessionGroup(current.nextId, _name(name), unique.values);
    return save(
      SessionGroups(current.nextId + 1, [
        ..._excluding(unique.keys.toSet()),
        group,
      ], current.dismissed),
    );
  }

  Future<void> rename(int id, String name) => _replace([
    for (final group in snapshot.groups)
      if (group.id == id)
        SessionGroup(id, _name(name), group.members)
      else
        group,
  ]);

  Future<void> delete(int id) =>
      _replace(snapshot.groups.where((g) => g.id != id));

  /// Adding an already-grouped member moves it; adding to its own group
  /// leaves insertion order intact. A stale picker cannot orphan a member.
  Future<void> assign(int id, SessionMember member) async {
    final target = snapshot.groups.where((g) => g.id == id).firstOrNull;
    if (target == null || target.members.any((m) => m.key == member.key)) {
      return;
    }
    await _replace([
      for (final group in _excluding({member.key}))
        if (group.id == id)
          SessionGroup(id, group.name, [...group.members, member])
        else
          group,
    ]);
  }

  Future<void> remove(SessionKey key) async {
    if (snapshot.groups.any((g) => g.members.any((m) => m.key == key))) {
      await _replace(_excluding({key}));
    }
  }

  Future<void> dismiss(String name, Iterable<SessionKey> keys) => save(
    SessionGroups(snapshot.nextId, snapshot.groups, {
      ...snapshot.dismissed,
      name: {...?snapshot.dismissed[name], ...keys},
    }),
  );

  /// Missing rooms are not removals. Only loss of the pairing invalidates
  /// membership. Avoid disk writes on ordinary presence / working updates.
  Future<void> reconcile(
    Set<String> paired,
    Map<SessionKey, SessionMember> known,
  ) async {
    var changed = false;
    final groups = <SessionGroup>[];
    for (final group in snapshot.groups) {
      final members = <SessionMember>[];
      for (final member in group.members) {
        if (!paired.contains(member.key.epk)) {
          changed = true;
          continue;
        }
        final latest = known[member.key] ?? member;
        if (latest != member) changed = true;
        members.add(latest);
      }
      groups.add(SessionGroup(group.id, group.name, members));
    }
    final dismissed = <String, Set<SessionKey>>{};
    for (final entry in snapshot.dismissed.entries) {
      final kept = entry.value.where((key) => paired.contains(key.epk)).toSet();
      if (kept.length != entry.value.length) changed = true;
      if (kept.isNotEmpty) dismissed[entry.key] = kept;
    }
    if (changed) await save(SessionGroups(snapshot.nextId, groups, dismissed));
  }

  Iterable<SessionGroup> _excluding(Set<SessionKey> keys) =>
      snapshot.groups.map(
        (g) => SessionGroup(
          g.id,
          g.name,
          g.members.where((m) => !keys.contains(m.key)),
        ),
      );

  Future<void> _replace(Iterable<SessionGroup> groups) =>
      save(SessionGroups(snapshot.nextId, groups, snapshot.dismissed));

  String _name(String name) {
    if (name.trim().isEmpty) throw ArgumentError.value(name, 'name');
    return name.trim();
  }
}
