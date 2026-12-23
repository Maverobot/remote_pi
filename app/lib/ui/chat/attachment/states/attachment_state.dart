import 'package:app/data/files/file_picker_service.dart';
import 'package:app/data/images/image_picker_service.dart';
import 'package:flutter/foundation.dart';

sealed class AttachmentState {
  const AttachmentState({
    this.visionSupported,
    this.filesSupported = false,
    this.images = const [],
    this.files = const [],
  });

  /// Unknown vision does not block images. Files require explicit host support.
  final bool? visionSupported;
  final bool filesSupported;
  final List<PickedImage> images;
  final List<PickedFile> files;

  bool get attachBlockedByVision => visionSupported == false;
  bool get hasAttachments => images.isNotEmpty || files.isNotEmpty;

  @override
  bool operator ==(Object other) =>
      other is AttachmentState &&
      runtimeType == other.runtimeType &&
      visionSupported == other.visionSupported &&
      filesSupported == other.filesSupported &&
      listEquals(images, other.images) &&
      listEquals(files, other.files);

  @override
  int get hashCode => Object.hash(
    runtimeType,
    visionSupported,
    filesSupported,
    Object.hashAll(images),
    Object.hashAll(files),
  );
}

final class AttachmentEmpty extends AttachmentState {
  const AttachmentEmpty({super.visionSupported, super.filesSupported});
}

/// The current snapshot stays visible while either picker is open.
final class AttachmentPicking extends AttachmentState {
  AttachmentPicking({
    required List<PickedImage> images,
    required List<PickedFile> files,
    super.visionSupported,
    super.filesSupported,
  }) : super(
         images: List.unmodifiable(images),
         files: List.unmodifiable(files),
       );
}

final class AttachmentAttached extends AttachmentState {
  AttachmentAttached({
    required List<PickedImage> images,
    required List<PickedFile> files,
    super.visionSupported,
    super.filesSupported,
  }) : assert(images.isNotEmpty || files.isNotEmpty),
       super(
         images: List.unmodifiable(images),
         files: List.unmodifiable(files),
       );
}

enum AttachHint {
  cameraPermissionDenied,
  pickFailed,
  imageLimitReached,
  attachmentsTooLarge,
}
