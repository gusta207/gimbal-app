import 'dart:math' as math;

import 'package:flutter/material.dart';

const amarelo = Color(0xFFFFC94D);
const azulBm = Color(0xFF4DA3FF);
const painel = Color(0xFF14181F);

/// O que o rastreio de IA segue.
enum TrackTarget { off, rosto, corpo, objeto, grupo }

String trackTargetName(TrackTarget t) => switch (t) {
      TrackTarget.off => 'Desligado',
      TrackTarget.rosto => 'Rosto',
      TrackTarget.corpo => 'Corpo',
      TrackTarget.objeto => 'Objeto',
      TrackTarget.grupo => 'Grupo',
    };

IconData trackTargetIcon(TrackTarget t) => switch (t) {
      TrackTarget.off => Icons.block,
      TrackTarget.rosto => Icons.face,
      TrackTarget.corpo => Icons.directions_run,
      TrackTarget.objeto => Icons.view_in_ar,
      TrackTarget.grupo => Icons.groups,
    };

/// Folha "Rastreio de IA": escolhe o alvo e o estilo do movimento.
class TrackSheet extends StatefulWidget {
  final TrackTarget target;
  final bool fast;
  final void Function(TrackTarget target, bool fast) onChanged;
  const TrackSheet({super.key, required this.target, required this.fast, required this.onChanged});

  @override
  State<TrackSheet> createState() => _TrackSheetState();
}

class _TrackSheetState extends State<TrackSheet> {
  late TrackTarget target = widget.target;
  late bool fast = widget.fast;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Rastreio de IA',
                style: TextStyle(fontSize: 17, color: Colors.white70)),
            const SizedBox(height: 14),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                for (final t in TrackTarget.values)
                  GestureDetector(
                    onTap: () {
                      setState(() => target = t);
                      widget.onChanged(target, fast);
                    },
                    child: Column(
                      children: [
                        Container(
                          width: 58,
                          height: 58,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                                color: t == target ? azulBm : Colors.white24, width: 2),
                          ),
                          child: Icon(trackTargetIcon(t),
                              size: 32, color: t == target ? azulBm : Colors.white),
                        ),
                        const SizedBox(height: 6),
                        Text(trackTargetName(t),
                            style: TextStyle(
                                fontSize: 12, color: t == target ? azulBm : Colors.white70)),
                      ],
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 16),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('Suave (vlog)'), icon: Icon(Icons.waves)),
                ButtonSegment(value: true, label: Text('Rápido (esporte)'), icon: Icon(Icons.bolt)),
              ],
              selected: {fast},
              onSelectionChanged: (s) {
                setState(() => fast = s.first);
                widget.onChanged(target, fast);
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// Item do topo no estilo Blackmagic: rótulo pequeno em cima, valor grande embaixo.
class TopStat extends StatelessWidget {
  final String label;
  final String value;
  final VoidCallback? onTap;
  final bool dim;
  const TopStat({super.key, required this.label, required this.value, this.onTap, this.dim = false});

  @override
  Widget build(BuildContext context) {
    final c = dim ? Colors.white54 : Colors.white;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: TextStyle(fontSize: 11, color: c, letterSpacing: 0.5)),
            Text(value,
                style: TextStyle(
                    fontSize: 20, fontWeight: FontWeight.w600, color: c, shadows: _sombra)),
          ],
        ),
      ),
    );
  }
}

const _sombra = [Shadow(blurRadius: 6, color: Colors.black87)];

/// Selo de resolução (ex.: 4K / 16:9).
class ResBadge extends StatelessWidget {
  final String res;
  final VoidCallback onTap;
  const ResBadge({super.key, required this.res, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 52,
        decoration: BoxDecoration(
          border: Border.all(color: Colors.white, width: 1.5),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: double.infinity,
              color: Colors.white,
              alignment: Alignment.center,
              child: Text(res,
                  style: const TextStyle(
                      color: Colors.black, fontWeight: FontWeight.w800, fontSize: 13)),
            ),
            const Text('16:9', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600)),
          ],
        ),
      ),
    );
  }
}

/// Botão grande de gravar.
class RecButton extends StatelessWidget {
  final bool recording;
  final bool photo;
  final VoidCallback onTap;
  const RecButton({super.key, required this.recording, required this.photo, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 74,
        height: 74,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.black,
          border: Border.all(color: Colors.white, width: 3),
        ),
        child: Center(
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            width: recording ? 26 : 34,
            height: recording ? 26 : 34,
            decoration: BoxDecoration(
              color: photo ? Colors.white : (recording ? Colors.red : const Color(0xFF8E1A1A)),
              borderRadius: BorderRadius.circular(recording ? 5 : 17),
            ),
          ),
        ),
      ),
    );
  }
}

/// Ícone da coluna de controles, com legenda opcional.
class SideIcon extends StatelessWidget {
  final IconData icon;
  final String? tag;
  final bool active;
  final VoidCallback onTap;
  const SideIcon({super.key, required this.icon, this.tag, this.active = false, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = active ? amarelo : Colors.white;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        width: 72,
        height: 52,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: c, size: 30),
            if (tag != null)
              Padding(
                padding: const EdgeInsets.only(left: 2),
                child: Text(tag!,
                    style: TextStyle(color: c, fontWeight: FontWeight.w800, fontSize: 12)),
              ),
          ],
        ),
      ),
    );
  }
}

/// Item da barra de navegação da direita.
class NavItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const NavItem({super.key, required this.icon, required this.label, this.selected = false, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 84,
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF16263D) : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Column(
          children: [
            Icon(icon, color: azulBm, size: 30),
            const SizedBox(height: 4),
            Text(label, style: const TextStyle(color: azulBm, fontSize: 12)),
          ],
        ),
      ),
    );
  }
}

/// Cartão semitransparente da parte de baixo (histograma, gimbal, tracking).
class InfoCard extends StatelessWidget {
  final String title;
  final Widget child;
  final double width;
  final VoidCallback? onTap;
  const InfoCard({super.key, required this.title, required this.child, this.width = 190, this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: width,
        padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontSize: 11, color: Colors.white70)),
            const Divider(height: 8, color: Colors.white24),
            child,
          ],
        ),
      ),
    );
  }
}

/// Histograma de luminância.
class HistogramPainter extends CustomPainter {
  final List<double> bins;
  HistogramPainter(this.bins);

  @override
  void paint(Canvas canvas, Size size) {
    final axis = Paint()
      ..color = Colors.white38
      ..strokeWidth = 1;
    canvas.drawLine(Offset(0, size.height), Offset(size.width, size.height), axis);
    if (bins.isEmpty) return;
    final path = Path()..moveTo(0, size.height);
    for (var i = 0; i < bins.length; i++) {
      final x = size.width * i / (bins.length - 1);
      final y = size.height * (1 - bins[i].clamp(0.0, 1.0));
      path.lineTo(x, y);
    }
    path
      ..lineTo(size.width, size.height)
      ..close();
    canvas.drawPath(path, Paint()..color = Colors.white.withValues(alpha: 0.55));
    // avisos de estouro (direita) e sombra cortada (esquerda)
    if (bins.last > 0.6) {
      canvas.drawRect(Rect.fromLTWH(size.width - 3, 0, 3, size.height), Paint()..color = Colors.redAccent);
    }
    if (bins.first > 0.6) {
      canvas.drawRect(Rect.fromLTWH(0, 0, 3, size.height), Paint()..color = azulBm);
    }
  }

  @override
  bool shouldRepaint(covariant HistogramPainter old) => old.bins != bins;
}

/// Grade de terços, quadro da pessoa seguida e quadrado de foco.
class OverlayPainter extends CustomPainter {
  final Rect? box;
  final List<Rect> others;
  final Size? imageSize;
  final bool mirror;
  final bool grid;
  final Offset? focus; // 0..1
  final bool locked;

  OverlayPainter({
    required this.box,
    this.others = const [],
    required this.imageSize,
    required this.mirror,
    required this.grid,
    this.focus,
    this.locked = false,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (grid) {
      final g = Paint()
        ..color = Colors.white30
        ..strokeWidth = 0.8;
      for (var i = 1; i < 3; i++) {
        final x = size.width * i / 3, y = size.height * i / 3;
        canvas.drawLine(Offset(x, 0), Offset(x, size.height), g);
        canvas.drawLine(Offset(0, y), Offset(size.width, y), g);
      }
    }

    final f = focus;
    if (f != null) {
      final c = Offset(f.dx * size.width, f.dy * size.height);
      final r = Rect.fromCenter(center: c, width: 70, height: 70);
      canvas.drawRect(
          r,
          Paint()
            ..color = locked ? amarelo : Colors.white
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5);
    }

    final b = box, s = imageSize;
    if (s == null) return;
    final sx = size.width / s.width, sy = size.height / s.height;
    Rect toScreen(Rect r) {
      var left = r.left * sx, right = r.right * sx;
      if (mirror) {
        final l = size.width - right, rr = size.width - left;
        left = l;
        right = rr;
      }
      return Rect.fromLTRB(left, r.top * sy, right, r.bottom * sy);
    }

    final thin = Paint()
      ..color = Colors.white54
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    for (final o in others) {
      canvas.drawRect(toScreen(o), thin);
    }
    if (b == null) return;
    final rect = toScreen(b);
    canvas.drawRect(
        rect,
        Paint()
          ..color = const Color(0x552FD27A)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1);
    final p = Paint()
      ..color = const Color(0xFF2FD27A)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5;
    final c = math.min(rect.width, rect.height) * 0.25;
    void corner(Offset o, double dx, double dy) {
      canvas.drawLine(o, o + Offset(dx, 0), p);
      canvas.drawLine(o, o + Offset(0, dy), p);
    }

    corner(rect.topLeft, c, c);
    corner(rect.topRight, -c, c);
    corner(rect.bottomLeft, c, -c);
    corner(rect.bottomRight, -c, -c);
  }

  @override
  bool shouldRepaint(covariant OverlayPainter old) => true;
}

/// Lista de opções em folha de baixo.
Future<T?> pickOption<T>(BuildContext context, String title, List<T> options,
    String Function(T) label, T current) {
  return showModalBottomSheet<T>(
    context: context,
    backgroundColor: painel,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
          ),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final o in options)
                ChoiceChip(
                  label: Text(label(o)),
                  selected: o == current,
                  onSelected: (_) => Navigator.pop(ctx, o),
                ),
            ],
          ),
          const SizedBox(height: 16),
        ],
      ),
    ),
  );
}
