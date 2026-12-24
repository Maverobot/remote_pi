import 'dart:convert';
import 'dart:typed_data';

import 'package:app/domain/session_state.dart';
import 'package:app/ui/core/themes/themes.dart';
import 'package:flutter/material.dart';

class ImagesOmittedNote extends StatelessWidget {
  const ImagesOmittedNote(this.count, {super.key});

  final int count;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Text(
      '$count ${count == 1 ? 'image' : 'images'} not shown (too large)',
      style: context.typo.sansBody.copyWith(
        color: context.colors.muted,
        fontSize: 12,
      ),
    ),
  );
}

/// Ordered static image thumbnails plus an optional caption in chat.
/// There is intentionally no full-screen or tap/zoom behavior.
class ImageBubble extends StatelessWidget {
  const ImageBubble({
    super.key,
    required this.images,
    this.caption = '',
    this.isFailed = false,
  }) : assert(images.length > 0);

  final List<MessageImage> images;
  final String caption;
  final bool isFailed;

  /// Cap each thumbnail height; width follows the bubble's 300px max.
  static const double maxHeight = 220;

  @override
  Widget build(BuildContext context) {
    final trimmedCaption = caption.trim();
    final colors = context.colors;
    final bubble = Container(
      decoration: BoxDecoration(
        color: colors.userBubble,
        borderRadius: BorderRadius.circular(12),
        border: isFailed ? Border.all(color: colors.error, width: 1) : null,
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var index = 0; index < images.length; index++) ...[
            if (index > 0) Divider(height: 1, color: colors.border),
            _DecodedMessageImage(
              key: Key('message-image-$index'),
              image: images[index],
            ),
          ],
          if (trimmedCaption.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
              child: Text(
                trimmedCaption,
                style: context.typo.sansBody.copyWith(color: colors.text),
              ),
            ),
        ],
      ),
    );
    // A stretching Column needs a finite width even in a horizontal viewport.
    return LimitedBox(maxWidth: 300, child: bubble);
  }
}

class _DecodedMessageImage extends StatefulWidget {
  const _DecodedMessageImage({super.key, required this.image});

  final MessageImage image;

  @override
  State<_DecodedMessageImage> createState() => _DecodedMessageImageState();
}

class _DecodedMessageImageState extends State<_DecodedMessageImage> {
  late Uint8List _bytes;

  @override
  void initState() {
    super.initState();
    _bytes = _decode(widget.image.data);
  }

  @override
  void didUpdateWidget(_DecodedMessageImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.image.data != widget.image.data) {
      _bytes = _decode(widget.image.data);
    }
  }

  static Uint8List _decode(String data) {
    try {
      return base64Decode(data);
    } catch (_) {
      return Uint8List(0);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: ImageBubble.maxHeight),
      child: _bytes.isEmpty
          ? _broken(context)
          : LayoutBuilder(
              builder: (context, constraints) {
                final ratio = MediaQuery.devicePixelRatioOf(context);
                final width = constraints.maxWidth * ratio;
                final height = constraints.maxHeight * ratio;
                if (!width.isFinite ||
                    !height.isFinite ||
                    width <= 0 ||
                    height <= 0) {
                  return const SizedBox.shrink();
                }
                return Image(
                  image: ResizeImage(
                    MemoryImage(_bytes),
                    width: width.ceil(),
                    height: height.ceil(),
                    policy: ResizeImagePolicy.fit,
                  ),
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (context, error, stackTrace) =>
                      _broken(context),
                );
              },
            ),
    );
  }

  Widget _broken(BuildContext context) {
    final colors = context.colors;
    return Container(
      height: 120,
      color: colors.codeBg,
      alignment: Alignment.center,
      child: Icon(Icons.broken_image_outlined, color: colors.muted, size: 28),
    );
  }
}
