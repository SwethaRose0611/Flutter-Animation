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
      debugShowCheckedModeBanner: false,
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
  Timer? _idleCycleTimer;
  final List<RiveAnimationController> _activeControllers = [];

  static const String _riveAssetPath = 'assets/animation.riv';
  static const String _visemeJsonPath = 'assets/visemes.json';
  static const String _audioAssetPath = 'assets/speech.mp3';

  @override
  void initState() {
    super.initState();
    _loadAssets();
  }

  Future<void> _loadAssets() async {
    try {
      final data = await rootBundle.load(_riveAssetPath);
      final file = RiveFile.import(data);
      final artboard = file.artboardByName('riveflutter') ?? file.mainArtboard;

      _startIdleCycle(artboard);

      final jsonString = await rootBundle.loadString(_visemeJsonPath);
      _visemes = jsonDecode(jsonString);

      setState(() {
        _artboard = artboard;
        _isLoading = false;
      });

      print('✅ Assets loaded (visemes: ${_visemes.length})');
    } catch (e) {
      print('❌ Error loading assets: $e');
      setState(() {
        _isLoading = false;
      });
    }
  }

  void _startIdleCycle(Artboard artboard) {
    _idleCycleTimer?.cancel();

    void playIdleOnce() {
      if (_idleController != null) {
        try {
          artboard.removeController(_idleController!);
        } catch (_) {}
      }

      final controller = SimpleAnimation('idle');
      controller.instance?.animation?.loop = Loop.oneShot;
      artboard.addController(controller);
      _idleController = controller;

      final duration = controller.instance?.animation?.durationSeconds ?? 2.0;
      Future.delayed(Duration(milliseconds: (duration * 1000).toInt() + 100), () {
        try {
          artboard.removeController(controller);
        } catch (_) {}
        _idleController = null;
      });
    }

    playIdleOnce();
    _idleCycleTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      playIdleOnce();
    });
  }

  Future<void> _reloadArtboardAndRestartIdle() async {
    try {
      final data = await rootBundle.load(_riveAssetPath);
      final file = RiveFile.import(data);
      final newArtboard = file.artboardByName('riveflutter') ?? file.mainArtboard;

      _startIdleCycle(newArtboard);

      setState(() {
        _artboard = newArtboard;
        _activeControllers.clear();
      });
    } catch (e) {
      print('❌ Error reloading artboard: $e');
    }
  }

  /// 🔥 UPDATED: Smooth viseme blending for lifelike mouth movement
  Future<void> _playAudioAndVisemes() async {
    if (_artboard == null || _visemes.isEmpty) return;

    try {
      await _audioPlayer.setAsset(_audioAssetPath);
    } catch (e) {
      print('❌ Error loading audio: $e');
      return;
    }

    await _audioPlayer.play();

    int visemeIndex = 0;
    bool done = false;

    SimpleAnimation? currentController;
    SimpleAnimation? nextController;

    const blendDuration = Duration(milliseconds: 120); // smooth crossfade time
    const frameRate = Duration(milliseconds: 33); // ~30fps update

    double blendProgress = 1.0;
    bool isBlending = false;

    // Smoothstep easing
    double _ease(double t) => t * t * (3 - 2 * t);

    final ticker = Stream.periodic(frameRate).asyncMap((_) => _audioPlayer.position).listen((pos) {
      if (done || visemeIndex >= _visemes.length) return;

      final currentTime = pos.inMilliseconds / 1000.0;
      final viseme = _visemes[visemeIndex];
      final visemeTime = (viseme['time'] as num).toDouble();

      if (currentTime >= visemeTime && !isBlending) {
        final name = viseme['viseme'] as String;
        final anim = _artboard!.animations.firstWhere(
          (a) => a.name == name,
          orElse: () => _artboard!.animations.first,
        );

        // Start crossfade to next viseme
        nextController = SimpleAnimation(anim.name);
        nextController!.instance?.animation?.loop = Loop.oneShot;
        nextController!.mix = 0.0;
        _artboard!.addController(nextController!);

        // Begin blending
        blendProgress = 0.0;
        isBlending = true;

        if (currentController != null) {
          _activeControllers.add(currentController!);
        }
        _activeControllers.add(nextController!);
      }

      // Perform smooth blending
      if (isBlending && nextController != null) {
        blendProgress += frameRate.inMilliseconds / blendDuration.inMilliseconds;
        final t = _ease(blendProgress.clamp(0.0, 1.0));

        // Use controller-level mix (correct API)
        if (currentController != null) {
          currentController!.mix = 1.0 - t;
        }
        nextController!.mix = t;

        if (blendProgress >= 1.0) {
          // Finish blending
          if (currentController != null) {
            try {
              _artboard!.removeController(currentController!);
            } catch (_) {}
            _activeControllers.remove(currentController);
          }

          currentController = nextController;
          nextController = null;
          isBlending = false;
          visemeIndex++;
        }
      }
    });

    _audioPlayer.playerStateStream.listen((state) {
      if (state.processingState == ProcessingState.completed) {
        done = true;
        ticker.cancel();

        for (final c in List<RiveAnimationController>.from(_activeControllers)) {
          try {
            _artboard!.removeController(c);
          } catch (_) {}
        }
        _activeControllers.clear();

        _reloadArtboardAndRestartIdle();
      }
    });
  }

  Future<void> _playWave() async {
    if (_artboard == null) return;

    final waveAnim = _artboard!.animations.firstWhere(
      (a) => a.name == 'Wave',
      orElse: () => throw Exception('Wave animation not found'),
    );

    if (_idleController != null) {
      final tempIdle = _idleController;
      _idleController = null;
      Future.delayed(const Duration(milliseconds: 200), () {
        try {
          _artboard!.removeController(tempIdle!);
        } catch (_) {}
      });
    }

    final waveController = SimpleAnimation(waveAnim.name);
    waveController.instance?.animation?.loop = Loop.oneShot;
    _artboard!.addController(waveController);
    _activeControllers.add(waveController);

    final waveDuration = waveController.instance?.animation?.durationSeconds ?? 1.0;
    await Future.delayed(Duration(milliseconds: (waveDuration * 1000).toInt() + 100));

    try {
      _artboard!.removeController(waveController);
    } catch (_) {}
    _activeControllers.remove(waveController);

    _reloadArtboardAndRestartIdle();
  }

  Future<void> _playFullSequence() async {
    if (_artboard == null) return;
    final waveFuture = _playWave();
    await Future.delayed(const Duration(milliseconds: 100));
    _playAudioAndVisemes();
    await waveFuture;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Lip Sync Animation')),
      body: SafeArea(
        child: Center(
          child: _isLoading
              ? const CircularProgressIndicator()
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final double size = constraints.maxHeight * 0.6;
                    return SingleChildScrollView(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          SizedBox(
                            height: size,
                            width: size,
                            child: _artboard == null
                                ? const SizedBox()
                                : Rive(
                                    artboard: _artboard!,
                                    fit: BoxFit.contain,
                                  ),
                          ),
                          const SizedBox(height: 24),
                          ElevatedButton(
                            onPressed: _playFullSequence,
                            child: const Text('Play Full Animation'),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _idleCycleTimer?.cancel();
    _audioPlayer.dispose();
    super.dispose();
  }
}
