// Plan/30 — InputBar image wiring: attach button gating by vision, preview +
// remove, send-with-image. Drives a real AttachmentViewModel + fakes.

import 'dart:async';
import 'dart:convert';

import 'package:app/data/actions/actions_repository.dart';
import 'package:app/data/files/file_picker_service.dart';
import 'package:app/data/images/image_picker_service.dart';
import 'package:app/domain/session_state.dart';
import 'package:app/protocol/protocol.dart';
import 'package:app/ui/chat/attachment/states/attachment_state.dart';
import 'package:app/ui/chat/attachment/viewmodels/attachment_viewmodel.dart';
import 'package:app/ui/chat/widgets/input_bar.dart';
import 'package:app/ui/chat/widgets/message_bubble.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

// 1×1 transparent PNG so Image.memory decodes cleanly in the test env.
final _pngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
);

class _FakePicker implements IImagePickerService {
  PickedImage next = PickedImage(bytes: _pngBytes, mime: 'image/jpeg');
  List<PickedImage>? gallery;
  Completer<List<PickedImage>>? delayedGallery;
  @override
  Future<PickedImage?> pickFromCamera() async => next;
  @override
  Future<List<PickedImage>> pickFromGallery({int limit = 10}) async {
    final delayed = delayedGallery;
    if (delayed != null) return delayed.future;
    return (gallery ?? [next]).take(limit).toList();
  }
}

class _FakeActions implements IActionsRepository {
  ModelsCatalogue catalogue = const ModelsCatalogue(models: [], current: null);
  final _ctrl = StreamController<ActiveRoomMeta>.broadcast();
  @override
  Future<ModelsCatalogue> listModels({bool forceRefresh = false}) async =>
      catalogue;
  @override
  ActiveRoomMeta get activeRoomMeta => const ActiveRoomMeta();
  @override
  Stream<ActiveRoomMeta> get activeRoomMetaStream => _ctrl.stream;
  @override
  void dispose() => _ctrl.close();
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

WireModel _m(bool vision) => WireModel(
  id: 'id',
  name: 'M',
  provider: 'p',
  reasoning: false,
  contextWindow: 1,
  vision: vision,
);

void main() {
  late _FakePicker picker;
  late _FakeActions actions;
  late AttachmentViewModel vm;

  setUp(() {
    picker = _FakePicker();
    actions = _FakeActions();
    vm = AttachmentViewModel(picker, actions);
  });

  tearDown(() => vm.dispose());

  Future<void> pumpBar(
    WidgetTester tester, {
    bool channelOpen = true,
    bool streaming = false,
    VoidCallback? onCancel,
  }) {
    return tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: InputBar(
              onSend: (text) => true,
              attachment: vm,
              onOpenAttach: channelOpen ? (_) {} : null,
              streaming: streaming,
              onCancel: onCancel,
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('attach button is present and enabled by default', (
    tester,
  ) async {
    await pumpBar(tester);
    await tester.pump();
    final btn = tester.widget<IconButton>(
      find.byKey(const Key('input-bar-attach')),
    );
    expect(btn.onPressed, isNotNull);
  });

  testWidgets('vision=false disables the attach button (#9)', (tester) async {
    actions.catalogue = ModelsCatalogue(
      models: [_m(false)],
      current: _m(false),
    );
    // Recreate after the catalogue is set so the VM resolves vision=false.
    vm = AttachmentViewModel(picker, actions);
    await pumpBar(tester);
    await tester.pump(); // resolve vision
    final btn = tester.widget<IconButton>(
      find.byKey(const Key('input-bar-attach')),
    );
    expect(btn.onPressed, isNull);
  });

  testWidgets(
    'file-only composer works without vision and bubbles are read-only',
    (tester) async {
      vm.dispose();
      actions.catalogue = ModelsCatalogue(
        models: const [],
        current: _m(false),
        features: const ['files'],
      );
      vm = AttachmentViewModel(
        picker,
        actions,
        filePicker: FilePickerService(
          select: () async => [
            XFile.fromData(_pngBytes, path: 'image.png'),
            XFile.fromData(_pngBytes, path: 'second.png'),
          ],
        ),
      );
      UserMsg? sent;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: InputBar(
              attachment: vm,
              streaming: true,
              onOpenAttach: (_) {},
              onSetQueued: (_) => fail('attachments cannot be queued'),
              onSend: (text) {
                final attached = vm.prepareForSend();
                sent = UserMsg(
                  id: 'm',
                  text: text,
                  files: [for (final file in attached.files) file.metadata],
                );
                vm.clearAfterSend();
                return true;
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(
        tester
            .widget<IconButton>(find.byKey(const Key('input-bar-attach')))
            .onPressed,
        isNotNull,
      );
      await vm.pickFiles();
      await tester.pumpAndSettle();
      expect(find.text('image.png'), findsOneWidget);
      await tester.tap(find.byTooltip('Remove second.png'));
      await tester.pumpAndSettle();
      expect(find.text('second.png'), findsNothing);
      await tester.tap(find.byIcon(LucideIcons.send600));
      await tester.pump();
      expect(sent!.text, isEmpty);
      expect(vm.state, isA<AttachmentEmpty>());
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: UserBubble(sent!))),
      );
      expect(find.text('image.png'), findsOneWidget);
      expect(find.text('${_pngBytes.length} B'), findsOneWidget);
      expect(find.byTooltip('Remove image.png'), findsNothing);
      expect(find.byType(Image), findsNothing);
    },
  );

  testWidgets('file preview fits two scaled lines at text scale 2', (
    tester,
  ) async {
    vm.dispose();
    actions.catalogue = const ModelsCatalogue(models: [], features: ['files']);
    vm = AttachmentViewModel(
      picker,
      actions,
      filePicker: FilePickerService(
        select: () async => [XFile.fromData(_pngBytes, path: 'build.log')],
      ),
    );
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpBar(tester);
    await tester.pump();
    await vm.pickFiles();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('build.log'), findsOneWidget);
    expect(find.text('${_pngBytes.length} B'), findsOneWidget);
    expect(find.byTooltip('Remove build.log').hitTestable(), findsOneWidget);
  });

  testWidgets(
    'mixed previews keep input and send above a short keyboard viewport',
    (tester) async {
      vm.dispose();
      actions.catalogue = const ModelsCatalogue(
        models: [],
        features: ['files'],
      );
      vm = AttachmentViewModel(
        picker,
        actions,
        filePicker: FilePickerService(
          select: () async => [XFile.fromData(_pngBytes, path: 'build.log')],
        ),
      );
      const size = Size(360, 560);
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var sent = false;
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: size,
              viewInsets: EdgeInsets.only(bottom: 340),
            ),
            child: Scaffold(
              body: Column(
                children: [
                  const SizedBox(height: 56),
                  Expanded(
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: InputBar(
                        attachment: vm,
                        onSend: (_) => sent = true,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await vm.pickFromGallery();
      await vm.pickFiles();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('build.log'), findsOneWidget);
      expect(find.byKey(const Key('attach-preview-0')), findsOneWidget);
      expect(find.byType(TextField).hitTestable(), findsOneWidget);
      final send = find.byIcon(LucideIcons.send600);
      expect(tester.getBottomLeft(send).dy, lessThanOrEqualTo(220));
      await tester.tap(send);
      expect(sent, isTrue);
    },
  );

  testWidgets('missing file refs show a failure even on a steer', (
    tester,
  ) async {
    final row = UserMsg(
      id: 'a',
      text: '',
      steering: true,
      status: UserMsgStatus.failed,
      files: const [
        MessageFile(name: 'build.log', mime: 'text/plain', size: 2),
      ],
    );
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: UserBubble(row))));
    expect(find.text('files not delivered'), findsOneWidget);
    expect(find.text('steering…'), findsNothing);
  });

  testWidgets('offline (null onOpenAttach) disables the attach button', (
    tester,
  ) async {
    await pumpBar(tester, channelOpen: false);
    await tester.pump();
    final btn = tester.widget<IconButton>(
      find.byKey(const Key('input-bar-attach')),
    );
    expect(btn.onPressed, isNull);
  });

  testWidgets('multi-preview strip preserves order and removes one image', (
    tester,
  ) async {
    picker.gallery = [
      PickedImage(bytes: _pngBytes, mime: 'image/jpeg'),
      PickedImage(bytes: _pngBytes, mime: 'image/jpeg'),
    ];
    await pumpBar(tester);
    await tester.pump();

    await vm.pickFromGallery();
    await tester.pump();

    expect(find.byKey(const Key('attach-preview-strip')), findsOneWidget);
    expect(find.byKey(const Key('attach-preview-0')), findsOneWidget);
    expect(find.byKey(const Key('attach-preview-1')), findsOneWidget);
    expect(find.byIcon(LucideIcons.send600), findsOneWidget);
    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('input-bar-attach')))
          .onPressed,
      isNotNull,
      reason: 'more images can be appended below the cap',
    );

    await tester.tap(find.byKey(const Key('attach-remove-0')));
    await tester.pump();
    expect(find.byKey(const Key('attach-preview-0')), findsOneWidget);
    expect(find.byKey(const Key('attach-preview-1')), findsNothing);
  });

  testWidgets('preview removal and attach are disabled while picking', (
    tester,
  ) async {
    await pumpBar(tester);
    await tester.pump();
    await vm.pickFromGallery();
    await tester.pump();

    final delayed = Completer<List<PickedImage>>();
    picker.delayedGallery = delayed;
    final inFlight = vm.pickFromGallery();
    await tester.pump();

    expect(vm.state, isA<AttachmentPicking>());
    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('input-bar-attach')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<GestureDetector>(find.byKey(const Key('attach-remove-0')))
          .onTap,
      isNull,
    );

    delayed.complete([picker.next]);
    await inFlight;
    await tester.pump();
    expect(vm.imageCount, 2);
  });

  testWidgets(
    'attach stays enabled while streaming and image content keeps Stop',
    (tester) async {
      await pumpBar(tester, streaming: true, onCancel: () {});
      await tester.pump();
      expect(
        tester
            .widget<IconButton>(find.byKey(const Key('input-bar-attach')))
            .onPressed,
        isNotNull,
      );

      await vm.pickFromGallery();
      await tester.pumpAndSettle();
      expect(find.byIcon(LucideIcons.send600), findsOneWidget);
      expect(find.byKey(const Key('input-bar-inline-stop')), findsOneWidget);
    },
  );

  testWidgets('the ten-image cap is visible and disables further attachment', (
    tester,
  ) async {
    picker.gallery = List.filled(
      AttachmentViewModel.maxImages,
      PickedImage(bytes: _pngBytes, mime: 'image/jpeg'),
    );
    await pumpBar(tester);
    await tester.pump();

    await vm.pickFromGallery();
    await tester.pump();

    expect(find.text('10/10 images · limit reached'), findsOneWidget);
    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('input-bar-attach')))
          .onPressed,
      isNull,
    );
  });

  testWidgets(
    'send with an attached image + empty caption dispatches the image',
    (tester) async {
      List<MessageImage>? sent;
      String? sentText;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: InputBar(
                attachment: vm,
                onOpenAttach: (_) {},
                onSend: (text) {
                  sentText = text;
                  sent = vm.prepareForSend().images;
                  vm.clearAfterSend();
                  return true;
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await vm.pickFromGallery();
      await tester.pumpAndSettle(); // let the send icon's switcher settle

      await tester.tap(find.byIcon(LucideIcons.send600));
      await tester.pump();

      expect(sentText, '');
      expect(sent, hasLength(1));
      expect(sent!.single.mime, 'image/jpeg');
    },
  );
}
