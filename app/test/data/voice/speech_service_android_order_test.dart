// SpeechToTextService + SttPluginImpl against the REAL `speech_to_text` Dart
// layer, with a fake native platform that replays Android's callback order on
// stop: `notListening` + `doneNoResult` go out synchronously while the stop
// request is posted, and the final result or a recognizer error only arrives
// afterwards. The plugin's Dart layer also drops errors after a user stop, so
// these tests cover what a plugin-level fake cannot.

import 'dart:async';
import 'dart:convert';

import 'package:app/data/voice/speech_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;
import 'package:speech_to_text_platform_interface/speech_to_text_platform_interface.dart';

class _AndroidOrderPlatform extends SpeechToTextPlatform {
  /// What the native recognizer delivers after `stopListening`.
  String? finalAfterStop;
  String? errorAfterStop;

  @override
  Future<bool> initialize({
    debugLogging = false,
    List<SpeechConfigOption>? options,
  }) async => true;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<List<dynamic>> locales() async => ['en_US:English'];

  @override
  Future<bool> listen({
    String? localeId,
    partialResults = true,
    onDevice = false,
    int listenMode = 0,
    sampleRate = 0,
    SpeechListenOptions? options,
  }) async {
    onStatus?.call('listening');
    return true;
  }

  @override
  Future<void> stop() async {
    // SpeechToTextPlugin.kt stopListening → notifyListening(false): both
    // statuses are sent before the recognizer has produced anything.
    onStatus?.call('notListening');
    onStatus?.call('doneNoResult');
    final words = finalAfterStop;
    final error = errorAfterStop;
    Timer(const Duration(milliseconds: 20), () {
      if (words != null) {
        onTextRecognition?.call(
          jsonEncode({
            'alternates': [
              {'recognizedWords': words, 'confidence': 0.9},
            ],
            'resultType': 2, // finalResult
          }),
        );
      }
      if (error != null) {
        onError?.call(jsonEncode({'errorMsg': error, 'permanent': true}));
      }
    });
  }

  @override
  Future<void> cancel() async => onStatus?.call('notListening');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _AndroidOrderPlatform platform;
  late SpeechToTextService service;

  setUp(() async {
    platform = _AndroidOrderPlatform();
    SpeechToTextPlatform.instance = platform;
    service = SpeechToTextService(
      SttPluginImpl(stt.SpeechToText.withMethodChannel()),
      SoundLevelScale.android,
      const Duration(milliseconds: 500),
    );
    expect(
      await service.init(preferredLocaleId: 'en_US'),
      const SpeechReady('en_US'),
    );
    await service.start(
      localeId: 'en_US',
      maxDuration: const Duration(seconds: 60),
    );
  });

  test('final result after doneNoResult reaches the transcript', () async {
    platform.finalAfterStop = 'late final words';
    expect(await service.stop(), 'late final words');
  });

  test('recognizer error after release is surfaced', () async {
    platform.errorAfterStop = 'error_language_unavailable';
    await expectLater(
      service.stop(),
      throwsA(
        isA<SpeechRecognitionFailure>().having(
          (f) => f.code,
          'code',
          'error_language_unavailable',
        ),
      ),
    );
  });

  test('no-match after release stays a silent empty transcript', () async {
    platform.errorAfterStop = 'error_no_match';
    expect(await service.stop(), isEmpty);
  });
}
