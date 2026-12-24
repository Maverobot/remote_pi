// Plan/31 — record roundtrips + volatile runtime wipe on boot.

import 'dart:io';
import 'package:app/domain/thinking.dart';

import 'package:app/data/local/boxes.dart';
import 'package:app/data/local/records/message_record.dart';
import 'package:app/data/local/records/runtime_record.dart';
import 'package:app/data/local/records/session_index_record.dart';
import 'package:app/domain/session_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

void main() {
  test(
    'thinking records and scope survive roundtrip without legacy text leakage',
    () {
      const scope = ThinkingScope(sessionId: 'S', epoch: 'E');
      const thought = ThinkingObservation(
        scope: scope,
        messageId: 'm',
        revision: 2,
        status: ThinkingStatus.incomplete,
        text: '  Summary\n',
        locallyInterrupted: true,
      );
      final record = MessageRecord(
        id: thought.id,
        seq: 1,
        role: MsgRole.assistant,
        ts: DateTime.fromMillisecondsSinceEpoch(1),
        thinking: thought,
      );
      final back = MessageRecord.fromJson(record.copyWith(seq: 4).toJson());
      expect(back.thinking, thought);
      expect(back.text, isEmpty);
      expect(back.thinking!.incomplete, isTrue);
      expect(
        ThinkingObservation.tryFromJson({
          ...thought.toJson(),
          'text': '',
        })!.visible,
        isFalse,
      );
      final index = SessionIndexRecord(
        epk: 'peer',
        roomId: 'R',
        thinkingScope: scope,
      );
      expect(
        SessionIndexRecord.fromJson(
          index.copyWith(displayName: 'new').toJson(),
        ).thinkingScope,
        scope,
      );
      expect(index.copyWith(clearThinkingScope: true).thinkingScope, isNull);
      expect(
        SessionIndexRecord.fromJson({'epk': 'p', 'room_id': 'R'}).thinkingScope,
        isNull,
      );
      expect(
        SessionIndexRecord.fromJson({
          ...index.toJson(),
          'thinking_scope': {'epoch': 2},
        }).thinkingScope,
        isNull,
      );
      expect(
        MessageRecord.fromJson({
          ...record.toJson(),
          'thinking': {'revision': 'bad'},
        }).thinking,
        isNull,
      );
    },
  );

  group('record roundtrips', () {
    test('MessageRecord (user + images) survives toJson/fromJson in order', () {
      final r = MessageRecord(
        id: 'u1',
        seq: 3,
        role: MsgRole.user,
        text: 'hello',
        images: const [
          MessageImage(data: 'FIRST', mime: 'image/jpeg'),
          MessageImage(data: 'SECOND', mime: 'image/png'),
        ],
        ts: DateTime.fromMillisecondsSinceEpoch(1700),
        pending: true,
        steering: true,
      );
      final json = r.toJson();
      final back = MessageRecord.fromJson(json);
      expect(back.id, 'u1');
      expect(back.seq, 3);
      expect(back.role, MsgRole.user);
      expect(back.text, 'hello');
      expect(back.images.map((image) => image.data), ['FIRST', 'SECOND']);
      expect(
        json.containsKey('image'),
        isFalse,
        reason: 'new writes are plural only',
      );
      expect(back.pending, isTrue);
      expect(back.steering, isTrue);
      final msg = back.toChatMessage() as UserMsg;
      expect(msg.status, UserMsgStatus.pending);
      expect(msg.steering, isTrue);
      expect(msg.images.map((image) => image.data), ['FIRST', 'SECOND']);
    });

    test(
      'MessageRecord migrates a legacy singular image to a one-item list',
      () {
        final back = MessageRecord.fromJson({
          'id': 'legacy',
          'seq': 0,
          'role': 'user',
          'text': '',
          'image': {'data': 'OLD', 'mime': 'image/jpeg'},
          'ts': 1,
          'pending': false,
        });

        expect(back.images, const [
          MessageImage(data: 'OLD', mime: 'image/jpeg'),
        ]);
        expect(back.toJson().containsKey('image'), isFalse);
        expect(back.toJson()['images'], hasLength(1));
      },
    );

    test('legacy ToolEventData without images still loads', () {
      final tool = ToolEventData.fromJson({
        'tool_call_id': 'tc1',
        'tool': 'Read',
        'status': 'completed',
        'result': 'old text',
      });
      expect(tool.result, 'old text');
      expect(tool.images, isEmpty);
      expect(tool.imagesOmitted, 0);
      expect(tool.toJson(), isNot(contains('images')));
      expect(tool.toJson(), isNot(contains('images_omitted')));
    });

    test('MessageRecord (tool) survives roundtrip', () {
      final r = MessageRecord(
        id: 'tc1',
        seq: 0,
        role: MsgRole.tool,
        ts: DateTime.fromMillisecondsSinceEpoch(1),
        tool: const ToolEventData(
          toolCallId: 'tc1',
          tool: 'Bash',
          args: {'cmd': 'ls'},
          status: ToolEventStatus.completed,
          result: {'exit': 0},
        ),
      );
      final back = MessageRecord.fromJson(r.toJson());
      expect(back.tool?.tool, 'Bash');
      expect(back.tool?.status, ToolEventStatus.completed);
      final evt = back.toChatMessage() as ToolEvent;
      expect(evt.toolCallId, 'tc1');
      expect(evt.status, ToolEventStatus.completed);
    });

    test('MessageRecord (ask_user prompt) survives roundtrip', () {
      final r = MessageRecord(
        id: 'ask1',
        seq: 1,
        role: MsgRole.askUser,
        ts: DateTime.fromMillisecondsSinceEpoch(2),
        askUser: AskUserPromptData(
          question: 'Choose?',
          context: 'summary',
          options: const [
            AskUserPromptChoice(title: 'A', description: 'first'),
            AskUserPromptChoice(title: 'B'),
          ],
          allowMultiple: false,
          allowFreeform: true,
          allowComment: true,
          resolved: true,
          cancelled: false,
          answerLabel: 'A',
        ),
      );
      final back = MessageRecord.fromJson(r.toJson());
      expect(back.askUser, isNotNull);
      expect(back.askUser!.question, 'Choose?');
      expect(back.askUser!.options.length, 2);
      expect(back.askUser!.resolved, isTrue);
      final msg = back.toChatMessage() as AskUserPromptMsg;
      expect(msg.answerLabel, 'A');
      expect(msg.options.first.title, 'A');
    });

    test('SessionIndexRecord survives roundtrip', () {
      final r = SessionIndexRecord(
        epk: 'epk1',
        roomId: 'main',
        displayName: 'proj',
        status: SessionActivity.working,
        lastMessageAt: DateTime.fromMillisecondsSinceEpoch(99),
        lastMessagePreview: 'hi',
        sessionStartedAt: DateTime.fromMillisecondsSinceEpoch(10),
      );
      final back = SessionIndexRecord.fromJson(r.toJson());
      expect(back, r);
      expect(back.status, SessionActivity.working);
    });

    test('RuntimeRecord survives roundtrip', () {
      const r = RuntimeRecord(
        connection: RuntimeConnection.online,
        presence: RuntimePresence.alive,
      );
      final back = RuntimeRecord.fromJson(r.toJson());
      expect(back, r);
    });
  });

  group('volatile runtime wipe (#3)', () {
    late Directory dir;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('rp_v2_wipe_');
    });
    tearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });

    test('runtime box opens EMPTY after a simulated restart', () async {
      await LocalBoxes.initForTest(dir.path);
      final boxes = LocalBoxes();
      // Seed runtime as if a prior run left an "online" record.
      await boxes.runtimeBox().put(
        'epk1:main',
        const RuntimeRecord(connection: RuntimeConnection.online).toJson(),
      );
      expect(boxes.runtimeBox().isEmpty, isFalse);

      // "Restart": re-init wipes the volatile box.
      await LocalBoxes.initForTest(dir.path);
      expect(
        boxes.runtimeBox().isEmpty,
        isTrue,
        reason: 'runtime must never survive a boot (#3)',
      );
    });
  });
}
