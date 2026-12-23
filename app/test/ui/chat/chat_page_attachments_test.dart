import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:app/data/actions/actions_repository.dart';
import 'package:app/data/files/file_picker_service.dart';
import 'package:app/data/images/image_picker_service.dart';
import 'package:app/data/local/boxes.dart';
import 'package:app/data/preferences/preferences.dart';
import 'package:app/data/repositories/session_read_repository.dart';
import 'package:app/data/sync/sync_service.dart';
import 'package:app/data/transport/connection_manager.dart';
import 'package:app/data/voice/speech_service.dart';
import 'package:app/pairing/storage.dart';
import 'package:app/protocol/protocol.dart';
import 'package:app/ui/chat/attachment/viewmodels/attachment_viewmodel.dart';
import 'package:app/ui/chat/chat_page.dart';
import 'package:app/ui/chat/viewmodels/chat_viewmodel.dart';
import 'package:app/ui/chat/voice/viewmodels/voice_input_viewmodel.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import 'extension_ui_test_support.dart';

class _Storage extends ExtensionUiTestStorage {
  final peer = Completer<PeerRecord?>();
  @override
  Future<PeerRecord?> loadPeer(String epk) => peer.future;
}

class _Actions implements IActionsRepository {
  @override
  Future<ModelsCatalogue> listModels({bool forceRefresh = false}) async =>
      const ModelsCatalogue(models: [], features: ['files']);
  @override
  ActiveRoomMeta get activeRoomMeta => const ActiveRoomMeta();
  @override
  Stream<ActiveRoomMeta> get activeRoomMetaStream => const Stream.empty();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Speech implements SpeechService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Picker implements IImagePickerService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory directory;
  setUpAll(() async {
    directory = Directory.systemTemp.createTempSync('rp_page_attachments_');
    await LocalBoxes.initForTest(directory.path);
  });
  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  for (final keyboard in [false, true]) {
    testWidgets(
      keyboard
          ? 'empty chat fits above a 300px keyboard with a file-only composer'
          : 'activation window keeps the caption and file without sending',
      (tester) async {
        final epk = extensionUiTestPeer.remoteEpk;
        final boxes = LocalBoxes();
        final (channel, conn, sync, prefs, vm) = (await tester.runAsync(
          () async {
            final storage = _Storage();
            final channel = ExtensionUiTestChannel();
            final conn = ConnectionManager(
              factory: (_, _) async => channel,
              storage: storage,
            );
            final sync = SyncService(conn, boxes);
            final prefs = Preferences(ExtensionUiTestSecureStorage());
            await prefs.setSelectedRoom(epk: epk, roomId: 'next');
            await sync.activate(epk, 'main');
            conn.adopt(channel, extensionUiTestPeer);
            conn.switchRoom(
              'next',
            ); // Home selects the transport before bootstrap.
            final vm = ChatViewModel(
              SessionReadRepository(boxes),
              sync,
              conn,
              prefs,
              storage,
            );
            return (channel, conn, sync, prefs, vm);
          },
        ))!;
        final voice = VoiceInputViewModel(_Speech());
        final attach = AttachmentViewModel(
          _Picker(),
          _Actions(),
          filePicker: FilePickerService(
            select: () async => [
              XFile.fromData(Uint8List(3), path: 'report.log'),
            ],
          ),
        );
        const size = Size(360, 600);
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: MediaQuery(
                data: MediaQueryData(
                  size: size,
                  viewInsets: EdgeInsets.only(bottom: keyboard ? 300 : 0),
                ),
                child: MultiProvider(
                  providers: [
                    ChangeNotifierProvider.value(value: vm),
                    ChangeNotifierProvider.value(value: prefs),
                    ChangeNotifierProvider.value(value: voice),
                    ChangeNotifierProvider.value(value: attach),
                  ],
                  child: const ChatPage(),
                ),
              ),
            ),
          );
          await tester.pump();
          await attach.pickFiles();
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.text('Nothing here'), findsOneWidget);
          expect(find.text('report.log'), findsOneWidget);
          final send = find.byIcon(LucideIcons.send600);
          expect(send.hitTestable(), findsOneWidget);
          if (keyboard) {
            expect(tester.getBottomLeft(send).dy, lessThanOrEqualTo(300));
          } else {
            final field = find.byType(TextField);
            await tester.enterText(field, 'keep this');
            await tester.pumpAndSettle();
            await tester.tap(send);
            await tester.pump();
            expect(
              tester.widget<TextField>(field).controller!.text,
              'keep this',
            );
            expect(attach.state.files.single.name, 'report.log');
            expect(channel.sent.whereType<UserMessage>(), isEmpty);
            expect(sync.debugPendingSendTimerCount, 0);
            expect(boxes.openMsgsBox(epk, 'main').isEmpty, isTrue);
          }
        } finally {
          await tester.pumpWidget(const SizedBox());
          vm.dispose();
          attach.dispose();
          voice.dispose();
          sync.dispose();
          conn.dispose();
          prefs.dispose();
        }
      },
    );
  }
}
