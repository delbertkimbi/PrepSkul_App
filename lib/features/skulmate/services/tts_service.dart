import 'dart:async';
import 'mate_bundled_voice.dart';
import 'mate_cloud_voice.dart';
import 'package:flutter/foundation.dart' show kIsWeb, ValueNotifier;
import 'package:flutter_tts/flutter_tts.dart';
import 'package:prepskul/core/localization/language_service.dart';
import 'package:prepskul/core/services/log_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'game_sound_service.dart';

/// Service for text-to-speech functionality in games
class TTSService {
  static final TTSService _instance = TTSService._internal();
  factory TTSService() => _instance;
  TTSService._internal();

  FlutterTts? _flutterTts;
  final _bundledVoice = MateBundledVoice();
  final _cloudVoice = MateCloudVoice();
  bool _isInitialized = false;
  bool _isEnabled = true;
  final ValueNotifier<bool> speaking = ValueNotifier(false);
  String _currentLanguage = 'en';
  Completer<void>? _speakCompleter;
  double _ttsVolume = 1.0;
  late final double _defaultSpeechRate = kIsWeb ? 0.8 : 0.55;
  double _speechRate = kIsWeb ? 0.8 : 0.55;
  String? _activeSpeakText;
  Timer? _debounceTimer;
  int _utteranceGeneration = 0;

  /// Initialize TTS service
  Future<void> initialize() async {
    if (_isInitialized) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      _ttsVolume = prefs.getDouble('game_tts_volume') ?? 1.0;
      _flutterTts = FlutterTts();

      // Set language based on user preference
      final userLanguage = LanguageService.languageCode;
      _currentLanguage = userLanguage == 'fr' ? 'fr-FR' : 'en-US';

      await _flutterTts!.setLanguage(_currentLanguage);
      await _flutterTts!.setSpeechRate(_speechRate);
      await _flutterTts!.setVolume(_ttsVolume);
      await _flutterTts!.setPitch(1.12);
      // Prefer a clear male voice in the requested language. Browser voice
      // lists can arrive late, so refresh that selection before speaking too.
      await _preferNeuralVoice();

      _flutterTts!.setStartHandler(() => speaking.value = true);
      _flutterTts!.setContinueHandler(() => speaking.value = true);
      // Set completion handler (used by speakAndWait)
      _flutterTts!.setCompletionHandler(() {
        speaking.value = false;
        LogService.debug('[TTS] Speech completed');
        _activeSpeakText = null;
        _speakCompleter?.complete();
        _speakCompleter = null;
        // TTS often ducks/pauses other audio (especially on iOS); resume game BGM.
        unawaited(GameSoundService().resumeBgmIfNeeded());
        unawaited(
          Future<void>.delayed(
            const Duration(milliseconds: 220),
            () => GameSoundService().resumeBgmIfNeeded(),
          ),
        );
      });
      _flutterTts!.setCancelHandler(() {
        speaking.value = false;
        _activeSpeakText = null;
        _speakCompleter?.complete();
        _speakCompleter = null;
        unawaited(GameSoundService().resumeBgmIfNeeded());
      });
      _flutterTts!.setPauseHandler(() {
        speaking.value = false;
        _speakCompleter?.complete();
        _speakCompleter = null;
        unawaited(GameSoundService().resumeBgmIfNeeded());
      });
      _flutterTts!.setErrorHandler((_) {
        speaking.value = false;
        _speakCompleter?.complete();
        _speakCompleter = null;
        unawaited(GameSoundService().resumeBgmIfNeeded());
      });

      _isInitialized = true;
      LogService.success('[TTS] Initialized with language: $_currentLanguage');
    } catch (e) {
      LogService.error('[TTS] Error initializing: $e');
      _isInitialized = false;
    }
  }

  bool _matchedVoice = false;
  Future<void> _preferNeuralVoice() async {
    _matchedVoice = false;
    try {
      final raw = await _flutterTts!.getVoices;
      if (raw is! List) return;
      final want = _currentLanguage.split('-').first.toLowerCase();
      Map<dynamic, dynamic>? picked;
      var bestScore = -100;
      for (final item in raw) {
        if (item is! Map) continue;
        final name = '${item['name'] ?? ''}'.toLowerCase();
        final loc = '${item['locale'] ?? ''}'.toLowerCase();
        if (!loc.startsWith(want)) continue;
        final gender = '${item['gender'] ?? ''}'.toLowerCase();
        var score = gender == 'male'
            ? 12
            : gender == 'female'
            ? -12
            : 0;
        if (RegExp(
          r'daniel|thomas|henri|ryan|guy|jason|aaron|evan',
        ).hasMatch(name)) {
          score += 10;
        }
        if (RegExp(r'neural|natural|premium|enhanced').hasMatch(name)) {
          score += 2;
        }
        if (RegExp(
          r'samantha|karen|moira|victoria|amelie|amélie',
        ).hasMatch(name)) {
          score -= 10;
        }
        if (score > bestScore) {
          picked = item;
          bestScore = score;
        }
      }
      if (picked == null || picked['name'] == null || bestScore < 10) return;
      await _flutterTts!.setVoice({
        'name': '${picked['name']}',
        'locale': '${picked['locale'] ?? _currentLanguage}',
      });
      _matchedVoice = true;
    } catch (_) {}
  }

  /// Ensure TTS is ready (call init if needed)
  Future<void> ensureInitialized() async {
    if (_isInitialized) return;
    await initialize();
  }

  bool get isInitialized => _isInitialized;

  /// Speak text, interrupting any in-progress utterance by default.
  Future<void> speak(String text, {bool interrupt = true}) async {
    if (!_isEnabled || text.isEmpty) return;
    if (!interrupt && speaking.value) return;
    await speakAndWait(text);
  }

  /// Debounced speak — waits for the user to pause before reading aloud.
  void speakDebounced(
    String text, {
    Duration delay = const Duration(milliseconds: 520),
    bool interrupt = false,
  }) {
    _debounceTimer?.cancel();
    if (!_isEnabled || text.isEmpty) return;
    _debounceTimer = Timer(delay, () {
      unawaited(speak(text, interrupt: interrupt));
    });
  }

  void cancelDebouncedSpeak() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
  }

  /// Speak text and return a Future that completes when speech finishes (or after a timeout).
  /// Use this when you need to wait before advancing (e.g. wrong-answer explanation).
  Future<void> speakAndWait(String text, {Duration? timeout}) async {
    if (!_isEnabled || text.isEmpty) return;
    final generation = ++_utteranceGeneration;
    await _stopPlayback();
    if (generation != _utteranceGeneration) return;
    if (await _bundledVoice.speak(text, (value) => speaking.value = value)) {
      return;
    }
    if (generation != _utteranceGeneration) return;
    if (await _cloudVoice.speak(
      text,
      _currentLanguage,
      (value) => speaking.value = value,
    ))
      return;
    if (generation != _utteranceGeneration) return;
    if (!_isInitialized) await ensureInitialized();
    if (!_isInitialized || generation != _utteranceGeneration) return;
    if (!_matchedVoice) await _preferNeuralVoice();
    if (!_matchedVoice) return;

    if (generation != _utteranceGeneration) return;
    final completer = Completer<void>();
    _speakCompleter = completer;
    _activeSpeakText = text;
    try {
      await _flutterTts!.speak(text);
      final t =
          timeout ??
          Duration(milliseconds: (text.length * 80).clamp(2000, 15000));
      await completer.future.timeout(
        t,
        onTimeout: () {
          if (identical(_speakCompleter, completer)) {
            _speakCompleter = null;
          }
        },
      );
    } catch (e) {
      if (identical(_speakCompleter, completer)) {
        _speakCompleter = null;
      }
      if (e is TimeoutException) {
        LogService.debug('[TTS] speakAndWait timed out');
      } else {
        LogService.error('[TTS] Error speaking: $e');
      }
    } finally {
      if (identical(_speakCompleter, completer)) {
        _speakCompleter = null;
      }
      if (_activeSpeakText == text) _activeSpeakText = null;
    }
  }

  /// Stop current speech
  Future<void> stop() async {
    _utteranceGeneration++;
    await _stopPlayback();
  }

  Future<void> _stopPlayback() async {
    await _cloudVoice.stop();
    await _bundledVoice.stop();
    speaking.value = false;
    if (!_isInitialized) return;

    try {
      _speakCompleter?.complete();
      _speakCompleter = null;
      _activeSpeakText = null;
      _debounceTimer?.cancel();
      _debounceTimer = null;
      await _flutterTts!.stop();
      unawaited(GameSoundService().resumeBgmIfNeeded());
    } catch (e) {
      LogService.error('[TTS] Error stopping: $e');
    }
  }

  /// Pause current speech
  Future<void> pause() async {
    if (!_isInitialized) return;

    try {
      await _flutterTts!.pause();
    } catch (e) {
      LogService.error('[TTS] Error pausing: $e');
    }
  }

  /// Set language
  Future<void> setLanguage(String languageCode) async {
    if (!_isInitialized) return;

    try {
      final lang = languageCode == 'fr' ? 'fr-FR' : 'en-US';
      if (lang == _currentLanguage) return;
      await _flutterTts!.setLanguage(lang);
      _currentLanguage = lang;
      await _preferNeuralVoice();
      LogService.debug('[TTS] Language changed to: $_currentLanguage');
    } catch (e) {
      LogService.error('[TTS] Error setting language: $e');
    }
  }

  /// Set speech rate dynamically (e.g. slower in quiz only).
  Future<void> setSpeechRate(double rate) async {
    final clamped = rate.clamp(0.35, 1.0).toDouble();
    _speechRate = clamped;
    if (!_isInitialized) return;
    try {
      await _flutterTts!.setSpeechRate(clamped);
    } catch (e) {
      LogService.error('[TTS] Error setting speech rate: $e');
    }
  }

  /// Reset speech rate back to platform default.
  Future<void> resetSpeechRate() async {
    await setSpeechRate(_defaultSpeechRate);
  }

  /// Enable/disable TTS
  void setEnabled(bool enabled) {
    _isEnabled = enabled;
    if (!enabled) {
      stop();
    }
  }

  /// Check if TTS is enabled
  bool get isEnabled => _isEnabled;

  double get volume => _ttsVolume;

  /// Set TTS voice volume multiplier (0..1).
  Future<void> setVolume(double volume) async {
    final v = volume.clamp(0.0, 1.0).toDouble();
    _ttsVolume = v;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble('game_tts_volume', v);
      if (_isInitialized) {
        await _flutterTts?.setVolume(v);
      }
    } catch (e) {
      LogService.error('[TTS] Error saving volume: $e');
    }
  }

  /// Get current language
  String get currentLanguage => _currentLanguage;

  /// Dispose resources
  void dispose() {
    if (_isInitialized) {
      _flutterTts!.stop();
      _flutterTts = null;
      _isInitialized = false;
    }
  }
}
