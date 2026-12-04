import 'dart:async';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'gimbal.dart';
import 'tracker.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  runApp(const GimbalApp());
}

class GimbalApp extends StatelessWidget {
  const GimbalApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Gimbal',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true),
      home: const CameraScreen(),
    );
  }
}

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

  bool busy = false;
  bool tracking = false;
  bool recording = false;
  bool invPan = false;
  bool invTilt = false;
  int? trackId;
  Rect? faceBox;
  Size? imgSize;

  Offset joy = Offset.zero;
  bool joyActive = false;

  Timer? tick;
  DateTime lastTick = DateTime.now();
  int idleSends = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    gimbal.addListener(_refresh);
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
    tick?.cancel();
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

  // ---------------- Câmera ----------------

  Future<void> _startCamera() async {
    final old = ctrl;
    ctrl = null;
    if (mounted) setState(() {});
    await old?.dispose();

    final c = CameraController(
      cams[camIdx],
      ResolutionPreset.veryHigh,
      enableAudio: true,
      imageFormatGroup: ImageFormatGroup.nv21,
    );
    try {
      await c.initialize();
      await c.startImageStream(_onImage);
      ctrl = c;
    } catch (e) {
      _toast('Erro na câmera: $e');
    }
    if (mounted) setState(() {});
  }

  Future<void> _switchCamera() async {
    if (recording || cams.length < 2) return;
    camIdx = (camIdx + 1) % cams.length;
    faceBox = null;
    trackId = null;
    tracker.reset();
    await _startCamera();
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
    if (faces.isEmpty) {
      setState(() => faceBox = null);
      return;
    }

    // Mantém a mesma pessoa; se ela sumir, pega o maior rosto.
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

    setState(() {
      faceBox = b;
      imgSize = upright;
    });
  }

  // ---------------- Envio pro gimbal ----------------

  void _onTick() {
    final now = DateTime.now();
    final dt = now.difference(lastTick).inMicroseconds / 1e6;
    lastTick = now;
    if (!gimbal.connected) return;

    var px = 0.0, py = 0.0;
    if (joyActive) {
      px = joy.dx;
      py = joy.dy;
      tracker.reset();
    } else if (tracking) {
      tracker.step(dt);
      px = tracker.vx;
      py = tracker.vy;
      if (_isFront) px = -px; // a câmera frontal olha pro outro lado
    }
    if (invPan) px = -px;
    if (invTilt) py = -py;

    final neutral = px.abs() < 0.01 && py.abs() < 0.01;
    if (neutral) {
      if (idleSends >= 3) return; // como o app original: "parado" 3 vezes
      idleSends++;
    } else {
      idleSends = 0;
    }
    gimbal.sendSpeed(128 + (px * 127).round(), 128 + (py * 127).round());
  }

  // ---------------- Gravação ----------------

  Future<void> _toggleRecord() async {
    final c = ctrl;
    if (c == null) return;
    try {
      if (!recording) {
        if (!await Gal.hasAccess()) await Gal.requestAccess();
        await c.stopImageStream();
        await c.startVideoRecording(onAvailable: _onImage);
        setState(() => recording = true);
      } else {
        final file = await c.stopVideoRecording();
        setState(() => recording = false);
        await Gal.putVideo(file.path, album: 'Gimbal');
        _toast('Vídeo salvo na Galeria (álbum Gimbal)');
        await c.startImageStream(_onImage);
      }
    } catch (e) {
      _toast('Erro na gravação: $e');
    }
  }

  // ---------------- Interface ----------------

  void _toast(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(m), duration: const Duration(seconds: 2)));
  }

  Future<void> _savePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('invPan', invPan);
    await prefs.setBool('invTilt', invTilt);
  }

  void _openSettings() {
    showModalBottomSheet(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: const Text('Gimbal'),
                subtitle: Text('${gimbal.status}'
                    '${gimbal.name.isNotEmpty ? '\nModelo: ${gimbal.name}' : ''}'),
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
    final esporte = tracker.profile == esporteProfile;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Center(
            child: (c == null || !c.value.isInitialized)
                ? const CircularProgressIndicator()
                : CameraPreview(
                    c,
                    child: CustomPaint(
                      painter: FacePainter(
                        box: tracking ? faceBox : null,
                        imageSize: imgSize,
                        mirror: _isFront,
                      ),
                    ),
                  ),
          ),

          // Barra de cima
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  Expanded(
                    child: GestureDetector(
                      onTap: gimbal.connected ? null : gimbal.autoConnect,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              gimbal.connected ? Icons.bluetooth_connected : Icons.bluetooth,
                              size: 18,
                              color: gimbal.connected ? Colors.greenAccent : Colors.white70,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                gimbal.connected && gimbal.yaw != null
                                    ? '${gimbal.status}  •  ${gimbal.yaw!.toStringAsFixed(0)}°'
                                    : gimbal.status,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: _switchCamera,
                    icon: const Icon(Icons.cameraswitch),
                  ),
                  IconButton(
                    onPressed: _openSettings,
                    icon: const Icon(Icons.settings),
                  ),
                ],
              ),
            ),
          ),

          // Parte de baixo
          Align(
            alignment: Alignment.bottomCenter,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Joystick(
                          onChanged: (o, active) {
                            joy = o;
                            joyActive = active;
                          },
                        ),
                        const Spacer(),
                        SegmentedButton<bool>(
                          segments: const [
                            ButtonSegment(value: false, label: Text('Vlog')),
                            ButtonSegment(value: true, label: Text('Esporte')),
                          ],
                          selected: {esporte},
                          onSelectionChanged: (s) => setState(() {
                            tracker.profile = s.first ? esporteProfile : vlogProfile;
                          }),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        _RoundButton(
                          icon: tracking ? Icons.person_pin_circle : Icons.person_search,
                          label: tracking ? 'Seguindo' : 'Seguir',
                          active: tracking,
                          onTap: () => setState(() {
                            tracking = !tracking;
                            trackId = null;
                            faceBox = null;
                            tracker.reset();
                          }),
                        ),
                        GestureDetector(
                          onTap: _toggleRecord,
                          child: Container(
                            width: 76,
                            height: 76,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.white, width: 4),
                            ),
                            child: Center(
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 200),
                                width: recording ? 28 : 58,
                                height: recording ? 28 : 58,
                                decoration: BoxDecoration(
                                  color: Colors.red,
                                  borderRadius: BorderRadius.circular(recording ? 6 : 29),
                                ),
                              ),
                            ),
                          ),
                        ),
                        _RoundButton(
                          icon: Icons.center_focus_strong,
                          label: 'Parar',
                          active: false,
                          onTap: () {
                            tracker.reset();
                            idleSends = 0;
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RoundButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  const _RoundButton({
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: active ? Colors.greenAccent.withOpacity(0.9) : Colors.black54,
            ),
            child: Icon(icon, color: active ? Colors.black : Colors.white),
          ),
          const SizedBox(height: 4),
          Text(label, style: const TextStyle(fontSize: 12)),
        ],
      ),
    );
  }
}

/// Joystick na tela: arrastar gira o gimbal; soltar para suavemente.
class Joystick extends StatefulWidget {
  final void Function(Offset value, bool active) onChanged;
  const Joystick({super.key, required this.onChanged});

  @override
  State<Joystick> createState() => _JoystickState();
}

class _JoystickState extends State<Joystick> {
  static const double size = 120;
  Offset knob = Offset.zero;

  void _update(Offset local) {
    final c = const Offset(size / 2, size / 2);
    var d = local - c;
    final r = size / 2;
    if (d.distance > r) d = d / d.distance * r;
    setState(() => knob = d);
    var v = Offset(d.dx / r, d.dy / r);
    // curva suave: movimentos pequenos ficam mais precisos
    v = Offset(v.dx * v.dx.abs(), v.dy * v.dy.abs());
    widget.onChanged(v, true);
  }

  void _end() {
    setState(() => knob = Offset.zero);
    widget.onChanged(Offset.zero, false);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onPanStart: (d) => _update(d.localPosition),
      onPanUpdate: (d) => _update(d.localPosition),
      onPanEnd: (_) => _end(),
      onPanCancel: _end,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.black45,
          border: Border.all(color: Colors.white38),
        ),
        child: Center(
          child: Transform.translate(
            offset: knob,
            child: Container(
              width: 44,
              height: 44,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: Colors.white70,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Desenha o quadro em volta do rosto que está sendo seguido.
class FacePainter extends CustomPainter {
  final Rect? box;
  final Size? imageSize;
  final bool mirror;

  FacePainter({required this.box, required this.imageSize, required this.mirror});

  @override
  void paint(Canvas canvas, Size size) {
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
    final paint = Paint()
      ..color = Colors.greenAccent
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3;
    canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(12)), paint);
    final c = rect.center;
    canvas.drawCircle(c, math.max(3, rect.width * 0.02), paint..style = PaintingStyle.fill);
  }

  @override
  bool shouldRepaint(covariant FacePainter old) =>
      old.box != box || old.imageSize != imageSize || old.mirror != mirror;
}
