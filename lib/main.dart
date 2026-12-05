import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' show FontFeature;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:google_mlkit_object_detection/google_mlkit_object_detection.dart';
import 'package:google_mlkit_pose_detection/google_mlkit_pose_detection.dart';
import 'package:open_filex/open_filex.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'gimbal.dart';
import 'tracker.dart';
import 'widgets.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
    DeviceOrientation.portraitUp,
  ]);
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
        colorScheme: const ColorScheme.dark(primary: azulBm),
      ),
      home: const CameraScreen(),
    );
  }
}


class CameraScreen extends StatefulWidget {
  const CameraScreen({super.key});

  @override
  State<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen> with WidgetsBindingObserver {
  final gimbal = Gimbal();
  final tracker = Tracker();
  final detector = FaceDetector(
    options: FaceDetectorOptions(
      performanceMode: FaceDetectorMode.fast,
      enableTracking: true,
      minFaceSize: 0.08,
    ),
  );
  final poseDetector = PoseDetector(options: PoseDetectorOptions());
  final objectDetector = ObjectDetector(
    options: ObjectDetectorOptions(
      mode: DetectionMode.stream,
      classifyObjects: false,
      multipleObjects: true,
    ),
  );

  List<CameraDescription> cams = [];
  int camIdx = 0;
  CameraController? ctrl;

  // ajustes
  bool photoMode = false;
  TrackTarget target = TrackTarget.off;
  bool fastMove = false;
  int timerSec = 0;
  bool showGrid = true;
  int resIdx = 1; // 0 HD, 1 Full HD, 2 4K
  int fps = 30;
  static const _presets = [ResolutionPreset.high, ResolutionPreset.veryHigh, ResolutionPreset.ultraHigh];
  static const _resNames = ['HD', 'FHD', '4K'];
  static const _bitrates = [16000000, 35000000, 80000000];
  bool invPan = false;
  bool invTilt = false;

  // exposição, foco e zoom
  double minZoom = 1, maxZoom = 1, zoom = 1;
  double minEv = 0, maxEv = 0, ev = 0;
  bool aeAfLocked = false;
  Offset? focusPt;
  Timer? focusHide;

  // estado
  bool busy = false;
  bool recording = false;
  bool capturing = false;
  int? countdown;
  DateTime? recStart;
  Timer? uiTimer;
  String? lastPath;
  List<double> hist = const [];
  DateTime lastHist = DateTime.fromMillisecondsSinceEpoch(0);

  // tracking
  int? trackId; // rosto ou objeto escolhido
  Rect? mainBox; // o que está sendo seguido
  List<Rect> otherBoxes = [];
  List<(Rect, int?)> candidates = []; // para escolher tocando na tela
  Size? imgSize;

  // diagnóstico
  bool showDebug = true;
  int? rotOffset; // correção de rotação que funcionou (graus)
  int rotTry = 0; // índice da rotação em teste
  int emptyFrames = 0;
  int framesIn = 0, detections = 0;
  String camInfo = '';
  int lastPan = 128, lastTilt = 128;

  Timer? tick;
  DateTime lastTick = DateTime.now();
  int idleSends = 0;

  bool get tracking => target != TrackTarget.off;
  bool get _isFront => cams.isNotEmpty && cams[camIdx].lensDirection == CameraLensDirection.front;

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
    fps = prefs.getInt('fps') ?? 30;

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
    uiTimer?.cancel();
    focusHide?.cancel();
    ctrl?.dispose();
    detector.close();
    poseDetector.close();
    objectDetector.close();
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
    final shutterKey = k == LogicalKeyboardKey.audioVolumeUp ||
        k == LogicalKeyboardKey.audioVolumeDown ||
        k == LogicalKeyboardKey.camera ||
        k == LogicalKeyboardKey.mediaPlayPause;
    if (!shutterKey) return false;
    if (e is KeyDownEvent) _shutter();
    return true;
  }

  // ---------------- Câmera ----------------

  Future<CameraController> _makeController(bool withFps) async {
    final c = CameraController(
      cams[camIdx],
      _presets[resIdx],
      enableAudio: true,
      fps: withFps ? fps : null,
      videoBitrate: _bitrates[resIdx],
      imageFormatGroup: ImageFormatGroup.nv21,
    );
    await c.initialize();
    return c;
  }

  Future<void> _startCamera() async {
    final old = ctrl;
    ctrl = null;
    if (mounted) setState(() {});
    await old?.dispose();

    CameraController c;
    try {
      c = await _makeController(true);
    } catch (_) {
      // esse FPS não é aceito nessa resolução: volta pro automático
      c = await _makeController(false);
      _toast('$fps fps não suportado em ${_resNames[resIdx]}; usando o padrão');
    }
    try {
      minZoom = await c.getMinZoomLevel();
      maxZoom = await c.getMaxZoomLevel();
      zoom = 1.0.clamp(minZoom, maxZoom).toDouble();
      await c.setZoomLevel(zoom);
      minEv = await c.getMinExposureOffset();
      maxEv = await c.getMaxExposureOffset();
      ev = 0;
      aeAfLocked = false;
      await c.startImageStream(_onImage);
      ctrl = c;
    } catch (e) {
      ctrl = c;
      _toast('Erro na câmera: $e');
    }
    if (mounted) setState(() {});
  }

  Future<void> _switchCamera() async {
    if (recording || cams.length < 2) return;
    HapticFeedback.selectionClick();
    camIdx = (camIdx + 1) % cams.length;
    _clearTrack();
    rotOffset = null;
    rotTry = 0;
    await _startCamera();
  }

  Future<void> _savePrefs() async {
    final p = await SharedPreferences.getInstance();
    await p.setBool('invPan', invPan);
    await p.setBool('invTilt', invTilt);
    await p.setBool('grid', showGrid);
    await p.setInt('res', resIdx);
    await p.setInt('fps', fps);
  }

  Future<void> _pickRes() async {
    if (recording) return;
    final r = await pickOption<int>(context, 'Resolução', [0, 1, 2], (i) => _resNames[i], resIdx);
    if (r == null || r == resIdx) return;
    resIdx = r;
    await _savePrefs();
    await _startCamera();
  }

  Future<void> _pickFps() async {
    if (recording) return;
    final r = await pickOption<int>(context, 'Quadros por segundo', [24, 25, 30, 60], (f) => '$f fps', fps);
    if (r == null || r == fps) return;
    fps = r;
    await _savePrefs();
    await _startCamera();
  }

  int _mm(double z) => (26 * z).round();

  Future<void> _pickZoom() async {
    final opts = <double>[if (minZoom <= 0.6) minZoom, 1, if (maxZoom >= 2) 2, if (maxZoom >= 4) 4];
    final r = await pickOption<double>(
        context, 'Lente', opts, (z) => '${_mm(z)}mm (${z < 1 ? '.5' : z.toStringAsFixed(0)}x)', zoom);
    if (r == null) return;
    zoom = r.clamp(minZoom, maxZoom).toDouble();
    try {
      await ctrl?.setZoomLevel(zoom);
    } catch (_) {}
    setState(() {});
  }

  Future<void> _pickTimer() async {
    final r = await pickOption<int>(context, 'Timer', [0, 3, 10], (s) => s == 0 ? 'Desligado' : '$s s', timerSec);
    if (r != null) setState(() => timerSec = r);
  }

  void _evSheet() {
    final top = maxEv > minEv ? maxEv : minEv + 1;
    showModalBottomSheet(
      context: context,
      backgroundColor: painel,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('Exposição  ${ev >= 0 ? '+' : ''}${ev.toStringAsFixed(1)} EV',
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                Slider(
                  min: minEv,
                  max: top,
                  divisions: ((top - minEv) * 3).round().clamp(1, 60).toInt(),
                  value: ev.clamp(minEv, top).toDouble(),
                  onChanged: (v) async {
                    setSheet(() => ev = v);
                    setState(() {});
                    try {
                      await ctrl?.setExposureOffset(v);
                    } catch (_) {}
                  },
                ),
                TextButton(
                  onPressed: () async {
                    setSheet(() => ev = 0);
                    setState(() {});
                    try {
                      await ctrl?.setExposureOffset(0);
                    } catch (_) {}
                  },
                  child: const Text('Zerar'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _toggleLock() async {
    final c = ctrl;
    if (c == null) return;
    HapticFeedback.selectionClick();
    aeAfLocked = !aeAfLocked;
    try {
      await c.setExposureMode(aeAfLocked ? ExposureMode.locked : ExposureMode.auto);
      await c.setFocusMode(aeAfLocked ? FocusMode.locked : FocusMode.auto);
    } catch (_) {}
    if (!aeAfLocked) focusPt = null;
    setState(() {});
    _toast(aeAfLocked ? 'Foco e exposição travados' : 'Foco e exposição automáticos');
  }

  // ---------------- Imagem: histograma e rosto ----------------

  void _onImage(CameraImage img) {
    final now = DateTime.now();
    if (now.difference(lastHist).inMilliseconds > 250) {
      lastHist = now;
      _computeHist(img);
    }
    if (busy || !tracking) return;
    busy = true;
    _detect(img).whenComplete(() => busy = false);
  }

  void _computeHist(CameraImage img) {
    final y = img.planes.first.bytes;
    final n = (img.width * img.height).clamp(0, y.length).toInt();
    const nb = 48;
    final bins = List<double>.filled(nb, 0);
    for (var i = 0; i < n; i += 61) {
      bins[(y[i] * nb) >> 8] += 1;
    }
    var mx = 1.0;
    for (final b in bins) {
      if (b > mx) mx = b;
    }
    if (mounted) setState(() => hist = [for (final b in bins) b / mx]);
  }

  /// Quanto o celular está girado agora (0 em pé, 90/270 deitado).
  int _deviceDeg() {
    final o = ctrl?.value.deviceOrientation ?? DeviceOrientation.portraitUp;
    return switch (o) {
      DeviceOrientation.portraitUp => 0,
      DeviceOrientation.landscapeLeft => 90,
      DeviceOrientation.portraitDown => 180,
      DeviceOrientation.landscapeRight => 270,
    };
  }

  int _rotGuess() {
    final s = cams[camIdx].sensorOrientation;
    final d = _deviceDeg();
    return _isFront ? (s + d) % 360 : (s - d + 360) % 360;
  }

  /// Rotação usada pela IA. Se não achar nada por um tempo, testa as outras sozinha.
  int _rotDeg() {
    final off = rotOffset ?? const [0, 90, 270, 180][rotTry % 4];
    return (_rotGuess() + off) % 360;
  }

  /// Converte YUV de 3 planos em NV21 (o formato que a IA do Android espera).
  Uint8List? _nv21(CameraImage img) {
    if (img.planes.length == 1) return img.planes.first.bytes;
    if (img.planes.length < 3) return null;
    final w = img.width, h = img.height;
    final out = Uint8List(w * h * 3 ~/ 2);
    final yp = img.planes[0];
    var o = 0;
    for (var r = 0; r < h; r++) {
      final start = r * yp.bytesPerRow;
      final end = start + w;
      if (end > yp.bytes.length) break;
      out.setRange(o, o + w, yp.bytes, start);
      o += w;
    }
    o = w * h;
    final u = img.planes[1], v = img.planes[2];
    final ups = u.bytesPerPixel ?? 1, vps = v.bytesPerPixel ?? 1;
    for (var r = 0; r < h ~/ 2; r++) {
      for (var c = 0; c < w ~/ 2; c++) {
        final vi = r * v.bytesPerRow + c * vps;
        final ui = r * u.bytesPerRow + c * ups;
        if (vi >= v.bytes.length || ui >= u.bytes.length) break;
        out[o++] = v.bytes[vi];
        out[o++] = u.bytes[ui];
      }
    }
    return out;
  }

  Future<void> _detect(CameraImage img) async {
    framesIn++;
    camInfo = '${img.width}x${img.height} fmt ${img.format.raw} planos ${img.planes.length}';
    final deg = _rotDeg();
    final rot = InputImageRotationValue.fromRawValue(deg) ?? InputImageRotation.rotation0deg;
    final bytes = _nv21(img);
    if (bytes == null) return;
    final input = InputImage.fromBytes(
      bytes: bytes,
      metadata: InputImageMetadata(
        size: Size(img.width.toDouble(), img.height.toDouble()),
        rotation: rot,
        format: InputImageFormat.nv21,
        bytesPerRow: img.planes.length == 1 ? img.planes.first.bytesPerRow : img.width,
      ),
    );
    final sideways = rot == InputImageRotation.rotation90deg || rot == InputImageRotation.rotation270deg;
    final upright = sideways
        ? Size(img.height.toDouble(), img.width.toDouble())
        : Size(img.width.toDouble(), img.height.toDouble());

    Rect? main;
    var others = <Rect>[];
    var cands = <(Rect, int?)>[];
    Offset? center;

    switch (target) {
      case TrackTarget.off:
        return;
      case TrackTarget.rosto:
        final faces = await detector.processImage(input);
        cands = [for (final f in faces) (f.boundingBox, f.trackingId)];
        final pick = _pick(cands);
        if (pick != null) {
          main = pick.$1;
          trackId = pick.$2;
          others = [for (final c in cands) if (c.$1 != main) c.$1];
        }
      case TrackTarget.grupo:
        final faces = await detector.processImage(input);
        if (faces.isNotEmpty) {
          var u = faces.first.boundingBox;
          for (final f in faces) {
            u = u.expandToInclude(f.boundingBox);
          }
          main = u.inflate(20);
          others = [for (final f in faces) f.boundingBox];
        }
      case TrackTarget.corpo:
        final poses = await poseDetector.processImage(input);
        if (poses.isNotEmpty) {
          final lm = poses.first.landmarks;
          final pts = [
            for (final l in lm.values)
              if (l.likelihood > 0.5) Offset(l.x, l.y)
          ];
          if (pts.length >= 4) {
            var r = Rect.fromPoints(pts.first, pts.first);
            for (final p in pts) {
              r = r.expandToInclude(Rect.fromPoints(p, p));
            }
            main = r;
            // centro do tronco (ombros + quadril) quando aparecem
            final torso = [
              PoseLandmarkType.leftShoulder,
              PoseLandmarkType.rightShoulder,
              PoseLandmarkType.leftHip,
              PoseLandmarkType.rightHip,
            ].map((k) => lm[k]).where((l) => l != null && l.likelihood > 0.5).toList();
            if (torso.length >= 2) {
              final cx = torso.map((l) => l!.x).reduce((a, b) => a + b) / torso.length;
              final cy = torso.map((l) => l!.y).reduce((a, b) => a + b) / torso.length;
              center = Offset(cx, cy);
            }
          }
        }
      case TrackTarget.objeto:
        final objs = await objectDetector.processImage(input);
        cands = [for (final o in objs) (o.boundingBox, o.trackingId)];
        final pick = _pick(cands);
        if (pick != null) {
          main = pick.$1;
          trackId = pick.$2;
          others = [for (final c in cands) if (c.$1 != main) c.$1];
        }
    }

    if (!mounted) return;
    imgSize = upright;
    candidates = cands;
    if (main != null) {
      detections++;
      emptyFrames = 0;
      rotOffset ??= (deg - _rotGuess() + 360) % 360; // achou: guarda a correção
    } else if (rotOffset == null) {
      emptyFrames++;
      if (emptyFrames > 12) {
        emptyFrames = 0;
        rotTry++; // tenta a próxima rotação
      }
    }
    if (main != null) {
      final c = center ?? main.center;
      tracker.onFace((c.dx / upright.width) * 2 - 1, (c.dy / upright.height) * 2 - 1);
    }
    setState(() {
      mainBox = main;
      otherBoxes = others;
    });
  }

  /// Mantém o alvo escolhido; se ele sumir, pega o maior.
  (Rect, int?)? _pick(List<(Rect, int?)> list) {
    if (list.isEmpty) return null;
    if (trackId != null) {
      for (final c in list) {
        if (c.$2 == trackId) return c;
      }
    }
    final sorted = [...list]..sort((a, b) =>
        (b.$1.width * b.$1.height).compareTo(a.$1.width * a.$1.height));
    return sorted.first;
  }

  void _clearTrack() {
    trackId = null;
    mainBox = null;
    otherBoxes = [];
    candidates = [];
    tracker.reset();
    idleSends = 0;
  }

  /// Toque na tela: com o seguir ligado escolhe o rosto; senão, foca e mede a luz ali.
  Future<void> _onPreviewTap(TapUpDetails d, Size size) async {
    final s = imgSize;
    if (tracking && s != null && candidates.isNotEmpty) {
      var x = d.localPosition.dx;
      if (_isFront) x = size.width - x;
      final p = Offset(x * s.width / size.width, d.localPosition.dy * s.height / size.height);
      for (final c in candidates) {
        if (c.$1.inflate(40).contains(p)) {
          HapticFeedback.mediumImpact();
          setState(() => trackId = c.$2);
          _toast(target == TrackTarget.objeto ? 'Seguindo este objeto' : 'Seguindo esta pessoa');
          return;
        }
      }
    }
    final c = ctrl;
    if (c == null) return;
    final pt = Offset(d.localPosition.dx / size.width, d.localPosition.dy / size.height);
    setState(() => focusPt = pt);
    focusHide?.cancel();
    focusHide = Timer(const Duration(seconds: 2), () {
      if (mounted && !aeAfLocked) setState(() => focusPt = null);
    });
    try {
      await c.setFocusPoint(pt);
      await c.setExposurePoint(pt);
    } catch (_) {}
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
      if (_isFront) px = -px;
    }
    if (invPan) px = -px;
    if (invTilt) py = -py;

    final neutral = px.abs() < 0.01 && py.abs() < 0.01;
    if (neutral) {
      if (idleSends >= 3) return;
      idleSends++;
    } else {
      idleSends = 0;
    }
    lastPan = 128 + (px * 127).round();
    lastTilt = 128 + (py * 127).round();
    gimbal.sendSpeed(lastPan, lastTilt);
  }

  void _setTarget(TrackTarget tg, bool fast) {
    HapticFeedback.selectionClick();
    setState(() {
      target = tg;
      fastMove = fast;
      tracker.profile = fast ? esporteProfile : vlogProfile;
      _clearTrack();
    });
    if (tg == TrackTarget.objeto) _toast('Toque no objeto que você quer seguir');
  }

  void _openTrackSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: painel,
      builder: (ctx) => TrackSheet(
        target: target,
        fast: fastMove,
        onChanged: (tg, fast) => _setTarget(tg, fast),
      ),
    );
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
    if (photoMode) {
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
      lastPath = f.path;
      _toast('Foto salva');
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
      uiTimer = Timer.periodic(const Duration(milliseconds: 40), (_) {
        if (mounted) setState(() {});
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
      uiTimer?.cancel();
      recStart = null;
      HapticFeedback.heavyImpact();
      setState(() => recording = false);
      await Gal.putVideo(file.path, album: 'Gimbal');
      lastPath = file.path;
      _toast('Vídeo salvo na Galeria (álbum Gimbal)');
      await c.startImageStream(_onImage);
    } catch (e) {
      _toast('Erro ao salvar: $e');
    } finally {
      capturing = false;
    }
  }

  Future<void> _openMedia() async {
    final p = lastPath;
    if (p == null) {
      _toast('Seus vídeos e fotos ficam no álbum Gimbal da Galeria');
      return;
    }
    await OpenFilex.open(p);
  }

  String _timecode() {
    final st = recStart;
    if (st == null) return '00:00:00:00';
    final ms = DateTime.now().difference(st).inMilliseconds;
    final h = ms ~/ 3600000, m = (ms ~/ 60000) % 60, s = (ms ~/ 1000) % 60;
    final f = ((ms % 1000) * fps) ~/ 1000;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(h)}:${two(m)}:${two(s)}:${two(f)}';
  }

  void _toast(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(m),
      duration: const Duration(seconds: 2),
      behavior: SnackBarBehavior.floating,
      width: 360,
    ));
  }

  void _openSettings() {
    showModalBottomSheet(
      context: context,
      backgroundColor: painel,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: SingleChildScrollView(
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
                  title: const Text('Painel de diagnóstico'),
                  value: showDebug,
                  onChanged: (v) {
                    setSheet(() => showDebug = v);
                    setState(() {});
                  },
                ),
                SwitchListTile(
                  title: const Text('Modo foto (em vez de vídeo)'),
                  value: photoMode,
                  onChanged: (v) {
                    setSheet(() => photoMode = v);
                    setState(() {});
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
      ),
    );
  }

  // ---------------- Tela ----------------

  Widget _preview() {
    final c = ctrl;
    if (c == null || !c.value.isInitialized) {
      return const Center(child: CircularProgressIndicator(color: azulBm));
    }
    return Center(
      child: CameraPreview(
        c,
        child: LayoutBuilder(
          builder: (ctx, box) => GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (d) => _onPreviewTap(d, box.biggest),
            child: CustomPaint(
              size: box.biggest,
              painter: OverlayPainter(
                box: tracking ? mainBox : null,
                others: tracking ? otherBoxes : const [],
                imageSize: imgSize,
                mirror: _isFront,
                grid: showGrid,
                focus: focusPt,
                locked: aeAfLocked,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _timecodeText(double size) => FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          _timecode(),
          style: TextStyle(
            fontSize: size,
            fontWeight: FontWeight.w500,
            color: recording ? Colors.redAccent : Colors.white,
            fontFeatures: const [FontFeature.tabularFigures()],
            shadows: const [Shadow(blurRadius: 6, color: Colors.black87)],
          ),
        ),
      );

  List<Widget> _statsLeft() => [
        TopStat(label: 'LENTE', value: '${_mm(zoom)}mm', onTap: _pickZoom),
        TopStat(label: 'FPS', value: '$fps', onTap: _pickFps),
        const TopStat(label: 'OBTUR.', value: 'AUTO', dim: true),
        TopStat(label: 'EXP', value: '${ev >= 0 ? '+' : ''}${ev.toStringAsFixed(1)}', onTap: _evSheet),
      ];

  List<Widget> _statsRight() => [
        const TopStat(label: 'ISO', value: 'AUTO', dim: true),
        const TopStat(label: 'WB', value: 'AUTO', dim: true),
        TopStat(label: 'TIMER', value: timerSec == 0 ? '—' : '${timerSec}s', onTap: _pickTimer),
        const SizedBox(width: 6),
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: ResBadge(res: _resNames[resIdx], onTap: _pickRes),
        ),
      ];

  Widget _debugPanel() => Container(
        padding: const EdgeInsets.all(8),
        color: Colors.black54,
        child: Text(
          'Imagem: $camInfo\n'
          'Quadros analisados: $framesIn   achados: $detections\n'
          'Rotação IA: ${_rotDeg()}° ${rotOffset != null ? '(ok)' : '(testando)'}\n'
          'Gimbal: ${gimbal.connected ? 'conectado' : 'desconectado'}  '
          'envio pan $lastPan  tilt $lastTilt\n'
          'Rastreio: ${trackTargetName(target)}',
          style: const TextStyle(fontSize: 11, fontFamily: 'monospace', color: Colors.greenAccent),
        ),
      );

  Widget _countdown() => Center(
        child: Text('$countdown',
            style: const TextStyle(
                fontSize: 130,
                fontWeight: FontWeight.w300,
                shadows: [Shadow(blurRadius: 12, color: Colors.black54)])),
      );

  Widget _histCard(double w) => InfoCard(
        title: 'Histograma',
        width: w,
        child: SizedBox(
          height: 40,
          width: double.infinity,
          child: CustomPaint(painter: HistogramPainter(hist)),
        ),
      );

  Widget _gimbalCard(double w) => InfoCard(
        title: 'Gimbal',
        width: w,
        onTap: gimbal.connected ? null : gimbal.autoConnect,
        child: Row(
          children: [
            Icon(Icons.control_camera,
                color: gimbal.connected ? Colors.greenAccent : Colors.orangeAccent),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                gimbal.connected
                    ? (gimbal.yaw != null ? 'Conectado  ${gimbal.yaw!.toStringAsFixed(0)}°' : 'Conectado')
                    : gimbal.status,
                style: TextStyle(fontSize: gimbal.connected ? 14 : 11, fontWeight: FontWeight.w600),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      );

  Widget _trackCard(double w) {
    final label = tracking ? '${trackTargetName(target)} · ${fastMove ? 'rápido' : 'suave'}' : 'Desligado';
    return InfoCard(
      title: 'Rastreio de IA',
      width: w,
      onTap: _openTrackSheet,
      child: Row(
        children: [
          Icon(trackTargetIcon(target), color: tracking ? amarelo : Colors.white70),
          const SizedBox(width: 8),
          Expanded(
            child: Text(label,
                style: TextStyle(
                    fontSize: 14, fontWeight: FontWeight.w600, color: tracking ? amarelo : Colors.white)),
          ),
        ],
      ),
    );
  }

  List<Widget> _controls() => [
        SideIcon(
          icon: Icons.crop_free,
          active: showGrid,
          onTap: () {
            setState(() => showGrid = !showGrid);
            _savePrefs();
          },
        ),
        SideIcon(icon: Icons.center_focus_weak, tag: aeAfLocked ? 'L' : 'A', active: aeAfLocked, onTap: _toggleLock),
        SideIcon(icon: Icons.exposure, active: ev != 0, onTap: _evSheet),
        RecButton(recording: recording, photo: photoMode, onTap: _shutter),
        SideIcon(
          icon: trackTargetIcon(target),
          tag: tracking ? (fastMove ? 'R' : 'S') : null,
          active: tracking,
          onTap: _openTrackSheet,
        ),
        SideIcon(icon: Icons.flip_camera_android_outlined, onTap: _switchCamera),
      ];

  List<Widget> _navItems() => [
        NavItem(icon: Icons.videocam_outlined, label: 'Câmera', selected: true, onTap: () {}),
        NavItem(icon: Icons.video_library_outlined, label: 'Mídias', onTap: _openMedia),
        NavItem(icon: Icons.settings_outlined, label: 'Ajustes', onTap: _openSettings),
      ];

  @override
  Widget build(BuildContext context) {
    final landscape = MediaQuery.of(context).orientation == Orientation.landscape;
    return Scaffold(
      backgroundColor: Colors.black,
      body: landscape ? _buildLandscape() : _buildPortrait(),
    );
  }

  /// Horizontal (estilo Blackmagic): imagem à esquerda, controles e menu à direita.
  Widget _buildLandscape() {
    return Row(
      children: [
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              _preview(),
              Positioned(
                left: 8,
                right: 8,
                top: 6,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ..._statsLeft(),
                    Expanded(child: Center(child: _timecodeText(36))),
                    ..._statsRight(),
                  ],
                ),
              ),
              if (showDebug) Positioned(left: 12, top: 70, child: _debugPanel()),
              if (countdown != null) _countdown(),
              Positioned(
                left: 10,
                right: 10,
                bottom: 10,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    _histCard(190),
                    const Spacer(),
                    _gimbalCard(170),
                    const Spacer(),
                    _trackCard(190),
                  ],
                ),
              ),
            ],
          ),
        ),
        Container(
          width: 96,
          color: Colors.black,
          child: SafeArea(
            left: false,
            child: Column(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: _controls()),
          ),
        ),
        Container(
          width: 100,
          color: painel,
          child: SafeArea(
            left: false,
            child: Column(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: _navItems()),
          ),
        ),
      ],
    );
  }

  /// Vertical (Reels/TikTok): parâmetros em cima, imagem no meio, controles embaixo.
  Widget _buildPortrait() {
    return Column(
      children: [
        Container(
          color: Colors.black,
          child: SafeArea(
            bottom: false,
            child: Column(
              children: [
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [..._statsLeft(), ..._statsRight()],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: _timecodeText(30),
                ),
              ],
            ),
          ),
        ),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              _preview(),
              if (showDebug) Positioned(left: 8, top: 8, child: _debugPanel()),
              if (countdown != null) _countdown(),
              Positioned(
                left: 8,
                right: 8,
                bottom: 8,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(child: _gimbalCard(double.infinity)),
                    const SizedBox(width: 8),
                    Expanded(child: _trackCard(double.infinity)),
                  ],
                ),
              ),
            ],
          ),
        ),
        Container(
          color: Colors.black,
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: _controls()),
        ),
        Container(
          color: painel,
          child: SafeArea(
            top: false,
            child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: _navItems()),
          ),
        ),
      ],
    );
  }
}
