import 'dart:async';

import 'package:app/data/preferences/preferences.dart';
import 'package:app/data/transport/connection_manager.dart';
import 'package:app/data/transport/epk_encoding.dart';
import 'package:app/domain/entities/session_group.dart';
import 'package:app/domain/repositories/session_group_repository.dart';
import 'package:app/pairing/storage.dart';
import 'package:app/protocol/protocol.dart';
import 'package:app/ui/core/viewmodel/viewmodel.dart';
import 'package:app/ui/home/states/home_state.dart';
import 'package:flutter/foundation.dart' show listEquals;

/// HomeViewModel — one tile per (peer, room), organized into phone-local
/// groups followed by the remaining rooms on each machine.
///
/// The WS connection is owned by [ConnectionManager] from app boot (plano
/// 12). Home:
///   - manages session groups locally and reconciles them on peer changes
///   - reads the peer list from storage
///   - watches `presenceStream` + `roomsStream` to render dots / rooms
///     in real time
///   - writes [Preferences.selectedRoom] when the user taps a tile so
///     `/chat` knows which (peer, room) to address
class HomeViewModel extends ViewModel<HomeState> {
  final PairingStorage _storage;
  final Preferences _prefs;
  final ConnectionManager _conn;
  final SessionGroupRepository _groups;
  int _loadVersion = 0;
  StreamSubscription<Map<String, PresenceState>>? _presenceSub;
  StreamSubscription<Map<String, List<RoomInfo>>>? _roomsSub;
  StreamSubscription<ConnectionStatus>? _statusSub;
  bool _relayConnected = false;
  bool _disposed = false;
  bool _acceptingSuggestion = false;
  bool _groupSaveFailed = false;

  HomeViewModel(this._storage, this._prefs, this._conn, this._groups)
    : super(const HomeLoading()) {
    _relayConnected = _conn.status is StatusOnline;
    _load();
    _presenceSub = _conn.presenceStream.listen(_onPresence);
    _roomsSub = _conn.roomsStream.listen(_onRooms);
    _statusSub = _conn.statusStream.listen(_onStatus);
    // Settings (rename / revoke) and pairing flow both write through
    // PairingStorage; listening here keeps Home in sync without manual
    // notifications between screens.
    _storage.addListener(_onStorageChanged);
  }

  void _onStorageChanged() {
    if (_disposed) return;
    _load();
  }

  /// `true` when the app's WS to the relay is alive (StatusOnline).
  /// When `false`, every room dot should render in the "reconnecting"
  /// colour (amber) regardless of `isRoomLive`, because the app has
  /// no fresh signal on any room.
  bool get isRelayConnected => _relayConnected;

  /// `true` when `(epk, roomId)`'s agent is currently mid-turn. Drives
  /// the blue "working" dot on the Home tile.
  ///
  /// Plan/32 — single source of truth: the relay broadcasts `meta.working`
  /// (turn_start/turn_end from the Pi-extension) to ALL subscribed rooms,
  /// exactly like presence, so this reflects EVERY session — connected or
  /// not. We deliberately do NOT OR the DB session index here: that row is
  /// only kept fresh for the currently-connected room (the SyncService
  /// writer follows the active connection), so a session that finishes
  /// while the app is on a DIFFERENT chat would never get its index idled
  /// and the dot would stay blue forever. The relay flag has no such blind
  /// spot.
  bool isRoomWorking(String epk, String roomId) =>
      _conn.isRoomWorking(epk, roomId);

  Future<void> _load() async {
    final version = ++_loadVersion;
    final peers = await _storage.listPeers();
    if (_disposed || version != _loadVersion) return;
    final previous = state;
    // Make sure the relay is pushing updates for everyone we know about;
    // the call is idempotent so this is safe even mid-session. The same
    // subscribe also covers rooms (plan 17 — replay block in
    // ConnectionManager sends both presence and rooms subscribes).
    if (peers.isNotEmpty) {
      _conn.subscribeToPeers(peers.map((p) => p.remoteEpk).toList());
    }
    _publishRooms(
      HomeList(
        peers: peers,
        relayConnected: _relayConnected,
        filter: previous is HomeList ? previous.filter : HomeFilter.online,
        statusByEpk: _conn.presenceSnapshot,
        roomsByPeer: _conn.roomsSnapshot,
      ),
    );
  }

  void _onPresence(Map<String, PresenceState> snapshot) {
    final s = state;
    if (s is! HomeList) return;
    emit(s.copyWith(statusByEpk: snapshot));
  }

  void _onRooms(Map<String, List<RoomInfo>> snapshot) {
    final s = state;
    if (s is! HomeList) return;
    _publishRooms(s.copyWith(roomsByPeer: snapshot));
  }

  void _publishRooms(HomeList list) {
    _publishGroups(list);
    final saved = _groups.snapshot;
    if (saved.groups.isNotEmpty || saved.dismissed.isNotEmpty) {
      final paired = {
        for (final peer in list.peers) toStandardB64(peer.remoteEpk),
      };
      final known = <SessionKey, SessionMember>{};
      for (final peer in list.peers) {
        final rooms = list.roomsByPeer[toStandardB64(peer.remoteEpk)];
        if (rooms == null) continue;
        for (final room in rooms) {
          final member = _member(HomeItem(peer: peer, room: room));
          known[member.key] = member;
        }
      }
      unawaited(_editGroups(_groups.reconcile(paired, known)));
    }
  }

  void _publishGroups(HomeList list) {
    final saved = _groups.persistedSnapshot;
    if (list.peers.isEmpty && saved.groups.isEmpty) {
      emit(const HomeNoPeer());
    } else {
      emit(list.copyWith(sessionGroups: saved));
    }
  }

  void _onStatus(ConnectionStatus status) {
    final next = status is StatusOnline;
    if (next == _relayConnected) return;
    _relayConnected = next;
    final s = state;
    if (s is HomeList) emit(s.copyWith(relayConnected: next));
  }

  /// Plan-38 Fase 3 — switch the presence tab. No reload: it only swaps the
  /// `filter` in state so [visibleItems] re-derives. No-op when the state
  /// isn't a list or the filter is unchanged.
  void setFilter(HomeFilter filter) {
    final s = state;
    if (s is! HomeList) return;
    if (s.filter == filter) return;
    emit(s.copyWith(filter: filter));
  }

  /// `true` when `(epk, roomId)` is live on the relay AND the relay itself
  /// is reachable. The single source of truth for the Online/Offline split.
  /// [ConnectionManager.isRoomLive] is already gated on `StatusOnline`, so
  /// the `_relayConnected &&` is belt-and-suspenders that also documents
  /// intent: "online" requires a live relay.
  bool _online(HomeItem it) =>
      it.placeholder == null &&
      _relayConnected &&
      _conn.isRoomLive(it.peer.remoteEpk, it.room.roomId);

  SessionKey _key(HomeItem item) =>
      (epk: toStandardB64(item.peer.remoteEpk), roomId: item.room.roomId);

  SessionMember _member(HomeItem item) =>
      (key: _key(item), name: item.displayName, machine: item.machineLabel);

  /// Pull members out of the sorted machine list in insertion order, before
  /// filtering. A missing room is offline, never a second machine tile.
  HomeSections get sections {
    final s = state;
    if (s is! HomeList) return const HomeSections();
    final peers = {for (final p in s.peers) toStandardB64(p.remoteEpk): p};
    final remaining = {
      for (final item in s.items(normalizeEpk: toStandardB64)) _key(item): item,
    };
    var all = 0;
    var online = 0;
    bool visible(HomeItem item) {
      all++;
      final live = _online(item);
      if (live) online++;
      return switch (s.filter) {
        HomeFilter.all => true,
        HomeFilter.online => live,
        HomeFilter.offline => !live,
      };
    }

    final groups = <HomeGroup>[];
    for (final group in s.sessionGroups.groups) {
      final items = <HomeItem>[];
      for (final member in group.members) {
        final peer = peers[member.key.epk];
        if (peer == null) continue;
        final item =
            remaining.remove(member.key) ??
            HomeItem(
              peer: peer,
              room: RoomInfo(
                roomId: member.key.roomId,
                name: member.name.isEmpty ? member.key.roomId : member.name,
                startedAt: 0,
              ),
              placeholder: member,
            );
        if (visible(item)) items.add(item);
      }
      if (items.isNotEmpty ||
          (group.members.isEmpty && s.filter == HomeFilter.all)) {
        groups.add((group: group, items: items));
      }
    }
    final ungrouped = remaining.values.where(visible).toList();
    return HomeSections(
      groups: groups,
      ungrouped: ungrouped,
      counts: (all: all, online: online, offline: all - online),
      suggestion: _suggestion(remaining.values, s.sessionGroups),
    );
  }

  List<HomeItem> get visibleItems => sections.items;
  ({int all, int online, int offline}) get counts => sections.counts;

  GroupSuggestion? _suggestion(Iterable<HomeItem> items, SessionGroups saved) {
    final matches = <String, List<SessionMember>>{};
    for (final item in items) {
      final member = _member(item);
      for (final name in {item.basename?.trim(), item.displayName.trim()}) {
        if (name == null || name.isEmpty) continue;
        (matches[name] ??= []).add(member);
      }
    }
    for (final entry in matches.entries) {
      final members = entry.value;
      if (!members.any((m) => m.key.epk != members.first.key.epk)) continue;
      // Two rooms can share both a basename and a display alias. Don't
      // immediately offer that same set under its other name after dismissal.
      final dismissed = saved.dismissed.entries.any(
        (d) =>
            listEquals(matches[d.key], members) &&
            members.every((m) => d.value.contains(m.key)),
      );
      if (dismissed) continue;
      return (name: entry.key, members: members);
    }
    return null;
  }

  bool takeGroupSaveFailure() {
    final failed = _groupSaveFailed;
    _groupSaveFailed = false;
    return failed;
  }

  Future<void> _editGroups(Future<void> edit, {bool showAll = false}) async {
    try {
      await edit;
    } on SessionGroupSaveException {
      if (_disposed) return;
      _groupSaveFailed = true;
      final s = state;
      if (s is HomeList) _publishGroups(s);
      notifyListeners();
      return;
    }
    if (_disposed) return;
    final s = state;
    if (s is HomeList) {
      _publishGroups(showAll ? s.copyWith(filter: HomeFilter.all) : s);
    } else if (showAll && s is HomeNoPeer) {
      _publishGroups(const HomeList(peers: [], filter: HomeFilter.all));
    }
  }

  // A picker can outlive a room announcement, rename or disappearance.
  SessionMember _currentMember(HomeItem item) {
    final key = _key(item);
    final s = state as HomeList;
    final peer = s.peers.firstWhere((p) => p.remoteEpk == item.peer.remoteEpk);
    final room = s.roomsByPeer[key.epk]
        ?.where((r) => r.roomId == key.roomId)
        .firstOrNull;
    if (room != null) return _member(HomeItem(peer: peer, room: room));
    return _groups.snapshot.groups
            .expand((group) => group.members)
            .where((member) => member.key == key)
            .firstOrNull ??
        _member(item);
  }

  bool _paired(HomeItem item) {
    final s = state;
    return s is HomeList &&
        s.peers.any((p) => p.remoteEpk == item.peer.remoteEpk);
  }

  Future<void> createGroup(String name, {HomeItem? item}) async {
    if (item != null && !_paired(item)) return;
    await _editGroups(
      _groups.create(name, [if (item != null) _currentMember(item)]),
      showAll: item == null,
    );
  }

  /// Both menu actions and drops use the same path; null means ungrouped.
  Future<void> moveSession(HomeItem item, int? groupId) async {
    if (!_paired(item)) return;
    await _editGroups(
      groupId == null
          ? _groups.remove(_key(item))
          : _groups.assign(groupId, _currentMember(item)),
    );
  }

  Future<void> renameGroup(int id, String name) =>
      _editGroups(_groups.rename(id, name));
  Future<void> dissolveGroup(int id) => _editGroups(_groups.delete(id));
  Future<void> dismissSuggestion(GroupSuggestion suggestion) => _editGroups(
    _groups.dismiss(suggestion.name, suggestion.members.map((m) => m.key)),
  );
  Future<void> acceptSuggestion(GroupSuggestion suggestion) async {
    if (_acceptingSuggestion) return;
    _acceptingSuggestion = true;
    try {
      final peers = await _storage.listPeers();
      if (_disposed) return;
      final paired = {for (final peer in peers) toStandardB64(peer.remoteEpk)};
      final assigned = {
        for (final group in _groups.snapshot.groups)
          for (final member in group.members) member.key,
      };
      final members = [
        for (final member in suggestion.members)
          if (paired.contains(member.key.epk) && !assigned.contains(member.key))
            member,
      ];
      if (members.map((m) => m.key.epk).toSet().length < 2) return;
      await _editGroups(_groups.create(suggestion.name, members));
    } finally {
      _acceptingSuggestion = false;
    }
  }

  /// Remember which (peer, room) the user picked. Falls back to
  /// `roomId='main'` when the caller doesn't supply one (legacy /
  /// pre-room-announce). Also flips the ConnectionManager's active
  /// room so subsequent sends carry the right outer envelope.
  ///
  /// Plan-24 follow-up: when the peer record in storage has no
  /// `roomId` yet (post-mesh-restore: the mesh blob doesn't carry
  /// per-device room data, so `PeerRecord.roomId` is null until the
  /// relay announces the room and `ConnectionManager._maybeAdoptLegacyRoom`
  /// catches up), persist the tapped roomId on the PeerRecord too.
  /// Without this, the next cold-start reads `peer.roomId=null` →
  /// `ConnectionManager._connect` falls back to room `'main'` → Pi
  /// never sees the frame → ChatViewModel sits on Connecting/offline
  /// even though the WS is alive.
  Future<void> openSession(String epk, {String? roomId}) async {
    final peers = await _storage.listPeers();
    if (_disposed) return;
    final match = peers.where((p) => p.remoteEpk == epk).cast<PeerRecord?>();
    if (match.isEmpty) return;
    final peer = match.first!;
    final effectiveRoom = (roomId == null || roomId.isEmpty) ? 'main' : roomId;
    await _prefs.setSelectedRoom(epk: epk, roomId: effectiveRoom);
    if (peer.roomId != effectiveRoom) {
      // ignore: unawaited_futures
      _storage.savePeer(peer.copyWith(roomId: effectiveRoom));
    }
    // Tell the manager which Pi-side room to address. Safe to call
    // even if the manager is mid-connect (room is applied on the next
    // send and any active StatusOnline channel).
    _conn.switchRoom(effectiveRoom);
  }

  /// Helper for widgets: pass a peer's url-safe epk → returns standard
  /// for indexing into [HomeList.roomsByPeer] / [HomeList.statusByEpk].
  static String normalizeEpkForLookup(String epk) => toStandardB64(epk);

  /// Plan-17 follow-up — `true` if `(epk, roomId)` is currently live on
  /// the relay. Drives the presence dot on each tile (per-room, not
  /// per-peer anymore).
  bool isRoomLive(String epk, String roomId) => _conn.isRoomLive(epk, roomId);

  /// Long-press menu — rename a single room locally (Pi never sees it).
  Future<void> renameRoom(String epk, String roomId, String? name) =>
      _conn.setRoomLocalName(epk, roomId, name);

  /// Long-press menu — delete a cached room locally. Caller should
  /// gate on `!isRoomLive` (only offline rooms can be removed).
  Future<void> deleteRoom(String epk, String roomId) async {
    await _conn.deleteCachedRoom(epk, roomId);
    final key = (epk: toStandardB64(epk), roomId: roomId);
    await _editGroups(_groups.remove(key));
  }

  @override
  void dispose() {
    _disposed = true;
    _presenceSub?.cancel();
    _roomsSub?.cancel();
    _statusSub?.cancel();
    _storage.removeListener(_onStorageChanged);
    super.dispose();
  }
}
