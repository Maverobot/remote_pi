import 'dart:async';
import 'dart:convert' show jsonDecode;
import 'dart:io' show Platform;
import 'dart:ui' show PlatformDispatcher;

import 'package:app/domain/contracts/contracts.dart';
import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;
import 'package:speech_to_text_platform_interface/speech_to_text_platform_interface.dart'
    show SpeechToTextPlatform;

/// Plan 29 — on-device speech-to-text, app-only.
///
/// Wraps the `speech_to_text` plugin behind a testable contract. The audio
/// is captured by the recognizer and transcribed in-stream — **no audio file
/// is ever created** — and `onDevice: true` forces local recognition so the
/// audio never leaves the device (decisions #2 / #7). The output is plain
/// text that the caller drops into the chat composer for manual review.
///
/// ### On-device detection (Risk 1 spike — resolved)
///
/// `speech_to_text` 7.x does **not** expose a per-locale on-device capability
/// query: `locales()` returns a flat list of recognition locales with no
/// "supportsOnDevice" tag, and `onDevice` is only honored at `listen()` time
/// (`SpeechListenOptions.onDevice`). On iOS that maps to
/// `SFSpeechRecognizer.requiresOnDeviceRecognition`; a locale with no local
/// model fails the listen attempt at runtime (delivered via `onError`).
///
/// So detection is best-effort: [init] resolves the locale from `locales()`
/// membership (preferred → same-language → `en_US` → any English, decision
/// #9), and the `onDevice: true` flag plus the runtime error backstop guard
/// the "listed but no local model" case: such an error (e.g.
/// `error_language_unavailable`) makes [stop] throw
/// [SpeechRecognitionFailure] so the UI can say why. Only "nothing heard"
/// errors stay a silent empty transcript (decision #12).
abstract class SpeechService extends Service {
  /// Resolve permission + on-device availability + the locale to use.
  /// [preferredLocaleId] defaults to the platform locale when null.
  Future<SpeechAvailability> init({String? preferredLocaleId});

  /// Amplitude envelope in `0..1` for the waveform. This is a volume
  /// envelope, **not** an FFT spectrum (Risk 4).
  Stream<double> get soundLevel;

  /// Begin on-device capture for [localeId], hard-capped at [maxDuration].
  Future<void> start({required String localeId, required Duration maxDuration});

  /// Stop capture and resolve with the accumulated transcript (trimmed;
  /// empty string when nothing was recognized). Throws
  /// [SpeechRecognitionFailure] when the recognizer reported an error and no
  /// text was recognized, so the UI can say why instead of silently no-oping.
  Future<String> stop();

  /// Abort capture and discard any accumulated transcript.
  Future<void> cancel();

  /// Release the sound-level stream. Owned by the app lifecycle (the service
  /// is a singleton); ViewModels must NOT call this.
  @override
  void dispose();
}

/// Outcome of [SpeechService.init].
sealed class SpeechAvailability {
  const SpeechAvailability();
}

/// Voice input is usable; [localeId] is the resolved on-device locale.
final class SpeechReady extends SpeechAvailability {
  const SpeechReady(this.localeId);
  final String localeId;

  @override
  bool operator ==(Object other) =>
      other is SpeechReady && other.localeId == localeId;

  @override
  int get hashCode => localeId.hashCode;
}

/// Mic / speech permission was denied (decision #10).
final class SpeechPermissionDenied extends SpeechAvailability {
  const SpeechPermissionDenied();

  @override
  bool operator ==(Object other) => other is SpeechPermissionDenied;

  @override
  int get hashCode => (SpeechPermissionDenied).hashCode;
}

/// No on-device recognition available for any acceptable locale — the mic is
/// hidden (decision #9, edge case).
final class SpeechUnsupported extends SpeechAvailability {
  const SpeechUnsupported();

  @override
  bool operator ==(Object other) => other is SpeechUnsupported;

  @override
  int get hashCode => (SpeechUnsupported).hashCode;
}

/// The recognizer failed and produced no text. [code] is the plugin's error
/// id (e.g. `error_language_unavailable` when the on-device model for the
/// locale isn't downloaded).
final class SpeechRecognitionFailure implements Exception {
  const SpeechRecognitionFailure(this.code);
  final String code;

  @override
  String toString() => 'SpeechRecognitionFailure($code)';
}

// ---------------------------------------------------------------------------
// Production implementation
// ---------------------------------------------------------------------------

/// Default [SpeechService] backed by the `speech_to_text` plugin.
///
/// The plugin is reached through the [SttPlugin] seam so the locale-resolution
/// / cap / transcript-accumulation logic is unit-testable without a device.
class SpeechToTextService implements SpeechService {
  SpeechToTextService([
    SttPlugin? plugin,
    SoundLevelScale? levelScale,
    Duration finalResultTimeout = const Duration(seconds: 3),
  ]) : _plugin = plugin ?? SttPluginImpl(),
       _levelScale = levelScale ?? SoundLevelScale.forPlatform(),
       _finalResultTimeout = finalResultTimeout;

  final SttPlugin _plugin;
  final SoundLevelScale _levelScale;

  /// Upper bound on waiting for the recognizer to finish after [stop]. The
  /// plugin itself promotes the last partial to final after 2 s, so 3 s only
  /// trips when the recognizer never reports anything.
  final Duration _finalResultTimeout;

  /// Errors that just mean "nothing was heard" — these keep the silent
  /// empty-transcript no-op (decision #12) instead of surfacing a failure.
  static const _noSpeechErrors = {'error_no_match', 'error_speech_timeout'};
  final StreamController<double> _levelController =
      StreamController<double>.broadcast();

  bool _initialized = false;

  /// The capture in flight, from [start] until [stop]/[cancel] resolves.
  ///
  /// Known limitation: the plugin's callbacks carry no capture id and it
  /// replaces them on each `listen()`. If the recognizer stays silent past
  /// [_finalResultTimeout] and delivers later, while a newer capture is
  /// recording or waiting for its own post-release result, that late result
  /// or error lands in the newer capture (and can replace its text).
  _CaptureSession? _session;

  @override
  Stream<double> get soundLevel => _levelController.stream;

  @override
  Future<SpeechAvailability> init({String? preferredLocaleId}) async {
    final ok = _initialized || await _plugin.initialize();
    if (!ok) {
      // initialize() returns false for either a denied permission or an
      // unavailable recognizer — disambiguate via hasPermission().
      final granted = await _plugin.hasPermission();
      return granted
          ? const SpeechUnsupported()
          : const SpeechPermissionDenied();
    }
    _initialized = true;

    final supported = await _plugin.locales();
    final preferred = _normalize(preferredLocaleId ?? _platformLocaleId());
    final resolved = _resolveLocale(preferred, supported);
    return resolved == null ? const SpeechUnsupported() : SpeechReady(resolved);
  }

  @override
  Future<void> start({
    required String localeId,
    required Duration maxDuration,
  }) async {
    final session = _CaptureSession();
    _session = session;
    await _plugin.listen(
      localeId: localeId,
      listenFor: maxDuration,
      // Decision #6 — partial results are accumulated but never shown live;
      // the latest text wins and only materializes on stop().
      onResult: session.recordResult,
      onError: session.recordError,
      onLevel: (level) {
        if (!_levelController.isClosed) {
          _levelController.add(_levelScale.normalize(level));
        }
      },
    );
  }

  @override
  Future<String> stop() async {
    final session = _session;
    try {
      await _plugin.stop();
    } catch (_) {
      // Platform failure: end this capture cleanly so the composer can't stay
      // stuck transcribing, and report it like any recognizer failure.
      if (identical(_session, session)) _session = null;
      session?.discard();
      throw const SpeechRecognitionFailure('error_stop_failed');
    }
    if (session == null) return '';
    // On Android `stop()` returns as soon as the stop request is posted; the
    // final result arrives afterwards via the result callback. Reading the
    // transcript right away dropped everything the recognizer hadn't already
    // sent as a partial result. The plugin's `done`/`doneNoResult` status is
    // NOT an end signal: Android emits it synchronously on stop, before the
    // final result.
    if (!session.end.isCompleted) {
      await session.end.future.timeout(_finalResultTimeout, onTimeout: () {});
    }
    if (identical(_session, session)) _session = null;
    // Use what was heard so far; later deliveries are ignored.
    session.close();
    final text = session.transcript.trim();
    final error = session.error;
    if (text.isEmpty && error != null && !_noSpeechErrors.contains(error)) {
      throw SpeechRecognitionFailure(error);
    }
    return text;
  }

  @override
  Future<void> cancel() async {
    final session = _session;
    _session = null;
    // Discard what was heard, ignore anything delivered later, and release a
    // stop() still waiting on it.
    session?.discard();
    await _plugin.cancel();
  }

  @override
  void dispose() {
    if (!_levelController.isClosed) _levelController.close();
  }

  // -------------------------------------------------------------------------
  // Locale resolution (decision #8 / #9)
  // -------------------------------------------------------------------------

  /// `en-US` / `en_us` → `en_US`. The plugin reports underscores; normalize
  /// case + separator so comparisons are robust.
  static String _normalize(String id) {
    final parts = id.replaceAll('-', '_').split('_');
    if (parts.isEmpty) return id;
    final lang = parts.first.toLowerCase();
    if (parts.length == 1) return lang;
    return '${lang}_${parts[1].toUpperCase()}';
  }

  static String _platformLocaleId() {
    final l = PlatformDispatcher.instance.locale;
    final country = l.countryCode;
    return (country == null || country.isEmpty)
        ? l.languageCode
        : '${l.languageCode}_$country';
  }

  /// preferred exact → preferred language → `en_US` → any English → null.
  /// Returns the original (un-normalized) supported id so it round-trips back
  /// into `listen()`.
  static String? _resolveLocale(String preferred, List<String> supported) {
    String? firstWhere(bool Function(String normalized) test) {
      for (final s in supported) {
        if (test(_normalize(s))) return s;
      }
      return null;
    }

    final lang = preferred.split('_').first;
    return firstWhere((s) => s == preferred) ??
        firstWhere((s) => s.split('_').first == lang) ??
        firstWhere((s) => s == 'en_US') ??
        firstWhere((s) => s.split('_').first == 'en');
  }
}

/// State of one capture, from [SpeechToTextService.start] to its end.
class _CaptureSession {
  /// Latest recognized words (partial or final).
  String transcript = '';

  /// First error the recognizer reported for this capture.
  String? error;

  /// Once closed, deliveries no longer change [transcript]/[error]; they
  /// only complete [end].
  bool _closed = false;

  /// Completes on a final result, an error, or [discard].
  final Completer<void> end = Completer<void>();

  void recordResult(String words, bool isFinal) {
    if (!_closed && words.isNotEmpty) transcript = words;
    if (isFinal) _finish();
  }

  void recordError(String code) {
    if (!_closed) error ??= code;
    _finish();
  }

  /// Freeze the result: later deliveries only complete [end].
  void close() => _closed = true;

  /// Cancelled: drop everything heard and release any waiter.
  void discard() {
    transcript = '';
    error = null;
    _closed = true;
    _finish();
  }

  void _finish() {
    if (!end.isCompleted) end.complete();
  }
}

/// Maps the plugin's raw `onSoundLevelChange` value to the `0..1` envelope the
/// waveform renders. The raw scale is **platform-specific** because each native
/// side computes it differently (Risk 4 — heuristic, tune on a device):
///
/// - **Android** (`SpeechRecognizer.onRmsChanged`) reports an `rmsdB` envelope
///   roughly in `[-2, 10]`.
/// - **iOS / macOS** compute `20 * log10(rms)` over the PCM buffer — a *negative*
///   dBFS value, roughly `[-50, -10]` for typical speech.
///
/// A single fixed range cannot serve both: the Android range clamps every iOS
/// sample (all `< -2`) to `0`, flat-lining the waveform even though capture and
/// transcription work fine. So the range is chosen per platform.
class SoundLevelScale {
  const SoundLevelScale({required this.min, required this.max});

  /// Raw value mapped to `0`; anything at or below is silence.
  final double min;

  /// Raw value mapped to `1`; anything at or above is full amplitude.
  final double max;

  /// Android `rmsdB` envelope.
  static const SoundLevelScale android = SoundLevelScale(min: -2, max: 10);

  /// iOS / macOS dBFS envelope (`20 * log10(rms)`).
  static const SoundLevelScale darwin = SoundLevelScale(min: -50, max: -10);

  /// The scale matching the native plugin on the current platform.
  factory SoundLevelScale.forPlatform() =>
      (Platform.isIOS || Platform.isMacOS) ? darwin : android;

  /// Clamp [level] into `[min, max]` and scale to `0..1`. Tolerates `±∞`/`NaN`
  /// (a fully silent buffer yields `log10(0) = -∞`): both clamp to an endpoint.
  double normalize(double level) {
    if (level.isNaN) return 0;
    final clamped = level.clamp(min, max);
    return (clamped - min) / (max - min);
  }
}

// ---------------------------------------------------------------------------
// Plugin seam
// ---------------------------------------------------------------------------

typedef SttResultCallback = void Function(String words, bool isFinal);
typedef SttLevelCallback = void Function(double level);
typedef SttErrorCallback = void Function(String code);

/// Thin seam over the `speech_to_text` plugin so [SpeechToTextService]'s logic
/// can be exercised with a fake in unit tests (no platform channel / device).
abstract class SttPlugin {
  /// Initialize the recognizer (triggers the native permission prompt on the
  /// first call). Returns false if unavailable or permission denied.
  Future<bool> initialize();

  Future<bool> hasPermission();

  /// Recognition locale ids supported on this device (e.g. `pt_BR`, `en_US`).
  Future<List<String>> locales();

  /// Start an on-device listen session. [onResult] fires for partial + final
  /// results (including a final that arrives after [stop]); [onLevel] feeds
  /// the sound-level envelope; [onError] reports the recognizer's error id,
  /// including errors that arrive after [stop].
  Future<void> listen({
    required String localeId,
    required Duration listenFor,
    required SttResultCallback onResult,
    required SttLevelCallback onLevel,
    required SttErrorCallback onError,
  });

  Future<void> stop();

  Future<void> cancel();
}

/// Production [SttPlugin] wrapping the real `speech_to_text` plugin.
class SttPluginImpl implements SttPlugin {
  SttPluginImpl([stt.SpeechToText? plugin])
    : _stt = plugin ?? stt.SpeechToText();

  final stt.SpeechToText _stt;

  /// Error sink of the current listen session (see [_tapPlatformErrors]).
  SttErrorCallback? _sessionOnError;

  /// The plugin's own platform error handler, which [_platformErrorTap]
  /// forwards to.
  void Function(String errorJson)? _pluginOnError;
  late final void Function(String errorJson) _platformErrorTap =
      _onPlatformError;

  @override
  Future<bool> initialize() async {
    final ok = await _stt.initialize(
      // Swallow init-time errors so they don't throw into the ViewModel.
      onError: (SpeechRecognitionError _) {},
    );
    _tapPlatformErrors();
    return ok;
  }

  /// `SpeechToText` drops every error that arrives after a user `stop()`
  /// (`if (isNotListening && _userEnded) return;`) before calling its
  /// `errorListener`, yet on Android the recognizer reports failures such as
  /// `error_language_unavailable` asynchronously, often after release. Tap
  /// the platform channel in front of that filter so the service still sees
  /// them; the plugin's own handler keeps running unchanged.
  void _tapPlatformErrors() {
    final platform = SpeechToTextPlatform.instance;
    final current = platform.onError;
    if (current == null || identical(current, _platformErrorTap)) return;
    _pluginOnError = current;
    platform.onError = _platformErrorTap;
  }

  void _onPlatformError(String errorJson) {
    final sink = _sessionOnError;
    if (sink != null) {
      try {
        final map = jsonDecode(errorJson) as Map<String, dynamic>;
        final code = map['errorMsg'];
        if (code is String && code.isNotEmpty) sink(code);
      } catch (_) {
        // Malformed payload: the plugin's handler below still sees it.
      }
    }
    _pluginOnError?.call(errorJson);
  }

  @override
  Future<bool> hasPermission() => _stt.hasPermission;

  @override
  Future<List<String>> locales() async {
    final list = await _stt.locales();
    return [for (final l in list) l.localeId];
  }

  @override
  Future<void> listen({
    required String localeId,
    required Duration listenFor,
    required SttResultCallback onResult,
    required SttLevelCallback onLevel,
    required SttErrorCallback onError,
  }) async {
    _sessionOnError = onError;
    await _stt.listen(
      onResult: (SpeechRecognitionResult r) =>
          onResult(r.recognizedWords, r.finalResult),
      onSoundLevelChange: onLevel,
      listenOptions: stt.SpeechListenOptions(
        // Decision #7 — local recognition only; audio never leaves the device.
        onDevice: true,
        // Accumulate partials internally (decision #6 hides them visually).
        partialResults: true,
        // Hold-to-talk: don't auto-stop on a pause; only the user release or
        // the listenFor cap ends the session.
        pauseFor: listenFor,
        listenFor: listenFor,
        localeId: localeId,
        cancelOnError: false,
      ),
    );
  }

  @override
  Future<void> stop() => _stt.stop();

  @override
  Future<void> cancel() => _stt.cancel();
}
