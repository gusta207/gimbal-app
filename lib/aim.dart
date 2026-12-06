import 'calibration.dart';
import 'gimbal.dart';

/// Rastreio por "mira": em vez de reagir à posição na tela (que também se mexe
/// quando a câmera gira), converte a pessoa numa DIREÇÃO NA SALA usando os
/// ângulos reais do gimbal. Pessoa parada = direção parada = gimbal parado.
///
/// Ele só muda a mira quando a pessoa realmente se desloca além de uma margem
/// (alguns graus) e vai até lá de forma suave, com velocidade e aceleração
/// limitadas. Se perder a pessoa, fica parado onde está.
class AimProfile {
  final double moveDeg; // quanto a pessoa precisa se deslocar (graus) para ele mexer
  final int holdMs; // por quanto tempo fora da margem antes de mexer
  final double smooth; // suavização da posição medida (0..1, menor = mais suave)
  final double k; // rapidez de chegar na mira (por segundo)
  final double vmax; // velocidade máxima (graus/s)
  final double amax; // aceleração máxima (graus/s²)
  const AimProfile(this.moveDeg, this.holdMs, this.smooth, this.k, this.vmax, this.amax);
}

const aimVlog = AimProfile(5.0, 300, 0.35, 2.0, 25, 50);
const aimEsporte = AimProfile(2.5, 80, 0.55, 3.0, 40, 100);

class _Ax {
  double? meas; // direção da pessoa (graus), suavizada
  double? goal; // para onde o gimbal está mirando
  bool following = false;
  DateTime? outSince;
  double v = 0; // velocidade atual pedida (graus/s)

  void reset() {
    meas = null;
    goal = null;
    following = false;
    outSince = null;
    v = 0;
  }
}

class AimTracker {
  AimProfile profile = aimVlog;
  final Gimbal g;
  Calib calib = Calib();
  AimTracker(this.g);

  final _x = _Ax(), _y = _Ax();
  DateTime _lastSeen = DateTime.fromMillisecondsSinceEpoch(0);

  /// Altura onde o alvo deve ficar na tela (-1 topo, 0 meio).
  double yTarget = 0;
  bool front = true; // câmera frontal?
  bool portrait = true; // celular em pé?
  bool flipX = false, flipY = false; // ajustes manuais (Inverter giro/inclinação)

  // limites de inclinação (vistos no log: ~-36° e ~+45°)
  static const _pitchMin = -30.0, _pitchMax = 38.0;

  /// Só funciona com calibração e com os ângulos chegando do gimbal.
  bool get ready =>
      calib.valid && calib.panRate > 5 && calib.tiltRate > 5 && g.connected && g.angleFresh;

  // Metade do campo de visão (graus). Valores de propósito um pouco menores que o
  // real: assim ele nunca passa do ponto; no máximo chega em 2 passos.
  double get _halfX => front ? (portrait ? 22.0 : 32.0) : (portrait ? 24.0 : 34.0);
  double get _halfY => front ? (portrait ? 32.0 : 22.0) : (portrait ? 34.0 : 24.0);
  // direção: na frontal, pessoa à direita = aumentar o giro; na traseira, o contrário
  // (frontal confirmado nos testes; traseira deduzida)
  double get _sx => (front ? 1.0 : -1.0) * (flipX ? -1 : 1);
  double get _sy => (front ? 1.0 : -1.0) * (flipY ? -1 : 1);

  double? get goalYaw => _x.goal;
  double? get goalPitch => _y.goal;
  bool get following => _x.following || _y.following;

  void reset() {
    _x.reset();
    _y.reset();
  }

  /// Nova detecção. nx, ny de -1 a 1 (posição na imagem em pé, sem espelho).
  void onDetect(double nx, double ny, DateTime frameTime) {
    final a = g.angleAt(frameTime);
    if (a == null) return;
    _lastSeen = DateTime.now();
    final wx = a.yaw + _sx * nx * _halfX;
    final wy = a.pitch + _sy * (ny - yTarget) * _halfY;
    _feed(_x, wx);
    _feed(_y, wy.clamp(_pitchMin, _pitchMax).toDouble());
  }

  void _feed(_Ax ax, double w) {
    ax.meas = ax.meas == null ? w : ax.meas! + (w - ax.meas!) * profile.smooth;
    ax.goal ??= ax.meas;
  }

  /// Comandos para o gimbal agora: (pan, tilt) em -1..1 (128 + x*127).
  (double, double) step(double dt) {
    final seen = DateTime.now().difference(_lastSeen).inMilliseconds < 600;
    final px = _axis(_x, g.yawUnwrapped, dt, seen, profile.moveDeg, calib.panMin, calib.panRate, calib.panDir);
    final py = _axis(_y, g.pitch, dt, seen, profile.moveDeg * 1.4, calib.tiltMin, calib.tiltRate, calib.tiltDir);
    return (px, py);
  }

  double _axis(_Ax ax, double? now, double dt, bool seen, double moveDeg, double minOut, double rate, int dir) {
    var want = 0.0;
    if (now != null && ax.goal != null && ax.meas != null) {
      if (seen) {
        final off = ax.meas! - ax.goal!;
        if (ax.following) {
          // seguindo: a mira acompanha a pessoa; para quando ela sossega e o gimbal chegou
          ax.goal = ax.meas;
          if ((now - ax.goal!).abs() < 1.5 && ax.v.abs() < 3) {
            ax.following = false;
            ax.outSince = null;
          }
        } else if (off.abs() > moveDeg) {
          ax.outSince ??= DateTime.now();
          if (DateTime.now().difference(ax.outSince!).inMilliseconds >= profile.holdMs) {
            ax.following = true;
            ax.goal = ax.meas;
          }
        } else {
          ax.outSince = null;
        }
      }
      // vai até a mira (mesmo sem ver a pessoa: termina o movimento e para)
      final err = ax.goal! - now;
      if (err.abs() > 1.2) want = (profile.k * err).clamp(-profile.vmax, profile.vmax).toDouble();
    }
    // aceleração limitada = movimento suave
    final lim = profile.amax * dt;
    ax.v += (want - ax.v).clamp(-lim, lim).toDouble();
    if (want == 0 && ax.v.abs() < 2) ax.v = 0;
    if (ax.v == 0) return 0;
    // graus/s -> comando do motor (medido na calibração). dir: +1 se comando > 128 aumenta o ângulo
    final cmd = (minOut + ax.v.abs() / rate).clamp(0.0, 0.9).toDouble();
    return ax.v.sign * cmd * dir;
  }

  String describe() =>
      'mira ${_x.goal?.toStringAsFixed(0) ?? '-'}°/${_y.goal?.toStringAsFixed(0) ?? '-'}° '
      'agora ${g.yawUnwrapped?.toStringAsFixed(0) ?? '-'}°/${g.pitch?.toStringAsFixed(0) ?? '-'}° '
      'pessoa ${_x.meas?.toStringAsFixed(0) ?? '-'}°/${_y.meas?.toStringAsFixed(0) ?? '-'}° '
      '${following ? 'seguindo' : 'parado'} vel ${_x.v.toStringAsFixed(0)}/${_y.v.toStringAsFixed(0)}°/s';
}
