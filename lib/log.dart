import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

const appVersion = '0.36';

/// Registro do que o app está fazendo, para achar problemas.
/// Fica na memória e é salvo a cada poucos segundos (sobrevive se o app fechar sozinho).
class AppLog {
  static final List<String> lines = [];
  static List<String> previous = []; // sessão anterior
  static const _max = 1500;
  static bool _dirty = false;
  static Timer? _saveTimer;
  static final Map<String, DateTime> _lastOnce = {};

  static String _two(int v) => v.toString().padLeft(2, '0');

  static void add(String tag, String msg) {
    final t = DateTime.now();
    final ts = '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}.${_two(t.millisecond ~/ 10)}';
    lines.add('$ts [$tag] $msg');
    if (lines.length > _max) lines.removeRange(0, lines.length - _max);
    _dirty = true;
    if (kDebugMode) debugPrint('[$tag] $msg');
  }

  /// Igual ao add, mas no máximo uma vez a cada [every] para a mesma chave (evita lotar o log).
  static void throttled(String key, Duration every, String tag, String msg) {
    final now = DateTime.now();
    final last = _lastOnce[key];
    if (last != null && now.difference(last) < every) return;
    _lastOnce[key] = now;
    add(tag, msg);
  }

  static Future<void> init() async {
    try {
      final p = await SharedPreferences.getInstance();
      previous = p.getStringList('log_cur') ?? [];
      await p.setStringList('log_cur', []);
    } catch (_) {}
    _saveTimer?.cancel();
    _saveTimer = Timer.periodic(const Duration(seconds: 3), (_) => save());
    add('APP', 'Gimbal v$appVersion iniciado');
  }

  static Future<void> save() async {
    if (!_dirty) return;
    _dirty = false;
    try {
      final p = await SharedPreferences.getInstance();
      final tail = lines.length > 500 ? lines.sublist(lines.length - 500) : List<String>.of(lines);
      await p.setStringList('log_cur', tail);
    } catch (_) {}
  }

  static void clear() {
    lines.clear();
    previous = [];
    _dirty = true;
    add('APP', 'Registro apagado');
  }

  /// Texto para colar no chat.
  static String export() {
    final b = StringBuffer('=== LOG Gimbal v$appVersion — ${DateTime.now()} ===\n');
    if (previous.isNotEmpty) {
      b.writeln('--- sessão anterior (últimas ${previous.length > 200 ? 200 : previous.length} linhas) ---');
      for (final l in previous.length > 200 ? previous.sublist(previous.length - 200) : previous) {
        b.writeln(l);
      }
      b.writeln('--- sessão atual ---');
    }
    final cur = lines.length > 1000 ? lines.sublist(lines.length - 1000) : lines;
    for (final l in cur) {
      b.writeln(l);
    }
    return b.toString();
  }
}

/// Bytes em hexadecimal (para ver os pacotes do gimbal).
String hex(List<int> v) => v.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
