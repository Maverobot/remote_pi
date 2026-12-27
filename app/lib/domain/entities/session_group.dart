/// The same room id can occur on different machines. Labels are snapshots,
/// not part of identity, so a rename never changes membership.
typedef SessionKey = ({String epk, String roomId});
typedef SessionMember = ({SessionKey key, String name, String machine});

class SessionGroup {
  final int id;
  final String name;
  final List<SessionMember> members;

  SessionGroup(this.id, this.name, Iterable<SessionMember> members)
    : members = List.unmodifiable(members);
}

class SessionGroups {
  final int nextId;
  final List<SessionGroup> groups;
  final Map<String, Set<SessionKey>> dismissed;

  const SessionGroups.empty()
    : nextId = 1,
      groups = const [],
      dismissed = const {};

  SessionGroups(
    this.nextId,
    Iterable<SessionGroup> groups,
    Map<String, Set<SessionKey>> dismissed,
  ) : groups = List.unmodifiable(groups),
      dismissed = Map.unmodifiable({
        for (final entry in dismissed.entries)
          entry.key: Set<SessionKey>.unmodifiable(entry.value),
      });
}
