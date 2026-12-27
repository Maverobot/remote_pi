import 'dart:async';
import 'dart:typed_data';

import 'package:app/data/preferences/preferences.dart';
import 'package:app/data/transport/channel.dart';
import 'package:app/data/transport/connection_manager.dart';
import 'package:app/data/transport/peer_channel.dart';
import 'package:app/domain/contracts/dismissed_update_store.dart';
import 'package:app/domain/contracts/update_checker.dart';
import 'package:app/domain/contracts/url_opener.dart';
import 'package:app/domain/entities/session_group.dart';
import 'package:app/domain/repositories/session_group_repository.dart';
import 'package:app/pairing/pair_request_flow.dart';
import 'package:app/protocol/protocol.dart';
import 'package:app/pairing/storage.dart';
import 'package:app/routing/adaptive.dart';
import 'package:app/ui/home/home_page.dart';
import 'package:app/ui/home/states/home_state.dart';
import 'package:app/ui/home/viewmodels/home_viewmodel.dart';
import 'package:app/ui/home/widgets/widgets.dart';
import 'package:app/ui/update/viewmodels/update_banner_viewmodel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _MemoryGroups extends SessionGroupRepository {
  @override
  SessionGroups snapshot = const SessionGroups.empty();

  @override
  SessionGroups persistedSnapshot = const SessionGroups.empty();
  Completer<void>? writeGate;

  @override
  Future<void> save(SessionGroups next) async {
    snapshot = next;
    try {
      if (writeGate != null) await writeGate!.future;
      persistedSnapshot = next;
    } finally {
      snapshot = persistedSnapshot;
    }
  }
}

class _UnusedUpdateServices extends Fake
    implements UpdateChecker, DismissedUpdateStore, UrlOpener {}

class _FakeStorage extends PairingStorage {
  List<PeerRecord> peers;
  _FakeStorage(this.peers);

  @override
  Future<List<PeerRecord>> listPeers() async => List.of(peers);

  @override
  Future<void> savePeer(PeerRecord r) async {
    peers = [r, ...peers.where((p) => p.remoteEpk != r.remoteEpk)];
  }

  @override
  Future<void> deletePeer(String epk) async {
    peers = peers.where((p) => p.remoteEpk != epk).toList();
    notifyListeners();
  }

  // Rooms persistence is exercised when a RoomAnnounced lands on a real
  // ConnectionManager (_persistRoomsForPeer). Keep it in-memory so the
  // test never touches flutter_secure_storage (no binding in unit tests).
  final Map<String, List<PersistedRoom>> _rooms = {};
  @override
  Future<void> saveRooms(String epk, List<PersistedRoom> rooms) async {
    _rooms[epk] = rooms;
  }

  @override
  Future<List<PersistedRoom>> loadRooms(String epk) async =>
      _rooms[epk] ?? const [];

  @override
  Future<void> deleteRooms(String epk) async {
    _rooms.remove(epk);
  }
}

class _FakeSecureStorage implements FlutterSecureStorage {
  final Map<String, String> _store = {};
  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => _store[key];
  @override
  Future<void> write({
    required String key,
    required String? value,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      _store.remove(key);
    } else {
      _store[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => _store.remove(key);
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

const _peerA = PeerRecord(
  remoteEpk: 'epk_A',
  sessionName: 'Pi A',
  relayUrl: 'ws://localhost',
  pairedAt: '2026-01-01T00:00:00Z',
);
const _peerB = PeerRecord(
  remoteEpk: 'epk_B',
  sessionName: 'Pi B',
  relayUrl: 'ws://localhost',
  pairedAt: '2026-01-02T00:00:00Z',
);

class _NoopTransport implements PeerTransport {
  @override
  Future<void> send(Uint8List data) async {}
  @override
  Future<Uint8List> receive() => Completer<Uint8List>().future;
  @override
  Future<void> close() async {}
}

PlainPeerChannel _channel() => PlainPeerChannel(transport: _NoopTransport());

/// Lets a test inject relay control frames (presence / rooms / working)
/// into a real ConnectionManager.
class _ControllableChannel implements IChannel, IControlLink {
  final _serverCtrl = StreamController<ServerMessage>.broadcast();
  final _controlCtrl = StreamController<ControlInbound>.broadcast();

  @override
  Stream<ServerMessage> get serverMessages => _serverCtrl.stream;
  @override
  Stream<ControlInbound> get controlFrames => _controlCtrl.stream;
  @override
  Future<void> send(ClientMessage msg) async {}
  @override
  void sendControl(Map<String, dynamic> json) {}
  @override
  Future<void> close() async {
    await _serverCtrl.close();
    await _controlCtrl.close();
  }

  void pushControl(ControlInbound m) => _controlCtrl.add(m);
}

ConnectionManager _conn({_FakeStorage? storage}) {
  return ConnectionManager(
    factory: (_, _) async => _channel(),
    storage: storage ?? _FakeStorage([]),
  );
}

void main() {
  late _MemoryGroups groups;
  setUp(() => groups = _MemoryGroups());

  group('HomeViewModel', () {
    test(
      'isRoomWorking follows the relay meta.working broadcast for ANY room — '
      'including one that is NOT the connected session, and clears when the '
      'relay says the turn ended (plan/32)',
      () async {
        // Reproduces the smoke-test bugs in sequence:
        //  1) the dot only lit for the active chat (working came from the
        //     connected peer's message channel), and
        //  2) a session that FINISHED while the app was on another chat
        //     stayed blue forever (the DB session index never got idled).
        // Home now reads ONLY ConnectionManager.isRoomWorking — the relay's
        // per-room broadcast — which has no such blind spot.
        final ch = _ControllableChannel();
        final storage = _FakeStorage([_peerA]);
        final conn = ConnectionManager(
          factory: (_, _) async => ch,
          storage: storage,
          emitDebounce: Duration.zero,
        );
        final prefs = Preferences(_FakeSecureStorage());
        final vm = HomeViewModel(storage, prefs, conn, groups);
        await conn.connectTo(_peerA);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        // Room comes online idle.
        ch.pushControl(
          const RoomAnnounced(peer: 'epk_A', roomId: 'r1', startedAt: 1),
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(vm.isRoomWorking('epk_A', 'r1'), isFalse);

        // turn_start → relay broadcasts meta.working=true.
        ch.pushControl(
          const RoomMetaUpdated(
            peer: 'epk_A',
            roomId: 'r1',
            working: true,
            hasModel: false,
            hasThinking: false,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(vm.isRoomWorking('epk_A', 'r1'), isTrue);

        // turn_end → meta.working=false → dot goes back off (this is the
        // case that previously stayed blue forever).
        ch.pushControl(
          const RoomMetaUpdated(
            peer: 'epk_A',
            roomId: 'r1',
            working: false,
            hasModel: false,
            hasThinking: false,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(vm.isRoomWorking('epk_A', 'r1'), isFalse);

        vm.dispose();
        await conn.disconnect();
        conn.dispose();
      },
    );

    test('initial state is HomeLoading', () {
      final storage = _FakeStorage([_peerA]);
      final prefs = Preferences(_FakeSecureStorage());
      final vm = HomeViewModel(storage, prefs, _conn(storage: storage), groups);
      expect(vm.state, isA<HomeLoading>());
      vm.dispose();
    });

    test('empty storage → HomeNoPeer', () async {
      final storage = _FakeStorage([]);
      final prefs = Preferences(_FakeSecureStorage());
      final vm = HomeViewModel(storage, prefs, _conn(storage: storage), groups);
      await Future<void>.delayed(Duration.zero);
      expect(vm.state, isA<HomeNoPeer>());
      vm.dispose();
    });

    test('two peers → HomeList containing both', () async {
      final storage = _FakeStorage([_peerA, _peerB]);
      final prefs = Preferences(_FakeSecureStorage());
      final vm = HomeViewModel(storage, prefs, _conn(storage: storage), groups);
      await Future<void>.delayed(Duration.zero);

      final s = vm.state as HomeList;
      expect(s.peers.map((p) => p.remoteEpk), ['epk_A', 'epk_B']);

      vm.dispose();
    });

    test('openSession writes selectedPeerEpk to Preferences', () async {
      final storage = _FakeStorage([_peerA, _peerB]);
      final prefs = Preferences(_FakeSecureStorage());
      final vm = HomeViewModel(storage, prefs, _conn(storage: storage), groups);
      await Future<void>.delayed(Duration.zero);

      await vm.openSession('epk_B');
      expect(prefs.selectedPeerEpk, 'epk_B');

      vm.dispose();
    });

    test(
      'plano app-state-normalization: openSession ONLY sets prefs '
      '(no switchTo from Home — boot races would otherwise happen)',
      () async {
        final storage = _FakeStorage([_peerA, _peerB]);
        final prefs = Preferences(_FakeSecureStorage());
        final connects = <String>[];
        final conn = ConnectionManager(
          factory: (peer, _) async {
            connects.add(peer.remoteEpk);
            return _channel();
          },
          storage: storage,
        );
        final vm = HomeViewModel(storage, prefs, conn, groups);
        await Future<void>.delayed(Duration.zero);

        await vm.openSession('epk_B');
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(prefs.selectedPeerEpk, 'epk_B');
        expect(
          connects,
          isEmpty,
          reason:
              'Home must NOT call the connection factory — chat owns '
              'the switchTo decision',
        );
        expect(conn.activePeer, isNull);

        vm.dispose();
        conn.dispose();
      },
    );

    test('openSession with unknown epk is a no-op', () async {
      final storage = _FakeStorage([_peerA]);
      final prefs = Preferences(_FakeSecureStorage());
      final vm = HomeViewModel(storage, prefs, _conn(storage: storage), groups);
      await Future<void>.delayed(Duration.zero);

      await vm.openSession('epk_unknown');
      expect(prefs.selectedPeerEpk, isNull);

      vm.dispose();
    });

    test(
      'openSession with roomId persists the composite epk:room AND '
      'awaits before returning — caller can rely on Preferences being '
      'updated before navigating to /chat (race-condition regression)',
      () async {
        final storage = _FakeStorage([_peerA]);
        final prefs = Preferences(_FakeSecureStorage());
        final vm = HomeViewModel(
          storage,
          prefs,
          _conn(storage: storage),
          groups,
        );
        await Future<void>.delayed(Duration.zero);

        // Seed prefs with a DIFFERENT room (simulating the previous
        // chat the user was looking at).
        await prefs.setSelectedRoom(epk: 'epk_A', roomId: 'room-previous');
        expect(prefs.selectedRoomId, 'room-previous');

        // Now tap a new room → openSession completes, prefs reflect it.
        await vm.openSession('epk_A', roomId: 'room-target');

        // After awaiting openSession, prefs ARE updated. If
        // ChatViewModel.bootstrap reads prefs at this point, it sees
        // the correct room.
        expect(prefs.selectedPeerEpk, 'epk_A');
        expect(prefs.selectedRoomId, 'room-target');

        vm.dispose();
      },
    );
  });

  group('HomeViewModel — presence filter (plan-38 Fase 3)', () {
    test('counts / visibleItems split rooms by liveness; setFilter re-derives '
        'without reloading', () async {
      final ch = _ControllableChannel();
      final storage = _FakeStorage([_peerA]);
      final conn = ConnectionManager(
        factory: (_, _) async => ch,
        storage: storage,
        emitDebounce: Duration.zero,
      );
      final prefs = Preferences(_FakeSecureStorage());
      final vm = HomeViewModel(storage, prefs, conn, groups);
      await conn.connectTo(_peerA);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // r1 stays live; r2 is announced then ended → cached but offline
      // (grey tile — still in _roomsByPeer, dropped from _liveRoomIds).
      ch.pushControl(
        const RoomAnnounced(peer: 'epk_A', roomId: 'r1', startedAt: 1),
      );
      ch.pushControl(
        const RoomAnnounced(peer: 'epk_A', roomId: 'r2', startedAt: 2),
      );
      ch.pushControl(const RoomEnded(peer: 'epk_A', roomId: 'r2', sinceTs: 3));
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Sanity — one live, one cached/offline.
      expect(vm.isRoomLive('epk_A', 'r1'), isTrue);
      expect(vm.isRoomLive('epk_A', 'r2'), isFalse);

      // Counts are independent of the selected tab.
      expect(vm.counts, (all: 2, online: 1, offline: 1));

      // Default tab is Online → only the live room is visible.
      expect((vm.state as HomeList).filter, HomeFilter.online);
      expect(vm.visibleItems.map((i) => i.room.roomId).toList(), ['r1']);

      // Offline → only the cached room.
      vm.setFilter(HomeFilter.offline);
      expect((vm.state as HomeList).filter, HomeFilter.offline);
      expect(vm.visibleItems.map((i) => i.room.roomId).toList(), ['r2']);

      // All → both (sorted), and the counts are unchanged.
      vm.setFilter(HomeFilter.all);
      expect(vm.visibleItems.map((i) => i.room.roomId).toList(), ['r1', 'r2']);
      expect(vm.counts, (all: 2, online: 1, offline: 1));

      vm.dispose();
      await conn.disconnect();
      conn.dispose();
    });

    test(
      'setFilter is a no-op when the tab is unchanged, and emits exactly once '
      'when it changes',
      () async {
        final storage = _FakeStorage([_peerA]);
        final prefs = Preferences(_FakeSecureStorage());
        final vm = HomeViewModel(
          storage,
          prefs,
          _conn(storage: storage),
          groups,
        );
        await Future<void>.delayed(Duration.zero);

        expect((vm.state as HomeList).filter, HomeFilter.online);
        var notifies = 0;
        vm.addListener(() => notifies++);

        vm.setFilter(HomeFilter.online); // same tab → no emit
        expect(notifies, 0);

        vm.setFilter(HomeFilter.offline); // changed → one emit
        expect(notifies, 1);
        expect((vm.state as HomeList).filter, HomeFilter.offline);

        vm.dispose();
      },
    );

    test('counts / visibleItems are empty-safe outside a HomeList', () {
      final storage = _FakeStorage([_peerA]);
      final prefs = Preferences(_FakeSecureStorage());
      final vm = HomeViewModel(storage, prefs, _conn(storage: storage), groups);

      // Synchronously still HomeLoading — the getters must not throw.
      expect(vm.state, isA<HomeLoading>());
      expect(vm.counts, (all: 0, online: 0, offline: 0));
      expect(vm.visibleItems, isEmpty);

      vm.dispose();
    });
  });

  group('HomeViewModel session groups', () {
    late _ControllableChannel channel;
    late _FakeStorage storage;
    late ConnectionManager conn;
    late HomeViewModel vm;

    Future<void> announce(List<ControlInbound> frames) async {
      final update = conn.roomsStream.first;
      for (final frame in frames) {
        channel.pushControl(frame);
      }
      await update.timeout(const Duration(seconds: 2));
    }

    setUp(() async {
      storage = _FakeStorage([_peerA, _peerB]);
      channel = _ControllableChannel();
      conn = ConnectionManager(
        factory: (_, _) async => channel,
        storage: storage,
        emitDebounce: Duration.zero,
      );
      await conn.connectTo(_peerA);
      await Future<void>.delayed(Duration.zero);
      vm = HomeViewModel(
        storage,
        Preferences(_FakeSecureStorage()),
        conn,
        groups,
      );
      await Future<void>.delayed(Duration.zero);
    });

    tearDown(() async {
      vm.dispose();
      await conn.disconnect();
      conn.dispose();
    });

    test(
      'standalone groups switch to All; drop adds, moves, ignores own group and removes',
      () async {
        await announce(const [
          RoomAnnounced(peer: 'epk_A', roomId: 'item', startedAt: 1),
        ]);
        await vm.createGroup('First');
        await vm.createGroup('Second');
        expect((vm.state as HomeList).filter, HomeFilter.all);
        final first = vm.sections.groups.first.group.id;
        final second = vm.sections.groups.last.group.id;
        final item = vm.sections.ungrouped.single;
        await vm.moveSession(item, first);
        expect(vm.sections.groups.first.items.single, item);
        expect(vm.sections.ungrouped, isEmpty);
        final snapshot = groups.snapshot;
        await vm.moveSession(item, first);
        expect(groups.snapshot, same(snapshot));
        await vm.moveSession(item, second);
        expect(vm.sections.groups.first.items, isEmpty);
        expect(vm.sections.groups.last.items.single, item);
        await vm.moveSession(item, null);
        expect(vm.sections.ungrouped.single, item);
        expect(vm.sections.groups.last.items, isEmpty);
      },
    );

    test(
      'groups precede machines, include missing rooms only offline, and retain visible order',
      () async {
        await groups.create('Cross machine', [
          (
            key: (epk: 'epk_B', roomId: 'same'),
            name: 'Last known name',
            machine: 'Studio',
          ),
          (
            key: (epk: 'epk_A', roomId: 'same'),
            name: 'Old',
            machine: 'Old machine',
          ),
        ]);
        await groups.create('Empty', []);
        await announce(const [
          RoomAnnounced(
            peer: 'epk_A',
            roomId: 'same',
            startedAt: 1,
            name: 'Project',
          ),
          RoomAnnounced(
            peer: 'epk_A',
            roomId: 'other',
            startedAt: 1,
            name: 'Another',
          ),
          RoomAnnounced(peer: 'epk_B', roomId: 'cached', startedAt: 1),
          RoomEnded(peer: 'epk_B', roomId: 'cached', sinceTs: 2),
        ]);
        expect(vm.counts, (all: 4, online: 2, offline: 2));
        expect(vm.sections.groups.single.items.single.displayName, 'Project');
        expect(vm.sections.ungrouped.single.room.roomId, 'other');
        expect(groups.snapshot.groups.first.members.last.name, 'Project');
        expect(groups.snapshot.groups.first.members.last.machine, 'Pi A');
        vm.setFilter(HomeFilter.offline);
        final missing = vm.sections.groups.single.items.single;
        expect(missing.placeholder, isNotNull);
        expect(missing.displayName, 'Last known name');
        expect(missing.machineLabel, 'Studio');
        expect(vm.sections.ungrouped.single.room.roomId, 'cached');
        vm.setFilter(HomeFilter.all);
        expect(vm.sections.groups.map((g) => g.group.name), [
          'Cross machine',
          'Empty',
        ]);
        expect(vm.visibleItems.map((i) => i.room.roomId), [
          'same',
          'same',
          'other',
          'cached',
        ]);
        expect(vm.sections.ungrouped.map((i) => i.room.roomId), [
          'other',
          'cached',
        ]);
        await announce(const [
          RoomAnnounced(
            peer: 'epk_B',
            roomId: 'same',
            startedAt: 3,
            name: 'Returned',
          ),
        ]);
        expect(vm.visibleItems.first.displayName, 'Returned');
        expect(vm.visibleItems.first.placeholder, isNull);
        expect(vm.counts, (all: 4, online: 3, offline: 1));
        vm.setFilter(HomeFilter.offline);
        expect(vm.sections.groups, isEmpty);
        await storage.deletePeer('epk_B');
        await Future<void>.delayed(Duration.zero);
        expect(groups.snapshot.groups.first.members.single.key.epk, 'epk_A');
        expect((vm.state as HomeList).filter, HomeFilter.offline);
        await storage.deletePeer('epk_A');
        await Future<void>.delayed(Duration.zero);
        vm.setFilter(HomeFilter.all);
        expect(vm.sections.groups, hasLength(2));
        expect(vm.visibleItems, isEmpty);
      },
    );

    test(
      'a stale picker moves the refreshed snapshot, including to a new group',
      () async {
        const key = (epk: 'epk_A', roomId: 'item');
        await groups.create('Source', [
          (key: key, name: 'Old', machine: 'Old Mac'),
        ]);
        await vm.createGroup('Destination');
        final stale = vm.sections.groups.first.items.single;
        expect(stale.placeholder, isNotNull);
        await announce(const [
          RoomAnnounced(
            peer: 'epk_A',
            roomId: 'item',
            startedAt: 1,
            name: 'Current',
          ),
        ]);
        final latest = (key: key, name: 'Current', machine: 'Pi A');
        await vm.moveSession(stale, vm.sections.groups.last.group.id);
        expect(groups.snapshot.groups.last.members.single, latest);
        await vm.createGroup('Another', item: stale);
        expect(groups.snapshot.groups.last.members.single, latest);
      },
    );

    test(
      'accept rechecks grouping and pairing before creating a suggestion',
      () async {
        await announce(const [
          RoomAnnounced(
            peer: 'epk_A',
            roomId: 'one',
            startedAt: 1,
            name: 'Work',
          ),
          RoomAnnounced(
            peer: 'epk_A',
            roomId: 'two',
            startedAt: 1,
            name: 'Work',
          ),
          RoomAnnounced(
            peer: 'epk_B',
            roomId: 'one',
            startedAt: 1,
            name: 'Work',
          ),
        ]);
        final stale = vm.sections.suggestion!;
        final taken = stale.members.first;
        await groups.create('Manual', [taken]);
        storage.peers = [
          _peerA,
        ]; // Pairing changed before Home received a reload.
        await vm.acceptSuggestion(stale);
        expect(groups.snapshot.groups.single.members, [taken]);
        storage.peers = [_peerA, _peerB];
        await vm.acceptSuggestion(stale);
        expect(groups.snapshot.groups.first.members, [taken]);
        expect(groups.snapshot.groups.last.members, stale.members.skip(1));
        await vm.acceptSuggestion(stale);
        expect(groups.snapshot.groups, hasLength(2));
      },
    );

    test(
      'repeated Create while accepting a suggestion creates just one group',
      () async {
        await announce(const [
          RoomAnnounced(
            peer: 'epk_A',
            roomId: 'one',
            startedAt: 1,
            name: 'Work',
          ),
          RoomAnnounced(
            peer: 'epk_B',
            roomId: 'one',
            startedAt: 1,
            name: 'Work',
          ),
        ]);
        final suggestion = vm.sections.suggestion!;
        groups.writeGate = Completer<void>();
        final first = vm.acceptSuggestion(suggestion);
        final second = vm.acceptSuggestion(suggestion);
        await Future<void>.delayed(Duration.zero);
        groups.writeGate!.complete();
        await Future.wait([first, second]);
        expect(groups.snapshot.groups.single.members, suggestion.members);
      },
    );

    test(
      'reconciliation never publishes a pending or failed label refresh',
      () async {
        await groups.create('Source', [
          (
            key: (epk: 'epk_A', roomId: 'item'),
            name: 'Saved',
            machine: 'Old Mac',
          ),
        ]);
        final saved = groups.snapshot;
        groups.writeGate = Completer<void>();
        await announce(const [
          RoomAnnounced(
            peer: 'epk_A',
            roomId: 'item',
            startedAt: 1,
            name: 'Current',
          ),
        ]);
        expect(groups.snapshot.groups.single.members.single.name, 'Current');
        expect((vm.state as HomeList).sessionGroups, same(saved));
        vm.setFilter(HomeFilter.all);
        groups.writeGate!.completeError(
          const SessionGroupSaveException('disk full'),
        );
        await Future<void>.delayed(Duration.zero);
        expect((vm.state as HomeList).sessionGroups, same(saved));
        expect((vm.state as HomeList).filter, HomeFilter.all);
        expect(vm.takeGroupSaveFailure(), isTrue);
        expect(vm.takeGroupSaveFailure(), isFalse);
      },
    );

    test(
      'dismissing a shared basename does not repeat the same set under an alias',
      () async {
        await announce(const [
          RoomAnnounced(
            peer: 'epk_A',
            roomId: 'one',
            startedAt: 1,
            cwd: '/src/project',
            name: 'Work',
          ),
          RoomAnnounced(
            peer: 'epk_B',
            roomId: 'one',
            startedAt: 1,
            cwd: '/dev/project',
            name: 'Work',
          ),
        ]);
        final suggestion = vm.sections.suggestion!;
        expect(suggestion.name, 'project');
        await vm.dismissSuggestion(suggestion);
        expect(vm.sections.suggestion, isNull);
      },
    );

    test(
      'suggestions require multiple peers, ignore grouped rooms and remember dismissed identities',
      () async {
        await announce(const [
          RoomAnnounced(
            peer: 'epk_A',
            roomId: 'one',
            startedAt: 1,
            cwd: '/src/remote_pi',
          ),
          RoomAnnounced(
            peer: 'epk_A',
            roomId: 'two',
            startedAt: 1,
            cwd: '/dev/remote_pi/',
          ),
        ]);
        expect(vm.sections.suggestion, isNull);
        await vm.createGroup('Existing', item: vm.visibleItems.first);
        await announce(const [
          RoomAnnounced(
            peer: 'epk_B',
            roomId: 'one',
            startedAt: 1,
            name: 'remote_pi',
          ),
          RoomEnded(peer: 'epk_B', roomId: 'one', sinceTs: 2),
        ]);
        final suggestion = vm.sections.suggestion!;
        expect(suggestion.name, 'remote_pi');
        expect(suggestion.members, hasLength(2));
        await vm.dismissSuggestion(suggestion);
        vm.setFilter(HomeFilter.all);
        expect(vm.sections.suggestion, isNull);
        await announce(const [
          RoomAnnounced(
            peer: 'epk_B',
            roomId: 'three',
            startedAt: 3,
            cwd: '/remote_pi',
          ),
        ]);
        final more = vm.sections.suggestion!;
        expect(more.members, hasLength(3));
        await vm.acceptSuggestion(more);
        expect(vm.sections.suggestion, isNull);
        expect(vm.sections.ungrouped, isEmpty);
        expect(vm.sections.groups.last.group.name, 'remote_pi');
        expect(vm.sections.groups.last.items, hasLength(3));
        await vm.deleteRoom('epk_B', 'one');
        expect(vm.sections.groups.last.items, hasLength(2));
        await vm.dissolveGroup(vm.sections.groups.last.group.id);
        expect(vm.sections.ungrouped, hasLength(2));
      },
    );
  });

  group('HomePage session group slivers', () {
    const project = (
      key: (epk: 'epk_A', roomId: 'item'),
      name: 'Project',
      machine: 'Pi A',
    );
    late Preferences prefs;
    late _FakeStorage storage;
    late ConnectionManager conn;
    late HomeViewModel vm;

    setUp(() async {
      prefs = Preferences(_FakeSecureStorage());
      storage = _FakeStorage([_peerA]);
      await storage.saveRooms('epk_A', const [
        PersistedRoom(roomId: 'item', name: 'Project', startedAt: 1),
      ]);
      conn = _conn(storage: storage);
      await conn.boot();
    });

    tearDown(() {
      vm.dispose();
      conn.dispose();
    });

    Future<void> pumpHome(WidgetTester tester) async {
      vm = HomeViewModel(storage, prefs, conn, groups);
      await tester.pump();
      vm.setFilter(HomeFilter.all);
      final unused = _UnusedUpdateServices();
      await tester.pumpWidget(
        MaterialApp(
          home: MultiProvider(
            providers: [
              ChangeNotifierProvider.value(value: vm),
              ChangeNotifierProvider(create: (_) => ShellLayout()),
              ChangeNotifierProvider(create: (_) => SessionSelection()),
              ChangeNotifierProvider(
                create: (_) => UpdateBannerViewModel(
                  unused,
                  unused,
                  unused,
                  currentVersion: '1.0.0',
                  enabled: false,
                ),
              ),
            ],
            child: const Padding(
              padding: EdgeInsets.only(top: 64),
              child: HomePage(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<TestGesture> hold(WidgetTester tester, Offset point) async {
      final gesture = await tester.startGesture(point);
      await tester.pump(const Duration(milliseconds: 600));
      return gesture;
    }

    testWidgets(
      'drag to header and back to ungrouped; release a hold for actions',
      (tester) async {
        await groups.create('Work', []);
        await pumpHome(tester);
        Future<void> drop(Finder target) async {
          final pointer = await hold(
            tester,
            tester.getCenter(find.byType(SessionTile)),
          );
          await pointer.moveTo(tester.getCenter(target));
          await tester.pump();
          await pointer.up();
          await tester.pumpAndSettle();
          expect(find.byType(BottomSheet), findsNothing);
        }

        await drop(find.text('Work'));
        expect(groups.snapshot.groups.single.members, [project]);
        await drop(find.text('Drop here to ungroup'));
        expect(groups.snapshot.groups.single.members, isEmpty);
        await tester.longPress(find.byType(SessionTile));
        await tester.pumpAndSettle();
        expect(find.text('Add to group…'), findsOneWidget);
        expect(find.text('Rename session'), findsOneWidget);
      },
    );

    testWidgets(
      'missing room cannot open chat but still offers Move and Remove',
      (tester) async {
        await groups.create('Work', [
          (
            key: (epk: 'epk_A', roomId: 'gone'),
            name: 'Absent',
            machine: 'Pi A',
          ),
        ]);
        await pumpHome(tester);
        final previous = conn.activeRoomId;
        await tester.tap(find.text('Absent'));
        await tester.pumpAndSettle();
        expect(prefs.selectedRoomId, isNull);
        expect(conn.activeRoomId, previous);
        await tester.longPress(find.text('Absent'));
        await tester.pumpAndSettle();
        expect(find.text('Move to group…'), findsOneWidget);
        expect(find.text('Remove from group'), findsOneWidget);
        expect(find.text('Rename session'), findsNothing);
        expect(find.text('Delete session (local only)'), findsNothing);
      },
    );

    testWidgets(
      'stationary edge drag scrolls an inset viewport and drops on a newly visible header',
      (tester) async {
        await groups.create('Source', [project]);
        for (var i = 1; i <= 14; i++) {
          await groups.create('Section $i', []);
        }
        await pumpHome(tester);
        final target = find.ancestor(
          of: find.text('Section 10'),
          matching: find.byType(SessionGroupHeader),
        );
        expect(target, findsNothing);
        final pointer = await hold(
          tester,
          tester.getCenter(find.byType(SessionTile)),
        );
        final edge =
            tester.getBottomLeft(find.byType(CustomScrollView)) +
            const Offset(80, -12);
        await pointer.moveTo(edge);
        for (var step = 0; step < 120; step++) {
          await tester.pump(const Duration(milliseconds: 70));
          if (target.evaluate().isNotEmpty &&
              tester.getRect(target).contains(edge)) {
            break;
          }
        }
        expect(target, findsOneWidget);
        expect(tester.getRect(target).contains(edge), isTrue);
        await pointer.up();
        await tester.pumpAndSettle();
        expect(groups.snapshot.groups[10].members, [project]);
        expect(groups.snapshot.groups.first.members, isEmpty);
      },
    );

    testWidgets(
      'drifting across a group boundary below slop never moves a session',
      (tester) async {
        await groups.create('Source', [project]);
        await groups.create('Target', []);
        await pumpHome(tester);
        final bottom = tester.getBottomLeft(find.byType(SessionTile));
        final pointer = await hold(tester, bottom + const Offset(80, -3));
        await pointer.moveBy(const Offset(0, 10));
        await tester.pump();
        expect(find.text('Project'), findsOneWidget);
        await pointer.up();
        await tester.pumpAndSettle();
        expect(groups.snapshot.groups.first.members, [project]);
        expect(groups.snapshot.groups.last.members, isEmpty);
        expect(find.text('Move to group…'), findsOneWidget);
      },
    );

    testWidgets('pointer cancellation during a hold never opens the menu', (
      tester,
    ) async {
      await pumpHome(tester);
      final pointer = await hold(
        tester,
        tester.getCenter(find.byType(SessionTile)),
      );
      await pointer.cancel();
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
    });

    testWidgets('a failed group edit keeps saved data and reports a snackbar', (
      tester,
    ) async {
      await groups.create('Saved', []);
      await pumpHome(tester);
      groups.writeGate = Completer<void>();
      final save = vm.renameGroup(groups.snapshot.groups.single.id, 'Lost');
      groups.writeGate!.completeError(
        const SessionGroupSaveException('disk full'),
      );
      await save;
      await tester.pumpAndSettle();
      expect(find.text('Saved'), findsOneWidget);
      expect(find.text('Lost'), findsNothing);
      expect(find.text("Couldn't save session groups."), findsOneWidget);
    });
  });

  testWidgets('a quick swipe scrolls instead of dragging or opening actions', (
    tester,
  ) async {
    const item = HomeItem(
      peer: _peerA,
      room: RoomInfo(roomId: 'one', name: 'Project', startedAt: 1),
    );
    var menus = 0;
    final controller = ScrollController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView(
            controller: controller,
            children: [
              DraggableSession(
                item: item,
                groupId: null,
                onMenu: () => menus++,
                child: SessionTile(
                  peer: item.peer,
                  room: item.room,
                  isLive: true,
                  onOpen: () {},
                ),
              ),
              const SizedBox(height: 1500),
            ],
          ),
        ),
      ),
    );
    await tester.drag(find.byType(SessionTile), const Offset(0, -180));
    await tester.pumpAndSettle();
    expect(controller.offset, greaterThan(0));
    expect(menus, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });

  testWidgets(
    'stationary hold opens actions; drag onto group header and back to ungrouped',
    (tester) async {
      final storage = _FakeStorage([_peerA]);
      final conn = _conn(storage: storage);
      final vm = HomeViewModel(
        storage,
        Preferences(_FakeSecureStorage()),
        conn,
        groups,
      );
      const item = HomeItem(
        peer: _peerA,
        room: RoomInfo(roomId: 'one', name: 'Project', startedAt: 1),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: ChangeNotifierProvider.value(
            value: vm,
            child: Scaffold(
              body: Consumer<HomeViewModel>(
                builder: (context, vm, _) {
                  final group = groups.snapshot.groups.firstOrNull;
                  final grouped = group != null && group.members.isNotEmpty;
                  return Column(
                    children: [
                      if (group != null)
                        SessionGroupHeader(
                          group: group,
                          count: group.members.length,
                        ),
                      const NewGroupButton(),
                      DraggableSession(
                        item: item,
                        groupId: grouped ? group.id : null,
                        onMenu: () => showSessionMenu(
                          context,
                          item,
                          groupId: grouped ? group.id : null,
                          isLive: true,
                          onRename: () {},
                          onDelete: () {},
                        ),
                        child: SessionTile(
                          peer: item.peer,
                          room: item.room,
                          isLive: true,
                          machineLabel: grouped ? item.machineLabel : null,
                          onOpen: () {},
                        ),
                      ),
                      const SessionDropTarget(
                        child: Padding(
                          padding: EdgeInsets.all(20),
                          child: Text('Ungrouped'),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> tap(Finder finder) async {
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      await tester.longPress(find.byType(SessionTile));
      await tester.pumpAndSettle();
      expect(find.text('Rename session'), findsOneWidget);
      expect(find.text('Delete session (local only)'), findsOneWidget);
      expect(
        find.text('Only available when the room is offline'),
        findsOneWidget,
      );
      await tap(find.text('Add to group…'));
      await tap(find.text('Create new group…'));
      await tester.enterText(find.byType(TextFormField), 'Work');
      await tester.pump();
      await tap(find.text('Create'));
      expect(find.text('Work'), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
      expect(find.text('Pi A'), findsOneWidget);
      await tap(find.byTooltip('Group options'));
      await tap(find.text('Rename'));
      await tester.enterText(find.byType(TextFormField), 'Edited');
      await tester.pump();
      await tap(find.text('Save'));
      expect(find.text('Edited'), findsOneWidget);
      await tester.longPress(find.byType(SessionTile));
      await tester.pumpAndSettle();
      expect(find.text('Move to group…'), findsOneWidget);
      await tap(find.text('Remove from group'));
      expect(
        find.text('Long-press a session to add it to this group.'),
        findsOneWidget,
      );
      await tap(find.byTooltip('Group options'));
      await tap(find.text('Dissolve'));
      expect(find.text('Dissolve group?'), findsOneWidget);
      expect(groups.snapshot.groups, hasLength(1));
      await tap(find.text('Dissolve'));
      expect(find.byType(SessionGroupHeader), findsNothing);
      expect(find.byType(SessionTile), findsOneWidget);

      await tap(find.byTooltip('New group'));
      await tester.enterText(find.byType(TextFormField), 'Drop target');
      await tester.pump();
      await tap(find.text('Create'));
      expect(groups.snapshot.groups.single.members, isEmpty);
      Future<void> dragTo(Finder target) async {
        final gesture = await tester.startGesture(
          tester.getCenter(find.byType(SessionTile)),
        );
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.text('Rename session'), findsNothing);
        await gesture.moveTo(tester.getCenter(target));
        await tester.pump();
        expect(find.text('Project'), findsNWidgets(2));
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('Rename session'), findsNothing);
      }

      await dragTo(find.text('Drop target'));
      expect(groups.snapshot.groups.single.members.single.name, 'Project');
      await dragTo(find.text('Ungrouped'));
      expect(groups.snapshot.groups.single.members, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      vm.dispose();
      conn.dispose();
    },
  );
}
