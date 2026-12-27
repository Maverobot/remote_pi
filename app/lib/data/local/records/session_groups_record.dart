import 'package:app/domain/entities/session_group.dart';

/// A single Hive value preserves creation/insertion order and atomic moves.
class SessionGroupsRecord {
  static Map<String, dynamic> toJson(SessionGroups value) => {
    'next_id': value.nextId,
    'groups': [
      for (final group in value.groups)
        {
          'id': group.id,
          'name': group.name,
          'members': [
            for (final member in group.members)
              {
                'epk': member.key.epk,
                'room_id': member.key.roomId,
                'name': member.name,
                'machine': member.machine,
              },
          ],
        },
    ],
    'dismissed': {
      for (final entry in value.dismissed.entries)
        entry.key: [
          for (final key in entry.value)
            {'epk': key.epk, 'room_id': key.roomId},
        ],
    },
  };

  static SessionKey? _key(Object? row) {
    if (row case {'epk': String epk, 'room_id': String roomId}) {
      if (epk.trim().isNotEmpty && roomId.trim().isNotEmpty) {
        return (epk: epk, roomId: roomId);
      }
    }
    return null;
  }

  /// Ids at or above this are treated as corrupt, so `id + 1` never overflows
  /// and the next allocated id stays positive and unused.
  static const _maxId = 1 << 31;

  static SessionGroups fromJson(Map<dynamic, dynamic> json) {
    final groups = <SessionGroup>[];
    final ids = <int>{};
    final assigned = <SessionKey>{};
    var nextId = 1;
    if (json['groups'] case List rows) {
      for (final row in rows.whereType<Map>()) {
        final id = row['id'];
        final name = row['name'];
        final members = row['members'] ?? const [];
        if (id is! int ||
            id < 1 ||
            id >= _maxId ||
            name is! String ||
            name.trim().isEmpty ||
            members is! List ||
            !ids.add(id)) {
          continue;
        }
        if (id >= nextId) nextId = id + 1;
        final valid = <SessionMember>[];
        for (final member in members.whereType<Map>()) {
          final key = _key(member);
          if (key == null || !assigned.add(key)) continue;
          valid.add((
            key: key,
            name: member['name'] is String ? member['name'] : '',
            machine: member['machine'] is String ? member['machine'] : '',
          ));
        }
        groups.add(SessionGroup(id, name, valid));
      }
    }
    if (json['next_id'] case int saved when saved > nextId && saved <= _maxId) {
      nextId = saved;
    }
    final dismissed = <String, Set<SessionKey>>{};
    if (json['dismissed'] case Map entries) {
      for (final entry in entries.entries) {
        final name = entry.key;
        final keys = entry.value;
        if (name is! String || name.trim().isEmpty || keys is! List) continue;
        final valid = keys.map(_key).whereType<SessionKey>().toSet();
        if (valid.isNotEmpty) dismissed[name] = valid;
      }
    }
    return SessionGroups(nextId, groups, dismissed);
  }
}
