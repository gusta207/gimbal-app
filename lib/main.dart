import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PlatformDispatcher;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:google_mlkit_object_detection/google_mlkit_object_detection.dart';
import 'package:google_mlkit_pose_detection/google_mlkit_pose_detection.dart';
import 'package:open_filex/open_filex.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'gimbal.dart';
import 'tracker.dart';
import 'aim.dart';
import 'boxtrack.dart';
import 'calibration.dart';
import 'dji.dart';
import 'sweep.dart';
import 'log.dart';
import 'widgets.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await AppLog.init();
  // qualquer erro inesperado vai para o registro
  FlutterError.onError = (d) {
    AppLog.add('ERRO', '${d.exceptionAsString()}\n${(d.stack ?? StackTrace.empty).toString().split('\n').take(6).join('\n')}');
    FlutterError.presentError(d);
  };
  PlatformDispatcher.instance.onError = (e, st) {
    AppLog.add('ERRO', '$e\n${st.toString().split('\n').take(6).join('\n')}');
    return true;
  };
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
  late final aim = AimTracker(gimbal); // rastreio por mira (precisa de calibração)
  bool _aimWarned = false;
  final detector = FaceDetector(
    options: FaceDetectorOptions(
      performanceMode: FaceDetectorMode.fast,
      enableTracking: true,
      minFaceSize: 0.06, // acha rosto menor (pessoa mais longe) sem deixar a IA lenta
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

  // tracking
  final boxTrack = BoxTracker(); // modo Objeto: segue o quadrado desenhado
  Rect? _pendingBox; // quadrado recém-desenhado (0..1 na imagem em pé), espera o próximo quadro
  Rect? _drawRect; // quadrado sendo desenhado com o dedo (tela)
  Offset? _dragStart;
  int _odSkip = 0;
  int? trackId; // rosto ou objeto escolhido
  Rect? mainBox; // o que está sendo seguido
  List<Rect> otherBoxes = [];
  List<(Rect, int?)> candidates = []; // para escolher tocando na tela
  Size? imgSize;

  // diagnóstico
  bool showDebug = false;
  String? _panel; // painel aberto: 'pro', 'mais', 'rastreio', 'gimbal'
  bool get proOpen => _panel == 'pro';
  bool cleanMode = false; // tela limpa: só o disparador
  bool torch = false; // lanterna
  bool showLevel = true; // nível do horizonte
  bool sweepMode = false; // modo "Varredura" no seletor
  bool proManual = false;
  int? rotOffset; // correção de rotação que funcionou (graus)
  int rotTry = 0; // índice da rotação em teste
  int emptyFrames = 0;
  // Rosto perdido (de lado, de costas, longe): segue a cabeça pelo corpo até achar de novo
  DateTime? _faceMissSince;
  bool _bodyFallback = false;
  int framesIn = 0, detections = 0;
  String camInfo = '';
  int lastPan = 128, lastTilt = 128;

  Timer? tick;
  bool _starting = false; // câmera sendo aberta
  bool calibrating = false;
  SweepRun? sweep; // varredura em andamento
  final sweepCfg = SweepConfig();
  bool _sweepLocked = false, _sweepRecording = false;
  int _sweepUi = 0;
  double? _roll0; // rolagem no começo do rastreio (para a trava de segurança)
  Calib calib = Calib();
  bool _loggedFormat = false;
  int _lastDeviceDeg = -1;
  int _lastStalls = 0;
  int _secFrames = 0, _secHits = 0, _latSum = 0, _latN = 0;
  DateTime _lastSummary = DateTime.now();
  DateTime _lastKey = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime lastTick = DateTime.now();
  int idleSends = 0;

  bool get tracking => target != TrackTarget.off;
  bool get _isFront => cams.isNotEmpty && cams[camIdx].lensDirection == CameraLensDirection.front;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    gimbal.addListener(_refresh);
    gimbal.onButton = _onGimbalButton;
    _keys.setMethodCallHandler((call) async {
      if (call.method != 'key') return;
      final a = (call.arguments as Map?) ?? const {};
      AppLog.add('BOTAO', 'Tecla ${a['code']} (${a['device']})');
      if (mounted) _buttonShutter('tecla');
    });
    HardwareKeyboard.instance.addHandler(_onKey);
    _startLevel();
    _init();
  }

  // Nível pelo sensor do próprio celular: o do gimbal muda de referência quando
  // ele gira o celular para a horizontal (marcava ~7° com a imagem reta).
  StreamSubscription<AccelerometerEvent>? _accSub;
  double? _phoneRoll;
  DateTime _levelPaint = DateTime(0);

  void _startLevel() {
    try {
      _accSub = accelerometerEventStream(samplingPeriod: SensorInterval.uiInterval).listen((e) {
        if (math.sqrt(e.x * e.x + e.y * e.y) < 3) {
          _phoneRoll = null; // apontado muito para cima/baixo: sem leitura confiável
          return;
        }
        final g = math.atan2(e.x, e.y) * 180 / math.pi;
        final r = -(g - (g / 90).round() * 90); // desvio do retrato/paisagem mais próximo
        final prev = _phoneRoll;
        _phoneRoll = prev == null ? r : prev * 0.8 + r * 0.2;
        final now = DateTime.now();
        if (mounted && now.difference(_levelPaint).inMilliseconds > 120) {
          _levelPaint = now;
          setState(() {});
        }
      }, onError: (_) {});
    } catch (_) {}
  }

  static const _keys = MethodChannel('gimbal/keys');
  DateTime _lastBtnShot = DateTime(0);

  /// Disparo por botão físico. O botão do gimbal pode chegar duas vezes
  /// (pelo Bluetooth do app e como tecla de volume): ignora repetição em 1 s.
  void _buttonShutter(String src) {
    final now = DateTime.now();
    if (now.difference(_lastBtnShot).inMilliseconds < 1000) {
      AppLog.add('BOTAO', 'Disparo repetido ignorado ($src)');
      return;
    }
    _lastBtnShot = now;
    _shutter();
  }

  /// Botões físicos do gimbal (chegam pelo estado, não como tecla).
  void _onGimbalButton(String b, int v) {
    AppLog.add('BOTAO', 'Gimbal: $b $v');
    if (!mounted) return;
    if (b == 'gravar') {
      _buttonShutter('gimbal');
    } else if (b == 'gatilho') {
      // M01 (teste v0.38): ao apertar manda 15 (gatilho pressionado — o próprio
      // gimbal trava enquanto segura) e, ao soltar, 1/2/3 = número de toques
      if (v == 15) return;
      if (v == 2) {
        _recenter(); // 2 toques: centraliza
      } else if (v == 3) {
        // 3 toques: o próprio gimbal faz o efeito "Spin" e grava sozinho
        // (manda a tecla de gravar no começo e no fim) — o app só avisa
        _toast('Efeito de giro do gimbal');
      } else {
        // 1 toque: liga/desliga o rastreio de rosto
        final on = !tracking;
        _setTarget(on ? TrackTarget.rosto : TrackTarget.off, fastMove);
        _toast(on ? 'Rastreio de rosto ligado' : 'Rastreio desligado');
      }
    }
  }

  int? _lastDir;
  Timer? _wheelTimer;

  /// Roda do gimbal = zoom (como no app original): enquanto gira, aproxima/afasta.
  void _wheelZoom() {
    if (gimbal.wheel == 0 || _wheelTimer != null) return;
    _wheelTimer = Timer.periodic(const Duration(milliseconds: 60), (t) {
      final w = gimbal.wheel;
      if (w == 0 || !mounted || ctrl == null) {
        t.cancel();
        _wheelTimer = null;
        return;
      }
      final hi = maxZoom.clamp(minZoom, 10).toDouble();
      final z = (zoom * (1 + w * 0.004)).clamp(minZoom, hi).toDouble();
      if ((z - zoom).abs() > 0.004) _setZoom(z);
    });
  }

  void _refresh() {
    _wheelZoom();
    // o gimbal gira o celular (botão M 2x ou "Girar celular"): a tela acompanha,
    // mesmo com a rotação automática do Android desligada
    final d = gimbal.direction;
    if (d != null && d != _lastDir) {
      final first = _lastDir == null;
      _lastDir = d;
      if (!first) AppLog.add('GIMBAL', 'Celular ${d == 0 ? 'na horizontal' : 'na vertical'}');
      SystemChrome.setPreferredOrientations(d == 0
          ? [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
          : [DeviceOrientation.portraitUp]);
    }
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
    showLevel = prefs.getBool('level') ?? true;
    resIdx = prefs.getInt('res') ?? 1;
    fps = prefs.getInt('fps') ?? 30;
    calib = await Calib.load();
    tracker.applyCalib(calib);
    aim.calib = calib;
    AppLog.add('CALIB', calib.valid ? 'Usando calibração: $calib' : 'Sem calibração (valores padrão)');

    // o gimbal e o envio de comandos começam mesmo se a câmera falhar
    tick = Timer.periodic(const Duration(milliseconds: 60), (_) => _onTick());
    gimbal.autoConnect();

    try {
      cams = await availableCameras();
    } catch (_) {
      cams = [];
    }
    if (cams.isEmpty) {
      _toast('Nenhuma câmera disponível. Verifique a permissão de câmera.');
      return;
    }
    final back = cams.indexWhere((c) => c.lensDirection == CameraLensDirection.back);
    camIdx = back >= 0 ? back : 0;
    await _startCamera();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_onKey);
    _accSub?.cancel();
    _wheelTimer?.cancel();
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
    AppLog.add('APP', 'Estado: ${state.name}');
    if (state == AppLifecycleState.paused) AppLog.save();
    final c = ctrl;
    if (state == AppLifecycleState.inactive) {
      if (c != null && !recording) {
        ctrl = null;
        c.dispose();
      }
    } else if (state == AppLifecycleState.resumed) {
      if (ctrl == null && cams.isNotEmpty && !_starting) _startCamera();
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
    if (e is KeyDownEvent) AppLog.add('BOTAO', 'Tecla ${k.keyLabel.isEmpty ? k.debugName : k.keyLabel}');
    if (e is KeyDownEvent) {
      final now = DateTime.now();
      if (now.difference(_lastKey).inMilliseconds > 600) {
        _lastKey = now;
        _shutter();
      }
    }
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
    if (_starting || cams.isEmpty) return;
    _starting = true;
    try {
      await _startCameraInner();
    } finally {
      _starting = false;
    }
  }

  Future<void> _startCameraInner() async {
    final old = ctrl;
    ctrl = null;
    if (mounted) setState(() {});
    try {
      await old?.dispose();
    } catch (_) {}

    CameraController c;
    AppLog.add('CAMERA', 'Abrindo ${_isFront ? 'frontal' : 'traseira'} (sensor ${cams[camIdx].sensorOrientation}°), '
        '${_resNames[resIdx]} $fps fps');
    try {
      c = await _makeController(true);
    } catch (e) {
      AppLog.add('CAMERA', 'Recusou $fps fps: $e');
      // esse FPS não é aceito nessa resolução: volta pro automático
      try {
        c = await _makeController(false);
        _toast('$fps fps não suportado em ${_resNames[resIdx]}; usando o padrão');
      } catch (e) {
        _toast('Não consegui abrir a câmera: $e');
        if (mounted) setState(() {});
        return;
      }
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
      AppLog.add('CAMERA', 'Pronta: prévia ${c.value.previewSize?.width.toInt()}x${c.value.previewSize?.height.toInt()}, zoom $minZoom–$maxZoom, EV $minEv–$maxEv');
      _loggedFormat = false;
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
    torch = false;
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
    await p.setBool('level', showLevel);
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

  int _mm(double z) => (26 * z).round();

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
    if (busy || !tracking) return;
    busy = true;
    _detect(img, DateTime.now()).catchError((Object e, StackTrace st) {
      AppLog.throttled('detErr', const Duration(seconds: 5), 'ERRO',
          'IA: $e\n${st.toString().split('\n').take(3).join('\n')}');
    }).whenComplete(() => busy = false);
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

  Future<void> _detect(CameraImage img, DateTime frameTime) async {
    framesIn++;
    camInfo = '${img.width}x${img.height} fmt ${img.format.raw} planos ${img.planes.length}';
    _secFrames++;
    if (!_loggedFormat) {
      _loggedFormat = true;
      AppLog.add('IA', 'Imagem $camInfo, bytesPerRow ${img.planes.first.bytesPerRow}');
    }
    final dd = _deviceDeg();
    if (dd != _lastDeviceDeg) {
      _lastDeviceDeg = dd;
      AppLog.add('IA', 'Celular girado ${dd}° → rotação da IA ${_rotDeg()}°');
    }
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

    final forTarget = target;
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
          _faceMissSince = null;
          if (_bodyFallback) {
            _bodyFallback = false;
            AppLog.add('RASTREIO', 'Rosto achado de novo');
          }
        } else {
          final now = DateTime.now();
          _faceMissSince ??= now;
          // sem rosto há 0,3 s: procura a pessoa pelo corpo e mira na cabeça
          if (now.difference(_faceMissSince!).inMilliseconds > 300) {
            final poses = await poseDetector.processImage(input);
            final head = poses.isEmpty ? null : _headFromPose(poses.first);
            if (head != null) {
              main = head.$1;
              center = head.$2;
              if (!_bodyFallback) {
                _bodyFallback = true;
                AppLog.add('RASTREIO', 'Rosto perdido: seguindo pelo corpo');
              }
            }
          }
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
            final sh = [PoseLandmarkType.leftShoulder, PoseLandmarkType.rightShoulder]
                .map((k) => lm[k])
                .where((l) => l != null && l.likelihood > 0.5)
                .toList();
            final nose = lm[PoseLandmarkType.nose];
            if (sh.isNotEmpty) {
              // mira entre o rosto e os ombros: enquadra a pessoa sem cortar a cabeça
              final sx = sh.map((l) => l!.x).reduce((a, b) => a + b) / sh.length;
              final sy = sh.map((l) => l!.y).reduce((a, b) => a + b) / sh.length;
              center = (nose != null && nose.likelihood > 0.5)
                  ? Offset((sx + nose.x) / 2, (sy + nose.y) / 2)
                  : Offset(sx, sy);
            } else if (torso.length >= 2) {
              final cx = torso.map((l) => l!.x).reduce((a, b) => a + b) / torso.length;
              final cy = torso.map((l) => l!.y).reduce((a, b) => a + b) / torso.length;
              center = Offset(cx, cy);
            }
          }
        }
      case TrackTarget.objeto:
        final w = img.width, h = img.height;
        final stride = img.planes.length == 1 ? img.planes.first.bytesPerRow : w;
        final wd = w.toDouble(), hd = h.toDouble();
        final pend = _pendingBox;
        if (pend != null) {
          _pendingBox = null;
          final ub = Rect.fromLTRB(pend.left * upright.width, pend.top * upright.height, pend.right * upright.width,
              pend.bottom * upright.height);
          boxTrack.start(bytes, w, h, stride, uprightToRaw(ub, deg, wd, hd));
          AppLog.add('RASTREIO', 'Quadrado desenhado ${ub.width.round()}x${ub.height.round()} (rotação $deg°) → ${boxTrack.describe()}');
        } else if (boxTrack.active) {
          boxTrack.update(bytes, w, h, stride);
        }
        // o detector de objetos (a cada 3 quadros, ou quando perde) ajuda a reencontrar
        if (!boxTrack.active || boxTrack.lostFrames > 0 || _odSkip++ % 3 == 0) {
          final objs = await objectDetector.processImage(input);
          cands = [for (final o in objs) (o.boundingBox, o.trackingId)];
        }
        final bt = boxTrack.box;
        if (bt == null) {
          others = [for (final c in cands) c.$1]; // mostra o que achou: dá para tocar em um
        } else {
          if (boxTrack.lostFrames > 0) {
            final ub = rawToUpright(bt, deg, wd, hd);
            (Rect, int?)? best;
            var bestIou = 0.0;
            for (final c in cands) {
              final v = iou(c.$1, ub);
              if (v > bestIou) {
                bestIou = v;
                best = c;
              }
            }
            if (best != null && bestIou > 0.3) {
              boxTrack.start(bytes, w, h, stride, uprightToRaw(best.$1, deg, wd, hd));
              AppLog.throttled('reancora', const Duration(seconds: 2), 'RASTREIO', 'Reencontrei o alvo pelo detector');
            }
          }
          final nb = boxTrack.box;
          if (nb != null && boxTrack.lostFrames == 0) {
            main = rawToUpright(nb, deg, wd, hd);
          } else if (boxTrack.lostFrames == 60) {
            AppLog.add('RASTREIO', 'Alvo perdido (${boxTrack.describe()})');
            _toast('Perdi o alvo: desenhe o quadrado de novo');
          }
        }
    }

    if (!mounted || target != forTarget) return;
    imgSize = upright;
    candidates = cands;
    if (main != null) {
      detections++;
      _secHits++;
      emptyFrames = 0;
      if (rotOffset == null) {
        rotOffset = (deg - _rotGuess() + 360) % 360; // achou: guarda a correção
        AppLog.add('IA', 'Achou ${trackTargetName(target)} com rotação $deg° (correção $rotOffset°)');
      }
    } else if (rotOffset == null) {
      emptyFrames++;
      if (emptyFrames > 12) {
        emptyFrames = 0;
        rotTry++; // tenta a próxima rotação
        AppLog.add('IA', 'Nada encontrado; testando rotação ${_rotDeg()}°');
      }
    }
    if (main != null) {
      final c = center ?? main.center;
      final nx = (c.dx / upright.width) * 2 - 1, ny = (c.dy / upright.height) * 2 - 1;
      tracker.onFace(nx, ny, frameTime: frameTime);
      aim
        ..front = _isFront
        ..portrait = _deviceDeg() % 180 == 0
        ..flipX = invPan
        ..flipY = invTilt
        ..onDetect(nx, ny, frameTime);
      _latSum += DateTime.now().difference(frameTime).inMilliseconds;
      _latN++;
    }
    setState(() {
      mainBox = main;
      otherBoxes = others;
    });
  }

  /// Cabeça a partir da pose (para quando o rosto não aparece): caixa e ponto de mira.
  (Rect, Offset)? _headFromPose(Pose p) {
    final lm = p.landmarks;
    PoseLandmark? ok(PoseLandmarkType t) {
      final l = lm[t];
      return (l != null && l.likelihood > 0.5) ? l : null;
    }

    final headPts = [
      PoseLandmarkType.nose,
      PoseLandmarkType.leftEye,
      PoseLandmarkType.rightEye,
      PoseLandmarkType.leftEar,
      PoseLandmarkType.rightEar,
    ].map(ok).whereType<PoseLandmark>().toList();
    final sh = [PoseLandmarkType.leftShoulder, PoseLandmarkType.rightShoulder].map(ok).whereType<PoseLandmark>().toList();
    Offset c;
    double size;
    if (headPts.isNotEmpty) {
      c = Offset(headPts.map((l) => l.x).reduce((a, b) => a + b) / headPts.length,
          headPts.map((l) => l.y).reduce((a, b) => a + b) / headPts.length);
      size = sh.length == 2 ? (sh[0].x - sh[1].x).abs() * 0.7 : 80;
    } else if (sh.length == 2) {
      // de costas: a cabeça fica acima do meio dos ombros
      final w = (sh[0].x - sh[1].x).abs();
      c = Offset((sh[0].x + sh[1].x) / 2, (sh[0].y + sh[1].y) / 2 - w * 0.6);
      size = w * 0.7;
    } else {
      return null;
    }
    size = size.clamp(40.0, 600.0).toDouble();
    return (Rect.fromCenter(center: c, width: size, height: size), c);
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
    boxTrack.reset();
    _pendingBox = null;
    mainBox = null;
    otherBoxes = [];
    candidates = [];
    tracker.reset();
    idleSends = 0;
    _faceMissSince = null;
    _bodyFallback = false;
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
          if (target == TrackTarget.objeto) {
            final r = c.$1;
            _pendingBox = Rect.fromLTRB(r.left / s.width, r.top / s.height, r.right / s.width, r.bottom / s.height);
          }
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
    if (calibrating) return; // a calibração controla o gimbal sozinha

    // varredura de horizonte: ela controla o giro sozinha
    final sw = sweep;
    if (sw != null) {
      if (!gimbal.connected) {
        _endSweep('Gimbal desconectou: varredura parada');
        return;
      }
      // o próprio gimbal faz o movimento (comando de posição); aqui só acompanha
      sw.tick();
      if (sw.done) {
        _endSweep('Varredura concluída');
        return;
      }
      if (++_sweepUi % 4 == 0 && mounted) setState(() {});
      AppLog.throttled('sweep', const Duration(seconds: 2), 'VARREDURA',
          '${(sw.progress * 100).round()}% passada ${sw.passes + 1} giro ${gimbal.yawUnwrapped?.toStringAsFixed(0)}° '
              'falta ${sw.lastErr.toStringAsFixed(1)}° a ${sw.speedDps.toStringAsFixed(1)}°/s');
      return;
    }

    // segurança: se o celular inclinar demais ou tombar de lado, desliga o rastreio
    final sp = gimbal.pitch, sr = gimbal.roll;
    if (!tracking) {
      _roll0 = sr;
    } else if (sp != null && sr != null) {
      _roll0 ??= sr;
      if (sp.abs() > 55 || (sr - _roll0!).abs() > 30) {
        AppLog.add('SEGURANCA', 'Gimbal fora do equilíbrio: inclinação ${sp.toStringAsFixed(0)}°, '
            'rolagem ${sr.toStringAsFixed(0)}° (início ${_roll0!.toStringAsFixed(0)}°). Rastreio desligado.');
        _setTarget(TrackTarget.off, fastMove);
        _toast('O gimbal saiu do equilíbrio: desliguei o rastreio por segurança');
        idleSends = 0;
      }
    }
    if (!gimbal.connected) {
      tracker.reset();
      idleSends = 0;
      return;
    }

    var px = 0.0, py = 0.0;
    final useAim = tracking && aim.ready;
    if (useAim) {
      // mira pela direção na sala: já sai com o sentido certo de cada eixo
      final (ax, ay) = aim.step(dt);
      px = ax;
      py = ay;
    } else if (tracking) {
      if (!_aimWarned && !calib.valid) {
        _aimWarned = true;
        _toast('Dica: calibre o gimbal (… → Calibrar) para o rastreio ficar suave');
      }
      tracker.step(dt);
      px = tracker.vx;
      py = tracker.vy;
      // modo antigo (sem mira). No log da traseira, inverter a inclinação fez o
      // gimbal fugir (girou 140° e apontou para o teto): usa o mesmo da frontal.
      px = -px;
    }
    if (!useAim) {
      if (invPan) px = -px;
      if (invTilt) py = -py;
    }

    // limite suave da inclinação: perto do fim de curso não empurra mais
    // (tilt > 128 aumenta o ângulo; limites vistos no log: ~-36° e ~+45°)
    final pitch = gimbal.pitch;
    if (pitch != null && ((pitch >= 38 && py > 0) || (pitch <= -32 && py < 0))) {
      if (py != 0) AppLog.throttled('tiltLim', const Duration(seconds: 3), 'RASTREIO', 'Inclinação no limite (${pitch.toStringAsFixed(0)}°): parei de empurrar');
      py = 0;
    }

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
    _summary();
  }

  /// Uma linha a cada 2 s com o estado do rastreio (só com rastreio ligado).
  void _summary() {
    final now = DateTime.now();
    final s = now.difference(_lastSummary).inMilliseconds / 1000;
    if (s < 2) return;
    _lastSummary = now;
    if (tracker.stalls != _lastStalls) {
      _lastStalls = tracker.stalls;
      _toast('O alvo não chega ao centro: pausei o gimbal (fim de curso ou alvo errado)');
    }
    final sl = aim.signLog;
    if (sl != null) {
      aim.signLog = null;
      AppLog.add('MIRA', sl);
    }
    if (tracking) {
      AppLog.add(
          'RASTREIO',
          '${trackTargetName(target)}/${fastMove ? 'esporte' : 'vlog'} '
              '${aim.ready ? 'MIRA ${aim.describe()} | ' : 'sem mira (${aim.notReadyReason}) | '}'
              'quadros ${(_secFrames / s).toStringAsFixed(1)}/s achados ${(_secHits / s).toStringAsFixed(1)}/s '
              'erro x ${tracker.ex.toStringAsFixed(2)} y ${tracker.ey.toStringAsFixed(2)} '
              'vel ${tracker.vx.toStringAsFixed(2)}/${tracker.vy.toStringAsFixed(2)} '
              'pan $lastPan tilt $lastTilt atraso IA ${_latN == 0 ? '-' : '${_latSum ~/ _latN}ms'} '
              'G ${tracker.gx.toStringAsFixed(2)}/${tracker.gy.toStringAsFixed(2)} '
              '${tracker.settled ? 'centralizado' : 'corrigindo'} travas ${tracker.stalls} '
              '${target == TrackTarget.objeto ? '${boxTrack.describe()} ' : ''}'
              'enviados ${gimbal.sent} recebidos ${gimbal.received} '
              'ângulo ${gimbal.pitch?.toStringAsFixed(0) ?? '-'}°/${gimbal.yaw?.toStringAsFixed(0) ?? '-'}° '
              'câmera ${_isFront ? 'frontal' : 'traseira'}${invPan ? ' invPan' : ''}${invTilt ? ' invTilt' : ''}');
    }
    _secFrames = 0;
    _secHits = 0;
    _latSum = 0;
    _latN = 0;
  }

  void _setTarget(TrackTarget tg, bool fast, {bool quiet = false}) {
    HapticFeedback.selectionClick();
    AppLog.add('RASTREIO', 'Alvo: ${trackTargetName(tg)}, ${fast ? 'esporte' : 'vlog'}');
    setState(() {
      target = tg;
      fastMove = fast;
      tracker.profile = fast ? esporteProfile : vlogProfile;
      tracker.yTarget = (tg == TrackTarget.rosto || tg == TrackTarget.grupo || tg == TrackTarget.corpo) ? -0.2 : 0;
      aim
        ..profile = fast ? aimEsporte : aimVlog
        ..yTarget = tracker.yTarget
        ..reset();
      _clearTrack();
    });
    if (tg == TrackTarget.objeto && !quiet) _toast('Arraste o dedo desenhando um quadrado em volta do que quer seguir');
  }

  void _togglePanel(String p) {
    HapticFeedback.selectionClick();
    setState(() => _panel = _panel == p ? null : p);
  }

  // ---------------- Captura ----------------

  Future<void> _shutter() async {
    if (capturing || countdown != null) return;
    if (sweepMode) {
      if (sweep != null) {
        await _endSweep('Varredura parada');
      } else {
        await _startSweepChecked();
      }
      return;
    }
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
      try {
        await c.stopImageStream();
      } catch (_) {}
      await c.startVideoRecording(onAvailable: _onImage);
      HapticFeedback.heavyImpact();
      AppLog.add('GRAVACAO', 'Começou (${_resNames[resIdx]} $fps fps)');
      recStart = DateTime.now();
      uiTimer?.cancel();
      uiTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (mounted) setState(() {});
      });
      setState(() => recording = true);
    } catch (e) {
      _toast('Erro ao gravar: $e');
      try {
        if (!c.value.isStreamingImages) await c.startImageStream(_onImage);
      } catch (_) {}
    } finally {
      capturing = false;
    }
  }

  Future<void> _stopRecording() async {
    final c = ctrl;
    if (c == null) return;
    capturing = true;
    XFile? file;
    try {
      file = await c.stopVideoRecording();
      AppLog.add('GRAVACAO', 'Parou: ${file.path}');
      HapticFeedback.heavyImpact();
    } catch (e) {
      _toast('Erro ao parar a gravação: $e');
    }
    uiTimer?.cancel();
    recStart = null;
    if (mounted) setState(() => recording = false);
    try {
      if (!c.value.isStreamingImages) await c.startImageStream(_onImage);
    } catch (_) {}
    try {
      if (file != null) {
        await Gal.putVideo(file.path, album: 'Gimbal');
        lastPath = file.path;
        _toast('Vídeo salvo na Galeria (álbum Gimbal)');
      }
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
    AppLog.add('AVISO', m);
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(m),
      duration: const Duration(seconds: 2),
      behavior: SnackBarBehavior.floating,
      // no alto da tela: embaixo ele cobria o disparador e os modos (teste ao vivo)
      margin: EdgeInsets.only(
        bottom: math.max(16.0, MediaQuery.of(context).size.height - 150),
        left: 40,
        right: 40,
      ),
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
                    setSheet(() {
                      photoMode = v;
                      sweepMode = false;
                    });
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
                  leading: const Icon(Icons.terminal),
                  title: const Text('Testes de comando (avançado)'),
                  subtitle: const Text('Botões para mandar comandos ao gimbal e ver o resultado'),
                  onTap: () {
                    Navigator.pop(ctx);
                    _openCmdTests();
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.science_outlined),
                  title: const Text('Teste: comando de posição'),
                  subtitle: const Text('Gira 30° e volta usando o comando do app original (veja o log)'),
                  onTap: () {
                    Navigator.pop(ctx);
                    _testAngleCommand();
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.tune),
                  title: const Text('Calibrar movimento do gimbal'),
                  subtitle: Text(calib.describe()),
                  onTap: () {
                    Navigator.pop(ctx);
                    _calibrate();
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.receipt_long),
                  title: const Text('Registro (log) do app'),
                  subtitle: const Text('Para copiar e mandar no chat quando algo der errado'),
                  onTap: () {
                    Navigator.pop(ctx);
                    _openLog();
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

  /// Calibração: mede o motor de verdade (velocidade mínima, rapidez e atraso).
  Future<void> _calibrate() async {
    if (!gimbal.connected) {
      _toast('Conecte o gimbal antes de calibrar');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Calibrar movimento'),
        content: const Text('O gimbal vai dar pequenos giros para os lados e para cima/baixo '
            'por cerca de 20 segundos.\n\nDeixe o gimbal parado em uma mesa, com o celular '
            'preso e nada encostando nele.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancelar')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Começar')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    _setTarget(TrackTarget.off, fastMove);
    final progress = ValueNotifier<(String, double)>(('Preparando...', 0));
    final cal = Calibrator(gimbal, (s, p) => progress.value = (s, p));
    setState(() => calibrating = true);
    if (gimbal.positionUsed) await gimbal.resumeSpeed(); // depois do comando de posição ele pode ignorar a velocidade
    AppLog.add('CALIB', 'Calibração iniciada');
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Calibrando...'),
        content: ValueListenableBuilder<(String, double)>(
          valueListenable: progress,
          builder: (_, v, __) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              LinearProgressIndicator(value: v.$2),
              const SizedBox(height: 12),
              Text(v.$1),
            ],
          ),
        ),
        actions: [TextButton(onPressed: () => cal.cancelled = true, child: const Text('Parar'))],
      ),
    );
    String msg;
    try {
      final c = await cal.run();
      if (c.valid) {
        calib = c;
        await c.save();
        tracker.applyCalib(c);
        aim.calib = c;
        msg = 'Calibração concluída!\n${c.describe()}';
      } else {
        msg = 'Não consegui medir o movimento. Veja o log.';
      }
    } on CalibCancelled {
      msg = 'Calibração cancelada';
      AppLog.add('CALIB', msg);
    } catch (e) {
      msg = 'Erro na calibração: $e';
      AppLog.add('ERRO', msg);
    } finally {
      calibrating = false;
    }
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pop(); // fecha o "Calibrando..."
    setState(() {});
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Calibração'),
        content: Text(msg),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
      ),
    );
  }

  // ---------------- Varredura de horizonte ----------------

  Widget _sweepBar() {
    final sw = sweep!;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
      decoration: BoxDecoration(color: djiFundo, borderRadius: BorderRadius.circular(10)),
      child: Row(
        children: [
          const Icon(Icons.panorama_horizontal, size: 18, color: amarelo),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Varredura ${sw.cfg.describe()}', style: const TextStyle(fontSize: 12)),
                const SizedBox(height: 4),
                LinearProgressIndicator(value: sw.progress, color: amarelo),
              ],
            ),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent, minimumSize: const Size(84, 40)),
            onPressed: () => _endSweep('Varredura parada'),
            child: const Text('Parar'),
          ),
        ],
      ),
    );
  }

  bool _sweepReady() {
    if (!gimbal.connected) {
      _toast('Conecte o gimbal primeiro');
      return false;
    }
    return true; // a varredura usa o comando de posição: não precisa de calibração
  }

  Future<void> _startSweepChecked() async {
    if (sweep != null || !_sweepReady()) return;
    await _startSweep();
  }

  /// Cartão de ajustes da varredura (lado direito, como o painel da DJI).
  Widget _sweepCard() {
    return Glass(
      child: SizedBox(
        width: 214,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(children: [
              Icon(Icons.panorama_horizontal, size: 18, color: amarelo),
              SizedBox(width: 6),
              Text('Varredura', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            ]),
            const SizedBox(height: 8),
            DjiStepSlider<double>(
              label: 'Ângulo',
              values: const [30, 60, 90, 120, 180, 270, 360],
              selected: sweepCfg.angle,
              format: (a) => '${a.round()}°',
              onChanged: (a) => setState(() => sweepCfg.angle = a),
            ),
            DjiStepSlider<int>(
              label: 'Duração',
              values: const [5, 10, 15, 20, 30, 45, 60, 90],
              selected: sweepCfg.seconds,
              format: (v) => '$v s',
              onChanged: (v) => setState(() => sweepCfg.seconds = v),
            ),
            const SizedBox(height: 4),
            Wrap(spacing: 6, runSpacing: 6, children: [
              DjiToggle(
                label: sweepCfg.toRight ? 'Para a direita →' : '← Para a esquerda',
                on: true,
                onTap: () => setState(() => sweepCfg.toRight = !sweepCfg.toRight),
              ),
              DjiToggle(
                label: 'Vai e volta',
                on: sweepCfg.pingPong,
                onTap: () => setState(() => sweepCfg.pingPong = !sweepCfg.pingPong),
              ),
              DjiToggle(
                label: 'Gravar junto',
                on: sweepCfg.record,
                onTap: () => setState(() => sweepCfg.record = !sweepCfg.record),
              ),
            ]),
            const SizedBox(height: 10),
            DjiBigButton(label: 'Iniciar', icon: Icons.play_arrow, onTap: _startSweepChecked),
          ],
        ),
      ),
    );
  }

  Future<void> _startSweep() async {
    _setTarget(TrackTarget.off, fastMove);
    // trava foco e exposição para o vídeo não piscar ao passar do claro para o escuro
    _sweepLocked = !aeAfLocked;
    if (_sweepLocked) await _toggleLock();
    _sweepRecording = false;
    if (sweepCfg.record && !recording) {
      if (photoMode) setState(() => photoMode = false);
      await _startRecording();
      _sweepRecording = recording;
    }
    AppLog.add('VARREDURA', 'Início: ${sweepCfg.describe()} (giro ${gimbal.yawUnwrapped?.toStringAsFixed(0)}°)');
    setState(() => sweep = SweepRun(gimbal, calib, sweepCfg));
  }

  Future<void> _endSweep(String msg) async {
    if (sweep == null) return;
    AppLog.add('VARREDURA', '$msg (giro ${gimbal.yawUnwrapped?.toStringAsFixed(0)}°)');
    final wasDone = sweep!.done;
    setState(() {
      sweep = null;
      calibrating = true; // o laço de controle espera o gimbal voltar ao normal
    });
    idleSends = 0;
    final y = gimbal.yaw, pt = gimbal.pitch;
    if (!wasDone && y != null && pt != null) {
      gimbal.sendAngle(yaw: y.round(), pitch: pt.round(), speed: 3000); // para onde está
      await Future.delayed(const Duration(milliseconds: 400));
    }
    if (_sweepRecording && recording) await _stopRecording();
    _sweepRecording = false;
    if (_sweepLocked && aeAfLocked) await _toggleLock();
    _sweepLocked = false;
    _toast(msg);
    await gimbal.resumeSpeed();
    if (mounted) setState(() => calibrating = false);
  }

  void _posHere(int mode, int speed, [int dYaw = 0]) {
    final y = gimbal.yaw, p = gimbal.pitch;
    if (y == null || p == null) return;
    gimbal.sendAngle(yaw: y.round() + dYaw, pitch: p.round(), speed: speed, mode: mode);
  }

  /// Painel de experimentos: manda comandos soltos ao gimbal (o laço de controle fica quieto).
  Future<void> _openCmdTests() async {
    if (!gimbal.connected) {
      _toast('Conecte o gimbal primeiro');
      return;
    }
    _setTarget(TrackTarget.off, fastMove);
    setState(() => calibrating = true);
    AppLog.add('TESTE', 'Painel de testes aberto');
    final tests = <(String, Future<void> Function())>[
      ('Teste de velocidade', () async {
        final d = await gimbal.speedProbe();
        _toast('Velocidade: andou ${d?.toStringAsFixed(1) ?? '?'}°');
      }),
      ('Olá', () async => gimbal.hello()),
      ('Pedir estado', () async => gimbal.requestState()),
      ('Trocar modo', () async => gimbal.sendStateCmd(switchMode: 1)),
      ('Trocar direção', () async => gimbal.sendStateCmd(switchDirection: true)),
      ('Posição aqui (modo 0)', () async => _posHere(0, 3000)),
      ('Posição aqui (modo 15)', () async => _posHere(15, 3000)),
      ('Posição aqui (vel 0)', () async => _posHere(0, 0)),
      ('Posição +20° (modo 0)', () async {
        _posHere(0, 3000, 20);
        await Future.delayed(const Duration(milliseconds: 1500));
        await gimbal.resumeSpeed();
      }),
      ('Parar (velocidade 128)', () async {
        for (var i = 0; i < 3; i++) {
          gimbal.sendSpeed(128, 128);
        }
      }),
      ('Reconectar', () async => gimbal.reconnect()),
    ];
    await showModalBottomSheet(
      context: context,
      backgroundColor: painel,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final t in tests)
                FilledButton.tonal(
                  onPressed: () async {
                    AppLog.add('TESTE', 'Botão: ${t.$1}');
                    await t.$2();
                  },
                  child: Text(t.$1),
                ),
            ],
          ),
        ),
      ),
    );
    AppLog.add('TESTE', 'Painel de testes fechado');
    if (mounted) setState(() => calibrating = false);
  }

  /// Testa o comando de posição descoberto no app original ("vá para X graus").
  Future<void> _testAngleCommand() async {
    if (!gimbal.connected) {
      _toast('Conecte o gimbal primeiro');
      return;
    }
    _setTarget(TrackTarget.off, fastMove);
    setState(() => calibrating = true); // o laço de controle fica quieto durante o teste
    _toast('Testando: o gimbal deve girar ~30° e voltar');
    String a() => 'giro ${gimbal.yaw?.toStringAsFixed(1)}° incl. ${gimbal.pitch?.toStringAsFixed(1)}° '
        'rol. ${gimbal.roll?.toStringAsFixed(1)}°';
    try {
      AppLog.add('TESTE', 'Antes: ${a()}');
      gimbal.sendAngle(yaw: 30, speed: 6000);
      for (var i = 1; i <= 4; i++) {
        await Future.delayed(const Duration(milliseconds: 750));
        AppLog.add('TESTE', '${i * 0.75}s depois de pedir +30°: ${a()}');
      }
      gimbal.sendAngle(yaw: 0, speed: 6000);
      for (var i = 1; i <= 4; i++) {
        await Future.delayed(const Duration(milliseconds: 750));
        AppLog.add('TESTE', '${i * 0.75}s depois de pedir 0°: ${a()}');
      }
    } finally {
      await gimbal.resumeSpeed();
      if (mounted) setState(() => calibrating = false);
    }
    _toast('Teste concluído: me mande o log');
  }

  /// Centraliza o gimbal com o comando de posição (giro 0°, inclinação 0°).
  Future<void> _recenter() async {
    if (!gimbal.connected) {
      _toast('Conecte o gimbal primeiro');
      return;
    }
    _setTarget(TrackTarget.off, fastMove);
    setState(() => calibrating = true); // o laço de controle fica quieto enquanto ele gira
    AppLog.add('GIMBAL', 'Centralizar (comando de posição); antes: giro ${gimbal.yaw?.toStringAsFixed(1)}°');
    // modo 0 a 60°/s; espera chegar antes de soltar (o modo 15 solta o gimbal)
    final dist = math.max((gimbal.yaw ?? 90).abs(), (gimbal.pitch ?? 0).abs());
    gimbal.sendAngle(yaw: 0, pitch: 0, speed: 6000);
    _toast('Centralizando');
    await Future.delayed(Duration(milliseconds: (dist / 60 * 1000).round().clamp(800, 4000).toInt() + 500));
    AppLog.add('GIMBAL', 'Centralizar; depois: giro ${gimbal.yaw?.toStringAsFixed(1)}° incl. ${gimbal.pitch?.toStringAsFixed(1)}°');
    await gimbal.resumeSpeed();
    if (mounted) setState(() => calibrating = false);
  }

  Future<void> _toggleTorch() async {
    final c = ctrl;
    if (c == null) return;
    if (_isFront) {
      _toast('A câmera frontal não tem lanterna');
      return;
    }
    try {
      await c.setFlashMode(torch ? FlashMode.off : FlashMode.torch);
      setState(() => torch = !torch);
    } catch (_) {
      _toast('Esta câmera não tem lanterna');
    }
  }

  void _openLog() {
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => const LogScreen()));
  }

  // ---------------- Tela (estilo DJI) ----------------

  /// Converte um retângulo da imagem da IA para a tela.
  Rect _toScreen(Rect r, Size size) {
    final s = imgSize!;
    final sx = size.width / s.width, sy = size.height / s.height;
    var left = r.left * sx, right = r.right * sx;
    if (_isFront) {
      final l = size.width - right;
      right = size.width - left;
      left = l;
    }
    return Rect.fromLTRB(left, r.top * sy, right, r.bottom * sy);
  }

  /// Dica do modo Objeto (o que fazer agora).
  String? _boxHint() {
    if (target != TrackTarget.objeto || cleanMode || _drawRect != null) return null;
    if (!boxTrack.active && _pendingBox == null) return 'Arraste o dedo para desenhar um quadrado no alvo';
    if (boxTrack.lostFrames > 8) return 'Procurando o alvo...';
    return null;
  }

  /// Terminou de desenhar: guarda o quadrado (0..1 na imagem em pé) e liga o modo Objeto.
  void _startBoxTrack(Rect r, Size size) {
    if (r.width < 28 || r.height < 28) return; // pequeno demais: foi só um toque
    var l = r.left / size.width, rr = r.right / size.width;
    if (_isFront) {
      final t = 1 - rr;
      rr = 1 - l;
      l = t;
    }
    final norm = Rect.fromLTRB(
      l.clamp(0.0, 1.0).toDouble(),
      (r.top / size.height).clamp(0.0, 1.0).toDouble(),
      rr.clamp(0.0, 1.0).toDouble(),
      (r.bottom / size.height).clamp(0.0, 1.0).toDouble(),
    );
    _setTarget(TrackTarget.objeto, fastMove, quiet: true);
    _pendingBox = norm;
    _panel = null;
    HapticFeedback.mediumImpact();
  }

  Widget _preview() {
    final c = ctrl;
    if (c == null || !c.value.isInitialized) {
      return const Center(child: CircularProgressIndicator(color: amarelo));
    }
    return Center(
      child: CameraPreview(
        c,
        child: LayoutBuilder(builder: (ctx, box) {
          final size = box.biggest;
          final mb = mainBox;
          final r = (tracking && mb != null && imgSize != null) ? _toScreen(mb, size) : null;
          final roll = _phoneRoll ?? gimbal.roll;
          return Stack(
            fit: StackFit.expand,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: (d) {
                  if (_panel != null) {
                    setState(() => _panel = null);
                    return;
                  }
                  _onPreviewTap(d, size);
                },
                // arrastar o dedo desenha o quadrado do alvo (como o ActiveTrack da DJI)
                onPanStart: (d) {
                  if (_panel != null || sweep != null) return;
                  setState(() {
                    _dragStart = d.localPosition;
                    _drawRect = Rect.fromPoints(d.localPosition, d.localPosition);
                  });
                },
                onPanUpdate: (d) {
                  final s0 = _dragStart;
                  if (s0 == null) return;
                  setState(() => _drawRect = Rect.fromPoints(s0, d.localPosition));
                },
                onPanEnd: (_) {
                  final r = _drawRect;
                  setState(() {
                    _drawRect = null;
                    _dragStart = null;
                  });
                  if (r != null) _startBoxTrack(r, size);
                },
                onPanCancel: () => setState(() {
                  _drawRect = null;
                  _dragStart = null;
                }),
                child: CustomPaint(
                  size: size,
                  painter: OverlayPainter(
                    box: tracking ? mainBox : null,
                    others: tracking ? otherBoxes : const [],
                    imageSize: imgSize,
                    mirror: _isFront,
                    grid: showGrid && !cleanMode,
                    focus: focusPt,
                    locked: aeAfLocked,
                  ),
                ),
              ),
              if (showLevel && !cleanMode && roll != null)
                IgnorePointer(child: CustomPaint(painter: LevelPainter(roll))),
              if (_drawRect != null)
                Positioned.fromRect(
                  rect: _drawRect!,
                  child: IgnorePointer(
                    child: Container(
                      decoration: BoxDecoration(
                        color: const Color(0x222FD27A),
                        border: Border.all(color: djiVerde, width: 2),
                      ),
                    ),
                  ),
                ),
              if (_boxHint() != null)
                Positioned(
                  top: 10,
                  left: 0,
                  right: 0,
                  child: IgnorePointer(
                    child: Center(
                      child: Glass(
                        radius: 10,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                        child: Text(_boxHint()!, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                      ),
                    ),
                  ),
                ),
              // botão verde "X" no canto do alvo, como na DJI
              if (r != null)
                Positioned(
                  left: (r.right - 13).clamp(0.0, math.max(0.0, size.width - 26)).toDouble(),
                  top: (r.top - 13).clamp(0.0, math.max(0.0, size.height - 26)).toDouble(),
                  child: GestureDetector(
                    onTap: () => _setTarget(TrackTarget.off, fastMove),
                    child: Container(
                      width: 26,
                      height: 26,
                      decoration: const BoxDecoration(color: djiVerde, shape: BoxShape.circle),
                      child: const Icon(Icons.close, size: 16, color: Colors.white),
                    ),
                  ),
                ),
            ],
          );
        }),
      ),
    );
  }

  String _evText() => '${ev >= 0 ? '+' : ''}${ev.toStringAsFixed(1)}';

  Future<void> _setEv(double v) async {
    setState(() => ev = v);
    try {
      await ctrl?.setExposureOffset(v);
    } catch (_) {}
  }

  Future<void> _setZoom(double z) async {
    setState(() => zoom = z);
    try {
      await ctrl?.setZoomLevel(z);
    } catch (_) {}
  }

  Future<void> _setRes(int i) async {
    if (recording || i == resIdx) return;
    resIdx = i;
    await _savePrefs();
    await _startCamera();
  }

  Future<void> _setFps(int f) async {
    if (recording || f == fps) return;
    fps = f;
    await _savePrefs();
    await _startCamera();
  }

  void _cycleTimer() {
    const opts = [0, 3, 10];
    setState(() => timerSec = opts[(opts.indexOf(timerSec) + 1) % opts.length]);
    _toast(timerSec == 0 ? 'Timer desligado' : 'Timer ${timerSec}s');
  }

  int get _modeIdx => sweepMode ? 2 : (photoMode ? 0 : 1);

  void _setMode(int i) {
    if (recording || sweep != null) return;
    HapticFeedback.selectionClick();
    setState(() {
      photoMode = i == 0;
      sweepMode = i == 2;
      _panel = null;
    });
    _savePrefs();
  }

  Widget _timecodeText(double size) => Text(
        _timecode(),
        style: TextStyle(
          fontSize: size,
          fontWeight: FontWeight.w600,
          color: Colors.white,
          fontFeatures: const [FontFeature.tabularFigures()],
          shadows: const [Shadow(blurRadius: 6, color: Colors.black87)],
        ),
      );

  /// Tempo de gravação no topo (bolinha vermelha), só enquanto grava.
  Widget _recBadge() => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(14)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Container(width: 9, height: 9, decoration: const BoxDecoration(color: Colors.red, shape: BoxShape.circle)),
          const SizedBox(width: 6),
          _timecodeText(15),
        ]),
      );

  Widget _topIcon(IconData i, VoidCallback f, {bool active = false, String? tag, double width = 50}) =>
      DjiIcon(icon: i, size: 23, width: width, active: active, tag: tag, onTap: f);

  /// Barra de cima: atalhos à esquerda, gravação no meio, gimbal e bateria à direita.
  Widget _topBar({required bool portrait}) {
    final g = gimbal.connected;
    final m = gimbal.gimbalMode;
    final w = portrait ? 44.0 : 50.0;
    return Container(
      decoration: portrait
          ? null
          : const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0x80000000), Color(0x00000000)],
              ),
            ),
      child: Row(
        children: [
          _topIcon(Icons.settings_outlined, _openSettings, width: w),
          _topIcon(torch ? Icons.flashlight_on : Icons.flashlight_off_outlined, _toggleTorch, active: torch, width: w),
          _topIcon(Icons.grid_on, () {
            setState(() => showGrid = !showGrid);
            _savePrefs();
          }, active: showGrid, width: w),
          _topIcon(timerSec == 0 ? Icons.timer_off_outlined : Icons.timer_outlined, _cycleTimer,
              active: timerSec > 0, tag: timerSec == 0 ? null : '${timerSec}s', width: w),
          _topIcon(Icons.center_focus_strong_outlined, _toggleLock,
              active: aeAfLocked, tag: aeAfLocked ? 'L' : null, width: w),
          _topIcon(Icons.visibility_off_outlined, () => setState(() {
                cleanMode = true;
                _panel = null;
              }), width: w),
          const Spacer(),
          if (recording && !portrait) _recBadge(),
          const Spacer(),
          if (g && m != null && m < Gimbal.modeShort.length)
            GestureDetector(
              onTap: () => _togglePanel('gimbal'),
              child: Container(
                margin: const EdgeInsets.only(right: 6),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  border: Border.all(color: Colors.white70),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(Gimbal.modeShort[m], style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800)),
              ),
            ),
          GestureDetector(
            onTap: g ? () => _togglePanel('gimbal') : gimbal.autoConnect,
            behavior: HitTestBehavior.opaque,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 12, 10, 12),
              child: g
                  ? DjiBattery(level: gimbal.battery, device: Icons.control_camera)
                  : const Row(mainAxisSize: MainAxisSize.min, children: [
                      Icon(Icons.bluetooth_searching, size: 18, color: Colors.orangeAccent),
                      SizedBox(width: 4),
                      Text('Sem gimbal',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.orangeAccent)),
                    ]),
            ),
          ),
        ],
      ),
    );
  }

  /// Telemetria embaixo da imagem (toque para abrir o painel profissional).
  Widget _telemetry() => GestureDetector(
        onTap: () => _togglePanel('pro'),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            DjiStat(
                label: 'Exposição', value: aeAfLocked ? 'AE/AF L' : 'AUTO', color: aeAfLocked ? amarelo : Colors.white),
            DjiStat(label: 'EV', value: _evText()),
            DjiStat(label: 'RES&FPS', value: '${_resNames[resIdx]} $fps'),
            DjiStat(label: 'Zoom', value: '${zoom.toStringAsFixed(1)}x'),
            if (gimbal.connected && gimbal.yaw != null) DjiStat(label: 'Giro', value: '${gimbal.yaw!.toStringAsFixed(0)}°'),
          ],
        ),
      );

  Widget _proRow(String title, Widget child) => Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontSize: 12, color: Colors.white60)),
            const SizedBox(height: 6),
            child,
          ],
        ),
      );

  /// Painel profissional (como o "M / AUTO" da DJI).
  Widget _proPanel(double width) {
    final evTop = maxEv > minEv ? maxEv : minEv;
    const divider = Divider(height: 1, color: Colors.white12);
    return Container(
      width: width,
      constraints: const BoxConstraints(maxHeight: 420),
      decoration: BoxDecoration(color: djiFundo, borderRadius: BorderRadius.circular(8)),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: _modeTab('M', proManual, () => setState(() => proManual = true))),
                Expanded(child: _modeTab('AUTO', !proManual, () => setState(() => proManual = false))),
              ],
            ),
            if (proManual)
              const Padding(
                padding: EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: Text('ISO e obturador manuais chegam na próxima versão (precisa de módulo nativo).',
                    style: TextStyle(fontSize: 11, color: Colors.white54)),
              ),
            _proRow('ISO', const DjiChoices<String>(values: ['AUTO', '100', '200', '400', '800'], selected: 'AUTO', label: _id)),
            divider,
            _proRow('Obturador',
                const DjiChoices<String>(values: ['AUTO', '1/60', '1/120', '1/240', '1/500'], selected: 'AUTO', label: _id)),
            divider,
            _proRow(
              'EV',
              DjiRuler(
                value: ev.clamp(minEv, evTop).toDouble(),
                min: minEv,
                max: evTop,
                step: 1 / 3,
                label: (v) => '${v >= 0 ? '+' : ''}${v.toStringAsFixed(1)}',
                onChanged: _setEv,
              ),
            ),
            divider,
            _proRow(
              'Zoom',
              DjiRuler(
                value: zoom,
                min: minZoom,
                max: maxZoom.clamp(minZoom, 10).toDouble(),
                step: 0.1,
                label: (v) => '${v.toStringAsFixed(1)}x  ·  ${_mm(v)}mm',
                onChanged: _setZoom,
              ),
            ),
            divider,
            _proRow('Resolução',
                DjiChoices<int>(values: const [0, 1, 2], selected: resIdx, label: (i) => _resNames[i], onSelect: _setRes)),
            _proRow('Quadros por segundo',
                DjiChoices<int>(values: const [24, 25, 30, 60], selected: fps, label: (f) => '$f', onSelect: _setFps)),
            divider,
            _proRow(
              'Foco e exposição',
              DjiChoices<bool>(
                values: const [false, true],
                selected: aeAfLocked,
                label: (b) => b ? 'Travados' : 'Automáticos',
                onSelect: (b) {
                  if (b != aeAfLocked) _toggleLock();
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  static String _id(String s) => s;

  Widget _modeTab(String t, bool sel, VoidCallback f) => GestureDetector(
        onTap: f,
        child: Container(
          height: 38,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: sel ? Colors.white : Colors.black,
            borderRadius: BorderRadius.only(
              topLeft: Radius.circular(t == 'M' ? 8 : 0),
              topRight: Radius.circular(t == 'M' ? 0 : 8),
            ),
          ),
          child: Text(t,
              style: TextStyle(
                  fontSize: t == 'M' ? 18 : 13, fontWeight: FontWeight.w800, color: sel ? Colors.black : Colors.white)),
        ),
      );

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

  /// Coluna da esquerda: resolução, exposição, rastreio, gimbal e "…".
  List<Widget> _leftTools() => [
        DjiBadge(top: _resNames[resIdx], bottom: '${fps}FPS', onTap: _pickRes),
        DjiBadge(top: aeAfLocked ? 'AE L' : 'AUTO', active: proOpen, onTap: () => _togglePanel('pro')),
        DjiIcon(
          icon: tracking ? trackTargetIcon(target) : Icons.filter_center_focus,
          tag: tracking ? (fastMove ? 'E' : 'V') : null,
          active: tracking || _panel == 'rastreio',
          onTap: () => _togglePanel('rastreio'),
        ),
        DjiIcon(icon: Icons.control_camera, active: _panel == 'gimbal', onTap: () => _togglePanel('gimbal')),
        DjiIcon(icon: Icons.more_horiz, active: _panel == 'mais', onTap: () => _togglePanel('mais')),
      ];

  /// Lista do "…" (como "Tracking+ / Pro Framing Grid" da DJI).
  Widget _moreList() => DjiPopList(items: [
        DjiMenuItem(
          icon: Icons.track_changes,
          label: 'Rastreio de IA',
          detail: tracking ? '${trackTargetName(target)} · ${fastMove ? 'Esporte' : 'Vlog'}' : 'Desligado',
          active: tracking,
          onTap: () => _togglePanel('rastreio'),
        ),
        DjiMenuItem(
          icon: Icons.panorama_horizontal,
          label: 'Varredura de horizonte',
          active: sweepMode,
          onTap: () => _setMode(2),
        ),
        DjiMenuItem(
          icon: Icons.grid_on,
          label: 'Grade de enquadramento',
          active: showGrid,
          onTap: () {
            setState(() => showGrid = !showGrid);
            _savePrefs();
          },
        ),
        DjiMenuItem(
          icon: Icons.straighten,
          label: 'Nível do horizonte',
          active: showLevel,
          onTap: () {
            setState(() => showLevel = !showLevel);
            _savePrefs();
          },
        ),
        DjiMenuItem(
          icon: Icons.visibility_off_outlined,
          label: 'Tela limpa',
          onTap: () => setState(() {
            cleanMode = true;
            _panel = null;
          }),
        ),
        DjiMenuItem(
          icon: Icons.settings_outlined,
          label: 'Ajustes',
          onTap: () {
            setState(() => _panel = null);
            _openSettings();
          },
        ),
        DjiMenuItem(
          icon: Icons.receipt_long,
          label: 'Registro (log)',
          onTap: () {
            setState(() => _panel = null);
            _openLog();
          },
        ),
      ]);

  static const _trackOrder = [TrackTarget.off, TrackTarget.rosto, TrackTarget.corpo, TrackTarget.grupo, TrackTarget.objeto];

  /// Escolha do alvo (barra de baixo) + estilo do movimento (etiqueta acima).
  Widget _trackPanel() => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DjiChip(
            icon: fastMove ? Icons.directions_run : Icons.videocam_outlined,
            label: fastMove ? 'Esporte (rápido)' : 'Vlog (suave)',
            color: fastMove ? amarelo : djiVerde,
            onTap: () => _setTarget(target, !fastMove),
          ),
          const SizedBox(height: 8),
          DjiSegment(
            items: const [
              (Icons.block, 'Desligado'),
              (Icons.face, 'Rosto'),
              (Icons.accessibility_new, 'Corpo'),
              (Icons.groups, 'Grupo'),
              (Icons.crop_free, 'Objeto'),
            ],
            selected: _trackOrder.indexOf(target),
            onSelect: (i) {
              _setTarget(_trackOrder[i], fastMove);
              if (_trackOrder[i] != TrackTarget.off) setState(() => _panel = null);
            },
          ),
        ],
      );

  /// Cartão do gimbal: conexão, bateria, modo, ângulos e ações.
  Widget _gimbalCard() {
    final g = gimbal.connected;
    final m = gimbal.gimbalMode;
    final pct = gimbal.batteryPct;
    String deg(double? v) => v == null ? '--' : '${v.toStringAsFixed(0)}°';
    return Glass(
      child: SizedBox(
        width: 250,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Icon(g ? Icons.bluetooth_connected : Icons.bluetooth_disabled,
                  size: 18, color: g ? djiVerde : Colors.orangeAccent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(g ? gimbal.name : 'Gimbal desconectado',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              ),
            ]),
            const SizedBox(height: 2),
            Text(gimbal.status, maxLines: 2, style: const TextStyle(fontSize: 11, color: Colors.white54)),
            if (g) ...[
              const SizedBox(height: 10),
              Wrap(runSpacing: 6, children: [
                DjiStat(
                  label: 'Bateria',
                  value: pct == null ? '--' : '$pct%',
                  color: pct != null && pct <= 25 ? Colors.redAccent : Colors.white,
                ),
                DjiStat(
                  label: 'Modo',
                  value: m != null && m < Gimbal.modeNames.length ? Gimbal.modeNames[m] : '--',
                ),
              ]),
              const SizedBox(height: 6),
              Wrap(runSpacing: 6, children: [
                DjiStat(label: 'Giro', value: deg(gimbal.yaw)),
                DjiStat(label: 'Inclinação', value: deg(gimbal.pitch)),
                DjiStat(label: 'Rolagem', value: deg(gimbal.roll)),
              ]),
              const SizedBox(height: 12),
              DjiBigButton(
                label: (gimbal.direction ?? 1) == 0 ? 'Celular na vertical' : 'Celular na horizontal',
                icon: Icons.screen_rotation,
                color: const Color(0x33FFFFFF),
                onTap: () => gimbal.sendStateCmd(switchDirection: true),
              ),
              const SizedBox(height: 8),
              Row(children: [
                Expanded(child: DjiBigButton(label: 'Centralizar', icon: Icons.center_focus_strong, onTap: _recenter)),
                const SizedBox(width: 8),
                Expanded(
                  child: DjiBigButton(
                    label: 'Calibrar',
                    icon: Icons.tune,
                    color: const Color(0x33FFFFFF),
                    onTap: () {
                      setState(() => _panel = null);
                      _calibrate();
                    },
                  ),
                ),
              ]),
            ] else ...[
              const SizedBox(height: 12),
              DjiBigButton(label: 'Conectar', icon: Icons.bluetooth_searching, onTap: gimbal.autoConnect),
            ],
          ],
        ),
      ),
    );
  }

  List<double> _zoomOpts() {
    final o = <double>[];
    if (maxZoom >= 3) {
      o.add(3);
    } else if (maxZoom >= 2) {
      o.add(2);
    }
    o.add(1);
    if (minZoom < 0.95) o.add(minZoom);
    return o;
  }

  Widget _zoomPill() {
    final zo = _zoomOpts();
    if (zo.length < 2) return const SizedBox.shrink();
    return DjiZoomPill(
      options: zo,
      value: zoom,
      onSelect: (z) {
        HapticFeedback.selectionClick();
        _setZoom(z.clamp(minZoom, maxZoom).toDouble());
      },
    );
  }

  Widget _shutterBtn() => DjiShutter(
        photo: photoMode && !sweepMode,
        recording: recording || sweep != null,
        onTap: _shutter,
      );

  static const _modeNames = ['Foto', 'Vídeo', 'Varredura'];

  /// Coluna da direita (horizontal): lentes, disparador, galeria e modos.
  Widget _rightColumn() => SizedBox(
        width: 170,
        child: Row(
          children: [
            SizedBox(width: 50, child: Center(child: _zoomPill())),
            const SizedBox(width: 2),
            SizedBox(
              width: 80,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  DjiIcon(icon: Icons.flip_camera_ios_outlined, onTap: _switchCamera),
                  _shutterBtn(),
                  DjiGallery(path: lastPath, onTap: _openMedia),
                ],
              ),
            ),
            Expanded(
              child: Center(child: DjiModes(modes: _modeNames, selected: _modeIdx, onSelect: _setMode)),
            ),
          ],
        ),
      );

  /// Tudo que fica por cima da imagem. [top] e [right] deixam espaço para as barras fixas.
  List<Widget> _overlays({required bool portrait}) {
    final top = portrait ? 4.0 : 50.0;
    final right = portrait ? 8.0 : 176.0;
    const left = 60.0;
    final bottom = portrait ? 52.0 : 56.0;
    if (cleanMode) {
      return [
        Positioned(
          top: portrait ? 4 : 8,
          left: 4,
          child: DjiIcon(icon: Icons.visibility_outlined, onTap: () => setState(() => cleanMode = false)),
        ),
        if (recording) Positioned(top: 12, left: 0, right: 0, child: Center(child: _recBadge())),
        if (!portrait) Positioned(right: 24, top: 0, bottom: 0, child: Center(child: _shutterBtn())),
        if (sweep != null) Positioned(bottom: 12, left: 70, right: portrait ? 12 : 120, child: _sweepBar()),
        if (countdown != null) _countdown(),
      ];
    }
    return [
      if (!portrait) Positioned(top: 0, left: 0, right: 0, child: _topBar(portrait: false)),
      if (portrait && recording) Positioned(top: 8, left: 0, right: 0, child: Center(child: _recBadge())),
      Positioned(
        left: 2,
        top: top,
        bottom: portrait ? null : 8,
        child: Column(
          mainAxisSize: portrait ? MainAxisSize.min : MainAxisSize.max,
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: _leftTools(),
        ),
      ),
      if (!portrait) Positioned(right: 0, top: 52, bottom: 0, child: _rightColumn()),
      if (portrait) Positioned(right: 8, top: 0, bottom: 0, child: Center(child: _zoomPill())),
      if (_panel != 'rastreio' && sweep == null)
        Positioned(
          bottom: 6,
          left: portrait ? 0 : left,
          right: portrait ? 0 : right,
          child: Center(child: FittedBox(fit: BoxFit.scaleDown, child: _telemetry())),
        ),
      if (showDebug && _panel == null) Positioned(left: left + 4, top: top + 4, child: _debugPanel()),
      if (countdown != null) _countdown(),
      if (sweep != null) Positioned(bottom: 10, left: left + 10, right: right + 10, child: _sweepBar()),
      if (sweepMode && sweep == null && _panel == null)
        Positioned(
          right: portrait ? 60 : right,
          top: top,
          bottom: portrait ? bottom : 8,
          child: Center(child: SingleChildScrollView(child: _sweepCard())),
        ),
      if (_panel == 'rastreio')
        Positioned(
          bottom: 8,
          left: portrait ? 0 : left,
          right: portrait ? 0 : right,
          child: Center(child: FittedBox(fit: BoxFit.scaleDown, child: _trackPanel())),
        ),
      if (_panel == 'mais')
        Positioned(
          left: left,
          top: top,
          bottom: 8,
          child: Align(alignment: Alignment.bottomLeft, child: SingleChildScrollView(child: _moreList())),
        ),
      if (_panel == 'gimbal')
        Positioned(
          left: left,
          top: top,
          bottom: 8,
          child: Align(alignment: Alignment.centerLeft, child: SingleChildScrollView(child: _gimbalCard())),
        ),
      if (_panel == 'pro') Positioned(left: left, top: top, bottom: portrait ? null : 8, child: _proPanel(portrait ? 290 : 250)),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final landscape = MediaQuery.of(context).orientation == Orientation.landscape;
    return Scaffold(
      backgroundColor: Colors.black,
      body: landscape ? _buildLandscape() : _buildPortrait(),
    );
  }

  /// Horizontal: imagem na tela toda, controles flutuando por cima (estilo DJI).
  Widget _buildLandscape() {
    return Stack(
      fit: StackFit.expand,
      children: [
        _preview(),
        SafeArea(child: Stack(children: _overlays(portrait: false))),
      ],
    );
  }

  /// Vertical (Reels/TikTok): barra em cima, imagem no meio, modos e disparador embaixo.
  Widget _buildPortrait() {
    return Column(
      children: [
        SafeArea(bottom: false, child: _topBar(portrait: true)),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              _preview(),
              ..._overlays(portrait: true),
            ],
          ),
        ),
        const SizedBox(height: 6),
        DjiModes(modes: _modeNames, selected: _modeIdx, onSelect: _setMode, axis: Axis.horizontal),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 10, top: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                DjiGallery(path: lastPath, onTap: _openMedia),
                _shutterBtn(),
                DjiIcon(icon: Icons.flip_camera_ios_outlined, onTap: _switchCamera),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Tela com o registro: copiar para colar no chat ou apagar.
class LogScreen extends StatefulWidget {
  const LogScreen({super.key});

  @override
  State<LogScreen> createState() => _LogScreenState();
}

class _LogScreenState extends State<LogScreen> {
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: AppLog.export()));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Log copiado! Agora é só colar na conversa com o Claude.')));
  }

  @override
  Widget build(BuildContext context) {
    final lines = AppLog.lines;
    return Scaffold(
      appBar: AppBar(
        title: Text('Registro · v$appVersion'),
        actions: [
          IconButton(
            tooltip: 'Apagar',
            icon: const Icon(Icons.delete_outline),
            onPressed: () => setState(AppLog.clear),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _copy,
        icon: const Icon(Icons.copy),
        label: const Text('Copiar log'),
      ),
      body: lines.isEmpty
          ? const Center(child: Text('Nada registrado ainda'))
          : ListView.builder(
              reverse: true,
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 90),
              itemCount: lines.length,
              itemBuilder: (_, i) {
                final l = lines[lines.length - 1 - i];
                final err = l.contains('[ERRO]');
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 1),
                  child: Text(l,
                      style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11,
                          color: err ? Colors.redAccent : Colors.white70)),
                );
              },
            ),
    );
  }
}
