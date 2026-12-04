import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show FontFeature;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:open_filex/open_filex.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'gimbal.dart';
import 'tracker.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  runApp(const GimbalApp());
}

class GimbalApp extends StatelessWidget {
  const GimbalApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Gimbal',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        colorScheme: const ColorScheme.dark(primary: Color(0xFFFFC94D)),
      ),
      home: const CameraScreen(),
    );
  }
}

enum CaptureMode { foto, video }

enum TrackMode { off, vlog, esporte }

const _amarelo = Color(0xFFFFC94D);

class CameraScreen extends StatefulWidget {
  const CameraScreen({super.key});

  @override
  State<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen>
    with WidgetsBindingObserver {
  final gimbal = Gimbal();
  final tracker = Tracker();
  final detector = FaceDetector(
    options: FaceDetectorOptions(
      performanceMode: FaceDetectorMode.fast,
      enableTracking: true,
      minFaceSize: 0.08,
    ),
  );

  List<CameraDescription> cams = [];
  int camIdx = 0;
  CameraController? ctrl;

  // modos e ajustes
  CaptureMode mode = CaptureMode.video;
  TrackMode trackMode = TrackMode.off;
  int timerSec = 0; // 0, 3 ou 10
  bool showGrid = true;
  int resIdx = 1; // 0 = HD, 1 = Full HD, 2 = 4K
  static const _presets = [
    ResolutionPreset.high,
    ResolutionPreset.veryHigh,
    ResolutionPreset.ultraHigh
  ];
  static const _resNames = ['HD', 'Full HD', '4K'];
  bool invPan = false;
  bool invTilt = false;

  // zoom
  double minZoom = 1, maxZoom = 1, zoom = 1;

  // estado
  bool busy = false;
  bool recording = false;
  bool capturing = false;
  int? countdown;
  DateTime? recStart;
  Timer? recTimer;
  Duration recElapsed = Duration.zero;
  String? lastPath;
  bool lastIsVideo = false;

  // tracking
  int? trackId;
  Rect? faceBox;
  List<Face> lastFaces = [];
  Size? imgSize;

  Timer? tick;
  DateTime lastTick = DateTime.now();
  int idleSends = 0;

  bool get tracking => trackMode != TrackMode.off;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    gimbal.addListener(_refresh);
    HardwareKeyboard.instance.addHandler(_onKey);
    _init();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _init() async {
    await [
      Permission.camera,
      Permission.microphone,
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
    ].request();

    final prefs = await SharedPreferences.getInstance();
    invPan = prefs.getBool('invPan') ?? false;
    invTilt = prefs.getBool('invTilt') ?? false;
    showGrid = prefs.getBool('grid') ?? true;
    resIdx = prefs.getInt('res') ?? 1;

    cams = await availableCameras();
    final back = cams.indexWhere((c) => c.lensDirection == CameraLensDirection.back);
    camIdx = back >= 0 ? back : 0;
    await _startCamera();

    gimbal.autoConnect();
    tick = Timer.periodic(const Duration(milliseconds: 60), (_) => _onTick());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_onKey);
    tick?.cancel();
    recTimer?.cancel();
    ctrl?.dispose();
    detector.close();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final c = ctrl;
    if (state == AppLifecycleState.inactive) {
      if (c != null && !recording) {
        ctrl = null;
        c.dispose();
      }
    } else if (state == AppLifecycleState.resumed) {
      if (ctrl == null && cams.isNotEmpty) _startCamera();
      gimbal.autoConnect();
    }
  }

  /// Botão de gravar do gimbal (ele age como tecla de volume).
  bool _onKey(KeyEvent e) {
    final k = e.logicalKey;
    final isShutterKey = k == LogicalKeyboardKey.audioVolumeUp ||
        k == LogicalKeyboardKey.audioVolumeDown ||
        k == LogicalKeyboardKey.camera ||
        k == LogicalKeyboardKey.mediaPlayPause;
    if (!isShutterKey) return false;
    if (e is KeyDownEvent) _shutter();
    return true;
  }

  // ---------------- Câmera ----------------

  Future<void> _startCamera() async {
    final old = ctrl;
    ctrl = null;
    if (mounted) setState(() {});
    await old?.dispose();

    final c = CameraController(
      cams[camIdx],
      _presets[resIdx],
      enableAudio: true,
      imageFormatGroup: ImageFormatGroup.nv21,
    );
    try {
      await c.initialize();
      minZoom = await c.getMinZoomLevel();
      maxZoom = await c.getMaxZoomLevel();
      zoom = 1.0.clamp(minZoom, maxZoom).toDouble();
      await c.setZoomLevel(zoom);
      await c.startImageStream(_onImage);
      ctrl = c;
    } catch (e) {
      _toast('Erro na câmera: $e');
    }
    if (mounted) setState(() {});
  }

  Future<void> _switchCamera() async {
    if (recording || cams.length < 2) return;
    HapticFeedback.selectionClick();
    camIdx = (camIdx + 1) % cams.length;
    faceBox = null;
    trackId = null;
    lastFaces = [];
    tracker.reset();
    await _startCamera();
  }

  Future<void> _cycleResolution() async {
    if (recording) return;
    HapticFeedback.selectionClick();
    resIdx = (resIdx + 1) % _presets.length;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('res', resIdx);
    await _startCamera();
  }

  Future<void> _setZoom(double z) async {
    final c = ctrl;
    if (c == null) return;
    HapticFeedback.selectionClick();
    zoom = z.clamp(minZoom, maxZoom).toDouble();
    await c.setZoomLevel(zoom);
    setState(() {});
  }

  bool get _isFront =>
      cams.isNotEmpty && cams[camIdx].lensDirection == CameraLensDirection.front;

  void _onImage(CameraImage img) {
    if (busy || !tracking) return;
    busy = true;
    _detect(img).whenComplete(() => busy = false);
  }

  Future<void> _detect(CameraImage img) async {
    final cam = cams[camIdx];
    final rot = InputImageRotationValue.fromRawValue(cam.sensorOrientation) ??
        InputImageRotation.rotation0deg;
    final fmt = InputImageFormatValue.fromRawValue(img.format.raw);
    if (fmt == null || img.planes.length != 1) return;
    final plane = img.planes.first;

    final input = InputImage.fromBytes(
      bytes: plane.bytes,
      metadata: InputImageMetadata(
        size: Size(img.width.toDouble(), img.height.toDouble()),
        rotation: rot,
        format: fmt,
        bytesPerRow: plane.bytesPerRow,
      ),
    );

    final faces = await detector.processImage(input);
    final sideways = rot == InputImageRotation.rotation90deg ||
        rot == InputImageRotation.rotation270deg;
    final upright = sideways
        ? Size(img.height.toDouble(), img.width.toDouble())
        : Size(img.width.toDouble(), img.height.toDouble());

    if (!mounted) return;
    lastFaces = faces;
    imgSize = upright;
    if (faces.isEmpty) {
      setState(() => faceBox = null);
      return;
    }

    // Mantém a pessoa escolhida; se ela sumir, pega o maior rosto.
    faces.sort((a, b) => (b.boundingBox.width * b.boundingBox.height)
        .compareTo(a.boundingBox.width * a.boundingBox.height));
    var f = faces.first;
    if (trackId != null) {
      final same = faces.where((x) => x.trackingId == trackId);
      if (same.isNotEmpty) f = same.first;
    }
    trackId = f.trackingId;

    final b = f.boundingBox;
    final nx = (b.center.dx / upright.width) * 2 - 1;
    final ny = (b.center.dy / upright.height) * 2 - 1;
    tracker.onFace(nx, ny);

    setState(() => faceBox = b);
  }

  /// Tocar num rosto da tela escolhe quem seguir.
  void _onPreviewTap(TapUpDetails d, Size previewSize) {
    final s = imgSize;
    if (s == null || lastFaces.isEmpty) return;
    var x = d.localPosition.dx;
    if (_isFront) x = previewSize.width - x;
    final p = Offset(x * s.width / previewSize.width,
        d.localPosition.dy * s.height / previewSize.height);
    for (final f in lastFaces) {
      if (f.boundingBox.inflate(40).contains(p)) {
        HapticFeedback.mediumImpact();
        setState(() {
          trackId = f.trackingId;
          if (trackMode == TrackMode.off) {
            trackMode = TrackMode.vlog;
            tracker.profile = vlogProfile;
          }
        });
        _toast('Seguindo esta pessoa');
        return;
      }
    }
  }

  // ---------------- Envio pro gimbal ----------------

  void _onTick() {
    final now = DateTime.now();
    final dt = now.difference(lastTick).inMicroseconds / 1e6;
    lastTick = now;
    if (!gimbal.connected) return;

    var px = 0.0, py = 0.0;
    if (tracking) {
      tracker.step(dt);
      px = tracker.vx;
      py = tracker.vy;
      if (_isFront) px = -px; // a câmera frontal olha pro outro lado
    }
    if (invPan) px = -px;
    if (invTilt) py = -py;

    final neutral = px.abs() < 0.01 && py.abs() < 0.01;
    if (neutral) {
      if (idleSends >= 3) return; // "parado" 3 vezes, como o app original
      idleSends++;
    } else {
      idleSends = 0;
    }
    gimbal.sendSpeed(128 + (px * 127).round(), 128 + (py * 127).round());
  }

  void _cycleTrack() {
    HapticFeedback.selectionClick();
    setState(() {
      trackMode = TrackMode.values[(trackMode.index + 1) % TrackMode.values.length];
      tracker.profile = trackMode == TrackMode.esporte ? esporteProfile : vlogProfile;
      trackId = null;
      faceBox = null;
      tracker.reset();
      idleSends = 0;
    });
  }

  // ---------------- Captura ----------------

  Future<void> _shutter() async {
    if (capturing || countdown != null) return;
    if (recording) {
      await _stopRecording();
      return;
    }
    if (timerSec > 0) {
      for (var i = timerSec; i > 0; i--) {
        if (!mounted) return;
        setState(() => countdown = i);
        HapticFeedback.lightImpact();
        await Future.delayed(const Duration(seconds: 1));
      }
      if (mounted) setState(() => countdown = null);
    }
    if (mode == CaptureMode.foto) {
      await _takePhoto();
    } else {
      await _startRecording();
    }
  }

  Future<void> _ensureGallery() async {
    if (!await Gal.hasAccess()) await Gal.requestAccess();
  }

  Future<void> _takePhoto() async {
    final c = ctrl;
    if (c == null) return;
    capturing = true;
    HapticFeedback.mediumImpact();
    try {
      await _ensureGallery();
      final f = await c.takePicture();
      await Gal.putImage(f.path, album: 'Gimbal');
      setState(() {
        lastPath = f.path;
        lastIsVideo = false;
      });
    } catch (e) {
      _toast('Erro na foto: $e');
    } finally {
      capturing = false;
    }
  }

  Future<void> _startRecording() async {
    final c = ctrl;
    if (c == null) return;
    capturing = true;
    try {
      await _ensureGallery();
      await c.stopImageStream();
      await c.startVideoRecording(onAvailable: _onImage);
      HapticFeedback.heavyImpact();
      recStart = DateTime.now();
      recElapsed = Duration.zero;
      recTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
        if (recStart != null && mounted) {
          setState(() => recElapsed = DateTime.now().difference(recStart!));
        }
      });
      setState(() => recording = true);
    } catch (e) {
      _toast('Erro ao gravar: $e');
    } finally {
      capturing = false;
    }
  }

  Future<void> _stopRecording() async {
    final c = ctrl;
    if (c == null) return;
    capturing = true;
    try {
      final file = await c.stopVideoRecording();
      recTimer?.cancel();
      recStart = null;
      HapticFeedback.heavyImpact();
      setState(() => recording = false);
      await Gal.putVideo(file.path, album: 'Gimbal');
      setState(() {
        lastPath = file.path;
        lastIsVideo = true;
      });
      _toast('Vídeo salvo na Galeria (álbum Gimbal)');
      await c.startImageStream(_onImage);
    } catch (e) {
      _toast('Erro ao salvar: $e');
    } finally {
      capturing = false;
    }
  }

  Future<void> _openLast() async {
    final p = lastPath;
    if (p == null) {
      _toast('Nada capturado ainda. Os arquivos ficam no álbum Gimbal da Galeria.');
      return;
    }
    await OpenFilex.open(p);
  }

  // ---------------- Interface ----------------

  void _toast(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(m),
      duration: const Duration(seconds: 2),
      behavior: SnackBarBehavior.floating,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 220),
    ));
  }

  Future<void> _savePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('invPan', invPan);
    await prefs.setBool('invTilt', invTilt);
    await prefs.setBool('grid', showGrid);
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return d.inHours > 0 ? '${d.inHours}:$m:$s' : '$m:$s';
  }

  void _openSettings() {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: Icon(
                  gimbal.connected ? Icons.bluetooth_connected : Icons.bluetooth_disabled,
                  color: gimbal.connected ? Colors.greenAccent : null,
                ),
                title: Text(gimbal.connected ? gimbal.name : 'Gimbal'),
                subtitle: Text(gimbal.status),
              ),
              SwitchListTile(
                title: const Text('Grade de enquadramento'),
                value: showGrid,
                onChanged: (v) {
                  setSheet(() => showGrid = v);
                  setState(() {});
                  _savePrefs();
                },
              ),
              SwitchListTile(
                title: const Text('Inverter giro (esquerda/direita)'),
                value: invPan,
                onChanged: (v) {
                  setSheet(() => invPan = v);
                  setState(() {});
                  _savePrefs();
                },
              ),
              SwitchListTile(
                title: const Text('Inverter inclinação (cima/baixo)'),
                value: invTilt,
                onChanged: (v) {
                  setSheet(() => invTilt = v);
                  setState(() {});
                  _savePrefs();
                },
              ),
              ListTile(
                leading: const Icon(Icons.bluetooth_searching),
                title: const Text('Conectar de novo'),
                onTap: () {
                  Navigator.pop(ctx);
                  gimbal.autoConnect();
                },
              ),
              ListTile(
                leading: const Icon(Icons.link_off),
                title: const Text('Esquecer este gimbal'),
                onTap: () {
                  Navigator.pop(ctx);
                  gimbal.forget();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = ctrl;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // Prévia da câmera
          Center(
            child: (c == null || !c.value.isInitialized)
                ? const CircularProgressIndicator(color: _amarelo)
                : CameraPreview(
                    c,
                    child: LayoutBuilder(
                      builder: (ctx, box) => GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTapUp: (d) => _onPreviewTap(d, box.biggest),
                        child: CustomPaint(
                          size: box.biggest,
                          painter: OverlayPainter(
                            box: tracking ? faceBox : null,
                            imageSize: imgSize,
                            mirror: _isFront,
                            grid: showGrid,
                          ),
                        ),
                      ),
                    ),
                  ),
          ),

          // Contagem do timer
          if (countdown != null)
            Center(
              child: Text(
                '$countdown',
                style: const TextStyle(
                  fontSize: 140,
                  fontWeight: FontWeight.w300,
                  color: Colors.white,
                  shadows: [Shadow(blurRadius: 12, color: Colors.black54)],
                ),
              ),
            ),

          // Barra de cima
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Row(
                children: [
                  _GimbalChip(gimbal: gimbal),
                  const Spacer(),
                  if (recording)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: Colors.red,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(_fmt(recElapsed),
                          style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontFeatures: [FontFeature.tabularFigures()])),
                    )
                  else ...[
                    _TopButton(
                      icon: timerSec == 0 ? Icons.timer_off_outlined : Icons.timer_outlined,
                      label: timerSec == 0 ? null : '${timerSec}s',
                      onTap: () {
                        HapticFeedback.selectionClick();
                        setState(() => timerSec = timerSec == 0 ? 3 : (timerSec == 3 ? 10 : 0));
                      },
                    ),
                    _TopButton(
                      icon: Icons.hd_outlined,
                      label: _resNames[resIdx],
                      onTap: _cycleResolution,
                    ),
                    _TopButton(
                      icon: Icons.settings_outlined,
                      onTap: _openSettings,
                    ),
                  ],
                ],
              ),
            ),
          ),

          // Parte de baixo
          Align(
            alignment: Alignment.bottomCenter,
            child: Container(
              color: Colors.black54,
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 18),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _ZoomBar(
                        min: minZoom,
                        max: maxZoom,
                        value: zoom,
                        onSelect: _setZoom,
                      ),
                      const SizedBox(height: 10),
                      if (!recording)
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            _ModeTab(
                              label: 'FOTO',
                              selected: mode == CaptureMode.foto,
                              onTap: () => setState(() => mode = CaptureMode.foto),
                            ),
                            const SizedBox(width: 24),
                            _ModeTab(
                              label: 'VÍDEO',
                              selected: mode == CaptureMode.video,
                              onTap: () => setState(() => mode = CaptureMode.video),
                            ),
                          ],
                        ),
                      const SizedBox(height: 14),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          _GalleryButton(
                            path: lastPath,
                            isVideo: lastIsVideo,
                            onTap: _openLast,
                          ),
                          _ShutterButton(
                            video: mode == CaptureMode.video,
                            recording: recording,
                            onTap: _shutter,
                          ),
                          Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _CircleIcon(
                                icon: Icons.cameraswitch_outlined,
                                onTap: _switchCamera,
                              ),
                            ],
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      _TrackSelector(mode: trackMode, onTap: _cycleTrack),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------- Componentes ----------------

class _GimbalChip extends StatelessWidget {
  final Gimbal gimbal;
  const _GimbalChip({required this.gimbal});

  @override
  Widget build(BuildContext context) {
    final ok = gimbal.connected;
    return GestureDetector(
      onTap: ok ? null : gimbal.autoConnect,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: Colors.black45,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: ok ? Colors.greenAccent : Colors.orangeAccent,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              ok ? 'Gimbal' : 'Sem gimbal',
              style: const TextStyle(fontSize: 13),
            ),
          ],
        ),
      ),
    );
  }
}

class _TopButton extends StatelessWidget {
  final IconData icon;
  final String? label;
  final VoidCallback onTap;
  const _TopButton({required this.icon, this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 22),
            if (label != null) ...[
              const SizedBox(width: 3),
              Text(label!, style: const TextStyle(fontSize: 12)),
            ],
          ],
        ),
      ),
    );
  }
}

class _ModeTab extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _ModeTab({required this.label, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () {
        HapticFeedback.selectionClick();
        onTap();
      },
      child: Text(
        label,
        style: TextStyle(
          fontSize: 14,
          letterSpacing: 1.2,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
          color: selected ? _amarelo : Colors.white70,
        ),
      ),
    );
  }
}

class _ShutterButton extends StatelessWidget {
  final bool video;
  final bool recording;
  final VoidCallback onTap;
  const _ShutterButton({required this.video, required this.recording, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 78,
        height: 78,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 4),
        ),
        child: Center(
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            width: recording ? 28 : 60,
            height: recording ? 28 : 60,
            decoration: BoxDecoration(
              color: video ? Colors.red : Colors.white,
              borderRadius: BorderRadius.circular(recording ? 6 : 30),
            ),
          ),
        ),
      ),
    );
  }
}

class _GalleryButton extends StatelessWidget {
  final String? path;
  final bool isVideo;
  final VoidCallback onTap;
  const _GalleryButton({required this.path, required this.isVideo, required this.onTap});

  @override
  Widget build(BuildContext context) {
    Widget inner;
    if (path != null && !isVideo) {
      inner = Image.file(File(path!), fit: BoxFit.cover, width: 52, height: 52);
    } else {
      inner = Icon(
        path != null ? Icons.play_circle_outline : Icons.photo_library_outlined,
        color: Colors.white,
      );
    }
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 52,
        height: 52,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: Colors.white12,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white54, width: 1.5),
        ),
        child: Center(child: inner),
      ),
    );
  }
}

class _CircleIcon extends StatelessWidget {
  final IconData icon;
  final VoidCallback onTap;
  const _CircleIcon({required this.icon, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 52,
        height: 52,
        decoration: const BoxDecoration(shape: BoxShape.circle, color: Colors.white12),
        child: Icon(icon, color: Colors.white),
      ),
    );
  }
}

class _ZoomBar extends StatelessWidget {
  final double min, max, value;
  final ValueChanged<double> onSelect;
  const _ZoomBar({required this.min, required this.max, required this.value, required this.onSelect});

  @override
  Widget build(BuildContext context) {
    final levels = <double>[if (min <= 0.6) 0.5, 1, if (max >= 2) 2, if (max >= 4) 4];
    if (levels.length < 2) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(color: Colors.black38, borderRadius: BorderRadius.circular(20)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final l in levels)
            GestureDetector(
              onTap: () => onSelect(l == 0.5 ? min : l),
              child: Container(
                margin: const EdgeInsets.symmetric(horizontal: 2),
                width: 36,
                height: 36,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: (value - (l == 0.5 ? min : l)).abs() < 0.05 ? Colors.white24 : Colors.transparent,
                ),
                child: Text(
                  l == 0.5 ? '.5' : '${l.toStringAsFixed(0)}x',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: (value - (l == 0.5 ? min : l)).abs() < 0.05 ? _amarelo : Colors.white,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _TrackSelector extends StatelessWidget {
  final TrackMode mode;
  final VoidCallback onTap;
  const _TrackSelector({required this.mode, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final on = mode != TrackMode.off;
    final label = switch (mode) {
      TrackMode.off => 'Seguir: desligado',
      TrackMode.vlog => 'Seguir: Vlog (suave)',
      TrackMode.esporte => 'Seguir: Esporte (rápido)',
    };
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: on ? _amarelo : Colors.white12,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              mode == TrackMode.esporte
                  ? Icons.directions_run
                  : (on ? Icons.face_retouching_natural : Icons.person_off_outlined),
              size: 18,
              color: on ? Colors.black : Colors.white,
            ),
            const SizedBox(width: 6),
            Text(label,
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: on ? Colors.black : Colors.white)),
          ],
        ),
      ),
    );
  }
}

/// Desenha a grade de terços e o quadro em volta da pessoa seguida.
class OverlayPainter extends CustomPainter {
  final Rect? box;
  final Size? imageSize;
  final bool mirror;
  final bool grid;

  OverlayPainter({required this.box, required this.imageSize, required this.mirror, required this.grid});

  @override
  void paint(Canvas canvas, Size size) {
    if (grid) {
      final g = Paint()
        ..color = Colors.white38
        ..strokeWidth = 0.8;
      for (var i = 1; i < 3; i++) {
        final x = size.width * i / 3, y = size.height * i / 3;
        canvas.drawLine(Offset(x, 0), Offset(x, size.height), g);
        canvas.drawLine(Offset(0, y), Offset(size.width, y), g);
      }
    }

    final b = box, s = imageSize;
    if (b == null || s == null) return;
    final sx = size.width / s.width, sy = size.height / s.height;
    var left = b.left * sx, right = b.right * sx;
    if (mirror) {
      final l = size.width - right, r = size.width - left;
      left = l;
      right = r;
    }
    final rect = Rect.fromLTRB(left, b.top * sy, right, b.bottom * sy);
    final p = Paint()
      ..color = _amarelo
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5;
    // cantos em vez de quadrado inteiro
    final c = math.min(rect.width, rect.height) * 0.25;
    void corner(Offset o, double dx, double dy) {
      canvas.drawLine(o, o + Offset(dx, 0), p);
      canvas.drawLine(o, o + Offset(0, dy), p);
    }

    corner(rect.topLeft, c, c);
    corner(rect.topRight, -c, c);
    corner(rect.bottomLeft, c, -c);
    corner(rect.bottomRight, -c, -c);
  }

  @override
  bool shouldRepaint(covariant OverlayPainter old) =>
      old.box != box || old.imageSize != imageSize || old.mirror != mirror || old.grid != grid;
}
