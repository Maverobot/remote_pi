// Plan/30 — AttachmentViewModel: pick / remove / take + vision gating,
// against fake picker + actions repositories.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:app/data/actions/actions_repository.dart';
import 'package:app/data/files/file_picker_service.dart';
import 'package:app/data/images/image_picker_service.dart';
import 'package:app/protocol/protocol.dart';
import 'package:app/ui/chat/attachment/states/attachment_state.dart';
import 'package:app/ui/chat/attachment/viewmodels/attachment_viewmodel.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';

class _FakePicker implements IImagePickerService {
  PickedImage? nextCamera = PickedImage(
    bytes: Uint8List.fromList([1, 2, 3]),
    mime: 'image/jpeg',
  );
  List<PickedImage> nextGallery = [
    PickedImage(bytes: Uint8List.fromList([1, 2, 3]), mime: 'image/jpeg'),
  ];
  bool denyCamera = false;
  bool fail = false;
  int? galleryLimit;
  int cameraCalls = 0;
  int galleryCalls = 0;
  Completer<List<PickedImage>>? delayedGallery;

  @override
  Future<PickedImage?> pickFromCamera() async {
    cameraCalls++;
    if (denyCamera) throw const ImagePermissionDeniedException();
    if (fail) throw Exception('boom');
    return nextCamera;
  }

  @override
  Future<List<PickedImage>> pickFromGallery({int limit = 10}) async {
    galleryCalls++;
    galleryLimit = limit;
    if (fail) throw Exception('boom');
    final delayed = delayedGallery;
    if (delayed != null) return delayed.future;
    return nextGallery.take(limit).toList();
  }
}

class _FakeActions implements IActionsRepository {
  ModelsCatalogue catalogue = const ModelsCatalogue(models: [], current: null);
  ActiveRoomMeta meta = const ActiveRoomMeta();
  final _metaCtrl = StreamController<ActiveRoomMeta>.broadcast();
  bool offline = false;

  void pushMeta(ActiveRoomMeta m) {
    meta = m;
    _metaCtrl.add(m);
  }

  @override
  Future<ModelsCatalogue> listModels({bool forceRefresh = false}) async {
    if (offline) throw const ActionFailure('offline');
    return catalogue;
  }

  @override
  ActiveRoomMeta get activeRoomMeta => meta;

  @override
  Stream<ActiveRoomMeta> get activeRoomMetaStream => _metaCtrl.stream;

  @override
  void dispose() => _metaCtrl.close();

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

WireModel _model({required bool vision, String name = 'M'}) => WireModel(
  id: 'id-$name',
  name: name,
  provider: 'p',
  reasoning: false,
  contextWindow: 1,
  vision: vision,
);

void main() {
  group('Android document picker', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('remote_pi/files');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late AttachmentViewModel vm;

    setUp(() async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final actions = _FakeActions()
        ..catalogue = const ModelsCatalogue(models: [], features: ['files']);
      vm = AttachmentViewModel(_FakePicker(), actions);
      await Future<void>.delayed(Duration.zero);
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
      vm.dispose();
    });

    test(
      'rejects large metadata before read and preserves build.log despite text MIME',
      () async {
        final reads = <Object?>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'pick') {
            return [
              {'uri': 'content://huge', 'name': 'big.bin', 'size': 1 << 40},
              {
                'uri': 'content://log',
                'name': 'build.log',
                'size': 3,
                'mime': 'text/plain',
              },
            ];
          }
          expect(call.method, 'read');
          reads.add(call.arguments);
          return Uint8List(3);
        });
        final hint = vm.hints.first;
        await vm.pickFiles();
        expect(await hint, AttachHint.attachmentsTooLarge);
        expect(reads, [
          {'uri': 'content://log', 'maxBytes': 3},
        ]);
        expect(vm.state.files.single.name, 'build.log');
        expect(vm.state.files.single.mime, 'text/plain');
      },
    );

    test(
      'missing display names use decoded basenames and preserve valid siblings of failed queries',
      () async {
        final reads = <String>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'pick') {
            return [
              {'uri': 'content://docs/a', 'name': 'a.md'},
              null, // provider query threw for this item
              {
                'uri': 'content://docs/folder%2Fsub%5Cbuild%20one.log',
                'name': null,
                'mime': 'text/plain',
              },
              {'uri': 'content://docs/'},
            ];
          }
          reads.add(call.arguments['uri'] as String);
          return Uint8List(3);
        });
        final hint = vm.hints.first;
        await vm.pickFiles();
        expect(vm.state.files.map((file) => file.name), [
          'a.md',
          'build one.log',
          'file',
        ]);
        expect(reads, hasLength(3));
        expect(await hint, AttachHint.pickFailed);
      },
    );

    test('malformed names and failed reads preserve valid siblings', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'pick') {
          return [
            {'uri': 'content://docs/a', 'name': 'a.md'},
            {'uri': 'content://docs/a%FF.txt', 'name': null},
            {'uri': 'content://docs/broken', 'name': 'broken.md'},
            {'uri': 'content://docs/d', 'name': 'd.md'},
          ];
        }
        if (call.arguments['uri'] == 'content://docs/broken') {
          throw PlatformException(code: 'read_failed');
        }
        return Uint8List(3);
      });
      final hint = vm.hints.first;
      await vm.pickFiles();
      expect(vm.state.files.map((file) => file.name), ['a.md', 'file', 'd.md']);
      expect(await hint, AttachHint.pickFailed);
    });

    test(
      'unknown sizes use only the remaining budget and overflow preserves other files',
      () async {
        final limits = <int>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'pick') {
            return [
              {'uri': 'content://one', 'name': 'one.pdf', 'size': null},
              {'uri': 'content://two', 'name': 'two.pdf', 'size': -1},
            ];
          }
          limits.add(call.arguments['maxBytes'] as int);
          if (call.arguments['uri'] == 'content://two') {
            throw PlatformException(code: 'too_large');
          }
          return Uint8List(100000);
        });
        final hint = vm.hints.first;
        await vm.pickFiles(text: 'caption');
        expect(await hint, AttachHint.attachmentsTooLarge);
        expect(limits, hasLength(2));
        expect(limits.first, inInclusiveRange(100000, 2064384));
        expect(limits.last, lessThan(limits.first - 100000));
        expect(vm.state.files.single.name, 'one.pdf');
        expect(vm.state.files.single.mime, 'application/pdf');
        expect(vm.state.files.single.bytes.length, 100000);
      },
    );
  });

  test('only advertised files are selectable, even without vision', () async {
    final actions = _FakeActions();
    var calls = 0;
    final vm = AttachmentViewModel(
      _FakePicker(),
      actions,
      filePicker: FilePickerService(
        select: () async {
          calls++;
          return [
            XFile.fromData(
              Uint8List(3),
              path: 'image.jpg',
              mimeType: 'image/custom',
            ),
            XFile.fromData(Uint8List(4), path: 'doc.pdf'),
            XFile.fromData(Uint8List(5), path: 'blob'),
          ];
        },
      ),
    );
    addTearDown(vm.dispose);
    await vm.pickFiles();
    expect(calls, 0);
    actions.catalogue = ModelsCatalogue(
      models: const [],
      current: _model(vision: false),
      features: const ['files'],
    );
    actions.pushMeta(const ActiveRoomMeta(model: 'M'));
    await Future<void>.delayed(Duration.zero);
    expect(vm.canAddImages, isFalse);
    expect(vm.canAddFiles, isTrue);
    await vm.pickFiles();
    expect(vm.state.files.map((file) => file.mime), [
      'image/custom',
      'application/pdf',
      'application/octet-stream',
    ]);
    vm.removeFileAt(1);
    final sent = vm.prepareForSend();
    vm.clearAfterSend();
    expect(sent.files.map((file) => file.name), ['image.jpg', 'blob']);
    expect(sent.images, isEmpty);
    expect(vm.state, isA<AttachmentEmpty>());
    expect(vm.canAddFiles, isTrue);
  });

  test(
    'double-base64 budget includes files, images and UTF-8 caption',
    () async {
      final actions = _FakeActions()
        ..catalogue = const ModelsCatalogue(models: [], features: ['files']);
      final picker = _FakePicker()
        ..nextCamera = PickedImage(
          bytes: Uint8List(600000),
          mime: 'image/jpeg',
        );
      final vm = AttachmentViewModel(
        picker,
        actions,
        filePicker: FilePickerService(
          select: () async => [
            XFile.fromData(Uint8List(2097152), path: 'too-big'),
            XFile.fromData(Uint8List(1400000), path: 'keep'),
            XFile.fromData(Uint8List(100000), path: 'too-much-together'),
          ],
        ),
      );
      addTearDown(vm.dispose);
      await vm.pickFromCamera();
      final hint = vm.hints.first;
      await vm.pickFiles();
      expect(await hint, AttachHint.attachmentsTooLarge);
      expect(vm.state.files.single.name, 'keep');
      expect(vm.state.images, hasLength(1));
      expect(vm.fitsFrame('small caption'), isTrue);
      expect(vm.fitsFrame('字' * 30000), isFalse);
      vm.removeImageAt(0);
      expect(vm.fitsFrame('字' * 30000), isTrue);
      vm.removeFileAt(0);
      expect(vm.state, isA<AttachmentEmpty>());
    },
  );

  test(
    'gallery and camera append in stable order; indexed removal preserves the rest',
    () async {
      final picker = _FakePicker()
        ..nextGallery = [
          PickedImage(bytes: Uint8List.fromList([1]), mime: 'image/jpeg'),
          PickedImage(bytes: Uint8List.fromList([2]), mime: 'image/jpeg'),
        ]
        ..nextCamera = PickedImage(
          bytes: Uint8List.fromList([3]),
          mime: 'image/jpeg',
        );
      final vm = AttachmentViewModel(picker, _FakeActions());

      await vm.pickFromGallery();
      picker.nextGallery = [
        PickedImage(bytes: Uint8List.fromList([3]), mime: 'image/jpeg'),
      ];
      picker.nextCamera = PickedImage(
        bytes: Uint8List.fromList([4]),
        mime: 'image/jpeg',
      );
      await vm.pickFromGallery();
      await vm.pickFromCamera();

      final attached = vm.state as AttachmentAttached;
      expect(attached.images.map((image) => image.bytes.single), [1, 2, 3, 4]);
      vm.removeImageAt(1);
      expect(
        (vm.state as AttachmentAttached).images.map(
          (image) => image.bytes.single,
        ),
        [1, 3, 4],
      );
      vm.dispose();
    },
  );

  test('prepareForSend keeps every image until acceptance', () async {
    final picker = _FakePicker()
      ..nextGallery = [
        PickedImage(bytes: Uint8List.fromList([10]), mime: 'image/jpeg'),
        PickedImage(bytes: Uint8List.fromList([20]), mime: 'image/jpeg'),
      ];
    final vm = AttachmentViewModel(picker, _FakeActions());
    await vm.pickFromGallery();

    final images = vm.prepareForSend().images;
    expect(vm.imageCount, 2);
    vm.clearAfterSend();
    expect(images.map((image) => base64Decode(image.data).single), [10, 20]);
    expect(vm.state, isA<AttachmentEmpty>());
    expect(vm.prepareForSend().images, isEmpty);
    vm.dispose();
  });

  test(
    'the tenth image reaches the cap, emits feedback, and blocks additions',
    () async {
      final picker = _FakePicker()
        ..nextGallery = List.generate(
          AttachmentViewModel.maxImages,
          (index) => PickedImage(
            bytes: Uint8List.fromList([index]),
            mime: 'image/jpeg',
          ),
        );
      final vm = AttachmentViewModel(picker, _FakeActions());
      final hints = <AttachHint>[];
      final sub = vm.hints.listen(hints.add);

      await vm.pickFromGallery();
      await Future<void>.delayed(Duration.zero);
      expect(vm.imageCount, AttachmentViewModel.maxImages);
      expect(vm.canAddImages, isFalse);
      expect(hints, contains(AttachHint.imageLimitReached));

      await vm.pickFromCamera();
      expect(vm.imageCount, AttachmentViewModel.maxImages);
      expect(picker.galleryLimit, AttachmentViewModel.maxImages);
      await sub.cancel();
      vm.dispose();
    },
  );

  test(
    'an in-flight pick blocks removal, send capture, and overlapping picks',
    () async {
      final picker = _FakePicker();
      final vm = AttachmentViewModel(picker, _FakeActions());
      await vm.pickFromGallery();
      final delayed = Completer<List<PickedImage>>();
      picker.delayedGallery = delayed;

      final inFlight = vm.pickFromGallery();
      await Future<void>.delayed(Duration.zero);
      expect(vm.state, isA<AttachmentPicking>());

      vm.removeImageAt(0);
      expect(vm.imageCount, 1, reason: 'existing preview cannot mutate');
      expect(
        vm.prepareForSend().images,
        isEmpty,
        reason: 'send capture is blocked',
      );
      await vm.pickFromCamera();
      expect(picker.cameraCalls, 0, reason: 'overlapping picker is blocked');

      delayed.complete([
        PickedImage(bytes: Uint8List.fromList([4]), mime: 'image/jpeg'),
      ]);
      await inFlight;

      expect(
        (vm.state as AttachmentAttached).images.map((image) => image.bytes),
        [
          [1, 2, 3],
          [4],
        ],
      );
      expect(picker.galleryCalls, 2);
      vm.dispose();
    },
  );

  test('a failed addition preserves images already attached', () async {
    final picker = _FakePicker();
    final vm = AttachmentViewModel(picker, _FakeActions());
    await vm.pickFromGallery();
    picker.fail = true;

    await vm.pickFromCamera();

    expect(vm.imageCount, 1);
    expect(vm.state, isA<AttachmentAttached>());
    vm.dispose();
  });

  test('denied camera permission emits a hint and stays empty', () async {
    final picker = _FakePicker()..denyCamera = true;
    final vm = AttachmentViewModel(picker, _FakeActions());
    final hints = <AttachHint>[];
    final sub = vm.hints.listen(hints.add);

    await vm.pickFromCamera();
    await Future<void>.delayed(Duration.zero);

    expect(vm.state, isA<AttachmentEmpty>());
    expect(hints, [AttachHint.cameraPermissionDenied]);
    await sub.cancel();
    vm.dispose();
  });

  test('vision=false from catalogue blocks the attach affordance', () async {
    final actions = _FakeActions()
      ..catalogue = ModelsCatalogue(
        models: [_model(vision: false)],
        current: _model(vision: false),
      );
    final vm = AttachmentViewModel(_FakePicker(), actions);
    await Future<void>.delayed(Duration.zero); // let init resolve vision

    expect(vm.state.visionSupported, isFalse);
    expect(vm.state.attachBlockedByVision, isTrue);
    vm.dispose();
  });

  test('vision=true does not block', () async {
    final actions = _FakeActions()
      ..catalogue = ModelsCatalogue(
        models: [_model(vision: true)],
        current: _model(vision: true),
      );
    final vm = AttachmentViewModel(_FakePicker(), actions);
    await Future<void>.delayed(Duration.zero);

    expect(vm.state.visionSupported, isTrue);
    expect(vm.state.attachBlockedByVision, isFalse);
    vm.dispose();
  });

  test('offline catalogue leaves vision unknown (does not block)', () async {
    final actions = _FakeActions()..offline = true;
    final vm = AttachmentViewModel(_FakePicker(), actions);
    await Future<void>.delayed(Duration.zero);

    expect(vm.state.visionSupported, isNull);
    expect(vm.state.attachBlockedByVision, isFalse);
    vm.dispose();
  });

  test('a model change re-resolves vision', () async {
    final actions = _FakeActions()
      ..catalogue = ModelsCatalogue(
        models: [_model(vision: true)],
        current: _model(vision: true),
      );
    final vm = AttachmentViewModel(_FakePicker(), actions);
    await Future<void>.delayed(Duration.zero);
    expect(vm.state.visionSupported, isTrue);

    // Pi switched to a text-only model.
    actions.catalogue = ModelsCatalogue(
      models: [_model(vision: false, name: 'TextOnly')],
      current: _model(vision: false, name: 'TextOnly'),
    );
    actions.pushMeta(const ActiveRoomMeta(model: 'TextOnly'));
    await Future<void>.delayed(Duration.zero);

    expect(vm.state.visionSupported, isFalse);
    vm.dispose();
  });
}
