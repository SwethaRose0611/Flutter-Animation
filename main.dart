import 'dart:convert';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:rive/rive.dart';
import 'package:just_audio/just_audio.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await RiveFile.initialize();
  runApp(const LipSyncApp());
}

class LipSyncApp extends StatelessWidget {
  const LipSyncApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Lip Sync Animation',
      theme: ThemeData(primarySwatch: Colors.blue),
      home: const LipSyncPage(),
    );
  }
}

class LipSyncPage extends StatefulWidget {
  const LipSyncPage({super.key});

  @override
  State<LipSyncPage> createState() => _LipSyncPageState();
}

class _LipSyncPageState extends State<LipSyncPage> {
  Artboard? _artboard;
  final _audioPlayer = AudioPlayer();
  bool _isLoading = true;
  List<dynamic> _visemes = [];

  SimpleAnimation? _idleController;

  // Track controllers ourselves (Rive 0.13.x does not expose artboard.controllers)
  final List<RiveAnimationController> _activeControllers = [];

  // Path to rive asset and viseme JSON - update if your file names differ
  static const String _riveAssetPath = 'assets/animation.riv';
  static const String _visemeJsonPath = 'assets/visemes.json';
  static const String _audioAssetPath = 'assets/speech.mp3';

  @override
  void initState() {
    super.initState();
    _loadAssets();
  }

  /// Loads the Rive file and visemes
  Future<void> _loadAssets() async {
    try {
      final data = await rootBundle.load(_riveAssetPath);
      final file = RiveFile.import(data);

      // Choose artboard by name if you have one, otherwise use mainArtboard
      final artboard = file.artboardByName('riveflutter') ?? file.mainArtboard;

      // Attach idle animation initially
      _idleController = SimpleAnimation('idle');
      artboard.addController(_idleController!);
      _activeControllers.clear();
      _activeControllers.add(_idleController!);

      final jsonString = await rootBundle.loadString(_visemeJsonPath);
      _visemes = jsonDecode(jsonString);

      setState(() {
        _artboard = artboard;
        _isLoading = false;
      });

      print('✅ Rive + visemes loaded (visemes: ${_visemes.length})');
    } catch (e) {
      print('❌ Error loading assets: $e');
      // keep loading false so UI shows failure rather than infinite loader
      setState(() {
        _isLoading = false;
      });
    }
  }

  /// Helper: replace current artboard with a fresh instance from the rive file,
  /// and attach the idle animation. This resets the character pose safely.
  Future<void> _reloadArtboardAndStartIdle() async {
    try {
      final data = await rootBundle.load(_riveAssetPath);
      final file = RiveFile.import(data);

      final newArtboard = file.artboardByName('riveflutter') ?? file.mainArtboard;

      // add idle on new artboard
      final newIdle = SimpleAnimation('idle');
      newArtboard.addController(newIdle);

      // swap artboard on UI thread
      setState(() {
        _artboard = newArtboard;
        _idleController = newIdle;
        _activeControllers
          ..clear()
          ..add(newIdle);
      });
    } catch (e) {
      print('❌ Error reloading artboard: $e');
    }
  }

  /// Play Wave animation for 0.71 s, then reset by reloading the artboard
  Future<void> _playWave() async {
    if (_artboard == null) return;

    // find wave animation
    final waveAnim = _artboard!.animations.firstWhere(
      (a) => a.name == 'Wave',
      orElse: () => throw Exception('Wave animation not found'),
    );

    // remove idle temporarily (if present)
    if (_idleController != null) {
      try {
        _artboard!.removeController(_idleController!);
      } catch (_) {}
      _activeControllers.remove(_idleController);
      _idleController = null;
    }

    // start wave controller and track it
    final waveController = SimpleAnimation(waveAnim.name);
    _artboard!.addController(waveController);
    _activeControllers.add(waveController);
    print('👋 Wave started');

    // wait wave duration
    await Future.delayed(const Duration(milliseconds: 1000));

    // remove controllers on the current artboard (best-effort)
    for (final c in List<RiveAnimationController>.from(_activeControllers)) {
      try {
        _artboard!.removeController(c);
      } catch (e) {
        // ignore if already removed
      }
    }
    _activeControllers.clear();

    // reload the artboard to ensure pose reset, then start idle on it
    await _reloadArtboardAndStartIdle();
    print('✅ Wave finished — artboard reloaded and idle restarted');
  }

  /// Play audio and visemes (keeps controllers tracked so they can be removed cleanly)
  Future<void> _playAudioAndVisemes() async {
    if (_artboard == null || _visemes.isEmpty) return;

    try {
      await _audioPlayer.setAsset(_audioAssetPath);
    } catch (e) {
      print('❌ Error loading audio asset: $e');
      return;
    }

    await _audioPlayer.play();

    int visemeIndex = 0;
    bool animationDone = false;

    final ticker = Stream.periodic(const Duration(milliseconds: 30))
        .asyncMap((_) => _audioPlayer.position)
        .listen((position) {
      if (animationDone || visemeIndex >= _visemes.length) return;

      final currentTime = position.inMilliseconds / 1000.0;
      final viseme = _visemes[visemeIndex];
      final visemeTime = (viseme['time'] as num).toDouble();

      if (currentTime >= visemeTime) {
        final name = viseme['viseme'] as String;

        // find animation by viseme name (fallback to first animation)
        final anim = _artboard!.animations.firstWhere(
          (a) => a.name == name,
          orElse: () => _artboard!.animations.first,
        );

        final controller = SimpleAnimation(anim.name);
        _artboard!.addController(controller);
        _activeControllers.add(controller);

        // remove this viseme controller after short time
        Future.delayed(const Duration(milliseconds: 120), () {
          try {
            _artboard!.removeController(controller);
          } catch (_) {}
          _activeControllers.remove(controller);
        });

        visemeIndex++;
      }
    });

    // stop ticker when audio completes
    _audioPlayer.playerStateStream.listen((state) {
      if (state.processingState == ProcessingState.completed) {
        animationDone = true;
        ticker.cancel();
      }
    });
  }

  /// Full flow: wave (reloads artboard) + audio/viseme started with slight overlap
  Future<void> _playFullSequence() async {
    if (_artboard == null) return;

    print('▶️ Wave + Audio/Visemes with overlap');

    // start wave (this will reload artboard after wave completes)
    final waveFuture = _playWave();

    // start audio+visemes after a short overlap (350 ms)
    await Future.delayed(const Duration(milliseconds: 100));
    _playAudioAndVisemes();

    // wait for wave to complete (and artboard to be reloaded)
    await waveFuture;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Lip Sync Animation')),
      body: Center(
        child: _isLoading
            ? const CircularProgressIndicator()
            : Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  SizedBox(
                    height: 400,
                    width: 400,
                    child: _artboard == null
                        ? const SizedBox()
                        : Rive(
                            artboard: _artboard!,
                            fit: BoxFit.contain,
                          ),
                  ),
                  const SizedBox(height: 20),
                  ElevatedButton(
                    onPressed: _playFullSequence,
                    child: const Text('Play Full Animation'),
                  ),
                ],
              ),
      ),
    );
  }

  @override
  void dispose() {
    _audioPlayer.dispose();
    super.dispose();
  }
}
