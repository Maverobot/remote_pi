// Plan/31 — SyncService: the SINGLE writer of the local SSOT.
//
// Consumes the channel (ConnectionManager status + PeerChannel
// serverMessages) and writes row-granular records to Hive (v2 boxes). The UI
// never touches this stream — it reads the DB via the read repositories.
//
// Streaming is the ONE exception to SSOT (#7): AgentChunk deltas are coalesced
// into an in-memory Stream<StreamingMessage?> and NEVER written to the DB; only
// the finalized message lands in the box on `agent_done`.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:app/data/files/file_picker_service.dart';
import 'package:app/data/local/boxes.dart';
import 'package:app/data/local/records/message_record.dart';
import 'package:app/data/local/records/runtime_record.dart';
import 'package:app/data/local/records/session_index_record.dart';
import 'package:app/data/sync/sync_events.dart';
import 'package:app/data/transport/connection_manager.dart';
import 'package:app/domain/contracts/service.dart';
import 'package:app/domain/session_state.dart';
import 'package:app/domain/thinking.dart';
import 'package:app/protocol/thinking.dart';
import 'package:app/domain/background_progress.dart';
import 'package:app/protocol/protocol.dart';
import 'package:app/protocol/uuid7.dart';
import 'package:flutter/foundation.dart';

class SyncService extends Service {
  final ConnectionManager _conn;
  final LocalBoxes _boxes;
  bool _disposed = false;

  StreamSubscription<ConnectionStatus>? _connSub;
  StreamSubscription<ServerMessage>? _msgSub;
  StreamSubscription<Map<String, List<RoomInfo>>>? _roomsSub;
  StreamSubscription<Map<String, PresenceState>>? _presenceSub;

  // Active session being written (follows ConnectionManager).
  String? _activeEpk;
  String _activeRoomId = 'main';

  // In-memory dedupe + ordering for the active session's msgs box. Rebuilt on
  // [activate]. Key = `<role>:<id>` so a user msg and the assistant reply that
  // shares its id don't collide.
  final Map<String, int> _idToSeq = {};
  int _nextSeq = 0;
  bool _indexLoaded = false;
  ThinkingScope? _thinkingScope;
  final _thinkingRows = <String, _AcceptedThinking>{};
  final _pendingThinking = <String, MessageRecord>{};
  Timer? _thinkingWriteTimer;
  int _thinkingGeneration = 0;
  // Publication authority is separate from the matched history request owner.
  int _thinkingAuthority = 0;
  int _connectionGeneration = 0;
  bool _thinkingResetPending = false;
  _ThinkingHistoryRequest? _thinkingHistoryRequest;

  // Serialise box mutations so concurrent async writes stay ordered.
  Future<void> _writeChain = Future<void>.value();

  // Streaming — in-memory only (#7).
  final StringBuffer _chunkBuffer = StringBuffer();
  String _chunkReplyTo = '';
  Timer? _flushTimer;
  StreamingMessage? _streaming;
  final StreamController<StreamingMessage?> _streamingController =
      StreamController<StreamingMessage?>.broadcast();

  final StreamController<SessionEvent> _eventController =
      StreamController<SessionEvent>.broadcast();

  // Plan/57 — transient interactive extension prompts (ask_user via pi-ask).
  // Never persisted (live UI requests, not chat history); surfaced to the
  // ChatViewModel, which opens a full-screen modal.
  final StreamController<ExtensionUiRequest> _extensionUiController =
      StreamController<ExtensionUiRequest>.broadcast();

  List<QueuedMsg> _queuedMessages = const [];
  final StreamController<List<QueuedMsg>> _queuedController =
      StreamController<List<QueuedMsg>>.broadcast();

  BackgroundProgress? _backgroundProgress;
  BackgroundProgress? _backgroundBase;
  final _backgroundClock = Stopwatch();
  Timer? _backgroundTimer;
  Timer? _backgroundRenewal;
  Timer? _backgroundExpiry;
  String? _backgroundRequestId;
  int? _backgroundSessionStartedAt;
  bool _backgroundRoomWasLive = false;
  bool _backgroundRoomLost = false;
  final _backgroundController =
      StreamController<BackgroundProgress?>.broadcast();
  BackgroundProgress? get backgroundProgress => _backgroundProgress;
  Stream<BackgroundProgress?> get backgroundProgressStream =>
      _backgroundController.stream;

  bool _pendingSyncRequest = false;
  Timer? _syncDebounce;

  // Whether the active session's agent is currently producing a reply. Spans
  // the WHOLE turn (send/echo → agent_done), not just the token-streaming
  // window — restoring the old broad "working" signal. Mirrored into the
  // session index (durable, for Home) and exposed in-memory (for the chat
  // pill, no box-key matching needed).
  bool _working = false;
  bool _sawRemoteWorking = false;
  // Id of the user message the in-flight reply is answering — the `cancel`
  // target while working. Null when idle.
  String? _workingReplyTo;
  final StreamController<bool> _workingController =
      StreamController<bool>.broadcast();

  // Plan/32 safety net — if the relay never echoes a sent message back, the
  // optimistic `pending:true` bubble would spin forever. After this window we
  // remove the bubble SILENTLY (no "failed" state, no spinner). The real fix
  // lives in the relay; this is the app-side backstop. Per-message (`id`)
  // timers are armed only when a send is actually attempted online, and
  // cancelled on echo, user-cancel, session switch, and dispose.
  final Duration pendingSendTimeout;
  final Map<String, Timer> _pendingSendTimers = {};

  SyncService(
    this._conn,
    this._boxes, {
    this.pendingSendTimeout = const Duration(seconds: 20),
  }) {
    _connSub = _conn.statusStream.listen(_onStatus);
    _roomsSub = _conn.roomsStream.listen((_) {
      _writeRuntime();
      _syncTurnStateFromRoomMeta();
      _backgroundConnectivityChanged();
    });
    _presenceSub = _conn.presenceStream.listen((_) {
      _writeRuntime();
      _backgroundConnectivityChanged();
    });
    _onStatus(_conn.status); // replay current
  }

  // ---------------------------------------------------------------------------
  // Public surface (commands + in-memory streams)
  // ---------------------------------------------------------------------------

  StreamingMessage? get streaming => _streaming;
  Stream<StreamingMessage?> get streamingStream => _streamingController.stream;
  Stream<SessionEvent> get events => _eventController.stream;

  /// Plan/57 — stream of interactive extension_ui_request prompts (ask_user
  /// via pi-ask). Transient: not written to the DB; the ChatViewModel renders
  /// a full-screen modal and replies via [respondExtensionUi].
  Stream<ExtensionUiRequest> get extensionUiRequestStream =>
      _extensionUiController.stream;
  List<QueuedMsg> get queuedMessages => _queuedMessages;
  String? get queuedText =>
      _queuedMessages.isEmpty ? null : _queuedMessages.first.text;
  Stream<List<QueuedMsg>> get queuedStream => _queuedController.stream;

  /// True while the active session's agent is producing a reply (whole turn).
  bool get isWorking => _working;
  Stream<bool> get workingStream => _workingController.stream;

  /// `cancel` target for the in-flight reply (null when idle).
  String? get workingReplyTo => _workingReplyTo;

  String? get activeEpk => _activeEpk;
  String get activeRoomId => _activeRoomId;

  /// Bind the writer to a (peer, room). Opens the box and rebuilds the
  /// dedupe/seq index from it. Called by the chat when it mounts / switches
  /// rooms; also adopted automatically on the first StatusOnline.
  Future<void> activate(String epk, String roomId) async {
    if (_disposed) return;
    final room = roomId.isEmpty ? 'main' : roomId;
    if (_activeEpk == epk && _activeRoomId == room && _indexLoaded) return;
    // Genuine session switch: drop the in-memory turn state so the
    // PREVIOUS session's streaming buffer + whole-turn working flag can't
    // bleed into the next chat (the bug where chat 2 looked "working"
    // because chat 1 was mid-turn). We deliberately do NOT clear the
    // durable session index — the previous room may still be running on
    // the Pi, and Home keeps showing it via the relay's per-room
    // `meta.working` broadcast.
    _finishThinkingHistory();
    _thinkingHistoryRequest?.timer?.cancel();
    _thinkingHistoryRequest = null;
    _interruptThinking();
    _thinkingGeneration++;
    _thinkingAuthority++;
    _thinkingRows.clear();
    _thinkingScope = null;
    _thinkingResetPending = false;
    _indexLoaded = false;
    _resetTurnState();
    _activeEpk = epk;
    _activeRoomId = room;
    // Room announcements may predate selection; bind to the current inventory.
    _backgroundRoomWasLive = _conn.isRoomLive(epk, room);
    await _loadIndex();
    if (_disposed) return;
    _writeRuntime();
  }

  /// Clears the in-memory streaming buffer + whole-turn working flag
  /// (emitting the cleared state so listeners update) WITHOUT touching the
  /// durable session index. Used on a session switch — see [activate].
  void _resetTurnState() {
    _clearBackgroundProgress();
    _backgroundSessionStartedAt = null;
    _backgroundRoomWasLive = false;
    _backgroundRoomLost = false;
    _flushTimer?.cancel();
    _flushTimer = null;
    _chunkBuffer.clear();
    _chunkReplyTo = '';
    _workingReplyTo = null;
    _sawRemoteWorking = false;
    _setQueuedMessages(const []);
    // Session switch: the previous chat's in-flight sends are no longer ours
    // to confirm — drop their backstops so a stale timer can't fire later.
    _cancelAllSendTimers();
    if (_streaming != null) _emitStreaming(null);
    if (_working) {
      _working = false;
      if (!_workingController.isClosed) _workingController.add(false);
    }
  }

  bool _transportTargets(String epk, String room) =>
      _conn.activePeer?.remoteEpk == epk && _conn.activeRoomId == room;

  (int?, Object?) _roomIncarnation(String epk, String room) {
    final active = _conn
        .roomsFor(epk)
        .where((r) => r.roomId == room)
        .firstOrNull;
    return (active?.startedAt, _conn.roomLiveToken(epk, room));
  }

  /// Null rejects the draft synchronously. A non-null future is the accepted
  /// send, so the composer can clear immediately without waiting on storage.
  Future<void>? sendMessage(
    String text, {
    List<MessageImage> images = const [],
    List<PickedFile> files = const [],
    UserMessageStreamingBehavior? streamingBehavior,
  }) {
    if (images.length > 10) {
      throw ArgumentError.value(images.length, 'images', 'maximum is 10');
    }
    final epk = _activeEpk;
    final room = _activeRoomId;
    if (_disposed || epk == null || !_transportTargets(epk, room)) return null;
    return _sendToRoom(
      epk,
      room,
      text,
      List<MessageImage>.unmodifiable(images),
      List<PickedFile>.unmodifiable(files),
      streamingBehavior,
    );
  }

  Future<void> _sendToRoom(
    String epk,
    String room,
    String text,
    List<MessageImage> immutableImages,
    List<PickedFile> immutableFiles,
    UserMessageStreamingBehavior? streamingBehavior,
  ) async {
    final incarnation = immutableFiles.isEmpty
        ? null
        : _roomIncarnation(epk, room);
    final id = _newId();
    final now = DateTime.now();
    final isSteer = streamingBehavior == UserMessageStreamingBehavior.steer;
    MessageRecord row(int seq, {required bool pending}) => MessageRecord(
      id: id,
      seq: seq,
      role: MsgRole.user,
      text: text,
      images: immutableImages,
      files: [for (final file in immutableFiles) file.metadata],
      ts: now,
      pending: pending,
      steering: pending && isSteer,
    );
    await _upsert(MsgRole.user, id, (seq, _) => row(seq, pending: true));
    // Never arm a timer or seed a turn in another room. The original room's
    // reaper picks up its pending row on the next load.
    if (_disposed || _activeEpk != epk || _activeRoomId != room) return;
    if (!_transportTargets(epk, room)) {
      _armSendTimeout(id, now);
      return;
    }
    // File support belonged to the old room instance. A non-pending row
    // with pathless metadata renders as files not delivered.
    if (incarnation != null && incarnation != _roomIncarnation(epk, room)) {
      await _upsert(MsgRole.user, id, (seq, _) => row(seq, pending: false));
      return;
    }
    _armSendTimeout(id, now);
    if (!isSteer) {
      _setWorking(true, preview: _preview(text, immutableImages), replyTo: id);
    }
    // A reconnect may have replaced the channel during the optimistic write.
    final ch = _conn.channel;
    if (ch == null) {
      debugPrint(
        '[msg-send] id=$id (offline → held pending, reaped in '
        '${pendingSendTimeout.inSeconds}s)',
      );
      return;
    }
    // Seed an EMPTY streaming buffer so the blinking cursor shows during the
    // "thinking" gap before the first agent_chunk (pre-31 behavior). In-memory
    // only (#7) — never written to the DB. agent_chunk appends; agent_done
    // clears it (even for a text-less, tool-only turn).
    // Steering messages should not create a new cursor, because they do not
    // start a fresh assistant turn.
    if (!isSteer) {
      _emitStreaming(StreamingMessage(inReplyTo: id));
    }
    debugPrint('[msg-send] id=$id text=${_preview(text, immutableImages)}');
    await ch.send(
      UserMessage(
        id: id,
        text: text,
        streamingBehavior: streamingBehavior,
        files: [
          for (final file in immutableFiles)
            WireFile(
              name: file.name,
              mime: file.mime,
              data: base64Encode(file.bytes),
            ),
        ],
        images: immutableImages.isEmpty
            ? null
            : [
                for (final image in immutableImages)
                  WireImage(data: image.data, mime: image.mime),
              ],
      ),
    );
  }

  /// Arm (or re-arm) the silent no-echo backstop for a pending row, keyed by
  /// `id`. The window is the time REMAINING relative to the row's [ts], so a
  /// row loaded from disk already past [pendingSendTimeout] fires immediately
  /// (floored at zero). Idempotent — cancels any existing timer for `id`.
  void _armSendTimeout(String id, DateTime ts) {
    _pendingSendTimers.remove(id)?.cancel();
    final remaining = pendingSendTimeout - DateTime.now().difference(ts);
    _pendingSendTimers[id] = Timer(
      remaining > Duration.zero ? remaining : Duration.zero,
      () => _onSendTimeout(id),
    );
  }

  /// No echo arrived within [pendingSendTimeout]: drop the optimistic bubble
  /// silently and unwind only the turn state that belongs to THIS `id`.
  void _onSendTimeout(String id) {
    _pendingSendTimers.remove(id);
    // Only reap a row that is still pending: a row already settled (e.g.
    // marked "files not delivered") must survive a timer re-armed on load.
    // ignore: discarded_futures
    _removePendingById(id);
    // Clear the thinking cursor only if it's seeded for this message.
    if (_streaming?.inReplyTo == id) _emitStreaming(null);
    // Clear working ONLY if this id owns it — never knock down a turn that a
    // different (echoed) message is already driving.
    if (_workingReplyTo == id) _setWorking(false);
    debugPrint(
      '[msg-timeout] id=$id removed (no echo in '
      '${pendingSendTimeout.inSeconds}s)',
    );
  }

  void _cancelAllSendTimers() {
    for (final t in _pendingSendTimers.values) {
      t.cancel();
    }
    _pendingSendTimers.clear();
  }

  /// Test seam — number of armed no-echo timers (asserts no leak on reset).
  @visibleForTesting
  int get debugPendingSendTimerCount => _pendingSendTimers.length;

  Future<void> queueMessage(String text) async {
    final ch = _conn.channel;
    if (ch == null) return;
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final id = _newId();
    _setQueuedMessages([
      ..._queuedMessages,
      QueuedMsg(
        id: id,
        text: trimmed,
        editable: true,
        createdAt: DateTime.now(),
      ),
    ]);
    await ch.send(QueuedMessageSet(id: id, text: trimmed));
  }

  Future<void> setQueuedMessage(String text) => queueMessage(text);

  Future<void> clearQueuedMessage([String? targetId]) async {
    if (targetId == null) {
      _setQueuedMessages(const []);
    } else {
      _setQueuedMessages([
        for (final item in _queuedMessages)
          if (item.id != targetId) item,
      ]);
    }
    final ch = _conn.channel;
    if (ch == null) return;
    await ch.send(QueuedMessageClear(id: _newId(), targetId: targetId));
  }

  Future<void> clearQueuedMessages() => clearQueuedMessage();

  Future<void> cancel(String targetId) async {
    // User-driven cancel of this message → disarm its no-echo backstop too.
    _pendingSendTimers.remove(targetId)?.cancel();
    final ch = _conn.channel;
    if (ch == null) return;
    await ch.send(Cancel(id: _newId(), targetId: targetId));
  }

  /// Plan/57 — respond to an interactive extension_ui_request (ask_user).
  /// The ChatViewModel builds the [ExtensionUiResponse] (value/confirmed/
  /// cancelled + optional `ask` envelope); the SyncService just ships it.
  /// Returns false when there is no live channel or the send fails so the
  /// caller can surface a retryable failure immediately instead of waiting on
  /// the sheet's 25s backstop.
  Future<bool> respondExtensionUi(ExtensionUiResponse resp) async {
    final ch = _conn.channel;
    if (ch == null) return false;
    try {
      await ch.send(resp);
      return true;
    } catch (error) {
      debugPrint('[extension-ui] failed to send response: $error');
      return false;
    }
  }

  Future<void> approveTool(String toolCallId, ApproveDecision decision) async {
    final ch = _conn.channel;
    if (ch == null) return;
    await ch.send(
      ApproveTool(id: _newId(), toolCallId: toolCallId, decision: decision),
    );
    await _upsert(MsgRole.tool, toolCallId, (seq, existing) {
      final base =
          existing?.tool ??
          ToolEventData(toolCallId: toolCallId, tool: 'unknown');
      return (existing ??
              MessageRecord(
                id: toolCallId,
                seq: seq,
                role: MsgRole.tool,
                ts: DateTime.now(),
              ))
          .copyWith(
            tool: base.copyWith(
              status: decision == ApproveDecision.allow
                  ? ToolEventStatus.allowed
                  : ToolEventStatus.denied,
            ),
          );
    });
  }

  void requestSync() {
    if (_disposed) return;
    final ch = _conn.channel;
    if (ch == null || _activeEpk == null) {
      _pendingSyncRequest = true;
      return;
    }
    _pendingSyncRequest = false;
    if (_thinkingHistoryRequest != null &&
        _ownsThinkingRequest(_thinkingHistoryRequest!)) {
      return;
    }
    _thinkingHistoryRequest?.timer?.cancel();
    final request = _ThinkingHistoryRequest(
      _newId(),
      _activeEpk!,
      _activeRoomId,
      _thinkingGeneration,
      _connectionGeneration,
    );
    _thinkingHistoryRequest = request;
    request.timer = Timer(const Duration(seconds: 3), _finishThinkingHistory);
    ch.send(SessionSync(id: request.id));
    _startBackgroundInterest();
  }

  bool get _canObserveBackground =>
      !_disposed &&
      _activeEpk != null &&
      _conn.status is StatusOnline &&
      _conn.activePeer?.remoteEpk == _activeEpk &&
      _conn.activeRoomId == _activeRoomId &&
      _conn.presenceFor(_activeEpk!) is! PresenceOffline &&
      !_backgroundRoomLost;

  void _endBackgroundInterest() {
    _backgroundRenewal?.cancel();
    _backgroundRenewal = null;
    _backgroundRequestId = null;
  }

  void _startBackgroundInterest() {
    _endBackgroundInterest();
    if (!_canObserveBackground) {
      _freezeBackground(BackgroundFreshness.offline);
      return;
    }
    _freezeBackground(BackgroundFreshness.refreshing);
    _backgroundRequestId = _newId();
    void renew() {
      if (!_canObserveBackground) {
        _endBackgroundInterest();
        _freezeBackground(BackgroundFreshness.offline);
        return;
      }
      _conn.channel?.send(
        Ping(id: _backgroundRequestId!, backgroundProgress: true),
      );
    }

    renew();
    // No session_history replay: renewal only extends the host's 15s lease.
    _backgroundRenewal = Timer.periodic(
      const Duration(seconds: 5),
      (_) => renew(),
    );
  }

  /// Plan/28 — `session_new` acked: wipe the active session's rows + index.
  Future<void> clearActiveSession() async {
    if (_disposed) return;
    final epk = _activeEpk;
    if (epk == null) return;
    final room = _activeRoomId;
    // A canonical reset can arrive before the initial message-box load returns.
    // Bind its authority to this destination's validated checkpoint now, not to
    // whichever scope happens to exist when the queued cleanup finally runs.
    final rawIndex = _thinkingScope == null && !_indexLoaded
        ? _boxes.sessionsIndexBox().get(LocalBoxes.sessionKey(epk, room))
        : null;
    final retiredScope =
        _thinkingScope ??
        (rawIndex is Map
            ? ThinkingScope.tryFromJson(rawIndex['thinking_scope'])
            : null);
    _thinkingHistoryRequest?.timer?.cancel();
    _thinkingHistoryRequest = null;
    _flushThinkingWrites();
    final clearGeneration = ++_thinkingGeneration;
    _thinkingAuthority++;
    _thinkingScope = null;
    _thinkingRows.clear();
    _thinkingResetPending = true;
    // Session wiped → any optimistic sends/streaming/working state are moot.
    _clearBackgroundProgress();
    _cancelAllSendTimers();
    _discardStreamingState();
    _setQueuedMessages(const []);
    _setWorking(false);
    await _enqueue(() async {
      final box = await _boxes.msgsBox(epk, room);
      if (_activeEpk != epk ||
          _activeRoomId != room ||
          _thinkingGeneration != clearGeneration) {
        // Preserve the existing inactive ordinary-clear behavior. Only retire
        // Thinking authorized by this explicit lifecycle, after its queued writes.
        if (retiredScope != null) {
          for (final key in box.keys.toList()) {
            final row = MessageRecord.fromJson(_coerce(box.get(key)));
            if (row.thinking?.scope.sessionId == retiredScope.sessionId) {
              await box.delete(key);
            }
          }
          final index = _boxes.sessionsIndexBox();
          final key = LocalBoxes.sessionKey(epk, room);
          final raw = index.get(key);
          if (raw is Map) {
            final current = SessionIndexRecord.fromJson(_coerce(raw));
            if (current.thinkingScope == retiredScope) {
              await index.put(
                key,
                current.copyWith(clearThinkingScope: true).toJson(),
              );
            }
          }
        }
        return;
      }
      await box.clear();
      _idToSeq.clear();
      _nextSeq = 0;
      _indexLoaded = true;
      final idx = _boxes.sessionsIndexBox();
      await idx.delete(LocalBoxes.sessionKey(epk, room));
    });
    if (_disposed) return;
    if (_activeEpk == epk && _activeRoomId == room) requestSync();
  }

  void _emitBackground(BackgroundProgress? value) {
    _backgroundProgress = value;
    if (!_backgroundController.isClosed) _backgroundController.add(value);
  }

  void _clearBackgroundProgress() {
    _endBackgroundInterest();
    _backgroundExpiry?.cancel();
    _backgroundExpiry = null;
    _backgroundTimer?.cancel();
    _backgroundTimer = null;
    _backgroundClock.stop();
    _backgroundClock.reset();
    _backgroundBase = null;
    _emitBackground(null);
  }

  void _freezeBackground(BackgroundFreshness freshness) {
    _backgroundExpiry?.cancel();
    _backgroundExpiry = null;
    _backgroundTimer?.cancel();
    _backgroundTimer = null;
    _backgroundClock.stop();
    final base = _backgroundBase;
    if (base != null) {
      final frozen = base.advance(
        _backgroundClock.elapsed,
        freshness: freshness,
      );
      _backgroundBase = frozen;
      _emitBackground(frozen);
    }
    _backgroundClock.reset();
  }

  void _backgroundConnectivityChanged() {
    final epk = _activeEpk;
    if (epk == null) return;
    final live = _conn.isRoomLive(epk, _activeRoomId);
    if (_backgroundRoomWasLive && !live) _backgroundRoomLost = true;
    if (live) _backgroundRoomLost = false;
    _backgroundRoomWasLive = live;
    if (!_canObserveBackground) {
      _interruptThinking();
      _endBackgroundInterest();
      _freezeBackground(BackgroundFreshness.offline);
    } else if (_backgroundRequestId == null) {
      _startBackgroundInterest();
    }
  }

  void _receiveBackground(BackgroundProgressMessage message) {
    if (_activeEpk == null || message.inReplyTo != _backgroundRequestId) return;
    final sessionId = message.sessionId;
    final epoch = message.epoch;
    if (sessionId == null || epoch == null) {
      _freezeBackground(BackgroundFreshness.unavailable);
      return;
    }
    final previous = _backgroundProgress;
    if (previous != null &&
        (previous.sessionId != sessionId || previous.epoch != epoch)) {
      // Only a valid identity can replace the parent/epoch of the current view.
      _freezeBackground(BackgroundFreshness.refreshing);
      _backgroundBase = null;
      _emitBackground(null);
    }
    if (!message.available) {
      _freezeBackground(BackgroundFreshness.unavailable);
      return;
    }
    _backgroundTimer?.cancel();
    _backgroundClock.stop();
    _backgroundClock.reset();
    final value = BackgroundProgress(
      sessionId: sessionId,
      epoch: epoch,
      truncated: message.truncated,
      freshness: BackgroundFreshness.fresh,
      groups: message.groups,
    );
    _backgroundBase = value;
    _emitBackground(value);
    _backgroundExpiry?.cancel();
    _backgroundExpiry = Timer(
      const Duration(seconds: 15),
      () => _freezeBackground(BackgroundFreshness.unavailable),
    );
    if (value.ticking) {
      _backgroundClock.start();
      _backgroundTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        _emitBackground(value.advance(_backgroundClock.elapsed));
      });
    }
  }

  // ---------------------------------------------------------------------------
  // Channel → DB
  // ---------------------------------------------------------------------------

  void _onStatus(ConnectionStatus s) {
    _finishThinkingHistory();
    _thinkingHistoryRequest?.timer?.cancel();
    _thinkingHistoryRequest = null;
    final connectionGeneration = ++_connectionGeneration;
    _interruptThinking();
    _msgSub?.cancel();
    _msgSub = null;
    _endBackgroundInterest();
    _freezeBackground(
      s is StatusOnline
          ? BackgroundFreshness.refreshing
          : BackgroundFreshness.offline,
    );
    if (s is StatusOnline) {
      // Plan/32f — bind this stream's writes to the PEER that owns the
      // channel RIGHT NOW. After a `switchTo`, a late frame from the OLD
      // peer's channel must not land in the NEW session's box: `_activeEpk`
      // has already moved (the chat calls `activate()` before `switchTo`), so
      // a straggler chat-1 frame would otherwise be written to chat-2's box
      // and bleed across until chat-2's history re-applied. We capture the
      // origin epk here and drop frames whose origin is no longer active.
      //
      // We gate on epk only — NOT room: rooms of the same peer share one
      // channel and `_onStatus` doesn't re-fire on a same-peer room switch
      // (the transport already demuxes by room), so a room gate would wrongly
      // drop everything after switching cwds on the same Mac.
      final originEpk = _conn.activePeer?.remoteEpk;
      _msgSub = s.channel.serverMessages.listen(
        (msg) {
          if ((msg is Pong || msg is SessionHistory) &&
              (connectionGeneration != _connectionGeneration ||
                  !identical(s.channel, _conn.channel))) {
            return;
          }
          _onServerMessage(msg, originEpk);
        },
        onError: (Object _, StackTrace _) {
          _endBackgroundInterest();
          _freezeBackground(BackgroundFreshness.offline);
        },
      );
      // ignore: discarded_futures
      _onlineActivated();
    }
    _writeRuntime();
  }

  Future<void> _onlineActivated() async {
    final peer = _conn.activePeer;
    if (peer != null && _activeEpk == null) {
      await activate(peer.remoteEpk, _conn.activeRoomId);
    }
    if (_disposed) return;
    _syncDebounce?.cancel();
    _syncDebounce = Timer(const Duration(milliseconds: 200), requestSync);
    if (_pendingSyncRequest) requestSync();
  }

  bool _isForActiveRoom(String? roomId) =>
      roomId == null || roomId == _activeRoomId;

  void _onServerMessage(ServerMessage msg, [String? originEpk]) {
    // Plan/32f — drop frames from a peer whose channel is no longer the active
    // session (a stale connection still draining after `switchTo`). Without
    // this, a straggler write targets `_activeEpk` — which already points at
    // the NEW chat — and bleeds the old session's messages into the new box.
    // Only gate when BOTH origin and active are set and differ: pre-bind
    // (`_activeEpk == null`, cold boot before `activate`) must still flow, and
    // direct test calls without an origin aren't gated.
    if (originEpk != null && _activeEpk != null && originEpk != _activeEpk) {
      return;
    }
    switch (msg) {
      case AgentChunk(:final inReplyTo, :final delta):
        _chunkBuffer.write(delta);
        _chunkReplyTo = inReplyTo;
        _flushTimer ??= Timer(const Duration(milliseconds: 16), () {
          _flushTimer = null;
          _flushChunks();
        });
        _setWorking(true, replyTo: inReplyTo);

      case AgentDone(:final inReplyTo):
        _interruptThinking(runId: inReplyTo);
        // Finalize whatever text accumulated since the last tool boundary.
        final text = _finalizeSegment();
        _clearSteeringLabel(inReplyTo);
        _setWorking(false, preview: text.isEmpty ? null : text);

      case AgentMessage(:final inReplyTo, :final text):
        // ignore: discarded_futures
        _upsert(
          MsgRole.assistant,
          inReplyTo,
          (seq, existing) =>
              existing ??
              MessageRecord(
                id: inReplyTo,
                seq: seq,
                role: MsgRole.assistant,
                text: text,
                ts: DateTime.now(),
              ),
        );

      case QueuedMessageState(:final items):
        _setQueuedMessages([
          for (final item in items)
            QueuedMsg(
              id: item.id,
              text: item.text,
              editable: item.editable,
              createdAt: item.createdAt,
            ),
        ]);

      case SteerConsumed(:final id):
        _clearSteeringLabel(id);

      case UserInput(
        :final id,
        :final text,
        :final images,
        :final imagesOmitted,
        :final files,
        :final streamingBehavior,
      ):
        // Echo dedupes against the optimistic row (same id): confirm it
        // (pending=false) or insert as confirmed (foreign device).
        debugPrint('[msg-echo] id=$id');
        // Echo arrived → the send landed; disarm the no-echo backstop.
        _pendingSendTimers.remove(id)?.cancel();
        if (_queuedMessages.any((item) => item.id == id)) {
          _setQueuedMessages([
            for (final item in _queuedMessages)
              if (item.id != id) item,
          ]);
        }
        // ignore: discarded_futures
        _upsert(
          MsgRole.user,
          id,
          (seq, existing) => existing != null
              ? existing.copyWith(
                  pending: false,
                  imagesOmitted: imagesOmitted,
                  files: files.isEmpty ? null : files,
                )
              : MessageRecord(
                  id: id,
                  seq: seq,
                  role: MsgRole.user,
                  text: text,
                  files: files,
                  images: _messageImages(images),
                  imagesOmitted: imagesOmitted,
                  ts: DateTime.now(),
                ),
        );
        // Steering input should not start/replace the working turn bubble.
        if (streamingBehavior == UserMessageStreamingBehavior.steer) {
          _setActivity(SessionActivity.working, preview: text);
        } else {
          _setWorking(true, preview: text, replyTo: id);
          // Show the thinking cursor for this turn (foreign-device echo, or the
          // local echo when the send-seed was already cleared). Guarded so it
          // never wipes a buffer that's already accumulating for this id.
          if (_streaming?.inReplyTo != id) {
            _emitStreaming(StreamingMessage(inReplyTo: id));
          }
        }

      case ToolRequest(:final toolCallId, :final tool, :final args):
        // Sequential ordering: close the current text segment as its own row
        // BEFORE the tool, so "narration → command → narration" renders in
        // order instead of all text landing after the commands.
        _finalizeSegment();
        // ignore: discarded_futures
        _upsert(
          MsgRole.tool,
          toolCallId,
          (seq, existing) =>
              existing ??
              MessageRecord(
                id: toolCallId,
                seq: seq,
                role: MsgRole.tool,
                ts: DateTime.now(),
                tool: ToolEventData(
                  toolCallId: toolCallId,
                  tool: tool,
                  args: args,
                ),
              ),
        );

      case ToolResult(
        :final toolCallId,
        :final result,
        :final error,
        :final images,
        :final imagesOmitted,
      ):
        // ignore: discarded_futures
        _upsert(MsgRole.tool, toolCallId, (seq, existing) {
          final base =
              existing?.tool ??
              ToolEventData(toolCallId: toolCallId, tool: 'unknown');
          return (existing ??
                  MessageRecord(
                    id: toolCallId,
                    seq: seq,
                    role: MsgRole.tool,
                    ts: DateTime.now(),
                  ))
              .copyWith(
                tool: base.copyWith(
                  status: error != null
                      ? ToolEventStatus.failed
                      : ToolEventStatus.completed,
                  result: result,
                  error: error,
                  images: _messageImages(images),
                  imagesOmitted: imagesOmitted,
                ),
              );
        });

      case Cancelled(:final targetId):
        _interruptThinking(runId: targetId);
        _pendingSendTimers.remove(targetId)?.cancel();
        _discardStreamingState();
        // Cancel is stop-generation, not delete-history. Only drop a local
        // optimistic row that never got confirmed by the Pi echo; preserve
        // confirmed user/tool rows as the audit trail of what happened.
        // ignore: discarded_futures
        _removePendingById(targetId);
        _clearSteeringLabels();
        _setWorking(false);

      case Bye(:final rawReason):
        _interruptThinking();
        _endBackgroundInterest();
        _freezeBackground(BackgroundFreshness.offline);
        if (!_eventController.isClosed) {
          _eventController.add(PeerWentOffline(rawReason));
        }
        _clearSteeringLabels();
        _setWorking(false);
        final peer = _conn.activePeer;
        if (peer != null) {
          // ignore: discarded_futures
          _conn.switchTo(peer);
        }

      case SessionHistory(:final roomId):
        if (!_isForActiveRoom(roomId)) break;
        _receiveThinkingHistory(msg);

      case ErrorMessage(:final code, :final message):
        final id = msg.inReplyTo;
        if (id != null &&
            (code == 'attachment_invalid' || code == 'attachment_failed')) {
          // A rejected steer never entered the running turn.
          _pendingSendTimers.remove(id)?.cancel();
          unawaited(_removePendingById(id));
          if (_streaming?.inReplyTo == id) _emitStreaming(null);
          if (_workingReplyTo == id) _setWorking(false);
        } else {
          _interruptThinking(runId: id ?? _workingReplyTo);
          if (code.contains('unknown_peer')) {
            if (!_eventController.isClosed) {
              _eventController.add(const PairingRevoked());
            }
            break;
          }
          _discardStreamingState();
          _clearSteeringLabels();
          _setWorking(false);
        }
        // ignore: discarded_futures
        _upsert(
          MsgRole.assistant,
          _newId(),
          (seq, _) => MessageRecord(
            id: 'err_$seq',
            seq: seq,
            role: MsgRole.assistant,
            text: '⚠ $code: $message',
            ts: DateTime.now(),
          ),
        );

      case Compaction(:final summary, :final tokensBefore, :final ts):
        _writeCompaction(summary, tokensBefore, ts);

      case Pong():
        if (msg.thinking != null) {
          if (msg.thinking!.historyIndex == null) {
            _receiveThinking(msg.thinking!);
          } else {
            _receiveThinkingSupplement(msg.inReplyTo, msg.thinking!);
          }
        }
        if (msg.backgroundProgress != null) {
          _receiveBackground(msg.backgroundProgress!);
        }

      case ExtensionUiRequest():
        // Plan/57 — transient interactive prompt (ask_user via pi-ask).
        // Surface to the UI; never persist (it's a live request, not history).
        _extensionUiController.add(msg);
        break;
      case PairOk():
      case PairError():
      case ActionOk():
      case ActionError():
      case ModelsList():
        break;
    }
  }

  /// Plan/32 — persist a compaction as a system row so it renders a system
  /// bubble in the chat and survives a re-sync. Keyed by `ts` when present so
  /// the live message and its history replay collapse to one row.
  void _writeCompaction(String summary, int? tokensBefore, int? ts) {
    final id = 'compaction_${ts ?? uuid7()}';
    final when = ts != null
        ? DateTime.fromMillisecondsSinceEpoch(ts)
        : DateTime.now();
    // ignore: discarded_futures
    _upsert(
      MsgRole.compaction,
      id,
      (seq, existing) =>
          existing ??
          MessageRecord(
            id: id,
            seq: seq,
            role: MsgRole.compaction,
            text: summary,
            tokensBefore: tokensBefore,
            ts: when,
          ),
    );
  }

  bool _ownsThinkingAuthority(String epk, String room, int authority) =>
      !_disposed &&
      _activeEpk == epk &&
      _activeRoomId == room &&
      _thinkingAuthority == authority;

  bool _ownsThinkingRequest(_ThinkingHistoryRequest request) =>
      request.epk == _activeEpk &&
      request.room == _activeRoomId &&
      request.generation == _thinkingGeneration &&
      request.connection == _connectionGeneration;

  void _adoptThinkingScope(ThinkingScope scope) {
    _flushThinkingWrites();
    _thinkingAuthority++;
    _thinkingScope = scope;
    _thinkingResetPending = false;
    _thinkingRows.removeWhere(
      (_, accepted) =>
          accepted.row.thinking!.scope.sessionId != scope.sessionId,
    );
    final epk = _activeEpk;
    final room = _activeRoomId;
    final generation = _thinkingGeneration;
    if (epk != null) {
      // Old accepted writes precede this retirement barrier. Later new-scope
      // writes cannot overtake it, even while optional supplements are missing.
      unawaited(
        _enqueue(() async {
          final box = await _boxes.msgsBox(epk, room);
          for (final key in box.keys.toList()) {
            final row = MessageRecord.fromJson(_coerce(box.get(key)));
            if (row.thinking == null ||
                row.thinking!.scope.sessionId == scope.sessionId) {
              continue;
            }
            await box.delete(key);
            if (_activeEpk == epk &&
                _activeRoomId == room &&
                _thinkingGeneration == generation) {
              final id = _key(row.role, row.id);
              if (_idToSeq[id] == key) _idToSeq.remove(id);
            }
          }
        }),
      );
    }
    _updateIndex((cur) => cur.copyWith(thinkingScope: scope));
  }

  void _receiveThinkingHistory(SessionHistory history) {
    if ((history.thinkingHistoryPresent || history.thinkingResetPending) &&
        (_conn.activePeer?.remoteEpk != _activeEpk ||
            _conn.activeRoomId != _activeRoomId)) {
      return;
    }
    final canonicalReset =
        history.events.isEmpty && history.eos && !history.truncated;
    if (history.thinkingResetPending &&
        !history.thinkingHistoryPresent &&
        canonicalReset) {
      // Explicit successful daemon-new-session lifecycle, not empty-history guessing.
      unawaited(clearActiveSession());
      return;
    }
    final manifest = history.thinkingHistory;
    if (history.thinkingHistoryPresent &&
        manifest?.reset == true &&
        !history.thinkingResetPending) {
      if (!canonicalReset) return;
      _thinkingHistoryRequest?.timer?.cancel();
      _thinkingHistoryRequest = null;
      _adoptThinkingScope(manifest!.scope);
      _applyReceivedHistory(history);
      return;
    }
    final request = _thinkingHistoryRequest;
    if (history.thinkingHistoryPresent) {
      // Association precedes ALL base-history and background-session side effects.
      if (request == null ||
          !_ownsThinkingRequest(request) ||
          request.id != history.inReplyTo) {
        return;
      }
      if (request.base != null) return;
      request.base = history;
      request.timer?.cancel();
      if (manifest != null && !history.thinkingResetPending) {
        _adoptThinkingScope(manifest.scope);
      } else {
        request.fallback = true;
      }
      request.timer = Timer(const Duration(seconds: 3), _finishThinkingHistory);
      _checkThinkingHistoryComplete();
      return;
    }
    // Truly absent metadata preserves old-extension ordinary-history behavior.
    if (request?.id == history.inReplyTo) {
      request!.timer?.cancel();
      _thinkingHistoryRequest = null;
    }
    _applyReceivedHistory(history);
  }

  void _receiveThinkingSupplement(String reply, ThinkingSnapshot snapshot) {
    final request = _thinkingHistoryRequest;
    if (request == null ||
        !_ownsThinkingRequest(request) ||
        request.id != reply ||
        snapshot.roomId != request.room) {
      return;
    }
    final index = snapshot.historyIndex!;
    if (request.snapshots.containsKey(index)) return;
    final bytes = utf8.encode(jsonEncode(snapshot.toJson())).length;
    if (request.snapshots.length >= 256 ||
        request.bytes + bytes > 16 * 1024 * 1024) {
      debugPrint('[thinking-history] optional assembly bound exceeded');
      request.fallback = true;
    } else {
      request.snapshots[index] = snapshot;
      request.bytes += bytes;
    }
    _checkThinkingHistoryComplete();
  }

  List<ThinkingSnapshot> _validThinkingSupplements(
    _ThinkingHistoryRequest request,
  ) {
    final base = request.base;
    final manifest = base?.thinkingHistory;
    if (base == null || manifest == null || base.thinkingResetPending) {
      return const [];
    }
    final identities = <String>{};
    return request.snapshots.values
        .where(
          (s) =>
              s.observation.scope == manifest.scope &&
              s.historyIndex! < manifest.count &&
              s.beforeEvent! <= base.events.length &&
              identities.add(s.observation.id),
        )
        .toList()
      ..sort((a, b) => a.historyIndex!.compareTo(b.historyIndex!));
  }

  void _checkThinkingHistoryComplete() {
    final request = _thinkingHistoryRequest;
    if (request == null || request.base == null) return;
    final count = request.base!.thinkingHistory?.count;
    if (count != null && count > 256) {
      debugPrint('[thinking-history] supplement count exceeds assembly bound');
      request.fallback = true;
    }
    if (request.fallback ||
        (count != null && _validThinkingSupplements(request).length == count)) {
      _finishThinkingHistory();
    }
  }

  void _finishThinkingHistory() {
    final request = _thinkingHistoryRequest;
    if (request == null) return;
    request.timer?.cancel();
    _thinkingHistoryRequest = null;
    if (!_ownsThinkingRequest(request) || request.base == null) return;
    _applyReceivedHistory(
      request.base!,
      _acceptThinkingHistory(_validThinkingSupplements(request)),
    );
  }

  ThinkingObservation _mergeHistoricalThinking(
    ThinkingObservation incoming,
    ThinkingObservation? previous,
  ) {
    if (previous == null) return incoming;
    if (previous.revision > incoming.revision) return previous;
    if (previous.revision == incoming.revision) {
      return previous.interrupted(
        previous.locallyInterrupted || incoming.locallyInterrupted,
      );
    }
    return incoming.interrupted(
      incoming.status == ThinkingStatus.streaming &&
          (incoming.locallyInterrupted || previous.locallyInterrupted),
    );
  }

  List<ThinkingSnapshot> _acceptThinkingHistory(
    List<ThinkingSnapshot> snapshots,
  ) => [for (final snapshot in snapshots) _acceptThinkingSnapshot(snapshot)];

  ThinkingSnapshot _acceptThinkingSnapshot(ThinkingSnapshot snapshot) {
    final previous = _thinkingRows[snapshot.observation.id];
    final observation = _mergeHistoricalThinking(
      snapshot.observation,
      previous?.row.thinking,
    );
    // Negative seq denotes accepted history not positioned yet. Only its wire
    // before_event anchor may place it; it is not a stored archival neighbor.
    _thinkingRows[observation.id] = (
      row: MessageRecord(
        id: observation.id,
        seq: previous?.row.seq ?? -1,
        role: MsgRole.assistant,
        ts:
            previous?.row.ts ??
            DateTime.fromMillisecondsSinceEpoch(snapshot.ts),
        thinking: observation,
      ),
      liveResume:
          previous != null &&
          previous.row.thinking!.revision >= snapshot.observation.revision &&
          previous.liveResume,
    );
    return ThinkingSnapshot(
      observation: observation,
      roomId: snapshot.roomId,
      ts: snapshot.ts,
      historyIndex: snapshot.historyIndex,
      beforeEvent: snapshot.beforeEvent,
    );
  }

  ThinkingObservation _mergeAcceptedThinking(
    _AcceptedThinking accepted,
    ThinkingObservation? stored,
  ) {
    final observation = accepted.row.thinking!;
    // Only a strictly newer LIVE observation can resume after interruption.
    // A loader may have persisted interruption before its cache was fenced.
    if (accepted.liveResume &&
        (stored == null || observation.revision > stored.revision)) {
      return observation;
    }
    return _mergeHistoricalThinking(observation, stored);
  }

  void _applyReceivedHistory(
    SessionHistory history, [
    List<ThinkingSnapshot> thinking = const [],
  ]) {
    final startedAt = history.sessionStartedAt;
    if (_backgroundSessionStartedAt != null &&
        _backgroundSessionStartedAt != startedAt) {
      _clearBackgroundProgress();
      requestSync();
    }
    _backgroundSessionStartedAt = startedAt;
    unawaited(_applyHistory(history, thinking));
  }

  Future<void> _applyHistory(
    SessionHistory h, [
    List<ThinkingSnapshot> thinking = const [],
  ]) async {
    final epk = _activeEpk;
    if (epk == null) return;
    final room = _activeRoomId;
    final authority = _thinkingAuthority;
    final generation = _thinkingGeneration;
    _flushThinkingWrites();
    final scope = h.thinkingResetPending
        ? null
        : h.thinkingHistory?.scope ?? _thinkingScope;
    await _enqueue(() async {
      final box = await _boxes.msgsBox(epk, room);
      final stored = [
        for (final v in box.values) MessageRecord.fromJson(_coerce(v)),
      ];
      // Revision arbitration uses accepted observations; unpositioned live or
      // historical rows never become positional archival neighbors.
      if (_ownsThinkingAuthority(epk, room, authority)) {
        for (final accepted in _thinkingRows.values) {
          final row = accepted.row;
          final at = stored.indexWhere(
            (r) => r.id == row.id && r.thinking != null,
          );
          if (at < 0) {
            if (row.seq >= 0) stored.add(row);
          } else {
            stored[at] = stored[at].copyWith(
              thinking: _mergeAcceptedThinking(accepted, stored[at].thinking),
            );
          }
        }
      }
      final latest = {
        for (final row in stored)
          if (row.thinking != null) row.id: row,
      };
      if (_ownsThinkingAuthority(epk, room, authority)) {
        for (final accepted in _thinkingRows.values) {
          final row = accepted.row;
          latest[row.id] = row.copyWith(
            thinking: _mergeAcceptedThinking(
              accepted,
              latest[row.id]?.thinking,
            ),
          );
        }
      }
      final rows = _convertHistory(h.events, thinking).map((row) {
        final incoming = row.thinking;
        if (incoming == null) return row;
        return row.copyWith(
          thinking: _mergeHistoricalThinking(
            incoming,
            latest[row.id]?.thinking,
          ),
        );
      }).toList();
      final historyIds = {for (final r in rows) _key(r.role, r.id)};
      // Pending users still follow server history until their echo arrives.
      final pending = [
        for (final r in stored)
          if (r.role == MsgRole.user &&
              r.pending &&
              !historyIds.contains(_key(r.role, r.id)))
            r,
      ];
      stored.sort((a, b) => a.seq.compareTo(b.seq));
      // Assistant segments share a turn ID. Match their text and occurrence
      // so a later segment cannot replace the archived card's neighbor.
      String anchorKey(MessageRecord r) => jsonEncode([
        r.role.name,
        r.id,
        if (r.role == MsgRole.assistant) r.text,
      ]);
      final serverPositions = <String, List<int>>{};
      for (var i = 0; i < rows.length; i++) {
        (serverPositions[anchorKey(rows[i])] ??= []).add(i);
      }
      final occurrences = <String, int>{};
      final storedPositions = List<int?>.filled(stored.length, null);
      for (var i = 0; i < stored.length; i++) {
        final key = anchorKey(stored[i]);
        final occurrence = occurrences[key] ?? 0;
        occurrences[key] = occurrence + 1;
        final positions = serverPositions[key];
        if (positions != null && occurrence < positions.length) {
          storedPositions[i] = positions[occurrence];
        }
      }
      // Anchor archived cards to their nearest surviving successor, or their
      // predecessor if no successor remains. Only cards are inserted: server
      // order is authoritative even when timestamps are equal or out of order.
      final successors = List<int?>.filled(stored.length, null);
      int? successor;
      for (var i = stored.length - 1; i >= 0; i--) {
        successor = storedPositions[i] ?? successor;
        successors[i] = successor;
      }
      final archived = List.generate(rows.length + 1, (_) => <MessageRecord>[]);
      int? predecessor;
      var lastSlot = 0;
      for (var i = 0; i < stored.length; i++) {
        final r = stored[i];
        predecessor = storedPositions[i] ?? predecessor;
        final retainThinking =
            r.thinking != null &&
            (scope == null || r.thinking!.scope.sessionId == scope.sessionId) &&
            !historyIds.contains(_key(r.role, r.id));
        if (r.role != MsgRole.askUser && !retainThinking) continue;
        // A truncated history may contain neither neighbor. Use time only to
        // place the card, never to sort or otherwise reorder server rows.
        var slot =
            successors[i] ??
            (predecessor == null
                ? rows.indexWhere((row) => row.ts.isAfter(r.ts))
                : predecessor + 1);
        if (slot < 0) slot = rows.length;
        slot = math.max(lastSlot, slot);
        archived[slot].add(r);
        lastSlot = slot;
      }
      final ordered = <MessageRecord>[
        for (var i = 0; i <= rows.length; i++) ...[
          ...archived[i],
          if (i < rows.length) rows[i],
        ],
        ...pending,
      ];
      final desired = [
        for (var i = 0; i < ordered.length; i++) ordered[i].copyWith(seq: i),
      ];
      // Reconcile the box to `desired` with the MINIMUM number of writes.
      //
      // The old path did `box.clear()` + re-put every row. Hive emits a watch
      // event per deleted AND per put key, so the read repo re-emitted ~2N
      // times — tearing the whole list down to EMPTY and rebuilding it — on
      // EVERY SessionHistory the relay re-delivered (which it does on every
      // reconnect). That was the flicker/"embaralha e some". Diffing instead
      // means a re-sent identical history produces ZERO box writes → ZERO
      // emits → no rebuild; a changed history only rewrites the rows that
      // actually differ.
      for (final k in box.keys.toList()) {
        if ((k as num).toInt() >= desired.length) {
          await box.delete(k);
        }
      }
      for (var i = 0; i < desired.length; i++) {
        final newJson = desired[i].toJson();
        final curRaw = box.get(i);
        // Normalise the stored value through fromJson→toJson so the compare is
        // independent of however Hive ordered the persisted map.
        final curNorm = curRaw == null
            ? null
            : jsonEncode(MessageRecord.fromJson(_coerce(curRaw)).toJson());
        if (curNorm != jsonEncode(newJson)) {
          await box.put(i, newJson);
        }
      }
      if (_activeEpk == epk &&
          _activeRoomId == room &&
          _thinkingGeneration == generation) {
        _idToSeq
          ..clear()
          ..addEntries([
            for (var i = 0; i < desired.length; i++)
              MapEntry(_key(desired[i].role, desired[i].id), i),
          ]);
        _nextSeq = desired.length;
        for (final row in desired) {
          if (!_ownsThinkingAuthority(epk, room, authority)) break;
          if (row.thinking == null) continue;
          _publishStoredThinking(row);
        }
        _indexLoaded = true;
      }
    });
    if (_activeEpk == epk && _activeRoomId == room) {
      final started = h.sessionStartedAt;
      _updateIndex(
        (cur) => cur.copyWith(
          sessionStartedAt: DateTime.fromMillisecondsSinceEpoch(started),
        ),
      );
    }
  }

  List<MessageRecord> _convertHistory(
    List<SessionHistoryEvent> events, [
    List<ThinkingSnapshot> thinking = const [],
  ]) {
    final out = <MessageRecord>[];
    var seq = 0;
    for (var eventIndex = 0; eventIndex <= events.length; eventIndex++) {
      for (final snapshot in thinking) {
        if (snapshot.beforeEvent != eventIndex) continue;
        out.add(
          MessageRecord(
            id: snapshot.observation.id,
            seq: seq++,
            role: MsgRole.assistant,
            ts: DateTime.fromMillisecondsSinceEpoch(snapshot.ts),
            thinking: snapshot.observation,
          ),
        );
      }
      if (eventIndex == events.length) break;
      final e = events[eventIndex];
      switch (e) {
        case UserInputEvt(
          :final id,
          :final text,
          :final images,
          :final imagesOmitted,
          :final files,
        ):
          out.add(
            MessageRecord(
              id: id,
              seq: seq++,
              role: MsgRole.user,
              text: text,
              files: files,
              images: _messageImages(images),
              imagesOmitted: imagesOmitted,
              ts: DateTime.fromMillisecondsSinceEpoch(e.ts),
            ),
          );
        case AgentMessageEvt(:final inReplyTo, :final text):
          out.add(
            MessageRecord(
              id: inReplyTo,
              seq: seq++,
              role: MsgRole.assistant,
              text: text,
              ts: DateTime.fromMillisecondsSinceEpoch(e.ts),
            ),
          );
        case ToolRequestEvt(:final toolCallId, :final tool, :final args):
          out.add(
            MessageRecord(
              id: toolCallId,
              seq: seq++,
              role: MsgRole.tool,
              ts: DateTime.fromMillisecondsSinceEpoch(e.ts),
              tool: ToolEventData(
                toolCallId: toolCallId,
                tool: tool,
                args: args,
              ),
            ),
          );
        case ToolResultEvt(
          :final toolCallId,
          :final result,
          :final error,
          :final images,
          :final imagesOmitted,
        ):
          final idx = out.lastIndexWhere(
            (m) => m.role == MsgRole.tool && m.tool?.toolCallId == toolCallId,
          );
          final status = error != null
              ? ToolEventStatus.failed
              : ToolEventStatus.completed;
          if (idx >= 0) {
            out[idx] = out[idx].copyWith(
              tool: out[idx].tool!.copyWith(
                status: status,
                result: result,
                error: error,
                images: _messageImages(images),
                imagesOmitted: imagesOmitted,
              ),
            );
          } else {
            out.add(
              MessageRecord(
                id: toolCallId,
                seq: seq++,
                role: MsgRole.tool,
                ts: DateTime.fromMillisecondsSinceEpoch(e.ts),
                tool: ToolEventData(
                  toolCallId: toolCallId,
                  tool: 'unknown',
                  status: status,
                  result: result,
                  error: error,
                  images: _messageImages(images),
                  imagesOmitted: imagesOmitted,
                ),
              ),
            );
          }
        case CompactionEvt(:final summary, :final tokensBefore):
          out.add(
            MessageRecord(
              id: 'compaction_${e.ts}',
              seq: seq++,
              role: MsgRole.compaction,
              text: summary,
              tokensBefore: tokensBefore,
              ts: DateTime.fromMillisecondsSinceEpoch(e.ts),
            ),
          );
      }
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // Box write helpers (all serialised through _enqueue)
  // ---------------------------------------------------------------------------

  String _key(MsgRole role, String id) => '${role.name}:$id';

  Future<void> _loadIndex() {
    final epk = _activeEpk;
    if (epk == null) return Future<void>.value();
    final room = _activeRoomId;
    final generation = _thinkingGeneration;
    final authority = _thinkingAuthority;
    bool ownsBinding() =>
        _activeEpk == epk &&
        _activeRoomId == room &&
        _thinkingGeneration == generation;
    return _enqueue(() async {
      if (!ownsBinding()) return;
      final box = await _boxes.msgsBox(epk, room);
      if (!ownsBinding()) return;
      final rawIndex = _boxes.sessionsIndexBox().get(
        LocalBoxes.sessionKey(epk, room),
      );
      final restoredScope = rawIndex is Map
          ? SessionIndexRecord.fromJson(_coerce(rawIndex)).thinkingScope
          : null;
      final restoredThinking = <String, _AcceptedThinking>{};
      final positions = <String, int>{};
      final pending = <MessageRecord>[];
      var next = 0;
      for (final k in box.keys) {
        final seq = (k as num).toInt();
        var row = MessageRecord.fromJson(_coerce(box.get(k)));
        if (row.thinking != null) {
          if (row.thinking!.status == ThinkingStatus.streaming &&
              !row.thinking!.locallyInterrupted) {
            row = row.copyWith(thinking: row.thinking!.interrupted(true));
            await box.put(k, row.toJson());
          }
          restoredThinking[row.id] = (row: row, liveResume: false);
        }
        positions[_key(row.role, row.id)] = seq;
        next = math.max(next, seq + 1);
        if (row.role == MsgRole.user && row.pending) pending.add(row);
      }
      if (!ownsBinding()) return;
      // Ordinary readiness describes this box, even if a matched manifest
      // established newer Thinking authority during either storage await.
      _idToSeq
        ..clear()
        ..addAll(positions);
      _nextSeq = next;
      _indexLoaded = true;
      if (_ownsThinkingAuthority(epk, room, authority)) {
        _thinkingScope = restoredScope;
        _thinkingRows
          ..clear()
          ..addAll(restoredThinking);
      }
      if (!_disposed) {
        for (final row in pending) {
          _armSendTimeout(row.id, row.ts);
        }
      }
    });
  }

  /// Leaving a page retains accepted text without borrowing another page's scope.
  void leaveThinking(String epk, String room) {
    if (_activeEpk == epk && _activeRoomId == room) _interruptThinking();
  }

  void _receiveThinking(ThinkingSnapshot snapshot) {
    if (_disposed ||
        _activeEpk == null ||
        _conn.activePeer?.remoteEpk != _activeEpk ||
        _conn.activeRoomId != _activeRoomId ||
        snapshot.roomId != _activeRoomId ||
        _thinkingResetPending) {
      return;
    }
    if (!_indexLoaded) {
      final generation = _thinkingGeneration;
      final connection = _connectionGeneration;
      // Wait for the queued scope checkpoint load, never bootstrap over it.
      unawaited(
        _enqueue(() async {
          if (generation == _thinkingGeneration &&
              connection == _connectionGeneration &&
              _indexLoaded) {
            _receiveThinking(snapshot);
          }
        }),
      );
      return;
    }
    final observation = snapshot.observation;
    if (_thinkingScope != null && _thinkingScope != observation.scope) {
      requestSync();
      return;
    }
    if (_thinkingScope == null) {
      _thinkingAuthority++;
      _thinkingScope = observation.scope;
      _updateIndex((cur) => cur.copyWith(thinkingScope: observation.scope));
    }
    final previous = _thinkingRows[observation.id]?.row;
    if ((previous?.thinking?.revision ?? 0) >= observation.revision) return;
    final row = MessageRecord(
      id: observation.id,
      // A new live observation has no archival position until its box write.
      seq: previous?.seq ?? -1,
      role: MsgRole.assistant,
      ts: DateTime.fromMillisecondsSinceEpoch(snapshot.ts),
      thinking: observation,
    );
    _thinkingRows[row.id] = (row: row, liveResume: true);
    _pendingThinking[row.id] = row;
    if (observation.status != ThinkingStatus.streaming ||
        !observation.visible ||
        (previous != null && previous.thinking!.status != observation.status)) {
      _flushThinkingWrites();
    } else {
      _thinkingWriteTimer ??= Timer(
        const Duration(milliseconds: 200),
        _flushThinkingWrites,
      );
    }
  }

  void _interruptThinking({String? runId}) {
    _finishThinkingHistory();
    for (final entry in _thinkingRows.entries.toList()) {
      final thought = entry.value.row.thinking!;
      if (thought.status != ThinkingStatus.streaming ||
          thought.locallyInterrupted ||
          (runId != null && thought.runId != runId)) {
        continue;
      }
      final row = entry.value.row.copyWith(thinking: thought.interrupted(true));
      _thinkingRows[entry.key] = (row: row, liveResume: entry.value.liveResume);
      _pendingThinking[entry.key] = row;
    }
    _flushThinkingWrites();
  }

  void _publishStoredThinking(MessageRecord stored) {
    final accepted = _thinkingRows[stored.id];
    final current = accepted?.row.thinking;
    final durable = stored.thinking!;
    if (current != null && current.revision > durable.revision) {
      // Its physical position is now known, but a newer accepted revision and
      // its live/history provenance must survive the older write's completion.
      _thinkingRows[stored.id] = (
        row: accepted!.row.copyWith(seq: stored.seq),
        liveResume: accepted.liveResume,
      );
      return;
    }
    final equal = current?.revision == durable.revision;
    _thinkingRows[stored.id] = (
      row: stored.copyWith(
        thinking: durable.interrupted(
          durable.locallyInterrupted || (equal && current!.locallyInterrupted),
        ),
      ),
      liveResume: equal && accepted!.liveResume,
    );
  }

  void _flushThinkingWrites() {
    _thinkingWriteTimer?.cancel();
    _thinkingWriteTimer = null;
    if (_pendingThinking.isEmpty) return;
    final epk = _activeEpk;
    final room = _activeRoomId;
    final authority = _thinkingAuthority;
    final rows = _pendingThinking.values.toList();
    _pendingThinking.clear();
    if (epk == null) return;
    // Unlike ordinary _upsert, accepted thinking stays bound to its original
    // box even when activate() switches before this serialized write executes.
    unawaited(
      _enqueue(() async {
        final box = await _boxes.msgsBox(epk, room);
        final positions = <String, int>{};
        var next = 0;
        for (final key in box.keys) {
          final seq = (key as num).toInt();
          final record = MessageRecord.fromJson(_coerce(box.get(key)));
          positions[_key(record.role, record.id)] = seq;
          next = math.max(next, seq + 1);
        }
        for (final row in rows) {
          final key = _key(row.role, row.id);
          final seq = positions[key] ?? next++;
          final old = box.get(seq);
          final stored = old == null
              ? null
              : MessageRecord.fromJson(_coerce(old));
          final previous = stored?.thinking;
          final incoming = row.thinking!;
          // The persisted producer fields win ties, including hidden tombstones.
          // Only the local interruption bit may be merged at equal revision.
          final resolved =
              previous != null && previous.revision >= incoming.revision
              ? stored!.copyWith(
                  seq: seq,
                  thinking: previous.revision == incoming.revision
                      ? previous.interrupted(
                          previous.locallyInterrupted ||
                              incoming.locallyInterrupted,
                        )
                      : previous,
                )
              : row.copyWith(seq: seq);
          final json = resolved.toJson();
          if (old == null || jsonEncode(_coerce(old)) != jsonEncode(json)) {
            await box.put(seq, json);
          }
          if (_ownsThinkingAuthority(epk, room, authority)) {
            _publishStoredThinking(resolved);
          }
          positions[key] = seq;
        }
        if (_activeEpk == epk && _activeRoomId == room) {
          _idToSeq
            ..clear()
            ..addAll(positions);
          _nextSeq = next;
        }
      }),
    );
  }

  Future<void> _upsert(
    MsgRole role,
    String id,
    MessageRecord Function(int seq, MessageRecord? existing) build,
  ) {
    final epk = _activeEpk;
    if (epk == null) return Future<void>.value();
    final room = _activeRoomId;
    return _enqueue(() async {
      final active = _activeEpk == epk && _activeRoomId == room;
      if (!active) return;
      final box = await _boxes.msgsBox(epk, room);
      final mapKey = _key(role, id);
      final existingSeq = _idToSeq[mapKey];
      if (existingSeq != null) {
        final existing = MessageRecord.fromJson(_coerce(box.get(existingSeq)));
        await box.put(existingSeq, build(existingSeq, existing).toJson());
      } else {
        final seq = _nextSeq++;
        await box.put(seq, build(seq, null).toJson());
        _idToSeq[mapKey] = seq;
      }
    });
  }

  void _clearSteeringLabel(String id) {
    final epk = _activeEpk;
    if (epk == null) return;
    final room = _activeRoomId;
    // ignore: discarded_futures
    _enqueue(() async {
      if (_activeEpk != epk || _activeRoomId != room) return;
      final box = await _boxes.msgsBox(epk, room);
      final seq = _idToSeq[_key(MsgRole.user, id)];
      if (seq == null) return;
      final raw = box.get(seq);
      if (raw == null) return;
      final existing = MessageRecord.fromJson(_coerce(raw));
      if (existing.role != MsgRole.user || !existing.steering) return;
      await box.put(seq, existing.copyWith(steering: false).toJson());
    });
  }

  void _clearSteeringLabels() {
    final epk = _activeEpk;
    if (epk == null) return;
    final room = _activeRoomId;
    // ignore: discarded_futures
    _enqueue(() async {
      if (_activeEpk != epk || _activeRoomId != room) return;
      final box = await _boxes.msgsBox(epk, room);
      for (final key in box.keys.toList()) {
        final raw = box.get(key);
        if (raw == null) continue;
        final existing = MessageRecord.fromJson(_coerce(raw));
        if (existing.role != MsgRole.user || !existing.steering) continue;
        await box.put(
          (key as num).toInt(),
          existing.copyWith(steering: false).toJson(),
        );
      }
    });
  }

  Future<void> _removePendingById(String id) {
    final epk = _activeEpk;
    if (epk == null) return Future<void>.value();
    final room = _activeRoomId;
    return _enqueue(() async {
      if (_activeEpk != epk || _activeRoomId != room) return;
      final box = await _boxes.msgsBox(epk, room);
      for (final role in MsgRole.values) {
        final key = _key(role, id);
        final seq = _idToSeq[key];
        if (seq == null) continue;
        final raw = box.get(seq);
        if (raw == null) {
          _idToSeq.remove(key);
          continue;
        }
        final existing = MessageRecord.fromJson(_coerce(raw));
        if (!existing.pending) continue;
        _idToSeq.remove(key);
        await box.delete(seq);
      }
    });
  }

  void _setActivity(SessionActivity status, {String? preview}) {
    _updateIndex(
      (cur) => cur.copyWith(
        status: status,
        lastMessageAt: preview != null ? DateTime.now() : null,
        lastMessagePreview: preview,
      ),
    );
  }

  void _setQueuedMessages(List<QueuedMsg> items) {
    final next = List<QueuedMsg>.unmodifiable(items);
    if (_queuedMessages == next) return;
    _queuedMessages = next;
    if (!_queuedController.isClosed) _queuedController.add(next);
  }

  /// Single source of "the active session is working". Drives the in-memory
  /// flag/stream (chat pill) AND the durable session index (Home dot).

  void _syncTurnStateFromRoomMeta() {
    final epk = _activeEpk;
    if (epk == null) return;
    final remoteWorking = _conn.isRoomWorking(epk, _activeRoomId);
    if (remoteWorking) {
      _sawRemoteWorking = true;
      return;
    }
    if (_sawRemoteWorking && _working) {
      // Pi publishes working=false at turn_end, before agent_done, so the
      // streamed reply may still be unsaved here. Keep it, don't discard it.
      _finalizeSegment();
      _setWorking(false);
    }
    _sawRemoteWorking = false;
  }

  void _setWorking(bool on, {String? preview, String? replyTo}) {
    _setActivity(
      on ? SessionActivity.working : SessionActivity.idle,
      preview: preview,
    );
    // Snapshot nullable field once; Dart won't promote mutable fields safely.
    final epk = _activeEpk;
    if (epk != null) {
      _conn.markRoomWorking(epk, _activeRoomId, on);
    }
    if (on) {
      if (replyTo != null) _workingReplyTo = replyTo;
    } else {
      _workingReplyTo = null;
      _sawRemoteWorking = false;
    }
    if (_working == on) return;
    _working = on;
    if (!_workingController.isClosed) _workingController.add(on);
  }

  void _updateIndex(SessionIndexRecord Function(SessionIndexRecord cur) build) {
    final epk = _activeEpk;
    if (epk == null) return;
    final room = _activeRoomId;
    // ignore: discarded_futures
    _enqueue(() async {
      final idx = _boxes.sessionsIndexBox();
      final key = LocalBoxes.sessionKey(epk, room);
      final raw = idx.get(key);
      final cur = raw is Map
          ? SessionIndexRecord.fromJson(raw.cast<String, dynamic>())
          : SessionIndexRecord(epk: epk, roomId: room);
      await idx.put(key, build(cur).toJson());
    });
  }

  void _writeRuntime() {
    final epk = _activeEpk;
    if (epk == null) return;
    final room = _activeRoomId;
    final s = _conn.status;
    final conn = switch (s) {
      StatusOnline() => RuntimeConnection.online,
      StatusConnecting() => RuntimeConnection.connecting,
      StatusRetrying() => RuntimeConnection.retrying,
      StatusOffline() => RuntimeConnection.offline,
      StatusNoPeer() => RuntimeConnection.connecting,
    };
    final presence = (s is StatusOnline && _conn.isRoomLive(epk, room))
        ? RuntimePresence.alive
        : (s is StatusOnline ? RuntimePresence.stale : RuntimePresence.unknown);
    // ignore: discarded_futures
    _enqueue(() async {
      _boxes.runtimeBox().put(
        LocalBoxes.sessionKey(epk, room),
        RuntimeRecord(connection: conn, presence: presence).toJson(),
      );
    });
  }

  // ---------------------------------------------------------------------------
  // Streaming (in-memory only)
  // ---------------------------------------------------------------------------

  void _flushChunks() {
    if (_chunkBuffer.isEmpty) return;
    final delta = _chunkBuffer.toString();
    _chunkBuffer.clear();
    final cur = _streaming;
    if (cur != null && cur.inReplyTo == _chunkReplyTo) {
      _emitStreaming(cur.appendDelta(delta));
    } else {
      _emitStreaming(StreamingMessage(inReplyTo: _chunkReplyTo, buffer: delta));
    }
  }

  /// Persist the accumulated streaming text as a standalone assistant row
  /// (unique id, in chronological seq order) and clear the live cursor.
  /// Called at every tool boundary AND on agent_done so text/tool/text
  /// renders sequentially. No-op (just clears the cursor) when there's no
  /// text — so a tool-only or empty turn never leaves a blank bubble.
  /// Returns the finalized text (empty if none).
  String _finalizeSegment() {
    // Drain any coalesced delta still sitting in the 16ms buffer.
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_chunkBuffer.isNotEmpty) {
      final delta = _chunkBuffer.toString();
      _chunkBuffer.clear();
      final cur = _streaming;
      _streaming = (cur != null && cur.inReplyTo == _chunkReplyTo)
          ? cur.appendDelta(delta)
          : StreamingMessage(inReplyTo: _chunkReplyTo, buffer: delta);
    }
    final text = _streaming?.buffer ?? '';
    if (text.isNotEmpty) {
      final id = 'agent_${uuid7()}';
      // ignore: discarded_futures
      _upsert(
        MsgRole.assistant,
        id,
        (seq, _) => MessageRecord(
          id: id,
          seq: seq,
          role: MsgRole.assistant,
          text: text,
          ts: DateTime.now(),
        ),
      );
    }
    _chunkReplyTo = '';
    _emitStreaming(null);
    return text;
  }

  void _discardStreamingState() {
    _flushTimer?.cancel();
    _flushTimer = null;
    _chunkBuffer.clear();
    _chunkReplyTo = '';
    _emitStreaming(null);
  }

  void _emitStreaming(StreamingMessage? s) {
    _streaming = s;
    if (!_streamingController.isClosed) _streamingController.add(s);
  }

  // ---------------------------------------------------------------------------

  Future<void> _enqueue(Future<void> Function() op) {
    final next = _writeChain.then((_) => op());
    _writeChain = next.catchError((Object _, StackTrace _) {});
    return next;
  }

  static Map<String, dynamic> _coerce(dynamic raw) {
    if (raw is Map<String, dynamic>) return raw;
    if (raw is Map) return raw.cast<String, dynamic>();
    return <String, dynamic>{};
  }

  static List<MessageImage> _messageImages(List<WireImage> images) =>
      List.unmodifiable(
        images.map((image) => MessageImage(data: image.data, mime: image.mime)),
      );

  static String _preview(String text, List<MessageImage> images) {
    if (text.isEmpty && images.isNotEmpty) {
      return images.length == 1 ? '📷 Image' : '📷 ${images.length} images';
    }
    return text.length <= 80 ? text : '${text.substring(0, 80)}…';
  }

  static String _newId() => 'cli_${uuid7()}';

  @override
  void dispose() {
    if (_disposed) return;
    // Fence pending activation/session-clear continuations before cancellation.
    _finishThinkingHistory();
    _thinkingHistoryRequest?.timer?.cancel();
    _thinkingHistoryRequest = null;
    _interruptThinking();
    _thinkingAuthority++;
    _disposed = true;
    _clearBackgroundProgress();
    _backgroundController.close();
    _flushTimer?.cancel();
    _syncDebounce?.cancel();
    _cancelAllSendTimers();
    _connSub?.cancel();
    _msgSub?.cancel();
    _roomsSub?.cancel();
    _presenceSub?.cancel();
    _streamingController.close();
    _eventController.close();
    _extensionUiController.close();
    _workingController.close();
    _queuedController.close();
  }
}

// Provenance belongs to the accepted cache, never to wire or persisted records.
typedef _AcceptedThinking = ({MessageRecord row, bool liveResume});

class _ThinkingHistoryRequest {
  final String id;
  final String epk;
  final String room;
  final int generation;
  final int connection;
  SessionHistory? base;
  final snapshots = <int, ThinkingSnapshot>{};
  int bytes = 0;
  bool fallback = false;
  Timer? timer;
  _ThinkingHistoryRequest(
    this.id,
    this.epk,
    this.room,
    this.generation,
    this.connection,
  );
}
