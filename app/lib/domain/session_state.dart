import 'thinking.dart';
// Session domain model — chat message variants + streaming buffer.
// Lives in domain/ → no Flutter, no network, no storage.

// ---------------------------------------------------------------------------
// ChatMessage — sealed union of message variants in the conversation history
// ---------------------------------------------------------------------------

sealed class ChatMessage {
  final String id;
  const ChatMessage({required this.id});
}

/// Plan/24-fix-app-source-of-truth: every UserMsg is tagged with the
/// lifecycle stage of its rebroadcast. `pending` = sent over WS but Pi
/// hasn't echoed it back yet; `confirmed` = Pi rebroadcast it (or it
/// came from `session_history` / another device's echo); `failed` =
/// 15s elapsed without echo, user can retry.
///
/// Default is `confirmed` for back-compat — every persisted UserMsg
/// from before this fix was effectively confirmed (the Pi wasn't
/// rebroadcasting then, but the local cache treated it as
/// authoritative).
enum UserMsgStatus { pending, confirmed, failed }

/// An image attached to a user message or tool result. Carries image bytes
/// base64-encoded plus its mime type, mirroring the SDK's `ImageContent`.
/// Bytes always travel inline (decision #8: history replays the image too),
/// so the bubble can render straight from [data] with no extra round-trip.
class MessageImage {
  /// Base64-encoded image bytes (no data-URI prefix).
  final String data;

  /// Mime type, e.g. `image/jpeg`.
  final String mime;

  const MessageImage({required this.data, required this.mime});

  @override
  bool operator ==(Object other) =>
      other is MessageImage && other.data == data && other.mime == mime;

  @override
  int get hashCode => Object.hash(data, mime);
}

/// Metadata retained by the chat. The host supplies the path on confirmation.
class MessageFile {
  final String name;
  final String mime;
  final int size;
  final String path;

  const MessageFile({
    required this.name,
    required this.mime,
    required this.size,
    this.path = '',
  });

  @override
  bool operator ==(Object other) =>
      other is MessageFile &&
      other.name == name &&
      other.mime == mime &&
      other.size == size &&
      other.path == path;

  @override
  int get hashCode => Object.hash(name, mime, size, path);
}

/// Android-owned queued follow-up shown above the composer. Protocol-free
/// domain value; SyncService maps wire items into this shape.
class QueuedMsg {
  final String id;
  final String text;
  final bool editable;
  final DateTime createdAt;

  const QueuedMsg({
    required this.id,
    required this.text,
    required this.editable,
    required this.createdAt,
  });

  @override
  bool operator ==(Object other) =>
      other is QueuedMsg &&
      other.id == id &&
      other.text == text &&
      other.editable == editable &&
      other.createdAt == createdAt;

  @override
  int get hashCode => Object.hash(id, text, editable, createdAt);
}

class UserMsg extends ChatMessage {
  final String text;
  final UserMsgStatus status;
  final bool steering;

  /// Ordered images attached to this message. Empty for text-only messages.
  final List<MessageImage> images;
  final int imagesOmitted;
  final List<MessageFile> files;

  UserMsg({
    required super.id,
    required this.text,
    this.status = UserMsgStatus.confirmed,
    this.steering = false,
    this.imagesOmitted = 0,
    List<MessageImage> images = const [],
    List<MessageFile> files = const [],
  }) : images = List.unmodifiable(images),
       files = List.unmodifiable(files);

  UserMsg copyWith({UserMsgStatus? status, bool? steering}) => UserMsg(
    id: id,
    text: text,
    status: status ?? this.status,
    steering: steering ?? this.steering,
    images: images,
    imagesOmitted: imagesOmitted,
    files: files,
  );

  @override
  bool operator ==(Object other) =>
      other is UserMsg &&
      other.id == id &&
      other.text == text &&
      other.status == status &&
      other.steering == steering &&
      other.imagesOmitted == imagesOmitted &&
      _sameAttachments(other.images, images) &&
      _sameAttachments(other.files, files);

  @override
  int get hashCode => Object.hash(
    id,
    text,
    status,
    steering,
    Object.hashAll(images),
    imagesOmitted,
    Object.hashAll(files),
  );
}

bool _sameAttachments<T>(List<T> left, List<T> right) {
  if (identical(left, right)) return true;
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

class ThinkingMsg extends ChatMessage {
  final ThinkingObservation observation;
  const ThinkingMsg({required super.id, required this.observation});
  @override
  bool operator ==(Object other) =>
      other is ThinkingMsg &&
      other.id == id &&
      other.observation == observation;
  @override
  int get hashCode => Object.hash(id, observation);
}

class AssistantMsg extends ChatMessage {
  final String text;
  const AssistantMsg({required super.id, required this.text});

  @override
  bool operator ==(Object other) =>
      other is AssistantMsg && other.id == id && other.text == text;

  @override
  int get hashCode => Object.hash(id, text);
}

class ToolEvent extends ChatMessage {
  final String toolCallId;
  final String tool;
  final dynamic args;
  final ToolEventStatus status;
  final dynamic result;
  final String? error;

  final List<MessageImage> images;
  final int imagesOmitted;

  const ToolEvent({
    required super.id,
    required this.toolCallId,
    required this.tool,
    required this.args,
    this.status = ToolEventStatus.pending,
    this.result,
    this.error,
    this.images = const [],
    this.imagesOmitted = 0,
  });

  ToolEvent copyWith({
    ToolEventStatus? status,
    dynamic result,
    String? error,
    List<MessageImage>? images,
    int? imagesOmitted,
  }) => ToolEvent(
    id: id,
    toolCallId: toolCallId,
    tool: tool,
    args: args,
    status: status ?? this.status,
    result: result ?? this.result,
    error: error ?? this.error,
    images: images ?? this.images,
    imagesOmitted: imagesOmitted ?? this.imagesOmitted,
  );

  @override
  bool operator ==(Object other) =>
      other is ToolEvent &&
      other.id == id &&
      other.toolCallId == toolCallId &&
      other.status == status &&
      other.imagesOmitted == imagesOmitted &&
      _sameAttachments(other.images, images);

  @override
  int get hashCode => Object.hash(
    id,
    toolCallId,
    status,
    imagesOmitted,
    Object.hashAll(images),
  );
}

/// Saved question + answer metadata from the retired pi-ask-user integration.
class AskUserPromptChoice {
  final String title;
  final String? description;
  const AskUserPromptChoice({required this.title, this.description});

  @override
  bool operator ==(Object other) =>
      other is AskUserPromptChoice &&
      other.title == title &&
      other.description == description;

  @override
  int get hashCode => Object.hash(title, description);
}

class AskUserPromptMsg extends ChatMessage {
  final String question;
  final String context;
  final List<AskUserPromptChoice> options;
  final bool allowMultiple;
  final bool allowFreeform;
  final bool allowComment;
  final bool resolved;
  final bool cancelled;
  final String? answerLabel;

  const AskUserPromptMsg({
    required super.id,
    required this.question,
    required this.context,
    required this.options,
    required this.allowMultiple,
    required this.allowFreeform,
    required this.allowComment,
    this.resolved = false,
    this.cancelled = false,
    this.answerLabel,
  });

  @override
  bool operator ==(Object other) =>
      other is AskUserPromptMsg &&
      other.id == id &&
      other.question == question &&
      other.context == context &&
      other.options == options &&
      other.allowMultiple == allowMultiple &&
      other.allowFreeform == allowFreeform &&
      other.allowComment == allowComment &&
      other.resolved == resolved &&
      other.cancelled == cancelled &&
      other.answerLabel == answerLabel;

  @override
  int get hashCode => Object.hash(
    id,
    question,
    context,
    options,
    allowMultiple,
    allowFreeform,
    allowComment,
    resolved,
    cancelled,
    answerLabel,
  );
}

/// Plan/32 — `denied` = the user/SDK declined the tool; `failed` = the tool
/// ran but errored (a distinct, red outcome). `expired` = approval timed out.
enum ToolEventStatus { pending, allowed, denied, expired, completed, failed }

/// Plan/32 — a context-compaction marker rendered as a system bubble
/// (distinct from user/assistant). [summary] is the Pi's recap of the
/// compacted thread; [tokensBefore] is the token count reclaimed (null when
/// the Pi didn't report it).
class CompactionMsg extends ChatMessage {
  final String summary;
  final int? tokensBefore;
  const CompactionMsg({
    required super.id,
    required this.summary,
    this.tokensBefore,
  });

  @override
  bool operator ==(Object other) =>
      other is CompactionMsg &&
      other.id == id &&
      other.summary == summary &&
      other.tokensBefore == tokensBefore;

  @override
  int get hashCode => Object.hash(id, summary, tokensBefore);
}

// ---------------------------------------------------------------------------
// StreamingMessage — accumulated deltas while the assistant is typing
// ---------------------------------------------------------------------------

class StreamingMessage {
  final String inReplyTo; // id of the UserMsg being answered
  final String buffer;

  const StreamingMessage({required this.inReplyTo, this.buffer = ''});

  StreamingMessage appendDelta(String delta) =>
      StreamingMessage(inReplyTo: inReplyTo, buffer: buffer + delta);

  @override
  bool operator ==(Object other) =>
      other is StreamingMessage &&
      other.inReplyTo == inReplyTo &&
      other.buffer == buffer;

  @override
  int get hashCode => Object.hash(inReplyTo, buffer);
}
