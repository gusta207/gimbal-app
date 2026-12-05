/// Controle de movimento do tracking: transforma a posição do rosto na tela
/// em velocidade de motor, com zona morta, previsão e limite de aceleração.
class TrackProfile {
  final String name;
  final double deadZone; // fração da tela (0..1) em que o gimbal não reage
  final double kp; // força da correção pelo erro
  final double kd; // força da previsão (velocidade do rosto na tela)
  final double vmax; // velocidade máxima (0..1 do motor)
  final double amax; // aceleração máxima (por segundo) -> suavidade

  const TrackProfile(
      this.name, this.deadZone, this.kp, this.kd, this.vmax, this.amax);
}

const vlogProfile = TrackProfile('Vlog', 0.12, 1.4, 0.25, 0.45, 1.6);
const esporteProfile = TrackProfile('Esporte', 0.08, 1.5, 0.3, 0.75, 3.5);

class Tracker {
  TrackProfile profile = vlogProfile;

  /// Velocidade comandada atual, de -1 a 1 em cada eixo.
  double vx = 0, vy = 0;

  double _ex = 0, _ey = 0; // erro atual (-1..1)
  double _fvx = 0, _fvy = 0; // velocidade do rosto na tela (filtrada)
  double? _lex, _ley;
  DateTime? _lastT;
  DateTime _lastFace = DateTime.fromMillisecondsSinceEpoch(0);

  double get ex => _ex;
  double get ey => _ey;

  bool get hasFace =>
      DateTime.now().difference(_lastFace).inMilliseconds < 600;

  /// nx, ny: centro do rosto de -1 (esquerda/cima) a 1 (direita/baixo).
  void onFace(double nx, double ny) {
    final now = DateTime.now();
    final recent = now.difference(_lastFace).inMilliseconds < 400;
    if (recent && _lastT != null && _lex != null) {
      final dt = now.difference(_lastT!).inMicroseconds / 1e6;
      if (dt > 0.005) {
        _fvx += ((nx - _lex!) / dt - _fvx) * 0.3;
        _fvy += ((ny - _ley!) / dt - _fvy) * 0.3;
      }
    } else {
      _fvx = 0;
      _fvy = 0;
    }
    // passou do centro desde a última leitura? freia para não ficar indo e voltando
    if (recent && _lex != null) {
      if (_lex! * nx < 0 && nx.abs() > 0.02) vx = 0;
      if (_ley! * ny < 0 && ny.abs() > 0.02) vy = 0;
    }
    _lex = nx;
    _ley = ny;
    _lastT = now;
    _lastFace = now;
    _ex = nx;
    _ey = ny;
  }

  void reset() {
    vx = 0;
    vy = 0;
    _fvx = 0;
    _fvy = 0;
  }

  /// Chamado a cada ciclo de envio (dt em segundos).
  void step(double dt) {
    var tx = 0.0, ty = 0.0;
    if (hasFace) {
      // leitura velha (IA atrasada): o gimbal já andou, então reage menos
      final age = DateTime.now().difference(_lastFace).inMilliseconds;
      final k = age < 150 ? 1.0 : (1 - (age - 150) / 300).clamp(0.0, 1.0).toDouble();
      tx = _cmd(_ex, _fvx) * k;
      ty = _cmd(_ey, _fvy) * k;
    }
    vx = _ramp(vx, tx, dt);
    vy = _ramp(vy, ty, dt);
  }

  double _cmd(double e, double fv) {
    final p = profile;
    final m = e.abs();
    final ee = m <= p.deadZone ? 0.0 : e.sign * (m - p.deadZone) / (1 - p.deadZone);
    // previsão só ajuda quando a pessoa está se afastando do centro;
    // se está voltando, não empurra mais (evita passar do ponto)
    final pred = (fv * e > 0) ? p.kd * fv : 0.0;
    var v = p.kp * ee + pred;
    if (ee == 0 && fv.abs() < 0.3) v = 0;
    return v.clamp(-p.vmax, p.vmax).toDouble();
  }

  double _ramp(double cur, double target, double dt) {
    final lim = profile.amax * dt;
    final d = (target - cur).clamp(-lim, lim);
    return cur + d;
  }
}
