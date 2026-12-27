import 'package:app/data/local/boxes.dart';
import 'package:app/data/local/records/session_groups_record.dart';
import 'package:app/domain/entities/session_group.dart';
import 'package:app/domain/repositories/session_group_repository.dart';
import 'package:hive/hive.dart';

class HiveSessionGroupRepository extends SessionGroupRepository {
  HiveSessionGroupRepository(LocalBoxes boxes)
    : _box = boxes.sessionGroupsBox();

  final Box<dynamic> _box;
  static const _key = 'groups';
  late SessionGroups _persisted = _read();
  SessionGroups? _pending;
  // Writes run one at a time in submission order. Overlapping Hive puts can
  // complete out of order (e.g. during compaction), which would let an older
  // snapshot overwrite a newer successful one.
  Future<void> _tail = Future<void>.value();

  SessionGroups _read() {
    final raw = _box.get(_key);
    return raw is Map
        ? SessionGroupsRecord.fromJson(raw)
        : const SessionGroups.empty();
  }

  @override
  SessionGroups get snapshot => _pending ?? _persisted;

  @override
  SessionGroups get persistedSnapshot => _persisted;

  @override
  Future<void> save(SessionGroups next) {
    _pending = next;
    final run = _tail.then((_) => _write(next));
    _tail = run.catchError((Object _) {});
    return run;
  }

  Future<void> _write(SessionGroups next) async {
    try {
      await _box.put(_key, SessionGroupsRecord.toJson(next));
      _persisted = next;
    } on HiveError catch (error) {
      throw SessionGroupSaveException(error);
    } on Exception catch (error) {
      throw SessionGroupSaveException(error);
    } finally {
      if (identical(_pending, next)) _pending = null;
    }
  }
}
