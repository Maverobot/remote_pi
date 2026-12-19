// Plan 29 — SpeechToTextService locale resolution + transcript / cancel /
// level behavior, exercised through the SttPlugin seam (no device).

import 'dart:async';

import 'package:app/data/voice/speech_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeSttPlugin implements SttPlugin {
  bool initializeResult = true;
  bool permission = true;
  List<String> localeList = ['en_US', 'pt_BR'];

  int stopCalls = 0;
  int cancelCalls = 0;
  String? listenedLocale;
  Duration? listenedFor;

  SttResultCallback? _onResult;
  SttLevelCallback? _onLevel;
  SttErrorCallback? _onError;

  /// Mimics Android: `stop()` resolves as soon as the stop request is posted
  /// (the plugin's `doneNoResult` status is already out by then); the final
  /// result or a recognizer error arrives afterwards — or nothing at all.
  String? finalAfterStop;
  String? errorAfterStop;

  /// When true, `stop()` fails like a broken platform channel.
  bool stopThrows = false;

  @override
  Future<bool> initialize() async => initializeResult;

  @override
  Future<bool> hasPermission() async => permission;

  @override
  Future<List<String>> locales() async => localeList;

  @override
  Future<void> listen({
    required String localeId,
    required Duration listenFor,
    required SttResultCallback onResult,
    required SttLevelCallback onLevel,
    required SttErrorCallback onError,
  }) async {
    listenedLocale = localeId;
    listenedFor = listenFor;
    _onResult = onResult;
    _onLevel = onLevel;
    _onError = onError;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    if (stopThrows) throw StateError('platform stop failed');
    final words = finalAfterStop;
    final error = errorAfterStop;
    Timer.run(() {
      if (words != null) _onResult?.call(words, true);
      if (error != null) _onError?.call(error);
    });
  }

  @override
  Future<void> cancel() async => cancelCalls++;

  // Test drivers.
  void emitResult(String words, {bool isFinal = false}) =>
      _onResult?.call(words, isFinal);
  void emitLevel(double level) => _onLevel?.call(level);
  void emitError(String code) => _onError?.call(code);
}

void main() {
  group('init — locale resolution (#8 / #9)', () {
    test('exact preferred locale is used', () async {
      final plugin = _FakeSttPlugin()..localeList = ['en_US', 'pt_BR'];
      final service = SpeechToTextService(plugin);
      final a = await service.init(preferredLocaleId: 'pt_BR');
      expect(a, const SpeechReady('pt_BR'));
    });

    test('falls back to a same-language variant', () async {
      final plugin = _FakeSttPlugin()..localeList = ['en_US', 'pt_BR'];
      final service = SpeechToTextService(plugin);
      final a = await service.init(preferredLocaleId: 'pt_PT');
      expect(a, const SpeechReady('pt_BR'));
    });

    test('locale without on-device support falls back to en_US (#9)', () async {
      final plugin = _FakeSttPlugin()..localeList = ['en_US', 'pt_BR'];
      final service = SpeechToTextService(plugin);
      final a = await service.init(preferredLocaleId: 'de_DE');
      expect(a, const SpeechReady('en_US'));
    });

    test('no en_US but another English variant present', () async {
      final plugin = _FakeSttPlugin()..localeList = ['en_GB', 'fr_FR'];
      final service = SpeechToTextService(plugin);
      final a = await service.init(preferredLocaleId: 'de_DE');
      expect(a, const SpeechReady('en_GB'));
    });

    test('case/separator-insensitive matching', () async {
      final plugin = _FakeSttPlugin()..localeList = ['en-us', 'pt_br'];
      final service = SpeechToTextService(plugin);
      final a = await service.init(preferredLocaleId: 'PT_BR');
      expect(a, const SpeechReady('pt_br'));
    });

    test('no acceptable locale → unsupported (mic hidden)', () async {
      final plugin = _FakeSttPlugin()..localeList = ['fr_FR'];
      final service = SpeechToTextService(plugin);
      final a = await service.init(preferredLocaleId: 'de_DE');
      expect(a, const SpeechUnsupported());
    });
  });

  group('init — availability', () {
    test(
      'permission denied when initialize fails & no permission (#10)',
      () async {
        final plugin = _FakeSttPlugin()
          ..initializeResult = false
          ..permission = false;
        final service = SpeechToTextService(plugin);
        final a = await service.init(preferredLocaleId: 'en_US');
        expect(a, const SpeechPermissionDenied());
      },
    );

    test('unsupported when initialize fails but permission granted', () async {
      final plugin = _FakeSttPlugin()
        ..initializeResult = false
        ..permission = true;
      final service = SpeechToTextService(plugin);
      final a = await service.init(preferredLocaleId: 'en_US');
      expect(a, const SpeechUnsupported());
    });
  });

  group('capture lifecycle', () {
    test('stop returns the latest accumulated transcript, trimmed', () async {
      final plugin = _FakeSttPlugin();
      final service = SpeechToTextService(plugin);
      await service.init(preferredLocaleId: 'en_US');

      await service.start(
        localeId: 'en_US',
        maxDuration: const Duration(seconds: 60),
      );
      expect(plugin.listenedLocale, 'en_US');
      expect(plugin.listenedFor, const Duration(seconds: 60));

      plugin.emitResult('hello');
      plugin.emitResult('hello world  ', isFinal: true);
      final text = await service.stop();
      expect(text, 'hello world');
      expect(plugin.stopCalls, 1);
    });

    test('empty/silent capture resolves to empty string (#12)', () async {
      final plugin = _FakeSttPlugin()..errorAfterStop = 'error_no_match';
      final service = SpeechToTextService(plugin);
      await service.init(preferredLocaleId: 'en_US');
      await service.start(
        localeId: 'en_US',
        maxDuration: const Duration(seconds: 60),
      );
      final text = await service.stop();
      expect(text, isEmpty);
    });

    test(
      'waits for the final result that arrives after stop (Android)',
      () async {
        final plugin = _FakeSttPlugin()..finalAfterStop = 'late final words';
        final service = SpeechToTextService(plugin);
        await service.init(preferredLocaleId: 'en_US');
        await service.start(
          localeId: 'en_US',
          maxDuration: const Duration(seconds: 60),
        );
        // No partial results while speaking — only the post-stop final.
        expect(await service.stop(), 'late final words');
      },
    );

    test('gives up waiting after the final-result timeout', () async {
      final plugin = _FakeSttPlugin();
      final service = SpeechToTextService(
        plugin,
        null,
        const Duration(milliseconds: 10),
      );
      await service.init(preferredLocaleId: 'en_US');
      await service.start(
        localeId: 'en_US',
        maxDuration: const Duration(seconds: 60),
      );
      plugin.emitResult('partial only');
      expect(await service.stop(), 'partial only');
    });

    test('recognizer error with no text → SpeechRecognitionFailure', () async {
      final plugin = _FakeSttPlugin();
      final service = SpeechToTextService(plugin);
      await service.init(preferredLocaleId: 'en_US');
      await service.start(
        localeId: 'en_US',
        maxDuration: const Duration(seconds: 60),
      );
      plugin.emitError('error_language_unavailable');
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

    test('a recognizer error that arrives after stop is surfaced', () async {
      final plugin = _FakeSttPlugin()
        ..errorAfterStop = 'error_language_unavailable';
      final service = SpeechToTextService(plugin);
      await service.init(preferredLocaleId: 'en_US');
      await service.start(
        localeId: 'en_US',
        maxDuration: const Duration(seconds: 60),
      );
      await expectLater(
        service.stop(),
        throwsA(isA<SpeechRecognitionFailure>()),
      );
    });

    test('cancel releases a stop still waiting for the final result', () async {
      final plugin = _FakeSttPlugin();
      final service = SpeechToTextService(plugin);
      await service.init(preferredLocaleId: 'en_US');
      await service.start(
        localeId: 'en_US',
        maxDuration: const Duration(seconds: 60),
      );
      plugin.emitResult('discard me');
      final pending = service.stop();
      await service.cancel();
      expect(await pending, isEmpty);
    });

    test(
      'a failing platform stop → error_stop_failed, next capture works',
      () async {
        final plugin = _FakeSttPlugin()..stopThrows = true;
        final service = SpeechToTextService(plugin);
        await service.init(preferredLocaleId: 'en_US');
        await service.start(
          localeId: 'en_US',
          maxDuration: const Duration(seconds: 60),
        );
        plugin.emitResult('lost');
        await expectLater(
          service.stop(),
          throwsA(
            isA<SpeechRecognitionFailure>().having(
              (f) => f.code,
              'code',
              'error_stop_failed',
            ),
          ),
        );

        plugin
          ..stopThrows = false
          ..finalAfterStop = 'next words';
        await service.start(
          localeId: 'en_US',
          maxDuration: const Duration(seconds: 60),
        );
        expect(await service.stop(), 'next words');
      },
    );

    test('an error delivered after cancel is ignored', () async {
      final plugin = _FakeSttPlugin();
      final service = SpeechToTextService(plugin);
      await service.init(preferredLocaleId: 'en_US');
      await service.start(
        localeId: 'en_US',
        maxDuration: const Duration(seconds: 60),
      );
      final pending = service.stop();
      await service.cancel();
      plugin.emitError('error_client');
      expect(await pending, isEmpty);
    });

    test(
      '"nothing heard" errors stay a silent empty transcript (#12)',
      () async {
        final plugin = _FakeSttPlugin();
        final service = SpeechToTextService(plugin);
        await service.init(preferredLocaleId: 'en_US');
        await service.start(
          localeId: 'en_US',
          maxDuration: const Duration(seconds: 60),
        );
        plugin.emitError('error_no_match');
        expect(await service.stop(), isEmpty);
      },
    );

    test('an error after text was recognized keeps the text', () async {
      final plugin = _FakeSttPlugin();
      final service = SpeechToTextService(plugin);
      await service.init(preferredLocaleId: 'en_US');
      await service.start(
        localeId: 'en_US',
        maxDuration: const Duration(seconds: 60),
      );
      plugin.emitResult('kept words');
      plugin.emitError('error_server_disconnected');
      expect(await service.stop(), 'kept words');
    });

    test('cancel discards the transcript and never returns text', () async {
      final plugin = _FakeSttPlugin();
      final service = SpeechToTextService(
        plugin,
        null,
        const Duration(milliseconds: 10),
      );
      await service.init(preferredLocaleId: 'en_US');

      await service.start(
        localeId: 'en_US',
        maxDuration: const Duration(seconds: 60),
      );
      plugin.emitResult('secret words');
      await service.cancel();
      expect(plugin.cancelCalls, 1);

      // A fresh capture must not inherit the cancelled transcript.
      await service.start(
        localeId: 'en_US',
        maxDuration: const Duration(seconds: 60),
      );
      expect(await service.stop(), isEmpty);
    });

    test(
      'sound level is normalized to 0..1 on the soundLevel stream (Android scale)',
      () async {
        final plugin = _FakeSttPlugin();
        // Pin the Android rmsdB scale so the assertions don't depend on the
        // host the test runs on (forPlatform() picks darwin on macOS).
        final service = SpeechToTextService(plugin, SoundLevelScale.android);
        await service.init(preferredLocaleId: 'en_US');

        final levels = <double>[];
        final sub = service.soundLevel.listen(levels.add);

        await service.start(
          localeId: 'en_US',
          maxDuration: const Duration(seconds: 60),
        );
        plugin.emitLevel(-2.0); // min → 0
        plugin.emitLevel(4.0); // midpoint → 0.5
        plugin.emitLevel(10.0); // max → 1
        plugin.emitLevel(99.0); // clamped → 1
        await Future<void>.delayed(Duration.zero);

        expect(levels, [0.0, 0.5, 1.0, 1.0]);
        await sub.cancel();
        service.dispose();
      },
    );

    test(
      'sound level uses the dBFS scale on iOS/macOS (negative avgPower)',
      () async {
        // Regression: iOS reports 20*log10(rms), a negative dBFS value. The
        // Android range [-2, 10] clamps all of it to 0 → flat waveform. The
        // darwin scale [-50, -10] must spread typical speech across 0..1.
        final plugin = _FakeSttPlugin();
        final service = SpeechToTextService(plugin, SoundLevelScale.darwin);
        await service.init(preferredLocaleId: 'en_US');

        final levels = <double>[];
        final sub = service.soundLevel.listen(levels.add);

        await service.start(
          localeId: 'en_US',
          maxDuration: const Duration(seconds: 60),
        );
        plugin.emitLevel(-50.0); // min → 0
        plugin.emitLevel(-30.0); // midpoint → 0.5
        plugin.emitLevel(-10.0); // max → 1
        plugin.emitLevel(-60.0); // below floor → clamped → 0
        plugin.emitLevel(double.negativeInfinity); // silent buffer → 0
        await Future<void>.delayed(Duration.zero);

        expect(levels, [0.0, 0.5, 1.0, 0.0, 0.0]);
        await sub.cancel();
        service.dispose();
      },
    );
  });

  group('SoundLevelScale', () {
    test('forPlatform picks the darwin scale on macOS test host', () {
      // The unit-test host is macOS, so the platform factory must resolve to
      // the dBFS scale — guarding the iOS waveform regression directly.
      expect(SoundLevelScale.forPlatform(), SoundLevelScale.darwin);
    });

    test('normalize clamps NaN and ±infinity to the endpoints', () {
      expect(SoundLevelScale.darwin.normalize(double.nan), 0.0);
      expect(SoundLevelScale.darwin.normalize(double.negativeInfinity), 0.0);
      expect(SoundLevelScale.darwin.normalize(double.infinity), 1.0);
    });
  });
}
