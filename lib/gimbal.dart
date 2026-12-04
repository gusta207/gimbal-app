import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Conexão Bluetooth com o gimbal (protocolo do app Gimbal Show / Honji).
/// Serviço ffe0, escrita em ffe1, notificações em ffe2.
/// Comando de velocidade: 48 06 01 PAN TILT CHK  (128 = parado).
/// O modelo M01 usa o pacote puro; os outros modelos usam o prefixo 01 09 <tamanho>.
class Gimbal extends ChangeNotifier {
  BluetoothDevice? device;
  BluetoothCharacteristic? _write;
  StreamSubscription? _connSub;
  StreamSubscription? _notifSub;

  String status = 'Desconectado';
  String name = '';
  bool usePrefix = false;
  bool _connecting = false;
  bool _busy = false;
  bool _wantConnected = true;

  /// Ângulos aproximados enviados pelo gimbal (graus, escala a confirmar).
  double? pitch, roll, yaw;

  bool get connected => _write != null;

  static bool _is(Guid g, String short) =>
      g.toString().toLowerCase().contains(short);

  void _set(String s) {
    status = s;
    notifyListeners();
  }

  Future<void> forget() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('gimbal_id');
    _wantConnected = false;
    await device?.disconnect();
    _write = null;
    _set('Gimbal esquecido');
    _wantConnected = true;
  }

  Future<void> autoConnect() async {
    if (connected || _connecting) return;
    _connecting = true;
    _set('Procurando gimbal...');
    try {
      if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
        try {
          await FlutterBluePlus.turnOn();
        } catch (_) {}
        await FlutterBluePlus.adapterState
            .where((s) => s == BluetoothAdapterState.on)
            .first
            .timeout(const Duration(seconds: 10));
      }
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString('gimbal_id');

      BluetoothDevice? found;
      String foundName = '';
      final sub = FlutterBluePlus.onScanResults.listen((results) {
        for (final r in results) {
          final n = r.advertisementData.advName.isNotEmpty
              ? r.advertisementData.advName
              : r.device.platformName;
          final hasSvc =
              r.advertisementData.serviceUuids.any((g) => _is(g, 'ffe0'));
          final match = r.device.remoteId.str == saved ||
              n.toUpperCase().startsWith('M01') ||
              hasSvc;
          if (match && found == null) {
            found = r.device;
            foundName = n;
          }
        }
      });
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));
      final end = DateTime.now().add(const Duration(seconds: 10));
      while (found == null && DateTime.now().isBefore(end)) {
        await Future.delayed(const Duration(milliseconds: 200));
      }
      await FlutterBluePlus.stopScan();
      await sub.cancel();

      if (found == null) {
        _set('Gimbal não encontrado. Ligue o gimbal e toque em Conectar.');
        return;
      }
      await _connect(found!, foundName);
      if (connected) await prefs.setString('gimbal_id', found!.remoteId.str);
    } catch (e) {
      _set('Erro ao conectar: $e');
    } finally {
      _connecting = false;
    }
  }

  Future<void> _connect(BluetoothDevice d, String n) async {
    _set('Conectando em $n...');
    name = n;
    usePrefix = !n.toUpperCase().startsWith('M01');
    await d.connect(timeout: const Duration(seconds: 15), autoConnect: false);
    device = d;

    final services = await d.discoverServices();
    BluetoothCharacteristic? w, nt;
    for (final s in services) {
      if (!_is(s.uuid, 'ffe0')) continue;
      for (final c in s.characteristics) {
        if (_is(c.uuid, 'ffe1')) w = c;
        if (_is(c.uuid, 'ffe2')) nt = c;
      }
    }
    if (w == null) {
      _set('Esse aparelho não é o gimbal (sem serviço ffe0).');
      await d.disconnect();
      return;
    }
    if (nt != null) {
      await nt.setNotifyValue(true);
      await _notifSub?.cancel();
      _notifSub = nt.onValueReceived.listen(_onData);
    }
    _write = w;
    _set('Conectado: $n');

    await _connSub?.cancel();
    _connSub = d.connectionState.listen((s) {
      if (s == BluetoothConnectionState.disconnected && _write != null) {
        _write = null;
        _set('Conexão perdida. Reconectando...');
        if (_wantConnected) {
          Future.delayed(const Duration(seconds: 2), autoConnect);
        }
      }
    });

    // Handshake: comando 0 ("quem é você?")
    for (var i = 0; i < 3; i++) {
      await _send(_wrap([0x48, 0x04, 0x00, 0x04]));
      await Future.delayed(const Duration(milliseconds: 200));
    }
  }

  void _onData(List<int> v) {
    var d = v;
    if (d.length > 3 && d[0] == 0x02 && d[1] == 0x08) d = d.sublist(3);
    if (d.length >= 10 && d[0] == 0x84 && d[2] == 0x01) {
      int s16(int i) {
        final x = d[i] | (d[i + 1] << 8);
        return x >= 0x8000 ? x - 0x10000 : x;
      }

      pitch = s16(3) / 10;
      roll = s16(5) / 10;
      yaw = s16(7) / 10;
      notifyListeners();
    }
  }

  List<int> _wrap(List<int> p) => usePrefix ? [0x01, 0x09, p.length, ...p] : p;

  /// pan e tilt de 0 a 255; 128 = parado.
  Future<void> sendSpeed(int pan, int tilt) async {
    pan = pan.clamp(0, 255);
    tilt = tilt.clamp(0, 255);
    final b = <int>[0x48, 0x06, 0x01, pan, tilt];
    var x = 0;
    for (var i = 1; i < 5; i++) {
      x ^= b[i];
    }
    b.add((x + pan) & 0xFF);
    await _send(_wrap(b));
  }

  Future<void> _send(List<int> bytes) async {
    final w = _write;
    if (w == null || _busy) return;
    _busy = true;
    try {
      await w.write(bytes,
          withoutResponse: w.properties.writeWithoutResponse, timeout: 2);
    } catch (_) {
      // um pacote perdido não importa: o próximo chega em ~60 ms
    } finally {
      _busy = false;
    }
  }
}
