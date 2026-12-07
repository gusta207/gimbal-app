import 'dart:math' as math;

import 'calibration.dart';
import 'gimbal.dart';

/// Varredura de horizonte: gira de um ponto a outro em velocidade de cinema,
/// com começo e fim suaves (curva em "S").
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
  final Calib calib;
  final SweepConfig cfg;
  SweepRun(this.g, this.calib, this.cfg);

  double? _start;
  double _t = 0;
  int _dir = 1;
  int passes = 0;
  bool done = false;
  double lastErr = 0;

  double get progress => (_t / cfg.seconds).clamp(0.0, 1.0).toDouble();

  double step(double dt) {
    final yaw = g.yawUnwrapped;
    if (yaw == null || done) return 0;
    if (_start == null) {
      _start = yaw;
      _dir = cfg.toRight ? 1 : -1;
    }
    _t += dt;
    final T = cfg.seconds.toDouble();
    if (_t >= T) {
      passes++;
      if (!cfg.pingPong) {
        done = true;
        return 0;
      }
      _start = _start! + _dir * cfg.angle;
      _dir = -_dir;
      _t = 0;
    }
    final u = _t / T;
    final target = _start! + _dir * cfg.angle * (1 - math.cos(math.pi * u)) / 2;
    final vel = _dir * cfg.angle * math.pi / (2 * T) * math.sin(math.pi * u);
    lastErr = target - yaw;
    final want = (vel + 1.5 * lastErr).clamp(-60.0, 60.0).toDouble();
    if (want.abs() < 0.3) return 0;
    final cmd = calib.cmdForRate(want.abs());
    return want.sign * cmd * calib.panDir;
  }
}
