import 'calibration.dart';
import 'gimbal.dart';

/// Varredura de horizonte.
///
/// Desde a v0.27 usa o comando de posição do próprio gimbal (o mesmo do
/// motionlapse do app original): o app diz "vá até X graus a Y°/s" e o
/// motor faz o movimento sozinho, liso, sem o app ficar corrigindo.
class SweepConfig {
  double angle; // graus
  int seconds; // duração de uma passada
  bool toRight; // esquerda -> direita
  bool pingPong; // vai e volta até parar
  bool record; // grava junto
  SweepConfig({this.angle = 90, this.seconds = 15, this.toRight = true, this.pingPong = false, this.record = true});

  String describe() => '${angle.round()}° em ${seconds}s ${toRight ? '→' : '←'}${pingPong ? ' vai-e-volta' : ''}';
}

class SweepRun {
  final Gimbal g;
  final Calib calib; // não é mais usada (fica para não mudar quem chama)
  final SweepConfig cfg;
  SweepRun(this.g, this.calib, this.cfg);

  final _points = <double>[]; // alvos da passada (giro "sem volta", em graus)
  int _i = 0;
  int _dir = 1; // +1 aumenta o giro
  double? _passStart;
  int _pitch = 0;
  DateTime _sentAt = DateTime.now();
  double _legTime = 0; // segundos esperados para o trecho atual
  int passes = 0;
  bool done = false;
  double lastErr = 0; // quanto falta para o alvo atual (log)
  double progress = 0; // 0..1 da passada atual

  double get speedDps => cfg.angle / cfg.seconds;

  /// Chamar a cada volta do laço de controle (não manda velocidade: o gimbal anda sozinho).
  void tick() {
    final yaw = g.yawUnwrapped;
    if (yaw == null || done) return;
    if (_passStart == null) {
      _passStart = yaw;
      _dir = cfg.toRight ? 1 : -1;
      _pitch = (g.pitch ?? 0).round();
      _plan(yaw);
      _go(yaw);
      return;
    }
    progress = ((yaw - _passStart!) * _dir / cfg.angle).clamp(0.0, 1.0).toDouble();
    final target = _points[_i];
    lastErr = target - yaw;
    final late = DateTime.now().difference(_sentAt).inMilliseconds / 1000 > _legTime * 1.5 + 3;
    if (lastErr.abs() > 1.5 && !late) return;
    if (_i < _points.length - 1) {
      _i++;
      _go(yaw);
      return;
    }
    passes++;
    if (!cfg.pingPong) {
      done = true;
      return;
    }
    // volta pelo mesmo caminho
    _passStart = target;
    _dir = -_dir;
    _plan(target);
    _go(yaw);
  }

  /// Divide a passada em trechos de até 120° (o gimbal vai sempre pelo caminho mais curto).
  void _plan(double from) {
    _points.clear();
    final n = (cfg.angle / 120).ceil();
    for (var k = 1; k <= n; k++) {
      _points.add(from + _dir * cfg.angle * k / n);
    }
    _i = 0;
  }

  void _go(double yawNow) {
    final t = _points[_i];
    final speed = (speedDps * 100).round().clamp(30, 9000).toInt(); // em 0,01°/s
    _legTime = (t - yawNow).abs() / speedDps;
    _sentAt = DateTime.now();
    // o gimbal entende o giro entre -180° e 180°
    final raw = ((t + 180) % 360) - 180;
    // modo 0: respeita a velocidade (o modo 15 ignora e vai rápido — teste ao vivo v0.29).
    // No fim, _endSweep -> resumeSpeed destrava com uma posição no modo 15.
    g.sendAngle(yaw: raw.round(), pitch: _pitch, speed: speed, mode: 0);
  }
}
