import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'widgets.dart' show amarelo;

/// Peças da interface no estilo DJI Mimo.

const djiFundo = Color(0xE6202020);

/// Ícone simples das colunas laterais (com legenda pequena opcional).
class DjiIcon extends StatelessWidget {
  final IconData icon;
  final String? tag;
  final bool active;
  final VoidCallback onTap;
  final double size;
  final double width;
  const DjiIcon(
      {super.key, required this.icon, this.tag, this.active = false, required this.onTap, this.size = 28, this.width = 56});

  @override
  Widget build(BuildContext context) {
    final c = active ? amarelo : Colors.white;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        width: width,
        height: 52,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Icon(icon, color: c, size: size, shadows: _sombra),
            if (tag != null)
              Positioned(
                right: 4,
                bottom: 6,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
                  decoration: BoxDecoration(color: Colors.black, borderRadius: BorderRadius.circular(4)),
                  child: Text(tag!, style: TextStyle(color: c, fontSize: 10, fontWeight: FontWeight.w800)),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Botão de disparo: branco na foto, anel com ponto vermelho no vídeo, quadrado gravando.
class DjiShutter extends StatelessWidget {
  final bool photo;
  final bool recording;
  final VoidCallback onTap;
  const DjiShutter({super.key, required this.photo, required this.recording, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 70,
        height: 70,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: photo ? Colors.white : Colors.transparent,
          border: Border.all(color: Colors.white, width: photo ? 0 : 4),
        ),
        child: photo
            ? null
            : Center(
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  width: recording ? 26 : 52,
                  height: recording ? 26 : 52,
                  decoration: BoxDecoration(
                    color: Colors.red,
                    borderRadius: BorderRadius.circular(recording ? 6 : 26),
                  ),
                ),
              ),
      ),
    );
  }
}

/// Lista de modos (Foto / Vídeo) ao lado do disparador.
class DjiModes extends StatelessWidget {
  final List<String> modes;
  final int selected;
  final ValueChanged<int> onSelect;
  final Axis axis;
  const DjiModes(
      {super.key, required this.modes, required this.selected, required this.onSelect, this.axis = Axis.vertical});

  @override
  Widget build(BuildContext context) {
    final items = [
      for (var i = 0; i < modes.length; i++)
        GestureDetector(
          onTap: () => onSelect(i),
          behavior: HitTestBehavior.opaque,
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: RotatedBox(
              quarterTurns: axis == Axis.vertical ? 3 : 0,
              child: Text(
                modes[i],
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: i == selected ? FontWeight.w700 : FontWeight.w500,
                  color: i == selected ? amarelo : Colors.white70,
                ),
              ),
            ),
          ),
        ),
    ];
    return GestureDetector(
      onVerticalDragEnd: axis == Axis.vertical
          ? (d) {
              final v = d.primaryVelocity ?? 0;
              if (v.abs() < 100) return;
              onSelect((selected + (v < 0 ? 1 : -1)).clamp(0, modes.length - 1).toInt());
            }
          : null,
      onHorizontalDragEnd: axis == Axis.horizontal
          ? (d) {
              final v = d.primaryVelocity ?? 0;
              if (v.abs() < 100) return;
              onSelect((selected + (v < 0 ? 1 : -1)).clamp(0, modes.length - 1).toInt());
            }
          : null,
      child: axis == Axis.vertical
          ? Column(mainAxisSize: MainAxisSize.min, children: items.reversed.toList())
          : Row(mainAxisSize: MainAxisSize.min, children: items),
    );
  }
}

/// Etiqueta pequena da barra de status (canto superior direito).
class DjiPill extends StatelessWidget {
  final IconData? icon;
  final String text;
  final Color color;
  final VoidCallback? onTap;
  const DjiPill({super.key, this.icon, required this.text, this.color = Colors.white, this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.only(left: 6),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
        decoration: BoxDecoration(color: Colors.black45, borderRadius: BorderRadius.circular(6)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) Icon(icon, size: 16, color: color),
            if (icon != null && text.isNotEmpty) const SizedBox(width: 4),
            if (text.isNotEmpty)
              Text(text, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: color)),
          ],
        ),
      ),
    );
  }
}

/// Régua de valores (EV, zoom): arraste para os lados ou use − / +.
class DjiRuler extends StatefulWidget {
  final double value, min, max, step;
  final String Function(double) label;
  final ValueChanged<double> onChanged;
  final bool enabled;
  const DjiRuler({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.label,
    required this.onChanged,
    this.enabled = true,
  });

  @override
  State<DjiRuler> createState() => _DjiRulerState();
}

class _DjiRulerState extends State<DjiRuler> {
  double _acc = 0;

  double _snap(double v) {
    final s = ((v - widget.min) / widget.step).round() * widget.step + widget.min;
    return s.clamp(widget.min, widget.max).toDouble();
  }

  void _nudge(int dir) {
    if (!widget.enabled) return;
    final n = _snap(widget.value + dir * widget.step);
    if (n != widget.value) widget.onChanged(n);
  }

  @override
  Widget build(BuildContext context) {
    final on = widget.enabled && widget.max > widget.min;
    return Opacity(
      opacity: on ? 1 : 0.4,
      child: Row(
        children: [
          _round(Icons.remove, () => _nudge(-1)),
          Expanded(
            child: LayoutBuilder(
              builder: (ctx, box) => GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragStart: (_) => _acc = widget.value,
                onHorizontalDragUpdate: on
                    ? (d) {
                        _acc += d.delta.dx / box.maxWidth * (widget.max - widget.min);
                        final n = _snap(_acc);
                        if (n != widget.value) widget.onChanged(n);
                      }
                    : null,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(widget.label(widget.value),
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 4),
                    SizedBox(
                      height: 16,
                      width: double.infinity,
                      child: CustomPaint(
                        painter: _RulerPainter(
                          frac: widget.max > widget.min
                              ? (widget.value - widget.min) / (widget.max - widget.min)
                              : 0.5,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          _round(Icons.add, () => _nudge(1)),
        ],
      ),
    );
  }

  Widget _round(IconData i, VoidCallback f) => GestureDetector(
        onTap: f,
        child: Container(
          width: 32,
          height: 32,
          margin: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: Colors.white70)),
          child: Icon(i, size: 18),
        ),
      );
}

class _RulerPainter extends CustomPainter {
  final double frac;
  _RulerPainter({required this.frac});

  @override
  void paint(Canvas canvas, Size size) {
    const n = 24;
    final on = Paint()
      ..color = Colors.white
      ..strokeWidth = 1.5;
    final off = Paint()
      ..color = Colors.white38
      ..strokeWidth = 1.5;
    for (var i = 0; i <= n; i++) {
      final x = size.width * i / n;
      final big = i % 6 == 0;
      final h = big ? size.height : size.height * 0.55;
      canvas.drawLine(Offset(x, size.height), Offset(x, size.height - h), i / n <= frac + 1e-6 ? on : off);
    }
    final mx = size.width * frac;
    canvas.drawLine(Offset(mx, 0), Offset(mx, size.height), Paint()
      ..color = amarelo
      ..strokeWidth = 2.5);
  }

  @override
  bool shouldRepaint(_RulerPainter o) => o.frac != frac;
}

/// Linha de opções (chips pequenos) do painel profissional.
class DjiChoices<T> extends StatelessWidget {
  final List<T> values;
  final T selected;
  final String Function(T) label;
  final ValueChanged<T>? onSelect;
  const DjiChoices({super.key, required this.values, required this.selected, required this.label, this.onSelect});

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final v in values)
          GestureDetector(
            onTap: onSelect == null ? null : () => onSelect!(v),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: v == selected ? Colors.white : Colors.transparent,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: Colors.white38),
              ),
              child: Text(label(v),
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: v == selected ? Colors.black : (onSelect == null ? Colors.white38 : Colors.white))),
            ),
          ),
      ],
    );
  }
}

// ---------------- Peças novas (v0.26): vidro, telemetria, painéis ----------------

const djiVerde = Color(0xFF2FD27A);
const djiVidro = Color(0xB3141414);
const _sombra = [Shadow(blurRadius: 8, color: Colors.black87)];

/// Painel de "vidro": fundo escuro translúcido com desfoque da imagem atrás.
class Glass extends StatelessWidget {
  final Widget child;
  final double radius;
  final EdgeInsetsGeometry padding;
  const Glass({super.key, required this.child, this.radius = 14, this.padding = const EdgeInsets.all(12)});

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 16, sigmaY: 16),
        child: Container(
          padding: padding,
          decoration: BoxDecoration(
            color: djiVidro,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: const Color(0x1FFFFFFF)),
          ),
          child: child,
        ),
      ),
    );
  }
}

/// Etiqueta em caixinha branca (ex.: "4K / 30FPS", "AUTO").
class DjiBadge extends StatelessWidget {
  final String top;
  final String? bottom;
  final bool active;
  final VoidCallback? onTap;
  const DjiBadge({super.key, required this.top, this.bottom, this.active = false, this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        width: 56,
        height: 52,
        child: Center(
          child: Container(
            constraints: const BoxConstraints(minWidth: 34),
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            decoration: BoxDecoration(
              color: active ? amarelo : Colors.white,
              borderRadius: BorderRadius.circular(4),
              boxShadow: const [BoxShadow(blurRadius: 6, color: Colors.black45)],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(top,
                    style: TextStyle(
                        color: Colors.black, fontSize: bottom == null ? 11 : 12, fontWeight: FontWeight.w900, height: 1.1)),
                if (bottom != null)
                  Text(bottom!,
                      style: const TextStyle(color: Colors.black, fontSize: 7.5, fontWeight: FontWeight.w800, height: 1.1)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Bateria com 4 tracinhos (como o app original: 0 a 4) e o ícone do aparelho ao lado.
class DjiBattery extends StatelessWidget {
  final int? level;
  final IconData device;
  const DjiBattery({super.key, required this.level, required this.device});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        CustomPaint(size: const Size(25, 12), painter: _BatteryPainter(level)),
        const SizedBox(width: 3),
        Icon(device, size: 14, color: Colors.white, shadows: _sombra),
      ],
    );
  }
}

class _BatteryPainter extends CustomPainter {
  final int? level;
  _BatteryPainter(this.level);

  @override
  void paint(Canvas canvas, Size size) {
    final n = (level ?? 0).clamp(0, 4).toInt();
    final low = level != null && n <= 1;
    final body = Rect.fromLTWH(0, 0, size.width - 2.5, size.height);
    canvas.drawRRect(
        RRect.fromRectAndRadius(body, const Radius.circular(2.5)),
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.3);
    canvas.drawRect(Rect.fromLTWH(size.width - 2, size.height * 0.3, 2, size.height * 0.4), Paint()..color = Colors.white);
    final inner = body.deflate(2.3);
    const gap = 1.2;
    final bw = (inner.width - 3 * gap) / 4;
    final fill = Paint()..color = low ? Colors.redAccent : Colors.white;
    for (var i = 0; i < n; i++) {
      canvas.drawRect(Rect.fromLTWH(inner.left + i * (bw + gap), inner.top, bw, inner.height), fill);
    }
  }

  @override
  bool shouldRepaint(_BatteryPainter old) => old.level != level;
}

/// Pílula vertical de lentes (3x / 1x / 0.5x).
class DjiZoomPill extends StatelessWidget {
  final List<double> options; // de cima para baixo
  final double value;
  final ValueChanged<double> onSelect;
  const DjiZoomPill({super.key, required this.options, required this.value, required this.onSelect});

  static String label(double z) {
    if (z < 1) return '${z.toStringAsFixed(1)}x';
    if ((z - z.roundToDouble()).abs() < 0.05) return '${z.round()}x';
    return '${z.toStringAsFixed(1)}x';
  }

  @override
  Widget build(BuildContext context) {
    var best = 0;
    for (var i = 1; i < options.length; i++) {
      if ((options[i] - value).abs() < (options[best] - value).abs()) best = i;
    }
    return Glass(
      radius: 24,
      padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 3),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < options.length; i++)
            GestureDetector(
              onTap: () => onSelect(options[i]),
              behavior: HitTestBehavior.opaque,
              child: Container(
                width: 40,
                height: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: i == best ? const Color(0x33FFFFFF) : null,
                ),
                child: Text(
                  i == best && (value - options[i]).abs() > 0.05 ? label(value) : label(options[i]),
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: i == best ? amarelo : Colors.white,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Item da lista "…" (ícone redondo + nome).
class DjiMenuItem {
  final IconData icon;
  final String label;
  final String? detail;
  final bool active;
  final VoidCallback onTap;
  const DjiMenuItem({required this.icon, required this.label, this.detail, this.active = false, required this.onTap});
}

class DjiPopList extends StatelessWidget {
  final List<DjiMenuItem> items;
  const DjiPopList({super.key, required this.items});

  @override
  Widget build(BuildContext context) {
    return Glass(
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final it in items)
            GestureDetector(
              onTap: it.onTap,
              behavior: HitTestBehavior.opaque,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 38,
                      height: 38,
                      decoration: const BoxDecoration(shape: BoxShape.circle, color: Color(0x26FFFFFF)),
                      child: Icon(it.icon, size: 20, color: it.active ? amarelo : Colors.white),
                    ),
                    const SizedBox(width: 10),
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(it.label,
                            style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: it.active ? amarelo : Colors.white)),
                        if (it.detail != null)
                          Text(it.detail!, style: const TextStyle(fontSize: 11, color: Colors.white54)),
                      ],
                    ),
                    const SizedBox(width: 10),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Barra de abas com ícone e nome (como "ActiveTrack / Spotlight / POI").
class DjiSegment extends StatelessWidget {
  final List<(IconData, String)> items;
  final int selected;
  final ValueChanged<int> onSelect;
  const DjiSegment({super.key, required this.items, required this.selected, required this.onSelect});

  @override
  Widget build(BuildContext context) {
    return Glass(
      radius: 12,
      padding: EdgeInsets.zero,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < items.length; i++)
            GestureDetector(
              onTap: () => onSelect(i),
              behavior: HitTestBehavior.opaque,
              child: Container(
                width: 72,
                padding: const EdgeInsets.symmetric(vertical: 9),
                decoration: BoxDecoration(
                  border: i == 0 ? null : const Border(left: BorderSide(color: Color(0x1FFFFFFF))),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(items[i].$1, size: 24, color: i == selected ? amarelo : Colors.white),
                    const SizedBox(height: 4),
                    Text(items[i].$2,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: i == selected ? FontWeight.w700 : FontWeight.w500,
                          color: i == selected ? amarelo : Colors.white,
                        )),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Etiqueta de vidro com ícone (ex.: "Vlog (suave)").
class DjiChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;
  const DjiChip({super.key, required this.icon, required this.label, this.color = djiVerde, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Glass(
        radius: 10,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 18, color: color),
            const SizedBox(width: 6),
            Text(label, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: color)),
          ],
        ),
      ),
    );
  }
}

/// Controle deslizante com valores fixos (nome, valor grande e trilho verde).
class DjiStepSlider<T> extends StatelessWidget {
  final String label;
  final List<T> values;
  final T selected;
  final String Function(T) format;
  final ValueChanged<T> onChanged;
  const DjiStepSlider({
    super.key,
    required this.label,
    required this.values,
    required this.selected,
    required this.format,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final idx = math.max(0, values.indexOf(selected));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(fontSize: 12, color: Colors.white60)),
        Text(format(values[idx]), style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 3,
            activeTrackColor: djiVerde,
            inactiveTrackColor: const Color(0x40FFFFFF),
            thumbColor: Colors.white,
            overlayShape: SliderComponentShape.noOverlay,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 9),
            tickMarkShape: SliderTickMarkShape.noTickMark,
          ),
          child: SizedBox(
            height: 30,
            child: Slider(
              value: idx.toDouble(),
              min: 0,
              max: (values.length - 1).toDouble(),
              divisions: values.length - 1,
              onChanged: (v) => onChanged(values[v.round()]),
            ),
          ),
        ),
      ],
    );
  }
}

/// Botão grande (verde = iniciar).
class DjiBigButton extends StatelessWidget {
  final String label;
  final IconData? icon;
  final Color color;
  final VoidCallback onTap;
  const DjiBigButton({super.key, required this.label, this.icon, this.color = djiVerde, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(8)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) Icon(icon, size: 19, color: Colors.white),
            if (icon != null) const SizedBox(width: 6),
            Text(label, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: Colors.white)),
          ],
        ),
      ),
    );
  }
}

/// Opção liga/desliga pequena (fica branca quando ligada).
class DjiToggle extends StatelessWidget {
  final String label;
  final bool on;
  final VoidCallback onTap;
  const DjiToggle({super.key, required this.label, required this.on, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: on ? Colors.white : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: Colors.white38),
        ),
        child: Text(label,
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: on ? Colors.black : Colors.white)),
      ),
    );
  }
}

/// Telemetria: nome pequeno em cima, valor embaixo (ex.: "RES&FPS / 4K 30").
class DjiStat extends StatelessWidget {
  final String label;
  final String value;
  final Color color;
  const DjiStat({super.key, required this.label, required this.value, this.color = Colors.white});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 9),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: 10.5, color: Colors.white70, shadows: _sombra)),
          Text(value,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: color,
                fontFeatures: const [FontFeature.tabularFigures()],
                shadows: _sombra,
              )),
        ],
      ),
    );
  }
}

/// Miniatura redonda da última foto/vídeo.
class DjiGallery extends StatelessWidget {
  final String? path;
  final VoidCallback onTap;
  const DjiGallery({super.key, required this.path, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final p = path;
    final lower = p?.toLowerCase() ?? '';
    final isImg = lower.endsWith('.jpg') || lower.endsWith('.jpeg') || lower.endsWith('.png');
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 44,
        height: 44,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: const Color(0x33FFFFFF),
          border: Border.all(color: Colors.white, width: 2),
        ),
        child: isImg && p != null
            ? Image.file(File(p), fit: BoxFit.cover, cacheWidth: 120)
            : Icon(p == null ? Icons.photo_library_outlined : Icons.play_arrow, size: 20),
      ),
    );
  }
}

/// Nível do horizonte: risco que gira com a rolagem; fica verde quando reto.
class LevelPainter extends CustomPainter {
  final double roll; // graus
  LevelPainter(this.roll);

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final ok = roll.abs() < 1.0;
    final fixed = Paint()
      ..color = const Color(0x99FFFFFF)
      ..strokeWidth = 1.5;
    canvas.drawLine(c + const Offset(-95, 0), c + const Offset(-65, 0), fixed);
    canvas.drawLine(c + const Offset(65, 0), c + const Offset(95, 0), fixed);
    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(-roll * math.pi / 180);
    canvas.drawLine(
        const Offset(-55, 0),
        const Offset(55, 0),
        Paint()
          ..color = ok ? djiVerde : Colors.white
          ..strokeWidth = 2);
    canvas.restore();
  }

  @override
  bool shouldRepaint(LevelPainter old) => (old.roll - roll).abs() > 0.05;
}
