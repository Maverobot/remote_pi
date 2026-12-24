// Plan/30 — ImageBubble renders a static thumbnail from base64 + optional
// caption, with a broken-image fallback for bad data.

import 'dart:convert';

import 'package:app/domain/session_state.dart';
import 'package:app/ui/chat/widgets/image_bubble.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// 1×1 transparent PNG.
const _transparentPng =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
const _redPng =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==';

void main() {
  Future<void> pump(
    WidgetTester tester,
    List<MessageImage> images,
    String caption,
  ) {
    return tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: ImageBubble(images: images, caption: caption),
          ),
        ),
      ),
    );
  }

  testWidgets('renders every image in stable order and the caption', (
    tester,
  ) async {
    await pump(tester, const [
      MessageImage(data: _transparentPng, mime: 'image/png'),
      MessageImage(data: _redPng, mime: 'image/png'),
    ], 'a kitten');
    await tester.pump();
    expect(find.byType(Image), findsNWidgets(2));
    final rendered = tester.widgetList<Image>(find.byType(Image));
    expect(
      rendered.map((image) {
        final memory =
            (image.image as ResizeImage).imageProvider as MemoryImage;
        return base64Encode(memory.bytes);
      }),
      [_transparentPng, _redPng],
    );
    expect(find.byKey(const Key('message-image-0')), findsOneWidget);
    expect(find.byKey(const Key('message-image-1')), findsOneWidget);
    expect(find.text('a kitten'), findsOneWidget);
  });

  testWidgets('thumbnail decode fits the display bounds in physical pixels', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 250,
            child: ImageBubble(
              images: const [MessageImage(data: _redPng, mime: 'image/png')],
            ),
          ),
        ),
      ),
    );
    final provider =
        tester.widget<Image>(find.byType(Image)).image as ResizeImage;
    expect(provider.policy, ResizeImagePolicy.fit);
    expect(provider.width, 500);
    expect(provider.height, 440);
  });

  testWidgets('thumbnail skips zero width and bounds unbounded width', (
    tester,
  ) async {
    Widget bubble() => ImageBubble(
      images: const [MessageImage(data: _redPng, mime: 'image/png')],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Row(
          children: [
            SizedBox(width: 0, child: bubble()),
            bubble(),
          ],
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.byType(Image), findsOneWidget);
    final provider =
        tester.widget<Image>(find.byType(Image)).image as ResizeImage;
    expect(provider.width, greaterThan(0));
    expect(provider.height, greaterThan(0));
  });

  testWidgets('renders without a caption when empty', (tester) async {
    await pump(tester, const [
      MessageImage(data: _transparentPng, mime: 'image/jpeg'),
    ], '');
    await tester.pump();
    expect(find.byType(Image), findsOneWidget);
    expect(find.byType(Text), findsNothing);
  });

  testWidgets(
    'shows the broken-image glyph when valid base64 fails the codec',
    (tester) async {
      await pump(tester, const [
        MessageImage(data: 'AAAA', mime: 'image/png'),
      ], '');
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
    },
  );

  testWidgets('falls back to a broken-image glyph on bad base64', (
    tester,
  ) async {
    await pump(tester, const [
      MessageImage(data: 'not valid base64 !!', mime: 'image/jpeg'),
    ], '');
    await tester.pump();
    expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });
}
