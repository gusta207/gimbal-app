import 'dart:async';
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

import 'gimbal.dart';
import 'log.dart';

/// Resultado da calibração do movimento do gimbal.
/// Velocidades são frações de 0..1 (1 = comando máximo, 128 ± 127).
class Calib {
  double panMin; // menor velocidade que faz o giro lateral se mexer
  double tiltMin; // idem para a inclinação
  double panRate; // rapidez: graus/s a mais para cada 100% de comando acima do mínimo (giro)
  double tiltRate; // idem inclinação
  double lag; // segundos até o motor responder ao comando
  int panDir; // +1: pan > 128 aumenta o ângulo de giro lido do gimbal
  int tiltDir; // +1: tilt > 128 aumenta a inclinação lida do gimbal
  bool exclusive; // o gimbal só obedece um eixo por vez (giro OU inclinação)
  Map<double, double> panTable; // comando (0..1) -> graus/s medidos no giro
  Map<double, double> tiltTable; // idem inclinação
  bool valid;

  Calib({
    this.panMin = 0.16,
    this.tiltMin = 0.16,
    this.panRate = 0,
    this.tiltRate = 0,
    this.lag = 0.22,
    this.panDir = 0,
    this.tiltDir = 0,
    this.exclusive = true,
    Map<double, double>? panTable,
    Map<double, double>? tiltTable,
    this.valid = false,
  })  : panTable = panTable ?? {},
        tiltTable = tiltTable ?? {};

  /// Comando (0..1) para girar a [degps] graus/s, usando a tabela medida
  /// (ou a reta mínimo + rapidez, se a tabela não existir).
  double cmdForRate(double degps, {bool tilt = false}) {
    if (degps <= 0) return 0;
    final table = tilt ? tiltTable : panTable;
    final slope = tilt ? tiltRate : panRate;
    final ks = table.keys.toList()..sort();
    if (ks.length >= 3) {
      // tabela "sempre crescente" (o motor às vezes mede menos numa velocidade maior)
      final pts = <(double, double)>[(0.0, 0.0)];
      var best = 0.0;
      for (final k in ks) {
        final r = table[k]!;
        if (r > best + 0.3) {
          best = r;
          pts.add((k, r));
        }
      }
      for (var i = 1; i < pts.length; i++) {
        final (s0, r0) = pts[i - 1];
        final (s1, r1) = pts[i];
        if (degps <= r1) return s0 + (s1 - s0) * (degps - r0) / (r1 - r0);
      }
      final (sl, rl) = pts.last;
      final extra = slope > 5 ? (degps - rl) / slope : 0.0;
      return (sl + extra).clamp(0.0, 0.9).toDouble();
    }
    return ((tilt ? tiltMin : panMin) + degps / (slope > 5 ? slope : 140)).clamp(0.0, 0.9).toDouble();
  }

  /// O eixo tem tabela medida (3+ velocidades)?
  bool hasTable({bool tilt = false}) => (tilt ? tiltTable : panTable).length >= 3;

  static Map<double, double> _readTable(SharedPreferences p, String key) => {
        for (final s in p.getStringList(key) ?? const <String>[])
          if (s.split(':').length == 2) double.parse(s.split(':')[0]): double.parse(s.split(':')[1]),
      };

  static Future<Calib> load() async {
    final p = await SharedPreferences.getInstance();
    if (!(p.getBool('cal_ok') ?? false)) return Calib();
    return Calib(
      panMin: p.getDouble('cal_panMin') ?? 0.16,
      tiltMin: p.getDouble('cal_tiltMin') ?? 0.16,
      panRate: p.getDouble('cal_panRate') ?? 0,
      tiltRate: p.getDouble('cal_tiltRate') ?? 0,
      lag: p.getDouble('cal_lag') ?? 0.22,
      panDir: p.getInt('cal_panDir') ?? 0,
      tiltDir: p.getInt('cal_tiltDir') ?? 0,
      exclusive: p.getBool('cal_excl') ?? true,
      panTable: _readTable(p, 'cal_panTable'),
      tiltTable: _readTable(p, 'cal_tiltTable'),
      valid: true,
    );
  }

  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setBool('cal_ok', valid);
    await p.setDouble('cal_panMin', panMin);
    await p.setDouble('cal_tiltMin', tiltMin);
    await p.setDouble('cal_panRate', panRate);
    await p.setDouble('cal_tiltRate', tiltRate);
    await p.setDouble('cal_lag', lag);
    await p.setInt('cal_panDir', panDir);
    await p.setInt('cal_tiltDir', tiltDir);
    await p.setBool('cal_excl', exclusive);
    await p.setStringList('cal_panTable', [for (final e in panTable.entries) '${e.key}:${e.value}']);
    await p.setStringList('cal_tiltTable', [for (final e in tiltTable.entries) '${e.key}:${e.value}']);
  }

  static Future<void> clear() async {
    final p = await SharedPreferences.getInstance();
    await p.setBool('cal_ok', false);
  }

  String describe() => valid
      ? 'mínimo giro ${(panMin * 100).round()}% · inclinação ${(tiltMin * 100).round()}%\n'
          'rapidez giro ${panRate.round()} · inclinação ${tiltRate.round()} · resposta ${(lag * 1000).round()} ms'
      : 'Ainda não calibrado (usando valores padrão)';

  @override
  String toString() => 'panMin ${panMin.toStringAsFixed(2)} tiltMin ${tiltMin.toStringAsFixed(2)} '
      'panRate ${panRate.toStringAsFixed(0)}°/s tiltRate ${tiltRate.toStringAsFixed(0)}°/s '
      'lag ${(lag * 1000).round()}ms panDir $panDir tiltDir $tiltDir ${exclusive ? 'um-eixo-por-vez' : 'dois-eixos'}';
}

class CalibCancelled implements Exception {}

/// Uma leitura de ângulo do gimbal.
class _Sample {
  final double t; // segundos desde o início
  final double yaw, pitch;
  _Sample(this.t, this.yaw, this.pitch);
}

/// Mede o comportamento real do motor: dá pequenos toques em cada eixo, em várias
/// velocidades, e lê os ângulos que o próprio gimbal informa.
class Calibrator {
  final Gimbal g;
  final void Function(String step, double progress) onProgress;
  bool cancelled = false;

  Calibrator(this.g, this.onProgress);

  final _sw = Stopwatch();
  final List<_Sample> _samples = [];
  Timer? _poll;
  int _lastCount = -1;
  double _yawUnwrapped = 0;
  double? _lastYawRaw;
  double? _roll0;

  double get _now => _sw.elapsedMicroseconds / 1e6;

  void _startPolling() {
    _poll = Timer.periodic(const Duration(milliseconds: 15), (_) {
      final y = g.yaw, p = g.pitch;
      if (y == null || p == null || g.angleCount == _lastCount) return;
      _lastCount = g.angleCount;
      // desenrola o giro (passar de 180 para -180 não é um salto)
      if (_lastYawRaw != null) {
        var d = y - _lastYawRaw!;
        while (d > 180) {
          d -= 360;
        }
        while (d < -180) {
          d += 360;
        }
        _yawUnwrapped += d;
      } else {
        _yawUnwrapped = y;
      }
      _lastYawRaw = y;
      _samples.add(_Sample(_now, _yawUnwrapped, p));
    });
  }

  /// Envia o mesmo comando por [secs] segundos (o gimbal precisa de repetição).
  Future<void> _hold(double pan, double tilt, double secs) async {
    final end = _now + secs;
    final pv = (128 + pan * 127).round().clamp(1, 255).toInt();
    final tv = (128 + tilt * 127).round().clamp(1, 255).toInt();
    while (_now < end) {
      if (cancelled) throw CalibCancelled();
      if (!g.connected) throw Exception('gimbal desconectou');
      // segurança: inclinou demais ou o celular girou de lado -> para tudo
      final p = g.pitch, r = g.roll;
      _roll0 ??= r;
      if ((p != null && p.abs() > 55) || (r != null && _roll0 != null && (r - _roll0!).abs() > 30)) {
        throw Exception('o gimbal saiu do equilíbrio (inclinação ${p?.toStringAsFixed(0)}°, '
            'rolagem ${r?.toStringAsFixed(0)}°) — parei por segurança');
      }
      g.sendSpeed(pv, tv);
      await Future.delayed(const Duration(milliseconds: 60));
    }
  }

  /// Inclinação (graus/s) dos ângulos no intervalo, por mínimos quadrados.
  ({double rate, double intercept, int n}) _fit(double from, double to, bool yaw) {
    final pts = _samples.where((s) => s.t >= from && s.t <= to).toList();
    if (pts.length < 3) return (rate: 0.0, intercept: 0.0, n: pts.length);
    final n = pts.length.toDouble();
    var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0;
    for (final s in pts) {
      final y = yaw ? s.yaw : s.pitch;
      sx += s.t;
      sy += y;
      sxx += s.t * s.t;
      sxy += s.t * y;
    }
    final den = n * sxx - sx * sx;
    if (den.abs() < 1e-9) return (rate: 0.0, intercept: 0.0, n: pts.length);
    final rate = (n * sxy - sx * sy) / den;
    return (rate: rate, intercept: (sy - rate * sx) / n, n: pts.length);
  }

  Future<Calib> run() async {
    final c = Calib();
    _sw.start();
    _startPolling();
    try {
      onProgress('Preparando...', 0);
      await _hold(0, 0, 0.8);
      if (_samples.length < 3) {
        throw Exception('o gimbal não está mandando os ângulos (necessários para calibrar)');
      }
      final hz = _samples.length / 0.8;
      AppLog.add('CALIB', 'Ângulos chegando a ${hz.toStringAsFixed(1)}/s');

      // ---- giro lateral ----
      const panSpeeds = [0.04, 0.08, 0.12, 0.16, 0.22, 0.32, 0.5];
      final panRates = <double, double>{};
      final lags = <double>[];
      var dirVotes = 0;
      for (var i = 0; i < panSpeeds.length; i++) {
        final s = panSpeeds[i];
        onProgress('Giro lateral: velocidade ${(s * 100).round()}%', 0.05 + 0.55 * i / panSpeeds.length);
        for (final sign in [1.0, -1.0]) {
          final t0 = _now;
          await _hold(s * sign, 0, 0.7);
          final f = _fit(t0 + 0.3, _now, true);
          await _hold(0, 0, 0.25);
          if (f.n >= 3) {
            panRates[s] = ((panRates[s] ?? 0) + f.rate.abs() / 2);
            if (f.rate.abs() > 3) {
              dirVotes += (f.rate * sign > 0) ? 1 : -1;
              // atraso: onde a reta do movimento cruza a posição de partida
              final start = _samples.lastWhere((x) => x.t <= t0, orElse: () => _samples.first).yaw;
              final tc = (start - f.intercept) / f.rate;
              final l = tc - t0;
              if (s >= 0.12 && l > 0 && l < 0.8) lags.add(l);
            }
          }
        }
      }
      c.panDir = dirVotes >= 0 ? 1 : -1;
      c.panMin = _minSpeed(panRates);
      c.panRate = _slope(panRates);
      c.panTable = Map.of(panRates);

      // ---- antes da inclinação: leva o eixo para perto do meio (longe dos limites) ----
      onProgress('Centralizando a inclinação...', 0.6);
      final p0 = g.pitch ?? 0;
      await _hold(0, 0.25, 0.4);
      await _hold(0, 0, 0.3);
      final moved = (g.pitch ?? p0) - p0;
      if (moved.abs() > 1) {
        final dir = moved > 0 ? 1.0 : -1.0; // tilt > 128 aumenta (+1) ou diminui (-1) o ângulo
        final until = _now + 3;
        while ((g.pitch ?? 0).abs() > 4 && _now < until) {
          await _hold(0, -dir * (g.pitch ?? 0).sign * 0.2, 0.12);
        }
        await _hold(0, 0, 0.3);
      }
      AppLog.add('CALIB', 'Inclinação antes do teste: ${(g.pitch ?? 0).toStringAsFixed(0)}°');

      // ---- inclinação (curso curto: toques menores) ----
      const tiltSpeeds = [0.12, 0.18, 0.24, 0.32, 0.42];
      final tiltRates = <double, double>{};
      var tDir = 0;
      for (var i = 0; i < tiltSpeeds.length; i++) {
        final s = tiltSpeeds[i];
        onProgress('Inclinação: velocidade ${(s * 100).round()}%', 0.62 + 0.33 * i / tiltSpeeds.length);
        for (final sign in [1.0, -1.0]) {
          final t0 = _now;
          await _hold(0, s * sign, 0.75);
          final f = _fit(t0 + 0.25, _now, false);
          await _hold(0, 0, 0.25);
          if (f.n >= 3) {
            tiltRates[s] = ((tiltRates[s] ?? 0) + f.rate.abs() / 2);
            if (f.rate.abs() > 3) tDir += (f.rate * sign > 0) ? 1 : -1;
          }
        }
      }
      c.tiltDir = tDir >= 0 ? 1 : -1;
      c.tiltMin = _minSpeed(tiltRates);
      c.tiltRate = _slope(tiltRates);
      c.tiltTable = Map.of(tiltRates);

      // ---- os dois eixos ao mesmo tempo: ele obedece os dois? ----
      onProgress('Testando os dois eixos juntos...', 0.96);
      {
        final t0 = _now;
        await _hold(0.32, 0.30, 0.6);
        final fy = _fit(t0 + 0.25, _now, true), fp = _fit(t0 + 0.25, _now, false);
        await _hold(0, 0, 0.25);
        final t1 = _now;
        await _hold(-0.32, -0.30, 0.6);
        final fy2 = _fit(t1 + 0.25, _now, true), fp2 = _fit(t1 + 0.25, _now, false);
        await _hold(0, 0, 0.3);
        final yawBoth = (fy.rate.abs() + fy2.rate.abs()) / 2;
        final pitchBoth = (fp.rate.abs() + fp2.rate.abs()) / 2;
        final yawAlone = panRates[0.32] ?? 0;
        // se o giro quase não andou com os dois juntos, ele só faz um eixo por vez
        c.exclusive = yawAlone > 5 && yawBoth < yawAlone * 0.4;
        AppLog.add('CALIB', 'Dois eixos juntos: giro ${yawBoth.toStringAsFixed(1)}°/s (sozinho ${yawAlone.toStringAsFixed(1)}), '
            'inclinação ${pitchBoth.toStringAsFixed(1)}°/s -> ${c.exclusive ? 'UM EIXO POR VEZ' : 'os dois juntos funcionam'}');
      }

      if (lags.isNotEmpty) {
        lags.sort();
        c.lag = lags[lags.length ~/ 2].clamp(0.05, 0.6).toDouble();
      }
      c.valid = panRates.values.any((r) => r > 3);
      AppLog.add('CALIB', 'Giro: ${panRates.entries.map((e) => '${(e.key * 100).round()}%=${e.value.toStringAsFixed(1)}°/s').join(' ')}');
      AppLog.add('CALIB', 'Inclinação: ${tiltRates.entries.map((e) => '${(e.key * 100).round()}%=${e.value.toStringAsFixed(1)}°/s').join(' ')}');
      AppLog.add('CALIB', 'Atrasos medidos: ${lags.map((l) => (l * 1000).round()).join(', ')} ms');
      AppLog.add('CALIB', 'Resultado: $c ${c.valid ? '' : '(INVÁLIDO: o giro não se mexeu)'}');
      onProgress('Pronto', 1);
      return c;
    } finally {
      _poll?.cancel();
      // garante que ele para
      for (var i = 0; i < 3; i++) {
        g.sendSpeed(128, 128);
        await Future.delayed(const Duration(milliseconds: 60));
      }
    }
  }

  /// Menor velocidade testada que de fato moveu o eixo (> 2 °/s), com folga.
  static double _minSpeed(Map<double, double> rates) {
    final keys = rates.keys.toList()..sort();
    for (final k in keys) {
      if ((rates[k] ?? 0) > 2) {
        // fica entre a última que não moveu e a primeira que moveu
        final i = keys.indexOf(k);
        final prev = i > 0 ? keys[i - 1] : 0.0;
        return ((prev + k) / 2).clamp(0.02, 0.35).toDouble();
      }
    }
    return 0.16;
  }

  /// Quantos °/s a mais por unidade de comando, usando os dois testes mais rápidos
  /// (acima do mínimo o motor responde quase em linha reta).
  static double _slope(Map<double, double> rates) {
    final ks = rates.keys.where((k) => (rates[k] ?? 0) > 1.5).toList()..sort();
    if (ks.length < 2) {
      if (ks.isEmpty) return 0;
      return (rates[ks.last] ?? 0) / math.max(ks.last, 0.05);
    }
    final k1 = ks[ks.length - 2], k2 = ks.last;
    return ((rates[k2]! - rates[k1]!) / (k2 - k1)).clamp(5.0, 400.0).toDouble();
  }
}
