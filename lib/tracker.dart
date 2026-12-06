import 'calibration.dart';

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
  final double kp; // rapidez da correção (por segundo), já dividida pelo ganho aprendido G
  final double kd; // quanto da velocidade da própria pessoa ele acompanha (0..1)
  final double vmax; // velocidade máxima (0..1 do motor) na horizontal
  final double amax; // aceleração máxima por segundo (suavidade)
  final int startMs; // a pessoa precisa ficar fora do centro por esse tempo para ele reagir
  final double pvStart; // velocidade da pessoa que já faz ele reagir na hora

  const TrackProfile(this.name, this.deadZone, this.kp, this.kd, this.vmax, this.amax,
      {this.startMs = 0, this.pvStart = 0.6});
}

// Vlog: área central grande e só reage se você sair dela por 0,35 s
// (olhar para o lado ou mexer a cabeça não move o gimbal)
const vlogProfile = TrackProfile('Vlog', 0.15, 2.0, 0.3, 0.40, 1.6, startMs: 350, pvStart: 9);
// Esporte: no log ainda balançava (±0,6 de um lado ao outro na velocidade máxima)
const esporteProfile = TrackProfile('Esporte', 0.09, 1.8, 0.5, 0.60, 1.8, startMs: 100, pvStart: 1.0);

/// Com calibração, 1,0 de velocidade interna vale isso em graus/s (giro e inclinação).
/// Vlog (máx 0,40) ≈ 24°/s; Esporte (máx 0,60) ≈ 36°/s. A calibração mostrou que
/// o motor chega a ~50°/s com só 50% de comando: rápido demais para filmar.
const _refPanDeg = 60.0;
const _refTiltDeg = 30.0;

/// O gimbal não muda de velocidade na hora: ele mesmo suaviza os comandos.
/// Esse atraso entra na conta de quanto a câmera já girou (medido na calibração).
double _motorLag = 0.22;

/// O eixo vertical (inclinação) tem curso curto: anda mais devagar que o horizontal.
const _tiltScale = 0.5;

/// Quanto da velocidade da pessoa entra na previsão de onde ela estará.
const _predict = 0.7;

class _Axis {
  double est = 0; // onde a pessoa deve estar agora (-1..1), já descontando a câmera
  double meas = 0; // última medida da IA
  double pv = 0; // velocidade da própria pessoa na imagem (por s)
  double g = 1.0; // quanto a imagem anda por unidade de velocidade por segundo
  double v = 0; // velocidade comandada
  double vAct = 0; // velocidade que o motor realmente tem (com o atraso dele)
  bool moving = false; // histerese: corrigindo ou parado no centro
  double? lastMeas;
  DateTime? lastFrame;
  // trava de segurança: girando no máximo sem o alvo chegar perto do centro
  DateTime? satSince;
  double satErr = 0;
  DateTime? pauseUntil;
  DateTime? outSince; // desde quando está fora do centro (antes de começar a corrigir)

  void reset() {
    pv = 0;
    v = 0;
    vAct = 0;
    moving = false;
    lastMeas = null;
    lastFrame = null;
    satSince = null;
    pauseUntil = null;
    outSince = null;
  }
}

class Tracker {
  TrackProfile profile = vlogProfile;

  final _x = _Axis(), _y = _Axis();
  final List<(DateTime, double, double)> _hist = []; // comandos enviados (tempo, vx, vy)
  DateTime _lastFace = DateTime.fromMillisecondsSinceEpoch(0);

  /// Abaixo de ~16% da velocidade o motor do gimbal nem se mexe (visto no log:
  /// comandos de 116–121 não moviam nada). Então qualquer movimento pedido
  /// começa já acima desse mínimo.
  /// (sem calibração usa 16%; com calibração, o valor medido em cada eixo)
  double minOutX = 0.16, minOutY = 0.16;
  // quanto de comando por unidade de velocidade interna (sem calibração: o resto até 1)
  double scaleX = 0.84, scaleY = 0.84;

  static double _out(double v, double minOut, double scale) {
    final m = v.abs();
    if (m < 0.005) return 0;
    // perto de zero sobe aos poucos até o mínimo (sem tranco perto do centro)
    if (m < 0.05) return v / 0.05 * (minOut + scale * 0.05);
    return v.sign * (minOut + scale * m).clamp(0.0, 1.0).toDouble();
  }

  /// Velocidade a enviar ao gimbal (-1..1), já compensando o mínimo do motor.
  double get vx => _out(_x.v, minOutX, scaleX);
  double get vy => _out(_y.v, minOutY, scaleY);

  /// Usa os números medidos na calibração.
  void applyCalib(Calib c) {
    if (!c.valid) {
      minOutX = minOutY = 0.16;
      scaleX = scaleY = 0.84;
      _motorLag = 0.22;
      return;
    }
    minOutX = c.panMin;
    minOutY = c.tiltMin;
    // converte a velocidade interna em graus/s de verdade usando a rapidez medida
    if (c.panRate > 5) scaleX = (_refPanDeg / c.panRate).clamp(0.1, 1.0).toDouble();
    if (c.tiltRate > 5) scaleY = (_refTiltDeg / c.tiltRate).clamp(0.1, 1.0).toDouble();
    _motorLag = c.lag;
  }
  double get ex => _x.meas;
  double get ey => _y.meas;
  double get gx => _x.g;
  double get gy => _y.g;
  bool get settled => !_x.moving && !_y.moving;

  /// Quantas vezes a trava de segurança parou o gimbal (alvo fora de alcance).
  int stalls = 0;

  /// Altura onde o alvo deve ficar (-1 topo, 0 meio). Rosto um pouco acima do meio
  /// fica mais bonito no vídeo e pede menos inclinação do gimbal.
  double yTarget = 0;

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
    _update(_y, 1, ny - yTarget, ft, now, fresh);
    _lastFace = now;
  }

  void _update(_Axis a, int axis, double m, DateTime ft, DateTime now, bool fresh) {
    // passou para o outro lado do centro enquanto corrigia: freia
    final prev = a.lastMeas;
    if (fresh && prev != null && a.moving && prev * m < 0 && m.abs() > profile.deadZone * 0.5) {
      a.v *= 0.4;
    }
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
    final e = m - a.g * _integral(axis, ft, now) + a.pv * now.difference(ft).inMicroseconds / 1e6 * _predict;
    // suaviza a tremidinha da caixa do rosto entre uma leitura e outra
    a.est = fresh ? a.est + (e - a.est) * 0.6 : e;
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
    // perdeu o alvo: para rápido (antes continuava girando ~0,5 s e jogava a câmera longe)
    final k = age < 200 ? 1.0 : (1 - (age - 200) / 200).clamp(0.0, 1.0).toDouble();
    for (final a in [_x, _y]) {
      final scale = identical(a, _y) ? _tiltScale : 1.0;
      final vmax = profile.vmax * scale;
      var target = 0.0;
      final paused = a.pauseUntil != null && now.isBefore(a.pauseUntil!);
      if (paused) {
        a.moving = false;
      } else if (has) {
        final e = a.est;
        // na vertical a área central é maior (o eixo tem pouco curso e oscilava)
        final dz = identical(a, _y) ? profile.deadZone * 1.5 : profile.deadZone;
        // histerese: para ao chegar perto do centro e só volta a corrigir
        // quando a pessoa sai da área central por um tempinho
        if (a.moving) {
          if (e.abs() < dz * 0.8 && a.pv.abs() < 0.3) {
            a.moving = false;
            a.outSince = null;
          }
        } else if (a.pv.abs() > profile.pvStart) {
          a.moving = true;
        } else if (e.abs() > dz * 1.6) {
          a.outSince ??= now;
          if (now.difference(a.outSince!).inMilliseconds >= profile.startMs) a.moving = true;
        } else {
          a.outSince = null;
        }
        if (a.moving) {
          final ee = e.abs() <= dz * 0.5 ? 0.0 : e - e.sign * dz * 0.5;
          // dividir pelo G aprendido deixa a reação igual em qualquer gimbal:
          // gimbal que gira rápido recebe comandos menores
          final g = a.g < 0.8 ? 0.8 : a.g;
          target = (profile.kp * ee + profile.kd * a.pv) / g * k * scale;
          target = target.clamp(-vmax, vmax).toDouble();
        }
      } else {
        a.moving = false;
      }
      // girando no máximo há 2,5 s e o alvo não chegou mais perto do centro?
      // (fim de curso do gimbal ou a IA seguindo algo que se move junto) -> para um pouco
      if (target.abs() >= vmax * 0.95 && has) {
        if (a.satSince == null) {
          a.satSince = now;
          a.satErr = a.meas.abs();
        } else if (now.difference(a.satSince!).inMilliseconds > (identical(a, _y) ? 1200 : 2500)) {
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
      // o motor chega na velocidade pedida com atraso
      a.vAct += (a.v - a.vAct) * (dt / _motorLag).clamp(0.0, 1.0);
      // entre uma leitura e outra, a pessoa "anda" na imagem conforme a câmera gira
      a.est -= a.g * a.vAct * dt;
      a.est += a.pv * _predict * dt;
      a.est = a.est.clamp(-1.5, 1.5).toDouble();
    }
    _hist.add((now, _x.vAct, _y.vAct));
    while (_hist.length > 2 && now.difference(_hist.first.$1).inMilliseconds > 1500) {
      _hist.removeAt(0);
    }
  }
}
