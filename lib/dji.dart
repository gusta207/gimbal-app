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
  const DjiIcon({super.key, required this.icon, this.tag, this.active = false, required this.onTap, this.size = 28});

  @override
  Widget build(BuildContext context) {
    final c = active ? amarelo : Colors.white;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        width: 56,
        height: 52,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Icon(icon, color: c, size: size),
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
