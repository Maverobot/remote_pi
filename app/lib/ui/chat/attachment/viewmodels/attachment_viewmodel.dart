import 'dart:async';
import 'dart:convert';

import 'package:app/data/actions/actions_repository.dart';
import 'package:app/data/files/file_picker_service.dart';
import 'package:app/data/images/image_picker_service.dart';
import 'package:app/domain/session_state.dart';
import 'package:app/protocol/protocol.dart';
import 'package:app/ui/chat/attachment/states/attachment_state.dart';
import 'package:app/ui/core/viewmodel/viewmodel.dart';

class AttachmentViewModel extends ViewModel<AttachmentState> {
  AttachmentViewModel(
    this._picker,
    this._actions, {
    IFilePickerService filePicker = const FilePickerService(),
  }) : _filePicker = filePicker,
       super(const AttachmentEmpty()) {
    // The initial lookup may itself publish a pending room change. Subscribe
    // after starting it so that notification cannot trigger a duplicate fetch.
    unawaited(_refreshCapabilities());
    _metaSub = _actions.activeRoomMetaStream.listen(
      (_) => _refreshCapabilities(),
    );
  }

  static const int maxImages = 10;
  static const int _maxCtBytes = 3584 * 1024;

  final IImagePickerService _picker;
  final IActionsRepository _actions;
  final IFilePickerService _filePicker;
  late final StreamSubscription<ActiveRoomMeta> _metaSub;
  int _catalogueRequest = 0;
  bool _disposed = false;

  final StreamController<AttachHint> _hints =
      StreamController<AttachHint>.broadcast();
  Stream<AttachHint> get hints => _hints.stream;

  int get imageCount => state.images.length;
  bool get canAddImages =>
      state is! AttachmentPicking &&
      !state.attachBlockedByVision &&
      imageCount < maxImages;
  bool get canAddFiles => state is! AttachmentPicking && state.filesSupported;

  Future<void> pickFromCamera({String text = ''}) =>
      _pickImages(text, () async {
        final image = await _picker.pickFromCamera();
        return image == null ? const [] : [image];
      });

  Future<void> pickFromGallery({String text = ''}) {
    final remaining = maxImages - imageCount;
    return _pickImages(text, () => _picker.pickFromGallery(limit: remaining));
  }

  Future<void> _pickImages(
    String text,
    Future<List<PickedImage>> Function() pick,
  ) async {
    if (state is AttachmentPicking || state.attachBlockedByVision) return;
    if (imageCount >= maxImages) {
      _emitHint(AttachHint.imageLimitReached);
      return;
    }
    _update(picking: true);
    try {
      final picked = await pick();
      final combined = [...state.images];
      for (final image in picked.take(maxImages - imageCount)) {
        if (state.files.isNotEmpty &&
            !_fits(text, [
              ...combined,
              image,
            ], state.files.map((file) => file.metadata))) {
          _emitHint(AttachHint.attachmentsTooLarge);
          continue;
        }
        combined.add(image);
      }
      _update(images: combined);
      if (combined.length >= maxImages) _emitHint(AttachHint.imageLimitReached);
    } on ImagePermissionDeniedException {
      _update();
      _emitHint(AttachHint.cameraPermissionDenied);
    } on Exception {
      _update();
      _emitHint(AttachHint.pickFailed);
    }
  }

  Future<void> pickFiles({String text = ''}) async {
    if (!canAddFiles) return;
    _update(picking: true);
    try {
      final files = [...state.files];
      var oversized = false;
      var pickFailed = false;
      for (final file in await _filePicker.pick()) {
        if (file == null) {
          pickFailed = true;
          continue;
        }
        // Reserve the escaped name/MIME before allocating any file bytes.
        final remaining = _remainingJsonBytes(text, state.images, [
          for (final picked in files) picked.metadata,
          MessageFile(name: file.name, mime: file.mime, size: 0),
        ]);
        final budget = (remaining ~/ 4) * 3;
        final limit = file.size ?? budget;
        if (remaining < 0 || limit > budget) {
          oversized = true;
          continue;
        }
        try {
          final bytes = await file.read(limit);
          if (bytes.length > limit) throw const FileTooLargeException();
          if (file.size != null && bytes.length != file.size) {
            throw const FormatException('File changed during selection');
          }
          files.add(PickedFile(name: file.name, mime: file.mime, bytes: bytes));
        } on FileTooLargeException {
          oversized = true;
        } on Exception {
          // A failed read must not discard siblings read before or after it.
          pickFailed = true;
        }
      }
      _update(files: files);
      if (oversized) _emitHint(AttachHint.attachmentsTooLarge);
      if (pickFailed) _emitHint(AttachHint.pickFailed);
    } on Exception {
      _update();
      _emitHint(AttachHint.pickFailed);
    }
  }

  /// Recheck the caption on submit: it may have grown since the pick.
  bool fitsFrame(String text) =>
      state.files.isEmpty ||
      _fits(text, state.images, state.files.map((file) => file.metadata));

  static int _base64Length(int bytes) => ((bytes + 2) ~/ 3) * 4;

  static bool _fits(
    String text,
    List<PickedImage> images,
    Iterable<MessageFile> files,
  ) => _remainingJsonBytes(text, images, files) >= 0;

  static int _remainingJsonBytes(
    String text,
    List<PickedImage> images,
    Iterable<MessageFile> files,
  ) {
    // Count escaped UTF-8 metadata and reserve a cli_<uuid> id and steer field.
    // Base64 payloads are ASCII and need no JSON escaping or allocation here.
    final frame = UserMessage(
      id: 'cli_${'0' * 36}',
      text: text,
      streamingBehavior: UserMessageStreamingBehavior.steer,
      images: [
        for (final image in images) WireImage(data: '', mime: image.mime),
      ],
      files: [
        for (final file in files)
          WireFile(name: file.name, mime: file.mime, data: ''),
      ],
    );
    var bytes = utf8.encode(jsonEncode(frame.toJson())).length;
    for (final image in images) {
      bytes += _base64Length(image.bytes.length);
    }
    for (final file in files) {
      bytes += _base64Length(file.size);
    }
    return (_maxCtBytes ~/ 4) * 3 - bytes;
  }

  void removeImageAt(int index) {
    if (state is AttachmentPicking || index < 0 || index >= imageCount) return;
    _update(images: [...state.images]..removeAt(index));
  }

  void removeFileAt(int index) {
    if (state is AttachmentPicking ||
        index < 0 ||
        index >= state.files.length) {
      return;
    }
    _update(files: [...state.files]..removeAt(index));
  }

  ({List<MessageImage> images, List<PickedFile> files}) prepareForSend() {
    if (state is AttachmentPicking || !state.hasAttachments) {
      return (images: const [], files: const []);
    }
    final files = state.files;
    final images = List<MessageImage>.unmodifiable(
      state.images.map(
        (image) =>
            MessageImage(data: base64Encode(image.bytes), mime: image.mime),
      ),
    );
    return (images: images, files: files);
  }

  void clearAfterSend() {
    if (state.hasAttachments && state is! AttachmentPicking) {
      _update(images: const [], files: const []);
    }
  }

  void _update({
    List<PickedImage>? images,
    List<PickedFile>? files,
    bool picking = false,
    ModelsCatalogue? catalogue,
  }) {
    if (_disposed) return;
    images ??= state.images;
    files ??= state.files;
    final vision = catalogue == null
        ? state.visionSupported
        : _resolveVision(catalogue);
    final supported =
        catalogue?.features.contains('files') ?? state.filesSupported;
    if (picking) {
      emit(
        AttachmentPicking(
          images: images,
          files: files,
          visionSupported: vision,
          filesSupported: supported,
        ),
      );
    } else if (images.isEmpty && files.isEmpty) {
      emit(AttachmentEmpty(visionSupported: vision, filesSupported: supported));
    } else {
      emit(
        AttachmentAttached(
          images: images,
          files: files,
          visionSupported: vision,
          filesSupported: supported,
        ),
      );
    }
  }

  void _emitHint(AttachHint hint) {
    if (!_hints.isClosed) _hints.add(hint);
  }

  Future<void> _refreshCapabilities() async {
    final request = ++_catalogueRequest;
    if (state.filesSupported) {
      _update(
        catalogue: const ModelsCatalogue(models: []),
        picking: state is AttachmentPicking,
      );
    }
    // A cached room tile can outlive its host. Wait for a fresh announcement
    // rather than sending list_models to a room that has already ended.
    if (_actions.activeRoomMeta.live == false) return;
    try {
      final catalogue = await _actions.listModels();
      if (request != _catalogueRequest) return;
      _update(catalogue: catalogue, picking: state is AttachmentPicking);
    } on ActionFailure {
      if (request != _catalogueRequest) return;
      _update(
        catalogue: const ModelsCatalogue(models: []),
        picking: state is AttachmentPicking,
      );
    }
  }

  bool? _resolveVision(ModelsCatalogue catalogue) {
    final current = catalogue.current;
    if (current != null) return current.vision;
    final name = _actions.activeRoomMeta.model;
    if (name != null) {
      for (final model in catalogue.models) {
        if (model.name == name) return model.vision;
      }
    }
    return null;
  }

  @override
  void dispose() {
    _disposed = true;
    _metaSub.cancel();
    _hints.close();
    super.dispose();
  }
}
