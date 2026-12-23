import 'dart:async';

import 'package:app/data/preferences/preferences.dart';
import 'package:app/domain/session_state.dart';
import 'package:app/domain/thinking.dart';
import 'package:app/pairing/storage.dart';
import 'package:app/protocol/protocol.dart';
import 'package:app/ui/core/themes/themes.dart';
import 'package:app/ui/chat/quick_actions/widgets/quick_actions_sheet.dart';
import 'package:app/ui/chat/attachment/states/attachment_state.dart';
import 'package:app/ui/chat/attachment/viewmodels/attachment_viewmodel.dart';
import 'package:app/ui/chat/states/chat_state.dart';
import 'package:app/ui/chat/viewmodels/chat_viewmodel.dart';
import 'package:app/ui/chat/voice/viewmodels/voice_input_viewmodel.dart';
import 'package:app/ui/chat/widgets/attach_sheet.dart';
import 'package:app/ui/chat/widgets/input_bar.dart';
import 'package:app/ui/chat/widgets/background_progress_panel.dart';
import 'package:app/ui/chat/widgets/ask_user_prompt_card.dart';
import 'package:app/ui/chat/widgets/message_bubble.dart';
import 'package:app/ui/chat/widgets/thinking_card.dart';
import 'package:app/ui/chat/widgets/streaming_bubble.dart';
import 'package:app/ui/chat/widgets/tool_request_card.dart';
import 'package:app/ui/chat/widgets/extension_ui_card.dart';
import 'package:app_settings/app_settings.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

class ChatPage extends StatefulWidget {
  /// Plan/24-fix-title: optional title hint passed via `go_router`
  /// `extra` from the Home tile. Used as the peer-label fallback in
  /// the AppBar so the user sees the right name *immediately* on
  /// navigation, instead of "—" / "Remote Pi" until the PeerRecord
  /// is loaded by the ViewModel and the first `room_meta_updated`
  /// arrives.
  final String? initialTitle;

  /// Plan/32g — the paired-device (Mac) label Home already knows, passed via
  /// `extra` / [SessionSelection]. Drives the AppBar's line 2 immediately so
  /// it never flickers empty/room-title while the PeerRecord loads async.
  /// When the PeerRecord arrives it resolves to the same string, so there's no
  /// visible change.
  final String? initialDevice;

  /// Plan/32g — the live state of the tile Home tapped (its green dot). Seeds
  /// the AppBar status dot so it doesn't flash "reconnecting" before the VM
  /// reads the real runtime. Superseded by the live signal once it resolves
  /// ([ChatViewModel.connectionResolved]).
  final bool initialOnline;

  /// Plan/tablet — `false` when the chat is embedded as the tablet's
  /// detail pane (no navigation stack to pop back to). Hides the back
  /// arrow; defaults to `true` for the phone full-screen route.
  final bool showBack;

  const ChatPage({
    super.key,
    this.initialTitle,
    this.initialDevice,
    this.initialOnline = false,
    this.showBack = true,
  });

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  // Keep choices outside lazy rows, which are disposed when scrolled away.
  final _expandedToolCallIds = <String>{};
  final _expandedCompactionIds = <String>{};
  // Explicit per-member expand/collapse choice (both directions). Recorded on
  // toggle and preferred over the automatic streaming default while the page
  // lives; a new page starts from the automatic defaults again.
  final _thinkingExpansionChoice = <String, bool>{};

  void _setThinkingExpansion(List<String> ids, bool expanded) {
    setState(() {
      for (final id in ids) {
        _thinkingExpansionChoice[id] = expanded;
      }
    });
  }

  void _toggleTool(String toolCallId) {
    setState(() {
      if (!_expandedToolCallIds.remove(toolCallId)) {
        _expandedToolCallIds.add(toolCallId);
      }
    });
  }

  void _toggleCompaction(String messageId) {
    setState(() {
      if (!_expandedCompactionIds.remove(messageId)) {
        _expandedCompactionIds.add(messageId);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final vm = context.watch<ChatViewModel>();
    final state = vm.state;

    return Scaffold(
      backgroundColor: context.colors.bg,
      body: SafeArea(
        child: Column(
          children: [
            _buildTopBar(context, state),
            // Pairing revocation is the only banner kept — it's a hard
            // failure (can't proceed without re-pairing), red, with an
            // explicit action. Plain offline / Pi-gone / presence-off
            // banners were removed: the AppBar status line already
            // surfaces those, and stacking duplicates noise the surface.
            if (state is ChatReady && state.pairingRevoked)
              _RevokedBanner(onRePair: () => context.go('/pair')),
            Expanded(
              child: LayoutBuilder(
                builder: (context, viewport) => Column(
                  children: [
                    Expanded(
                      child: LayoutBuilder(
                        builder: (context, constraints) => Column(
                          children: [
                            Expanded(child: _buildBody(context, state, vm)),
                            if (state is ChatReady &&
                                (state.backgroundProgress?.visible ?? false))
                              // The composer is measured first by the outer Column.
                              // Bound the entire panel to the space actually left over.
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxHeight: constraints.maxHeight / 2,
                                ),
                                child: BackgroundProgressPanel(
                                  key: ValueKey(
                                    '${state.backgroundProgress!.sessionId}:${state.backgroundProgress!.epoch}',
                                  ),
                                  progress: state.backgroundProgress!,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    // Reserve the input row first; previews can scroll in
                    // what remains above the keyboard and below the header.
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: viewport.maxHeight,
                      ),
                      child: _buildInput(context, state, vm),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar(BuildContext context, ChatState state) {
    // Plan-17 follow-up — two-line AppBar:
    //   Line 1: ROOM name (cwd basename / room.name / fallback).
    //   Line 2: peer (Mac nickname or sessionName) + presence dot.
    // The dot reads from the ChatReady.peerPresence flag (which the
    // ViewModel sources from `isRoomLive`).
    final colors = context.colors;
    final vm = context.watch<ChatViewModel>();
    final peer = vm.activePeer;
    final room = vm.activeRoom;
    // Plan/32g — until the VM has read a real runtime, trust the `initialOnline`
    // hint Home passed (the tile's live dot) so the status dot doesn't flash
    // "reconnecting" on the default runtime. The live signal takes over once
    // resolved.
    final resolved = vm.connectionResolved;
    final isOnline = resolved ? vm.isRoomLive : widget.initialOnline;
    // Plan-18 follow-up — when the chat is "offline" (WS to relay
    // down or retrying), prefer a "reconectando" amber pill so the
    // user knows it's the relay, not the Pi cwd, that's gone.
    final isReconnecting = resolved && state is ChatReady && (state).isOffline;
    // Plan-18 follow-up — when the agent is currently producing a
    // response, show "working…" instead of online/offline.
    final isWorking = vm.isWorking;

    // Plan/24-fix-title: pass the navigation hint into the helpers so
    // either line of the AppBar (room or peer) shows it instead of
    // the generic placeholders when the ViewModel hasn't finished
    // bootstrapping yet.
    final roomName = _roomDisplayName(room, state, widget.initialTitle);
    // Plan/32g — line 2 (device) falls back to `initialDevice` (the Mac name
    // Home passed), NOT `initialTitle` (the room name) — so it shows the right
    // device from frame 1 and doesn't flip when the PeerRecord loads.
    final peerLabel = _peerDisplayName(peer, widget.initialDevice);

    return Container(
      height: 56,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(
        color: colors.bg,
        border: Border(bottom: BorderSide(color: colors.border)),
      ),
      child: Row(
        children: [
          if (widget.showBack)
            IconButton(
              icon: Icon(LucideIcons.chevronLeft, size: 18, color: colors.text),
              tooltip: 'Back',
              onPressed: () =>
                  context.canPop() ? context.pop() : context.go('/home'),
            )
          else
            const SizedBox(width: 16),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _truncate(roomName, 28),
                  style: TextStyle(
                    fontFamily: kMonoFamily,
                    fontSize: 13,
                    color: colors.text,
                    letterSpacing: -0.2,
                    fontWeight: FontWeight.w500,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        _truncate(peerLabel, 24),
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: kMonoFamily,
                          fontSize: 10,
                          color: colors.muted,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Builder(
                      builder: (_) {
                        // Plan-18 follow-up — 4-state pill:
                        // working / reconnecting / online / offline.
                        // Priority: working > reconnecting > online > offline.
                        final color = isWorking
                            ? colors.working
                            : isReconnecting
                            ? colors.warning
                            : isOnline
                            ? colors.success
                            : colors.muted;
                        final label = isWorking
                            ? 'working…'
                            : isReconnecting
                            ? 'reconnecting…'
                            : isOnline
                            ? 'online'
                            : 'offline';
                        return Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: color,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Text(
                              label,
                              style: TextStyle(
                                fontFamily: kMonoFamily,
                                fontSize: 10,
                                color: color,
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
          // Plan/32g follow-up: ALWAYS render the info button. Gating it on the
          // async PeerRecord made it pop in on load → an AppBar layout shift
          // (the flicker the user saw). Title + device already render from the
          // nav hints, so the bar is stable from frame 1. The dialog needs the
          // loaded PeerRecord; we read it at tap time (loaded within ms of
          // mount for the connection) and no-op in the unlikely pre-load tap.
          IconButton(
            icon: Icon(LucideIcons.info, size: 18, color: colors.muted2),
            tooltip: 'Session info',
            onPressed: () {
              final p = vm.activePeer;
              if (p != null) {
                _showSessionInfo(context, p, vm.activeRoom, roomName);
              }
            },
          ),
        ],
      ),
    );
  }

  /// Session details dialog — surfaced from the AppBar info action.
  /// Shows the human name, the Pi-side path (cwd), the owning device,
  /// plus model/room/paired-date when known.
  static Future<void> _showSessionInfo(
    BuildContext context,
    PeerRecord peer,
    RoomInfo? room,
    String name,
  ) {
    final owner = (peer.nickname?.isNotEmpty ?? false)
        ? peer.nickname!
        : peer.sessionName.isNotEmpty
        ? peer.sessionName
        : peer.remoteEpk.substring(0, 8);
    final model = room?.model;
    final paired = peer.pairedAt.contains('T')
        ? peer.pairedAt.split('T').first
        : peer.pairedAt;
    return showDialog<void>(
      context: context,
      builder: (dCtx) {
        final colors = dCtx.colors;
        return AlertDialog(
          backgroundColor: colors.bg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: BorderSide(color: colors.border),
          ),
          title: Text(
            'Session info',
            style: TextStyle(
              fontFamily: kMonoFamily,
              fontSize: 15,
              color: colors.text,
            ),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _InfoRow(label: 'Name', value: name),
              _InfoRow(label: 'Path', value: room?.cwd ?? '—'),
              _InfoRow(label: 'Owner', value: owner),
              if (model != null && model.isNotEmpty)
                _InfoRow(label: 'Model', value: model),
              _InfoRow(label: 'Room', value: room?.roomId ?? '—'),
              _InfoRow(label: 'Paired', value: paired),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dCtx).pop(),
              child: Text(
                'Close',
                style: TextStyle(fontFamily: kMonoFamily, color: colors.accent),
              ),
            ),
          ],
        );
      },
    );
  }

  static String _roomDisplayName(
    RoomInfo? room,
    ChatState state,
    String? initialTitle,
  ) {
    if (room != null) {
      if (room.name != null && room.name!.isNotEmpty) return room.name!;
      final cwd = room.cwd;
      if (cwd != null && cwd.isNotEmpty) {
        final segs = cwd.split('/').where((s) => s.isNotEmpty).toList();
        if (segs.isNotEmpty) return segs.last;
      }
    }
    if (state is ChatReady && state.messages.isNotEmpty) {
      return _inferSessionName(state.messages);
    }
    // Plan/24-fix-title: Home knows the peer label before /chat
    // mounts; use it instead of the generic 'Remote Pi' placeholder
    // while we wait for the first room_meta_updated to populate
    // `room.name`.
    if (initialTitle != null && initialTitle.isNotEmpty) return initialTitle;
    return 'Remote Pi';
  }

  static String _peerDisplayName(PeerRecord? peer, String? fallback) {
    if (peer == null) {
      // Plan/32g: while the ViewModel hasn't loaded the PeerRecord yet, fall
      // back to the device label Home passed (initialDevice) — same value the
      // PeerRecord resolves to, so no flicker on load.
      if (fallback != null && fallback.isNotEmpty) return fallback;
      return '—';
    }
    if (peer.nickname != null && peer.nickname!.isNotEmpty) {
      return peer.nickname!;
    }
    if (peer.sessionName.isNotEmpty) return peer.sessionName;
    return peer.remoteEpk.substring(0, 8);
  }

  static String _truncate(String s, int max) =>
      s.length <= max ? s : '${s.substring(0, max - 1)}…';

  Widget _buildBody(BuildContext context, ChatState state, ChatViewModel vm) {
    final hideToolCalls = context.watch<Preferences>().hideToolCalls;
    return switch (state) {
      // Edge case: opened /chat without a peer (e.g. peer revoked while
      // user was here). The chat is not the place to pair — render
      // a minimal empty state without an action. User navigates back
      // and uses Home / Settings → pairing.
      ChatNoPeer() => const _EmptyState(
        icon: LucideIcons.messageCircle,
        message: 'No active device',
      ),
      ChatConnecting() => const _EmptyState(
        icon: LucideIcons.refreshCw,
        message: 'Connecting…',
      ),
      ChatFatalError(:final message) => _EmptyState(
        icon: LucideIcons.circleAlert,
        message: message,
        actionLabel: 'Re-pair',
        onAction: () => context.go('/pair'),
      ),
      ChatReady(:final messages, :final streaming) => () {
        final visible = hideToolCalls
            ? messages.where((m) => m is! ToolEvent).toList()
            : messages;
        // Empty body → the default placeholder (Pi brand icon + "Nothing
        // here"), shown whenever there's nothing to render — including while
        // reconnecting (the reconnect handshake never swaps the body).
        if (visible.isEmpty && streaming == null && state.uiFlows.isEmpty) {
          return const _EmptyState(
            icon: LucideIcons.terminal,
            message: 'Nothing here',
          );
        }
        return _MessageList(
          messages: messages,
          expandedToolCallIds: _expandedToolCallIds,
          onToggleTool: _toggleTool,
          thinkingExpansionChoice: _thinkingExpansionChoice,
          onToggleThinking: _setThinkingExpansion,
          expandedCompactionIds: _expandedCompactionIds,
          onToggleCompaction: _toggleCompaction,
          hideToolCalls: hideToolCalls,
          uiFlows: state.uiFlows,
          uiError: state.pendingUiError,
          uiErrorRevision: state.pendingUiErrorRevision,
          onRespond: vm.respondExtensionUi,
          streaming: streaming,
          onDecide: (id, decision) => vm.approveTool(id, decision),
        );
      }(),
    };
  }

  Widget _buildInput(BuildContext context, ChatState state, ChatViewModel vm) {
    final isReady = state is ChatReady;
    final isOffline = isReady && state.isOffline;
    final isRevoked = isReady && state.pairingRevoked;
    final isPeerOffline = isReady && state.peerOfflineReason != null;
    // Live relay-reported offline (no `bye`): Pi is just not reachable.
    final isPresenceOffline = isReady && state.peerPresence is PresenceOffline;
    // Plan/31 — the composer is locked + the send button becomes "stop" for
    // the WHOLE working turn (send/echo → agent_done), not just the narrow
    // token-streaming window. Driven by the broad working signal so it matches
    // the AppBar/Home "working" indicator.
    final isWorking = isReady && vm.isWorking;
    final cancelId = vm.cancelTargetId;
    // Quick actions need an open channel to dispatch — only offer the
    // entry point when the chat input itself is enabled. Hiding the
    // ⚙ button on offline avoids a tap that would just throw inside
    // the sheet.
    final actionsEnabled =
        isReady &&
        !isOffline &&
        !isRevoked &&
        !isPeerOffline &&
        !isPresenceOffline;

    return InputBar(
      disabled:
          !isReady ||
          isOffline ||
          isRevoked ||
          isPeerOffline ||
          isPresenceOffline,
      streaming: isWorking,
      onCancel: cancelId != null ? () => vm.cancel(cancelId) : null,
      onOpenQuickActions: actionsEnabled
          ? () => showQuickActionsSheet(context)
          : null,
      queuedMessages: isReady ? state.queuedMessages : const [],
      onSetQueued: vm.queueMessage,
      onClearQueued: vm.clearQueuedMessage,
      // Plan/29 — hold-to-talk voice input. The VM is route-scoped (bound in
      // app_router alongside ChatViewModel); InputBar listens to it directly,
      // so a read() is enough here.
      voice: context.read<VoiceInputViewModel>(),
      onVoiceHint: (hint) => _handleVoiceHint(context, hint),
      onVoiceFailure: (code) => _handleVoiceFailure(context, code),
      attachment: context.read<AttachmentViewModel>(),
      onOpenAttach: actionsEnabled
          ? (text) =>
                _openAttach(context, context.read<AttachmentViewModel>(), text)
          : null,
      onSend: (text) {
        final attachment = context.read<AttachmentViewModel>();
        final attached = attachment.prepareForSend();
        final sending = vm.sendMessage(
          text,
          images: attached.images,
          files: attached.files,
        );
        if (sending == null) return false;
        unawaited(sending);
        attachment.clearAfterSend();
        return true;
      },
    );
  }

  /// Open the attachment sheet and drive the picker. Captures the
  /// messenger up front so a permission-denied hint can deep-link to Settings
  /// after the async pick.
  static Future<void> _openAttach(
    BuildContext context,
    AttachmentViewModel vm,
    String text,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final source = await showAttachSheet(
      context,
      allowImages: vm.canAddImages,
      allowFiles: vm.canAddFiles,
    );
    if (!context.mounted || source == null) return;
    AttachHint? hint;
    final sub = vm.hints.listen((h) => hint = h);
    switch (source) {
      case AttachSource.camera:
        await vm.pickFromCamera(text: text);
      case AttachSource.gallery:
        await vm.pickFromGallery(text: text);
      case AttachSource.file:
        await vm.pickFiles(text: text);
    }
    await Future<void>.delayed(Duration.zero); // flush the hint microtask
    await sub.cancel();
    if (messenger.mounted && hint != null) _handleAttachHint(messenger, hint!);
  }

  static void _handleAttachHint(
    ScaffoldMessengerState messenger,
    AttachHint hint,
  ) {
    messenger.hideCurrentSnackBar();
    switch (hint) {
      case AttachHint.attachmentsTooLarge:
        messenger.showSnackBar(
          const SnackBar(content: Text(attachmentSizeWarning)),
        );
      case AttachHint.cameraPermissionDenied:
        messenger.showSnackBar(
          SnackBar(
            content: const Text(
              'Camera access is off — enable it in Settings to attach a photo.',
            ),
            duration: const Duration(seconds: 5),
            behavior: SnackBarBehavior.floating,
            action: SnackBarAction(
              label: 'Settings',
              onPressed: AppSettings.openAppSettings,
            ),
          ),
        );
      case AttachHint.pickFailed:
        messenger.showSnackBar(
          const SnackBar(
            content: Text("Couldn't add that attachment."),
            duration: Duration(seconds: 3),
            behavior: SnackBarBehavior.floating,
          ),
        );
      case AttachHint.imageLimitReached:
        messenger.showSnackBar(
          const SnackBar(
            content: Text('You can attach up to 10 images.'),
            duration: Duration(seconds: 3),
            behavior: SnackBarBehavior.floating,
          ),
        );
    }
  }

  /// Surfaces the InputBar's voice hints (decision #10 permission path +
  /// the "hold to talk" nudge) as snackbars. Captures the messenger up front
  /// so the settings deep-link is safe across the async permission round-trip.
  static void _handleVoiceHint(BuildContext context, VoiceHint hint) {
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    switch (hint) {
      case VoiceHint.holdToTalk:
        messenger.showSnackBar(
          const SnackBar(
            content: Text('Hold the mic to talk'),
            duration: Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      case VoiceHint.permissionDenied:
        messenger.showSnackBar(
          SnackBar(
            content: const Text(
              'Microphone access is off — enable it in Settings to dictate.',
            ),
            duration: const Duration(seconds: 5),
            behavior: SnackBarBehavior.floating,
            action: SnackBarAction(
              label: 'Settings',
              onPressed: AppSettings.openAppSettings,
            ),
          ),
        );
    }
  }

  /// A dictation produced no text because the recognizer failed. Shows the
  /// error id so the cause is visible without device logs; a missing
  /// on-device language model gets an actionable hint.
  static void _handleVoiceFailure(BuildContext context, String code) {
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    final languageMissing =
        code == 'error_language_unavailable' ||
        code == 'error_language_not_supported';
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          languageMissing
              ? 'Offline speech recognition isn\'t available for this '
                    'language. Download its offline speech pack in system '
                    'settings. ($code)'
              : 'Voice input failed ($code).',
        ),
        duration: const Duration(seconds: 6),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  static String _inferSessionName(List<ChatMessage> msgs) {
    for (final m in msgs) {
      if (m is UserMsg) return m.text.substring(0, m.text.length.clamp(0, 32));
    }
    return 'Remote Pi';
  }
}

// ---------------------------------------------------------------------------

class _MessageList extends StatelessWidget {
  final Map<String, bool> thinkingExpansionChoice;
  final void Function(List<String>, bool) onToggleThinking;
  final Set<String> expandedToolCallIds;
  final ValueChanged<String> onToggleTool;
  final Set<String> expandedCompactionIds;
  final ValueChanged<String> onToggleCompaction;
  final List<ChatMessage> messages;
  final StreamingMessage? streaming;
  final bool hideToolCalls;
  final List<ExtensionUiFlow> uiFlows;
  final String? uiError;
  final int uiErrorRevision;
  final Future<void> Function(ExtensionUiResponse) onRespond;
  final void Function(String, ApproveDecision) onDecide;
  const _MessageList({
    required this.thinkingExpansionChoice,
    required this.onToggleThinking,
    required this.expandedToolCallIds,
    required this.onToggleTool,
    required this.expandedCompactionIds,
    required this.onToggleCompaction,
    required this.messages,
    required this.streaming,
    required this.hideToolCalls,
    required this.uiFlows,
    required this.uiError,
    required this.uiErrorRevision,
    required this.onRespond,
    required this.onDecide,
  });

  @override
  Widget build(BuildContext context) {
    // Resolve tool anchors before filtering hidden tools. Only requests whose
    // tool has not reached the repository yet follow the current streaming tail.
    // Resolved anchors never chase later messages; truncated anchors go first.
    final rows = chatMessageRows(messages).toList();
    final rowIds = rows.map((row) => row.id).toSet();
    final items = <Widget>[];
    // Visible flows still split groups when their anchoring tool is hidden.
    final thinkingGroup = <ThinkingMsg>[];
    // Explicit member choices win over the automatic default: any manual
    // collapse keeps the group closed, any manual expand keeps it open, and
    // otherwise only a group with an actively streaming (not locally
    // interrupted) member opens.
    bool thinkingExpanded(List<ThinkingMsg> members) {
      for (final message in members) {
        if (thinkingExpansionChoice[message.id] == false) return false;
      }
      for (final message in members) {
        if (thinkingExpansionChoice[message.id] == true) return true;
      }
      return members.any(
        (message) =>
            message.observation.status == ThinkingStatus.streaming &&
            !message.observation.locallyInterrupted,
      );
    }

    void flushThinking() {
      if (thinkingGroup.isEmpty) return;
      final members = List<ThinkingMsg>.of(thinkingGroup);
      final ids = members.map((message) => message.id).toList();
      final expanded = thinkingExpanded(members);
      items.add(
        ThinkingCard.group(
          members,
          key: ValueKey(('thinking-group', members.first.id)),
          expanded: expanded,
          // Record the desired bool for every visible member so later
          // completions or regrouping cannot override the explicit choice.
          onToggle: () => onToggleThinking(ids, !expanded),
        ),
      );
      thinkingGroup.clear();
    }

    void addFlow(ExtensionUiFlow flow) {
      flushThinking();
      items.add(
        ExtensionUiCard(
          key: ValueKey(('extension-ui', flow.request.id)),
          request: flow.request,
          status: flow.status,
          submittedResponse: flow.submittedResponse,
          errorRevision: uiErrorRevision,
          error: flow.status == ExtensionUiFlowStatus.pending ? uiError : null,
          onRespond: onRespond,
        ),
      );
    }

    for (final flow in uiFlows) {
      if (!flow.awaitingToolRow && !rowIds.contains(flow.afterMessageRowId)) {
        addFlow(flow);
      }
    }
    for (final row in rows) {
      final msg = row.message;
      if (msg is ThinkingMsg && msg.observation.visible) {
        if (thinkingGroup.isNotEmpty &&
            thinkingGroup.last.observation.scope.sessionId !=
                msg.observation.scope.sessionId) {
          flushThinking();
        }
        thinkingGroup.add(msg);
      }
      final child = switch (msg) {
        ThinkingMsg() => null,
        ToolEvent() when hideToolCalls => null,
        UserMsg() => UserBubble(msg),
        AssistantMsg() => AssistantBubble(msg),
        ToolEvent() => ToolRequestCard(
          tool: msg,
          expanded: expandedToolCallIds.contains(msg.toolCallId),
          onToggle: () => onToggleTool(msg.toolCallId),
          onDecide: onDecide,
        ),
        CompactionMsg() => CompactionBubble(
          msg,
          expanded: expandedCompactionIds.contains(msg.id),
          onToggle: () => onToggleCompaction(msg.id),
        ),
        AskUserPromptMsg() => AskUserPromptCard(prompt: msg),
      };
      if (child != null) {
        flushThinking();
        items.add(
          KeyedSubtree(key: ValueKey(('message', row.id)), child: child),
        );
      }
      for (final flow in uiFlows) {
        if (flow.afterMessageRowId == row.id) addFlow(flow);
      }
    }
    flushThinking();
    if (streaming != null) {
      items.add(
        KeyedSubtree(
          key: const ValueKey('streaming'),
          child: StreamingBubble(streaming!),
        ),
      );
    }
    for (final flow in uiFlows) {
      if (flow.awaitingToolRow) addFlow(flow);
    }
    final newestFirst = items.reversed.toList();
    final indices = {
      for (var i = 0; i < newestFirst.length; i++) newestFirst[i].key!: i,
    };

    // Reverse anchors the viewport at the bottom. The index callback preserves
    // kept-alive form State when new messages shift its lazy-list index.
    return ListView.builder(
      reverse: true,
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 12),
      itemCount: newestFirst.length,
      findChildIndexCallback: (key) => indices[key],
      itemBuilder: (_, i) => Padding(
        key: newestFirst[i].key,
        padding: EdgeInsets.only(bottom: i == 0 ? 0 : 14),
        child: newestFirst[i],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  final IconData icon;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  const _EmptyState({
    required this.icon,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return Center(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: colors.muted, size: 48),
            const SizedBox(height: 16),
            Text(message, style: TextStyle(color: colors.muted, fontSize: 14)),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 24),
              FilledButton(
                onPressed: onAction,
                style: FilledButton.styleFrom(
                  backgroundColor: colors.accent,
                  foregroundColor: colors.onAccent,
                ),
                child: Text(actionLabel!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _RevokedBanner extends StatelessWidget {
  final VoidCallback onRePair;
  const _RevokedBanner({required this.onRePair});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      color: Colors.red.shade900.withValues(alpha: 0.85),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          const Icon(LucideIcons.unlink, color: Colors.white, size: 15),
          const SizedBox(width: 8),
          const Expanded(
            child: Text(
              'Pairing revoked by Mac — re-pair to continue',
              style: TextStyle(
                fontSize: 12,
                color: Colors.white,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          GestureDetector(
            onTap: onRePair,
            child: const Text(
              'Re-pair',
              style: TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w600,
                decoration: TextDecoration.underline,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// One labelled key/value row in the session-info dialog. The value is
/// selectable so the user can copy the path / device name.
class _InfoRow extends StatelessWidget {
  final String label;
  final String value;
  const _InfoRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label.toUpperCase(),
            style: TextStyle(
              fontFamily: kMonoFamily,
              fontSize: 10,
              color: colors.muted,
              letterSpacing: 0.4,
            ),
          ),
          const SizedBox(height: 2),
          SelectableText(
            value,
            style: TextStyle(
              fontFamily: kMonoFamily,
              fontSize: 13,
              color: colors.text,
            ),
          ),
        ],
      ),
    );
  }
}
