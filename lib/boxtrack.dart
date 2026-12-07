import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

/// Rastreio por "quadrado desenhado" (como o ActiveTrack da DJI).
///
/// Guarda a aparência do que está dentro do quadrado (em tons de cinza, reduzida)
/// e, a cada quadro, procura o trecho mais parecido perto da última posição.
/// Funciona com qualquer coisa: pessoa, carro, cachorro, bola...
/// Tudo aqui usa coordenadas da imagem crua do sensor (antes de girar).
class BoxTracker {
  Rect? box; // posição atual
  int _s = 1; // fator de redução (pixels crus por amostra)
  Float32List? _tpl; // modelo (média zero: aguenta mudança de luz)
  int _tw = 0, _th = 0; // tamanho do modelo em amostras
  double diff = 0; // diferença média do último encontro (0 = idêntico)
  int lostFrames = 0; // quadros seguidos sem achar
  int found = 0;

  static const _bom = 16.0; // abaixo disso: achou com certeza (atualiza o modelo)
  static const _aceita = 28.0; // até aqui: aceita a posição, sem mexer no modelo

  bool get active => box != null;

  void reset() {
    box = null;
    _tpl = null;
    lostFrames = 0;
    diff = 0;
    found = 0;
  }

  String describe() => box == null
      ? 'sem quadrado'
      : 'quadrado ${box!.width.round()}x${box!.height.round()} dif ${diff.toStringAsFixed(1)} '
          'perdido $lostFrames achou $found';

  /// Começa a seguir [r] na imagem [y] (plano de brilho, [stride] bytes por linha).
  void start(Uint8List y, int w, int h, int stride, Rect r) {
    final c = _clamp(r, w.toDouble(), h.toDouble());
    if (c.width < 8 || c.height < 8) return;
    final side = math.max(c.width, c.height);
    _s = math.max(1, (side / 30).ceil());
    _tw = math.max(6, (c.width / _s).floor());
    _th = math.max(6, (c.height / _s).floor());
    final x0 = c.left.floor(), y0 = c.top.floor();
    if (x0 + _tw * _s >= w || y0 + _th * _s >= h) return;
    _tpl = _patch(y, stride, x0, y0);
    box = Rect.fromLTWH(x0.toDouble(), y0.toDouble(), (_tw * _s).toDouble(), (_th * _s).toDouble());
    lostFrames = 0;
    diff = 0;
    found = 0;
  }

  /// Procura o alvo no quadro novo. Retorna true se achou.
  bool update(Uint8List y, int w, int h, int stride) {
    final b = box, t = _tpl;
    if (b == null || t == null) return false;
    final bw = _tw * _s, bh = _th * _s;
    final maxX = w - bw - 1, maxY = h - bh - 1;
    if (maxX <= 0 || maxY <= 0) return false;
    final cx = b.left.round(), cy = b.top.round();
    // raio de busca: cresce quando perde o alvo
    final r = (math.max(_tw, _th) * (lostFrames > 0 ? 1.0 : 0.6)).round().clamp(6, 40).toInt();

    var best = double.infinity;
    var bx = cx, by = cy;
    // passo grosso (de 2 em 2) e depois o ajuste fino ao redor do melhor
    for (var dy = -r; dy <= r; dy += 2) {
      for (var dx = -r; dx <= r; dx += 2) {
        final x = (cx + dx * _s).clamp(0, maxX).toInt(), yy = (cy + dy * _s).clamp(0, maxY).toInt();
        final d = _sad(y, stride, x, yy, t, best);
        if (d < best) {
          best = d;
          bx = x;
          by = yy;
        }
      }
    }
    final gx = bx, gy = by;
    for (var dy = -1; dy <= 1; dy++) {
      for (var dx = -1; dx <= 1; dx++) {
        if (dx == 0 && dy == 0) continue;
        final x = (gx + dx * _s).clamp(0, maxX).toInt(), yy = (gy + dy * _s).clamp(0, maxY).toInt();
        final d = _sad(y, stride, x, yy, t, best);
        if (d < best) {
          best = d;
          bx = x;
          by = yy;
        }
      }
    }
    diff = best / t.length;
    if (diff > _aceita) {
      lostFrames++;
      return false;
    }
    lostFrames = 0;
    found++;
    box = Rect.fromLTWH(bx.toDouble(), by.toDouble(), bw.toDouble(), bh.toDouble());
    if (diff < _bom) {
      // aprende devagar a aparência nova (a pessoa vira, a luz muda)
      final n = _patch(y, stride, bx, by);
      for (var k = 0; k < t.length; k++) {
        t[k] = t[k] * 0.9 + n[k] * 0.1;
      }
    }
    return true;
  }

  Float32List _patch(Uint8List y, int stride, int x0, int y0) {
    final p = Float32List(_tw * _th);
    var sum = 0.0;
    for (var j = 0; j < _th; j++) {
      final row = (y0 + j * _s) * stride + x0;
      for (var i = 0; i < _tw; i++) {
        final v = y[row + i * _s].toDouble();
        p[j * _tw + i] = v;
        sum += v;
      }
    }
    final m = sum / p.length;
    for (var k = 0; k < p.length; k++) {
      p[k] -= m;
    }
    return p;
  }

  /// Soma das diferenças (com média zero). Para cedo se já passou do melhor.
  double _sad(Uint8List y, int stride, int x0, int y0, Float32List t, double limit) {
    var sum = 0.0;
    for (var j = 0; j < _th; j++) {
      final row = (y0 + j * _s) * stride + x0;
      for (var i = 0; i < _tw; i++) {
        sum += y[row + i * _s];
      }
    }
    final m = sum / t.length;
    var d = 0.0;
    for (var j = 0; j < _th; j++) {
      final row = (y0 + j * _s) * stride + x0;
      final tr = j * _tw;
      for (var i = 0; i < _tw; i++) {
        d += (y[row + i * _s] - m - t[tr + i]).abs();
      }
      if (d >= limit) return d;
    }
    return d;
  }

  static Rect _clamp(Rect r, double w, double h) => Rect.fromLTRB(
        r.left.clamp(0.0, w - 2).toDouble(),
        r.top.clamp(0.0, h - 2).toDouble(),
        r.right.clamp(1.0, w - 1).toDouble(),
        r.bottom.clamp(1.0, h - 1).toDouble(),
      );
}

/// Converte um retângulo entre a imagem "em pé" (a que aparece na tela) e a
/// imagem crua do sensor. [deg] é quanto a imagem crua precisa girar (horário)
/// para ficar em pé; [w] e [h] são o tamanho da imagem crua.
Rect uprightToRaw(Rect r, int deg, double w, double h) {
  Offset f(Offset u) => switch (deg) {
        90 => Offset(u.dy, h - u.dx),
        180 => Offset(w - u.dx, h - u.dy),
        270 => Offset(w - u.dy, u.dx),
        _ => u,
      };
  return Rect.fromPoints(f(r.topLeft), f(r.bottomRight));
}

Rect rawToUpright(Rect r, int deg, double w, double h) {
  Offset f(Offset p) => switch (deg) {
        90 => Offset(h - p.dy, p.dx),
        180 => Offset(w - p.dx, h - p.dy),
        270 => Offset(p.dy, w - p.dx),
        _ => p,
      };
  return Rect.fromPoints(f(r.topLeft), f(r.bottomRight));
}

double iou(Rect a, Rect b) {
  final i = a.intersect(b);
  if (i.width <= 0 || i.height <= 0) return 0;
  final ia = i.width * i.height;
  return ia / (a.width * a.height + b.width * b.height - ia);
}
