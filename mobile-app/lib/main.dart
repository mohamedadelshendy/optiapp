import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:camera/camera.dart';
import 'package:flutter/services.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_recognition_error.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

import 'services/chime_generator.dart';
import 'services/hotspot_transport.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations(<DeviceOrientation>[
    DeviceOrientation.portraitUp,
  ]);
  runApp(const OptiCaptureApp());
}

class OptiCaptureApp extends StatelessWidget {
  const OptiCaptureApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'OptiCapture',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.black,
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFFFD600),
          secondary: Color(0xFF00E676),
          surface: Color(0xFF121212),
        ),
      ),
      home: const VoiceCaptureHomePage(),
    );
  }
}

enum CapturePhase {
  initializing,
  ready,
  listeningForCapture,
  capturing,
  confirmingPrompt,
  listeningForDecision,
  sending,
  sendFailed,
  permissionError,
}

class VoiceCaptureHomePage extends StatefulWidget {
  const VoiceCaptureHomePage({super.key});

  @override
  State<VoiceCaptureHomePage> createState() => _VoiceCaptureHomePageState();
}

class _VoiceCaptureHomePageState extends State<VoiceCaptureHomePage>
    with WidgetsBindingObserver {
  final SpeechToText _speech = SpeechToText();
  final FlutterTts _tts = FlutterTts();
  final AudioPlayer _audioPlayer = AudioPlayer();
  final HotspotTransport _transport = HotspotTransport();

  late final Uint8List _activationChime;
  late final Uint8List _successChime;

  CameraController? _cameraController;
  int _cameraEpoch = 0;
  bool _isInitializingCamera = false;

  CapturePhase _phase = CapturePhase.initializing;
  String _statusHeadline = 'INITIALIZING';
  String _statusSubtitle = 'Preparing camera and voice assistant...';
  String _recognizedPreview = '';

  bool _speechAvailable = false;
  bool _commandHandled = false;
  bool _hasEnteredListening = false;
  bool _isBusy = false;
  int _listenSessionId = 0;
  int _decisionRetryCount = 0;
  Timer? _listenGraceTimer;
  Timer? _listenWatchdogTimer;

  XFile? _pendingPhotoFile;
  Uint8List? _pendingPhotoBytes;

  // Helper-configurable settings
  String _manualIp = '';
  int _tcpPort = HotspotTransport.defaultTcpPort;
  int _udpPort = HotspotTransport.defaultUdpPort;
  String _targetFolder = '';

  static const String _prefManualIp = 'manual_ip';
  static const String _prefTcpPort = 'tcp_port';
  static const String _prefUdpPort = 'udp_port';
  static const String _prefTargetFolder = 'target_folder';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _activationChime = ChimeGenerator.buildActivationChime();
    _successChime = ChimeGenerator.buildSuccessChime();
    _bootstrap();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      final controller = _cameraController;
      if (controller != null) {
        _cameraController = null;
        if (mounted) setState(() {});
        unawaited(controller.dispose());
      }
    } else if (state == AppLifecycleState.resumed) {
      final controller = _cameraController;
      if (controller == null || !controller.value.isInitialized) {
        unawaited(_initCamera());
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancelListenTimers();
    _speech.cancel();
    _tts.stop();
    _audioPlayer.dispose();
    _cameraController?.dispose();
    _discardPendingPhotoFile();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    await _loadSettings();
    unawaited(_warmUpConnection());
    await _configureAudioPlayer();
    await _initTts();

    final granted = await _ensurePermissions();
    if (!granted) {
      _setPhase(
        CapturePhase.permissionError,
        headline: 'PERMISSIONS NEEDED',
        subtitle: 'Tap anywhere to grant Camera and Microphone access.',
      );
      await _speak(
        'Camera and microphone permissions are required. Tap the screen to grant access.',
      );
      return;
    }

    await _initCamera();
    await _initSpeech();

    _setPhase(
      CapturePhase.ready,
      headline: 'TAP & SAY "CAPTURE"',
      subtitle: 'Tap anywhere on this box to activate voice capture.',
    );
    await _speak('Ready. Tap the screen and say Capture.');
  }

  Future<void> _warmUpConnection() async {
    await _transport.warmUpDiscovery(
      manualIp: _manualIp,
      tcpPort: _tcpPort,
      udpPort: _udpPort,
    );
  }

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _manualIp = prefs.getString(_prefManualIp) ?? '';
      _tcpPort = prefs.getInt(_prefTcpPort) ?? HotspotTransport.defaultTcpPort;
      _udpPort = prefs.getInt(_prefUdpPort) ?? HotspotTransport.defaultUdpPort;
      _targetFolder = prefs.getString(_prefTargetFolder) ?? '';
    });
  }

  Future<void> _saveSettings({
    required String manualIp,
    required int tcpPort,
    required int udpPort,
    required String targetFolder,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefManualIp, manualIp.trim());
    await prefs.setInt(_prefTcpPort, tcpPort);
    await prefs.setInt(_prefUdpPort, udpPort);
    await prefs.setString(_prefTargetFolder, targetFolder.trim());
    if (!mounted) return;
    setState(() {
      _manualIp = manualIp.trim();
      _tcpPort = tcpPort;
      _udpPort = udpPort;
      _targetFolder = targetFolder.trim();
    });
    _transport.invalidateCache();
    unawaited(_warmUpConnection());
  }

  Future<bool> _ensurePermissions() async {
    final statuses = await <Permission>[
      Permission.camera,
      Permission.microphone,
    ].request();
    final camOk = statuses[Permission.camera]?.isGranted ?? false;
    final micOk = statuses[Permission.microphone]?.isGranted ?? false;
    return camOk && micOk;
  }

  Future<void> _configureAudioPlayer() async {
    try {
      await _audioPlayer.setAudioContext(
        AudioContext(
          android: const AudioContextAndroid(
            isSpeakerphoneOn: true,
            stayAwake: false,
            contentType: AndroidContentType.sonification,
            usageType: AndroidUsageType.assistanceSonification,
            audioFocus: AndroidAudioFocus.none,
          ),
          iOS: const AudioContextIOS(
            category: AVAudioSessionCategory.ambient,
            options: <AVAudioSessionOptions>{
              AVAudioSessionOptions.mixWithOthers,
            },
          ),
        ),
      );
    } catch (e) {
      debugPrint('AudioContext config warning: $e');
    }
  }

  Future<void> _initTts() async {
    await _tts.setLanguage('en-US');
    await _tts.setSpeechRate(0.52);
    await _tts.setVolume(1.0);
    await _tts.setPitch(1.0);
    await _tts.awaitSpeakCompletion(true);
  }

  Future<void> _initCamera() async {
    if (_isInitializingCamera) return;
    _isInitializingCamera = true;
    try {
      final previous = _cameraController;
      if (previous != null) {
        _cameraController = null;
        if (mounted) setState(() {});
        await previous.dispose();
      }

      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        _setPhase(
          CapturePhase.permissionError,
          headline: 'NO CAMERA FOUND',
          subtitle: 'No usable rear camera detected on this device.',
        );
        return;
      }

      final rearCamera = cameras.firstWhere(
        (cam) => cam.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );

      final controller = CameraController(
        rearCamera,
        ResolutionPreset.veryHigh,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.jpeg,
      );

      await controller.initialize();
      await _configureAutoFocusAndFlash(controller);

      if (!mounted) {
        await controller.dispose();
        return;
      }
      setState(() {
        _cameraController = controller;
        _cameraEpoch++;
      });
    } catch (e) {
      debugPrint('Camera initialization error: $e');
    } finally {
      _isInitializingCamera = false;
    }
  }

  Future<void> _configureAutoFocusAndFlash(CameraController controller) async {
    try {
      await controller.setFocusMode(FocusMode.auto);
    } catch (_) {}
    try {
      await controller.setFlashMode(FlashMode.auto);
    } catch (_) {}
  }

  Future<void> _initSpeech() async {
    _speechAvailable = await _speech.initialize(
      onStatus: _onSpeechStatus,
      onError: _onSpeechError,
    );
  }

  void _cancelListenTimers() {
    _listenGraceTimer?.cancel();
    _listenGraceTimer = null;
    _listenWatchdogTimer?.cancel();
    _listenWatchdogTimer = null;
  }

  void _onSpeechStatus(String status) {
    if (!mounted) return;
    if (status == 'listening') {
      _hasEnteredListening = true;
      return;
    }

    if (_isBusy || _commandHandled || !_hasEnteredListening) return;

    if (status == 'done' || status == 'notListening') {
      final sessionId = _listenSessionId;
      _listenGraceTimer?.cancel();
      // Give Android SpeechRecognizer ~400ms to deliver final onResults
      // after onEndOfSpeech/notListening fires.
      _listenGraceTimer = Timer(const Duration(milliseconds: 400), () {
        if (!mounted ||
            _commandHandled ||
            _isBusy ||
            sessionId != _listenSessionId) {
          return;
        }
        _triggerPhaseTimeout();
      });
    }
  }

  void _onSpeechError(SpeechRecognitionError err) {
    if (!mounted) return;
    final msg = err.errorMsg;
    final permanent = err.permanent;
    debugPrint('Speech error: $msg (permanent=$permanent)');

    if (permanent) {
      _speechAvailable = false;
    }

    if (_commandHandled || _isBusy) return;

    if (msg == 'error_busy' || msg == 'error_client') {
      final sessionId = _listenSessionId;
      unawaited(_recoverBusyRecognizer(sessionId));
      return;
    }

    if (msg == 'error_no_match' || msg == 'error_speech_timeout') {
      _cancelListenTimers();
      _triggerPhaseTimeout();
    }
  }

  Future<void> _recoverBusyRecognizer(int sessionId) async {
    try {
      await _speech.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      if (!mounted || _commandHandled || sessionId != _listenSessionId) return;

      if (_phase == CapturePhase.listeningForCapture) {
        await _openRecognizer(
          sessionId: sessionId,
          onResult: _onCaptureSpeechResult,
          listenFor: const Duration(seconds: 15),
        );
      } else if (_phase == CapturePhase.listeningForDecision ||
          _phase == CapturePhase.sendFailed) {
        await _openRecognizer(
          sessionId: sessionId,
          onResult: _onDecisionSpeechResult,
          listenFor: const Duration(seconds: 15),
        );
      }
    } catch (e) {
      debugPrint('Recognizer recovery failed: $e');
    }
  }

  void _triggerPhaseTimeout() {
    if (_phase == CapturePhase.listeningForCapture) {
      _handleCaptureListenTimeout();
    } else if (_phase == CapturePhase.listeningForDecision ||
        _phase == CapturePhase.sendFailed) {
      _handleDecisionListenTimeout();
    }
  }

  Future<void> _openRecognizer({
    required int sessionId,
    required void Function(SpeechRecognitionResult) onResult,
    required Duration listenFor,
  }) async {
    _cancelListenTimers();
    _hasEnteredListening = false;
    _listenWatchdogTimer = Timer(listenFor + const Duration(seconds: 2), () {
      if (!mounted || _commandHandled || sessionId != _listenSessionId) return;
      _triggerPhaseTimeout();
    });

    await _speech.listen(
      onResult: onResult,
      listenOptions: SpeechListenOptions(
        listenFor: listenFor,
        pauseFor: const Duration(seconds: 4),
        listenMode: ListenMode.confirmation,
        partialResults: true,
        cancelOnError: true,
      ),
    );
  }

  Future<void> _speak(String message) async {
    try {
      _cancelListenTimers();
      if (_speech.isListening) {
        await _speech.cancel();
      }
      await _tts.stop();
      await _tts.speak(message);
    } catch (e) {
      debugPrint('TTS error: $e');
    }
  }

  Future<void> _playChime(Uint8List wavBytes) async {
    try {
      await _audioPlayer.stop();
      await _audioPlayer.play(BytesSource(wavBytes));
    } catch (e) {
      debugPrint('Audio chime error: $e');
      await SystemSound.play(SystemSoundType.click);
    }
  }

  void _setPhase(
    CapturePhase phase, {
    required String headline,
    required String subtitle,
    String recognized = '',
  }) {
    if (!mounted) return;
    setState(() {
      _phase = phase;
      _statusHeadline = headline;
      _statusSubtitle = subtitle;
      _recognizedPreview = recognized;
    });
  }

  Future<void> _onMainBoxTapped() async {
    if (_isBusy) return;

    if (_phase == CapturePhase.permissionError) {
      await _bootstrap();
      return;
    }

    if (_phase == CapturePhase.listeningForCapture) {
      await _speech.stop();
      await _startListeningForCapture();
      return;
    }

    if (_phase == CapturePhase.listeningForDecision &&
        _pendingPhotoBytes != null) {
      await _speech.stop();
      await _promptAndListenForDecision();
      return;
    }

    if (_phase == CapturePhase.sendFailed && _pendingPhotoBytes != null) {
      await _speech.stop();
      await _sendPendingPhoto();
      return;
    }

    if (_phase != CapturePhase.ready) {
      return;
    }

    await _startListeningForCapture();
  }

  Future<void> _startListeningForCapture() async {
    if (!_speechAvailable) {
      await _initSpeech();
      if (!_speechAvailable) {
        await _speak(
          'Speech recognition is unavailable on this device. Please check Google Speech Services.',
        );
        return;
      }
    }

    _isBusy = true;
    try {
      _cancelListenTimers();
      await _tts.stop();
      if (_speech.isListening) {
        await _speech.cancel();
        await Future<void>.delayed(const Duration(milliseconds: 140));
      }

      await HapticFeedback.heavyImpact();
      await _playChime(_activationChime);
      // Wait for chime audio to finish before opening the microphone.
      await Future<void>.delayed(const Duration(milliseconds: 260));

      if (!mounted) return;
      _listenSessionId++;
      final sessionId = _listenSessionId;
      _commandHandled = false;
      _setPhase(
        CapturePhase.listeningForCapture,
        headline: 'LISTENING...',
        subtitle: 'Say "Capture" now to take a photo.',
      );

      await _openRecognizer(
        sessionId: sessionId,
        onResult: _onCaptureSpeechResult,
        listenFor: const Duration(seconds: 15),
      );
    } finally {
      _isBusy = false;
    }
  }

  void _onCaptureSpeechResult(SpeechRecognitionResult result) {
    if (_commandHandled || _phase != CapturePhase.listeningForCapture) return;

    final spoken = result.recognizedWords.trim().toLowerCase();
    if (mounted) {
      setState(() => _recognizedPreview = spoken);
    }

    if (_containsWord(spoken, const <String>['capture', 'shoot', 'photo'])) {
      _commandHandled = true;
      _cancelListenTimers();
      unawaited(_executePhotoCapture());
      return;
    }

    if (result.finalResult) {
      _cancelListenTimers();
      _handleCaptureListenTimeout();
    }
  }

  void _handleCaptureListenTimeout() {
    if (_commandHandled || _phase != CapturePhase.listeningForCapture) return;
    _commandHandled = true;
    unawaited(_resetAfterMissedCaptureCommand());
  }

  Future<void> _resetAfterMissedCaptureCommand() async {
    _setPhase(
      CapturePhase.ready,
      headline: 'TAP & SAY "CAPTURE"',
      subtitle: 'Did not hear "Capture". Tap anywhere to try again.',
    );
    await _speak('Did not hear Capture. Tap screen and say Capture.');
  }

  Future<void> _executePhotoCapture() async {
    _isBusy = true;
    try {
      await _speech.stop();
      _setPhase(
        CapturePhase.capturing,
        headline: 'CAPTURING PHOTO...',
        subtitle: 'Hold steady while capturing photo...',
      );

      var controller = _cameraController;
      if (controller == null || !controller.value.isInitialized) {
        await _initCamera();
        controller = _cameraController;
      }

      if (controller == null || !controller.value.isInitialized) {
        _setPhase(
          CapturePhase.ready,
          headline: 'CAMERA UNAVAILABLE',
          subtitle: 'Tap anywhere to try again.',
        );
        await _speak('Camera is not ready. Please try again.');
        return;
      }

      final xFile = await controller.takePicture();
      if (controller.value.isPreviewPaused) {
        try {
          await controller.resumePreview();
        } catch (_) {}
      }
      final bytes = await _compressCapturedPhoto(xFile);

      await _discardPendingPhotoFile();
      _pendingPhotoBytes = bytes;
      _decisionRetryCount = 0;
      await _deleteXFile(xFile);

      await HapticFeedback.mediumImpact();
      await _promptAndListenForDecision();
    } catch (e) {
      debugPrint('Capture error: $e');
      _setPhase(
        CapturePhase.ready,
        headline: 'CAPTURE FAILED',
        subtitle: 'Tap anywhere and say "Capture" to retry.',
      );
      await _speak('Photo capture failed. Tap screen and say Capture.');
    } finally {
      _isBusy = false;
    }
  }

  Future<Uint8List> _compressCapturedPhoto(XFile xFile) async {
    try {
      final compressed = await FlutterImageCompress.compressWithFile(
        xFile.path,
        minWidth: 1280,
        minHeight: 1280,
        quality: 82,
        format: CompressFormat.jpeg,
        autoCorrectionAngle: true,
        keepExif: false,
      );
      if (compressed != null && compressed.isNotEmpty) {
        return compressed;
      }
    } catch (e) {
      debugPrint('Image compression fallback to raw file: $e');
    }
    return xFile.readAsBytes();
  }

  String _formatByteSize(int byteCount) {
    if (byteCount < 1024 * 1024) {
      return '${(byteCount / 1024).round()} KB';
    }
    return '${(byteCount / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  Future<void> _promptAndListenForDecision() async {
    _commandHandled = false;
    _setPhase(
      CapturePhase.confirmingPrompt,
      headline: 'PHOTO CAPTURED',
      subtitle: 'Say "Yes" to send, or "Again" to retake.',
    );

    await _speak('Photo captured. Say Yes to send, or Again to retake.');
    if (!mounted || _pendingPhotoBytes == null) return;

    await HapticFeedback.selectionClick();
    _listenSessionId++;
    final sessionId = _listenSessionId;
    _commandHandled = false;
    _setPhase(
      CapturePhase.listeningForDecision,
      headline: 'SAY "YES" OR "AGAIN"',
      subtitle: 'Listening: Say "Yes" to send, or "Again" to retake.',
    );

    await _openRecognizer(
      sessionId: sessionId,
      onResult: _onDecisionSpeechResult,
      listenFor: const Duration(seconds: 15),
    );
  }

  void _onDecisionSpeechResult(SpeechRecognitionResult result) {
    if (_commandHandled ||
        (_phase != CapturePhase.listeningForDecision &&
            _phase != CapturePhase.sendFailed)) {
      return;
    }

    final spoken = result.recognizedWords.trim().toLowerCase();
    if (mounted) {
      setState(() => _recognizedPreview = spoken);
    }

    if (_containsWord(
        spoken, const <String>['yes', 'send', 'yeah', 'yep', 'retry'])) {
      _commandHandled = true;
      _cancelListenTimers();
      unawaited(_sendPendingPhoto());
      return;
    }

    if (_containsWord(spoken, const <String>['again', 'retake', 'no'])) {
      _commandHandled = true;
      _cancelListenTimers();
      unawaited(_retakePendingPhoto());
      return;
    }

    if (result.finalResult) {
      _cancelListenTimers();
      _handleDecisionListenTimeout();
    }
  }

  void _handleDecisionListenTimeout() {
    if (_commandHandled ||
        (_phase != CapturePhase.listeningForDecision &&
            _phase != CapturePhase.sendFailed)) {
      return;
    }
    _commandHandled = true;
    _cancelListenTimers();
    unawaited(_retryDecisionOrPromptTap());
  }

  Future<void> _retryDecisionOrPromptTap() async {
    if (_pendingPhotoBytes == null || _phase == CapturePhase.sendFailed) return;
    if (_decisionRetryCount < 1) {
      _decisionRetryCount++;
      await _speak('Say Yes to send, or Again to retake.');
      if (!mounted || _pendingPhotoBytes == null) return;
      _listenSessionId++;
      final sessionId = _listenSessionId;
      _commandHandled = false;
      await _openRecognizer(
        sessionId: sessionId,
        onResult: _onDecisionSpeechResult,
        listenFor: const Duration(seconds: 12),
      );
    } else {
      _setPhase(
        CapturePhase.listeningForDecision,
        headline: 'TAP TO REPEAT PROMPT',
        subtitle: 'Tap anywhere to hear options again: Yes or Again.',
      );
      await _speak('Tap the screen to repeat Yes or Again.');
    }
  }

  Future<void> _retakePendingPhoto() async {
    _isBusy = true;
    try {
      await _speech.stop();
      await _discardPendingPhotoFile();
      _pendingPhotoBytes = null;

      _setPhase(
        CapturePhase.ready,
        headline: 'RETAKING',
        subtitle: 'Photo discarded. Tap anywhere and say "Capture".',
      );
      await _speak('Retaking, tap screen and say Capture');
    } finally {
      _isBusy = false;
    }
  }

  Future<void> _sendPendingPhoto() async {
    final bytes = _pendingPhotoBytes;
    if (bytes == null) return;

    _isBusy = true;
    try {
      await _speech.stop();
      final sizeLabel = _formatByteSize(bytes.length);
      _setPhase(
        CapturePhase.sending,
        headline: 'SENDING ($sizeLabel)...',
        subtitle: 'Sending photo to laptop receiver...',
      );

      final result = await _transport.sendPhoto(
        jpegBytes: bytes,
        manualIp: _manualIp,
        tcpPort: _tcpPort,
        udpPort: _udpPort,
        targetFolder: _targetFolder,
      );

      await _discardPendingPhotoFile();
      _pendingPhotoBytes = null;

      await HapticFeedback.heavyImpact();
      await _playChime(_successChime);

      _setPhase(
        CapturePhase.ready,
        headline: 'PHOTO SENT ($sizeLabel)',
        subtitle:
            'Saved ${result.savedFileName} in ${result.elapsed.inMilliseconds} ms. Tap to capture again.',
      );
      await _speak('Photo sent successfully.');
    } catch (e) {
      debugPrint('Transfer error: $e');
      _commandHandled = false;
      _setPhase(
        CapturePhase.sendFailed,
        headline: 'SEND FAILED',
        subtitle:
            'Tap screen to retry sending, or say "Again" to retake.',
      );
      await _speak(
        'Could not send photo. Tap screen to retry, or say Again to retake.',
      );
      if (mounted &&
          _pendingPhotoBytes != null &&
          _phase == CapturePhase.sendFailed) {
        _listenSessionId++;
        final sessionId = _listenSessionId;
        _commandHandled = false;
        await _openRecognizer(
          sessionId: sessionId,
          onResult: _onDecisionSpeechResult,
          listenFor: const Duration(seconds: 12),
        );
      }
    } finally {
      _isBusy = false;
    }
  }

  Future<void> _discardPendingPhotoFile() async {
    final file = _pendingPhotoFile;
    _pendingPhotoFile = null;
    if (file != null) {
      await _deleteXFile(file);
    }
  }

  Future<void> _deleteXFile(XFile file) async {
    try {
      final diskFile = File(file.path);
      if (await diskFile.exists()) {
        await diskFile.delete();
      }
    } catch (_) {}
  }

  bool _containsWord(String haystack, List<String> candidates) {
    final words = haystack
        .replaceAll(RegExp(r'[^a-z0-9\s]'), ' ')
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .toSet();
    for (final candidate in candidates) {
      if (words.contains(candidate)) return true;
    }
    return false;
  }

  Future<void> _openHelperSettings() async {
    final ipController = TextEditingController(text: _manualIp);
    final tcpController = TextEditingController(text: _tcpPort.toString());
    final udpController = TextEditingController(text: _udpPort.toString());
    final folderController = TextEditingController(text: _targetFolder);
    String testStatus = '';
    bool testing = false;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              backgroundColor: const Color(0xFF1A1A1A),
              title: const Text(
                'Helper Network Settings',
                style: TextStyle(color: Colors.white),
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    const Text(
                      'Leave IP blank for automatic Wi-Fi Hotspot UDP discovery (with 192.168.137.1 fallback).',
                      style: TextStyle(color: Colors.white70, fontSize: 13),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: ipController,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: 'Server IP Override (optional)',
                        hintText: 'Auto-discover (e.g. 192.168.137.1)',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: TextField(
                            controller: tcpController,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: 'TCP Port',
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: TextField(
                            controller: udpController,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: 'UDP Port',
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: folderController,
                      decoration: const InputDecoration(
                        labelText: 'Target Folder Override (optional)',
                        hintText:
                            r'Server default (C:\Users\QS\Desktop\detectmoney\my_photos)',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: testing
                          ? null
                          : () async {
                              setDialogState(() {
                                testing = true;
                                testStatus = 'Testing hotspot connection...';
                              });
                              try {
                                final tcp = int.tryParse(tcpController.text) ??
                                    HotspotTransport.defaultTcpPort;
                                final udp = int.tryParse(udpController.text) ??
                                    HotspotTransport.defaultUdpPort;
                                final res = await _transport.testConnection(
                                  manualIp: ipController.text,
                                  tcpPort: tcp,
                                  udpPort: udp,
                                );
                                setDialogState(() => testStatus = res);
                              } catch (e) {
                                setDialogState(
                                  () => testStatus = 'Failed: $e',
                                );
                              } finally {
                                setDialogState(() => testing = false);
                              }
                            },
                      icon: const Icon(Icons.wifi_find),
                      label: const Text('Test Receiver Connection'),
                    ),
                    if (testStatus.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 8),
                      Text(
                        testStatus,
                        style: const TextStyle(
                          color: Color(0xFFFFD600),
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () async {
                    final parsedTcp = int.tryParse(tcpController.text.trim()) ??
                        HotspotTransport.defaultTcpPort;
                    final parsedUdp = int.tryParse(udpController.text.trim()) ??
                        HotspotTransport.defaultUdpPort;
                    await _saveSettings(
                      manualIp: ipController.text,
                      tcpPort: parsedTcp.clamp(1, 65535),
                      udpPort: parsedUdp.clamp(1, 65535),
                      targetFolder: folderController.text,
                    );
                    if (dialogContext.mounted) {
                      Navigator.of(dialogContext).pop();
                    }
                  },
                  child: const Text('Save'),
                ),
              ],
            );
          },
        );
      },
    );

    ipController.dispose();
    tcpController.dispose();
    udpController.dispose();
    folderController.dispose();
  }

  Color _accentColorForPhase() {
    switch (_phase) {
      case CapturePhase.ready:
        return const Color(0xFFFFD600);
      case CapturePhase.listeningForCapture:
      case CapturePhase.listeningForDecision:
        return const Color(0xFF00E5FF);
      case CapturePhase.capturing:
      case CapturePhase.confirmingPrompt:
        return const Color(0xFFFF9100);
      case CapturePhase.sending:
        return const Color(0xFF00E676);
      case CapturePhase.initializing:
        return const Color(0xFFB0BEC5);
      case CapturePhase.sendFailed:
      case CapturePhase.permissionError:
        return const Color(0xFFFF5252);
    }
  }

  IconData _iconForPhase() {
    switch (_phase) {
      case CapturePhase.ready:
        return Icons.touch_app;
      case CapturePhase.listeningForCapture:
      case CapturePhase.listeningForDecision:
        return Icons.mic;
      case CapturePhase.capturing:
        return Icons.camera_alt;
      case CapturePhase.confirmingPrompt:
        return Icons.record_voice_over;
      case CapturePhase.sending:
        return Icons.wifi_tethering;
      case CapturePhase.initializing:
        return Icons.hourglass_top;
      case CapturePhase.sendFailed:
        return Icons.refresh;
      case CapturePhase.permissionError:
        return Icons.warning_amber_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = _accentColorForPhase();
    final camera = _cameraController;
    final showCameraPreview =
        camera != null && camera.value.isInitialized;

    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      _manualIp.isEmpty
                          ? 'HOTSPOT AUTO-DISCOVERY'
                          : 'TARGET: $_manualIp:$_tcpPort',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1.0,
                      ),
                    ),
                  ),
                  Semantics(
                    button: true,
                    label: 'Helper settings',
                    hint:
                        'Open IP address, port, and folder settings for a sighted helper',
                    child: IconButton(
                      icon: const Icon(Icons.settings, color: Colors.white),
                      iconSize: 30,
                      tooltip: 'Helper Settings',
                      onPressed: _openHelperSettings,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                child: Semantics(
                  container: true,
                  excludeSemantics: true,
                  button: true,
                  liveRegion: true,
                  label: '$_statusHeadline. $_statusSubtitle',
                  hint: 'Double tap anywhere in the center box to interact.',
                  onTap: _onMainBoxTapped,
                  child: Material(
                    color: const Color(0xFF101010),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(28),
                      side: BorderSide(color: accent, width: 6),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: _onMainBoxTapped,
                      child: Stack(
                        fit: StackFit.expand,
                        children: <Widget>[
                          if (showCameraPreview)
                            KeyedSubtree(
                              key: ValueKey<int>(_cameraEpoch),
                              child: IgnorePointer(
                                child: Opacity(
                                  opacity: 0.45,
                                  child: FittedBox(
                                    fit: BoxFit.cover,
                                    child: SizedBox(
                                      width: camera.value.previewSize?.height ?? 1,
                                      height: camera.value.previewSize?.width ?? 1,
                                      child: CameraPreview(camera),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          Container(
                            color: const Color.fromRGBO(0, 0, 0, 0.40),
                          ),
                          Padding(
                            padding: const EdgeInsets.all(28),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: <Widget>[
                                Icon(
                                  _iconForPhase(),
                                  size: 108,
                                  color: accent,
                                ),
                                const SizedBox(height: 28),
                                Text(
                                  _statusHeadline,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: accent,
                                    fontSize: 32,
                                    fontWeight: FontWeight.w900,
                                    letterSpacing: 1.2,
                                  ),
                                ),
                                const SizedBox(height: 16),
                                Text(
                                  _statusSubtitle,
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 21,
                                    fontWeight: FontWeight.w600,
                                    height: 1.35,
                                  ),
                                ),
                                if (_recognizedPreview.isNotEmpty) ...<Widget>[
                                  const SizedBox(height: 24),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 16,
                                      vertical: 10,
                                    ),
                                    decoration: BoxDecoration(
                                      color: Colors.black87,
                                      borderRadius: BorderRadius.circular(12),
                                      border: Border.all(color: Colors.white38),
                                    ),
                                    child: Text(
                                      'Heard: "$_recognizedPreview"',
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 18,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
