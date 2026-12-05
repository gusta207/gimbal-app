/// Controle de movimento do rastreio.
///
/// O problema de seguir alguém com a câmera: a IA demora para responder, e
/// enquanto ela pensa o gimbal continua girando. Quando a resposta chega, a
/// pessoa "já não está mais lá" e o gimbal passa do ponto, volta, passa de
/// novo (fica balançando).
///
/// Aqui o rastreador lembra quanto ele mesmo girou desde a foto analisada e
/// desconta esse movimento (preditor). Ele também aprende sozinho quanto a
/// imagem anda para cada comando de velocidade (ganho G), separa o movimento
/// da pessoa do movimento da câmera e, quando a pessoa está centralizada,
/// para de corrigir até ela realmente sair do centro (histerese).
class TrackProfile {
  final String name;
  final double deadZone; // dentro disso (fração de meia tela) o gimbal para
  final double kp; // força da correção pelo erro
  final double kd; // quanto segue a velocidade da própria pessoa
  final double vmax; // velocidade máxima (0..1 do motor)
  final double amax; // aceleração máxima por segundo (suavidade)

  const TrackProfile(this.name, this.deadZone, this.kp, this.kd, this.vmax, this.amax);
}

const vlogProfile = TrackProfile('Vlog', 0.10, 1.0, 0.3, 0.40, 1.6);
const esporteProfile = TrackProfile('Esporte', 0.06, 1.6, 0.6, 0.80, 4.0);

class _Axis {
  double est = 0; // onde a pessoa deve estar agora (-1..1), já descontando a câmera
  double meas = 0; // última medida da IA
  double pv = 0; // velocidade da própria pessoa na imagem (por s)
  double g = 1.0; // quanto a imagem anda por unidade de velocidade por segundo
  double v = 0; // velocidade comandada
  bool moving = false; // histerese: corrigindo ou parado no centro
  double? lastMeas;
  DateTime? lastFrame;
  // trava de segurança: girando no máximo sem o alvo chegar perto do centro
  DateTime? satSince;
  double satErr = 0;
  DateTime? pauseUntil;

  void reset() {
    pv = 0;
    v = 0;
    moving = false;
    lastMeas = null;
    lastFrame = null;
    satSince = null;
    pauseUntil = null;
  }
}

class Tracker {
  TrackProfile profile = vlogProfile;

  final _x = _Axis(), _y = _Axis();
  final List<(DateTime, double, double)> _hist = []; // comandos enviados (tempo, vx, vy)
  DateTime _lastFace = DateTime.fromMillisecondsSinceEpoch(0);

  double get vx => _x.v;
  double get vy => _y.v;
  double get ex => _x.meas;
  double get ey => _y.meas;
  double get gx => _x.g;
  double get gy => _y.g;
  bool get settled => !_x.moving && !_y.moving;

  /// Quantas vezes a trava de segurança parou o gimbal (alvo fora de alcance).
  int stalls = 0;

  bool get hasFace => DateTime.now().difference(_lastFace).inMilliseconds < 700;

  /// Integral da velocidade comandada (eixo 0 = x, 1 = y) entre dois instantes.
  double _integral(int axis, DateTime from, DateTime to) {
    if (!to.isAfter(from) || _hist.isEmpty) return 0;
    var sum = 0.0;
    for (var i = 0; i < _hist.length; i++) {
      final t0 = _hist[i].$1;
      final t1 = i + 1 < _hist.length ? _hist[i + 1].$1 : to;
      final a = t0.isAfter(from) ? t0 : from;
      final b = t1.isBefore(to) ? t1 : to;
      if (!b.isAfter(a)) continue;
      final v = axis == 0 ? _hist[i].$2 : _hist[i].$3;
      sum += v * b.difference(a).inMicroseconds / 1e6;
    }
    return sum;
  }

  /// Nova posição da pessoa vinda da IA.
  /// nx, ny: centro de -1 (esquerda/cima) a 1 (direita/baixo).
  /// frameTime: quando a imagem analisada foi capturada.
  void onFace(double nx, double ny, {DateTime? frameTime}) {
    final now = DateTime.now();
    final ft = frameTime ?? now;
    final fresh = now.difference(_lastFace).inMilliseconds < 500;
    _update(_x, 0, nx, ft, now, fresh);
    _update(_y, 1, ny, ft, now, fresh);
    _lastFace = now;
  }

  void _update(_Axis a, int axis, double m, DateTime ft, DateTime now, bool fresh) {
    if (fresh && a.lastMeas != null && a.lastFrame != null) {
      final dt = ft.difference(a.lastFrame!).inMicroseconds / 1e6;
      if (dt > 0.02 && dt < 0.6) {
        final j = _integral(axis, a.lastFrame!, ft); // quanto a câmera girou entre as duas fotos
        final de = m - a.lastMeas!;
        // aprende o ganho G quando a câmera girou o suficiente
        if (j.abs() > 0.02) {
          final gObs = -de / j;
          if (gObs > 0.1 && gObs < 5) a.g += (gObs - a.g) * 0.15;
          a.g = a.g.clamp(0.2, 4.0).toDouble();
        }
        // o que sobra é movimento da própria pessoa
        final pvObs = ((de + a.g * j) / dt).clamp(-3.0, 3.0).toDouble();
        a.pv += (pvObs - a.pv) * 0.35;
      }
    } else {
      a.pv = 0;
    }
    a.lastMeas = m;
    a.lastFrame = ft;
    a.meas = m;
    // desconta o quanto a câmera já girou desde que a foto foi tirada
    a.est = m - a.g * _integral(axis, ft, now) + a.pv * now.difference(ft).inMicroseconds / 1e6 * profile.kd;
  }

  void reset() {
    _x.reset();
    _y.reset();
    _hist.clear();
  }

  /// Chamado a cada ciclo de envio (dt em segundos).
  void step(double dt) {
    final now = DateTime.now();
    final age = now.difference(_lastFace).inMilliseconds;
    final has = age < 700;
    // sem leitura nova há muito tempo: vai parando
    final k = age < 300 ? 1.0 : (1 - (age - 300) / 400).clamp(0.0, 1.0).toDouble();
    for (final a in [_x, _y]) {
      var target = 0.0;
      final paused = a.pauseUntil != null && now.isBefore(a.pauseUntil!);
      if (paused) {
        a.moving = false;
      } else if (has) {
        final e = a.est;
        final dz = profile.deadZone;
        // histerese: só volta a corrigir quando sai bem do centro
        if (a.moving) {
          if (e.abs() < dz * 0.6 && a.pv.abs() < 0.15) a.moving = false;
        } else {
          if (e.abs() > dz * 1.8 || a.pv.abs() > 0.5) a.moving = true;
        }
        if (a.moving) {
          final ee = e.abs() <= dz * 0.5 ? 0.0 : e - e.sign * dz * 0.5;
          target = (profile.kp * ee + profile.kd * a.pv) * k;
          target = target.clamp(-profile.vmax, profile.vmax).toDouble();
        }
      } else {
        a.moving = false;
      }
      // girando no máximo há 2,5 s e o alvo não chegou mais perto do centro?
      // (fim de curso do gimbal ou a IA seguindo algo que se move junto) -> para um pouco
      if (target.abs() >= profile.vmax * 0.95 && has) {
        if (a.satSince == null) {
          a.satSince = now;
          a.satErr = a.meas.abs();
        } else if (now.difference(a.satSince!).inMilliseconds > 2500) {
          if (a.meas.abs() > a.satErr - 0.1) {
            a.pauseUntil = now.add(const Duration(milliseconds: 2500));
            a.moving = false;
            target = 0;
            stalls++;
          }
          a.satSince = null;
        }
      } else {
        a.satSince = null;
      }
      final lim = profile.amax * dt;
      a.v += (target - a.v).clamp(-lim, lim).toDouble();
      if (a.v.abs() < 0.004) a.v = 0;
      // entre uma leitura e outra, a pessoa "anda" na imagem conforme a câmera gira
      a.est -= a.g * a.v * dt;
      a.est += a.pv * profile.kd * dt;
      a.est = a.est.clamp(-1.5, 1.5).toDouble();
    }
    _hist.add((now, _x.v, _y.v));
    while (_hist.length > 2 && now.difference(_hist.first.$1).inMilliseconds > 1500) {
      _hist.removeAt(0);
    }
  }
}
