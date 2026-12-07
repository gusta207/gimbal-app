import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'log.dart';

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
  List<int>? _pending; // último pacote que chegou enquanto outro era enviado
  bool _wantConnected = true;
  Timer? _retry;
  DateTime _lastAngleNotify = DateTime.fromMillisecondsSinceEpoch(0);

  /// Ângulos aproximados enviados pelo gimbal (graus, escala a confirmar).
  double? pitch, roll, yaw;
  int angleCount = 0; // quantas leituras de ângulo chegaram (para a calibração)
  int angleGlitches = 0; // leituras descartadas por serem impossíveis

  // ---- estado do gimbal (descoberto no app original: pacote tipo 2) ----
  int? battery; // nível de bateria do gimbal: 0..4 (4 = 100%, igual ao app original)
  int? get batteryPct => battery == null ? null : (battery! >= 4 ? 100 : battery! == 3 ? 75 : battery! == 2 ? 50 : 25);
  int? gimbalMode; // 0 tudo segue, 1 só giro segue, 2 travado, 3 FPV, 4 spin, 5/6 "plus"
  int? direction; // 0 paisagem / 1 retrato (a confirmar)
  /// Roda do gimbal girando: valor com sinal (+ aproxima, − afasta; 0 = parada).
  /// É o "zoomValue" do app original (6º byte do estado).
  int wheel = 0;
  int stateCount = 0;
  String? _lastStateRaw;

  /// Botões do gimbal. Ele manda o estado na hora do aperto (teste ao vivo v0.37):
  /// câmera = "gravar 1"; gatilho 1 toque = 15; gatilho 2 toques = 2. Roda e luz não aparecem.
  void Function(String name, int value)? onButton;
  final _prevBtn = <String, int>{};
  Timer? _statePoll;

  static const modeNames = ['Tudo segue', 'Giro segue', 'Travado', 'FPV', 'Spin', 'Giro segue+', 'Tudo segue+'];
  static const modeShort = ['AF', 'PF', 'AL', 'FPV', 'SPIN', 'PF+', 'AF+'];

  /// Pede o estado (bateria, modo, botões). O app original faz isso a cada poucos segundos.
  void requestState() {
    // 48 09 10 [payload 5 bytes] chk ; payload[0] = switchDirection | getState<<4
    _sendPacket([0x48, 0x09, 0x10, 0x10, 0x00, 0x00, 0x00, 0x00]);
  }

  /// Monta o checksum (xor dos bytes 1..n + primeiro byte de dados) e envia.
  void _sendPacket(List<int> b) {
    var x = 0;
    for (var i = 1; i < b.length; i++) {
      x ^= b[i];
    }
    _send(_wrap([...b, (x + b[3]) & 0xFF]));
  }

  /// Comando de POSIÇÃO (usado pelos modelos do app original): vai até os ângulos
  /// (graus) na velocidade dada. Unidade da velocidade ainda desconhecida (o app usa 6000–10000).
  /// Modo 15 (o dos templates do app original): vai até o ângulo e continua
  /// aceitando velocidade depois. O modo 0 trava a velocidade até destravar.
  /// Comando de posição. Testado ao vivo (v0.36) e conferido no app original:
  /// modo 0 = mover (respeita a velocidade, em 0,01°/s); modo 15 = soltar/resetar
  /// (o app original usa no resetAngle) — não move, só devolve o controle de velocidade.
  /// A rolagem não obedece em nenhum dos dois (o M01 só gira o celular 90°).
  void sendAngle({int yaw = 0, int pitch = 0, double? roll, int speed = 6000, int mode = 0}) {
    final r = roll ?? 0;
    var x = speed & 0xFFFF;
    x |= ((pitch * 5) & 0x7FFF) << 17;
    x |= ((r * 5).round() & 0x7FFF) << 33;
    x |= ((yaw * 5) & 0x7FFF) << 49;
    final payload = [for (var i = 0; i < 8; i++) (x >> (8 * i)) & 0xFF, mode & 0xFF];
    AppLog.add('GIMBAL', 'Comando de posição: giro $yaw° incl. $pitch° rol. ${r.toStringAsFixed(1)}° vel $speed modo $mode');
    positionUsed = mode != 15;
    _sendPacket([0x48, 0x0D, 0x02, ...payload]);
  }

  /// Depois de um comando de posição o M01 passou a ignorar os comandos de
  /// velocidade até reconectar (log da v0.26). Aqui: repete o "olá", testa com
  /// um toque curto para o lado e, se ainda não obedecer, reconecta sozinho.
  bool positionUsed = false;

  Future<bool> resumeSpeed() async {
    if (_write == null) return false;
    if (!positionUsed) return true;
    // Descoberto ao vivo (v0.28): depois de uma posição no modo 0 o M01 ignora a
    // velocidade; uma posição "fique aqui" no modo 15 destrava na hora.
    final y = yaw, p = pitch;
    if (y != null && p != null) sendAngle(yaw: y.round(), pitch: p.round(), speed: 3000, mode: 15);
    positionUsed = false;
    await Future.delayed(const Duration(milliseconds: 300));
    AppLog.add('GIMBAL', 'Destravado com posição no modo 15');
    return true;
  }

  /// Toque curto de velocidade para um lado e volta. Retorna quanto o giro andou.
  Future<double?> speedProbe() async {
    final y0 = yawUnwrapped;
    for (var i = 0; i < 6; i++) {
      sendSpeed(179, 128);
      await Future.delayed(const Duration(milliseconds: 60));
    }
    sendSpeed(128, 128);
    await Future.delayed(const Duration(milliseconds: 400));
    final y1 = yawUnwrapped;
    for (var i = 0; i < 6; i++) {
      sendSpeed(77, 128);
      await Future.delayed(const Duration(milliseconds: 60));
    }
    sendSpeed(128, 128);
    if (y0 == null || y1 == null) return null;
    final d = y1 - y0;
    AppLog.add('TESTE', 'Toque de velocidade: andou ${d.toStringAsFixed(1)}°');
    return d;
  }

  Future<void> hello() async {
    await _send(_wrap([0x48, 0x04, 0x00, 0x04]));
    AppLog.add('TESTE', 'Olá enviado');
  }

  /// Comando de estado do app original: B0 bit0 = trocar direção, bit4 = pedir estado; B1 = trocar modo.
  void sendStateCmd({bool getState = false, bool switchDirection = false, int switchMode = 0}) {
    final b0 = (switchDirection ? 1 : 0) | (getState ? 0x10 : 0);
    AppLog.add('TESTE', 'Comando de estado: b0=$b0 b1=$switchMode');
    _sendPacket([0x48, 0x09, 0x10, b0, switchMode & 0xFF, 0, 0, 0]);
  }

  /// Desconecta; a reconexão automática entra em seguida.
  Future<void> reconnect() async {
    try {
      await device?.disconnect();
    } catch (_) {}
  }

  final _batHist = <(DateTime, int)>[];

  void _parseState(List<int> d) {
    // 84 LEN 02 [dados...] chk ; dados lidos como número de 64 bits (little endian)
    final p = d.sublist(3, d.length - 1);
    var x = 0;
    for (var i = 0; i < p.length && i < 8; i++) {
      x |= (p[i] & 0xFF) << (8 * i);
    }
    stateCount++;
    final raw = hex(d);
    // a bateria oscila com o esforço do motor (4→1→4 em segundos no log):
    // mostra o maior valor do último minuto
    final now = DateTime.now();
    _batHist.add((now, (x >> 36) & 0xF));
    _batHist.removeWhere((e) => now.difference(e.$1).inSeconds > 60);
    battery = _batHist.map((e) => e.$2).reduce((a, b) => a > b ? a : b);
    gimbalMode = (x >> 24) & 0xF;
    direction = (x >> 32) & 0xF;
    final wb = (x >> 40) & 0xFF;
    wheel = wb >= 128 ? wb - 256 : wb;
    final btns = {'gravar': x & 0xF, 'M': (x >> 4) & 0xF, 'gatilho': (x >> 8) & 0xF, 'roda': (x >> 12) & 0xF};
    btns.forEach((k, v) {
      final before = _prevBtn[k] ?? 0;
      _prevBtn[k] = v;
      if (v != 0 && v != before && stateCount > 1) onButton?.call(k, v);
    });
    if (raw != _lastStateRaw) {
      _lastStateRaw = raw;
      AppLog.add('GIMBAL', 'Estado: bateria ${(x >> 36) & 0xF} (mostrando $battery), modo ${gimbalMode! < modeNames.length ? modeNames[gimbalMode!] : gimbalMode}, '
          'direção $direction, botões gravar ${x & 0xF} M ${(x >> 4) & 0xF} gatilho ${(x >> 8) & 0xF} '
          'roda ${(x >> 12) & 0xF} [$raw]');
    }
    notifyListeners();
  }
  int _rejectRun = 0;
  double? yawUnwrapped; // giro sem o salto de 180 para -180
  DateTime _angleAt = DateTime.fromMillisecondsSinceEpoch(0);
  final List<(DateTime, double, double)> _angleHist = []; // (hora, giro, inclinação)

  /// Os ângulos estão chegando (recebeu algum há menos de 0,5 s)?
  bool get angleFresh => DateTime.now().difference(_angleAt).inMilliseconds < 500;

  /// Atraso estimado entre o gimbal medir o ângulo e ele chegar no celular.
  static const _angleDelay = Duration(milliseconds: 80);

  /// Ângulo do gimbal (giro, inclinação) no instante [t], interpolando o histórico.
  ({double yaw, double pitch})? angleAt(DateTime t) {
    if (_angleHist.isEmpty) return null;
    final want = t.add(_angleDelay); // a leitura chega atrasada
    if (!want.isAfter(_angleHist.first.$1)) return (yaw: _angleHist.first.$2, pitch: _angleHist.first.$3);
    for (var i = _angleHist.length - 1; i > 0; i--) {
      final a = _angleHist[i - 1], b = _angleHist[i];
      if (!want.isBefore(a.$1) && !want.isAfter(b.$1)) {
        final span = b.$1.difference(a.$1).inMicroseconds;
        final f = span <= 0 ? 1.0 : want.difference(a.$1).inMicroseconds / span;
        return (yaw: a.$2 + (b.$2 - a.$2) * f, pitch: a.$3 + (b.$3 - a.$3) * f);
      }
    }
    final l = _angleHist.last;
    return (yaw: l.$2, pitch: l.$3);
  }

  bool get connected => _write != null;

  static bool _is(Guid g, String short) =>
      g.toString().toLowerCase().contains(short);

  int sent = 0, received = 0; // contadores para o log

  void _set(String s) {
    if (s != status) AppLog.add('GIMBAL', s);
    status = s;
    notifyListeners();
  }

  Future<void> forget() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('gimbal_id');
    _wantConnected = false;
    _retry?.cancel();
    try {
      await device?.disconnect();
    } catch (_) {}
    _write = null;
    _set('Gimbal esquecido');
    _wantConnected = true;
  }

  /// Sem gimbal: tenta de novo a cada 6 s enquanto o app estiver aberto.
  void _scheduleRetry() {
    _retry?.cancel();
    if (!_wantConnected) return;
    _retry = Timer(const Duration(seconds: 6), () {
      if (!connected) autoConnect();
    });
  }

  Future<void> autoConnect() async {
    if (connected || _connecting) return;
    _retry?.cancel();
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

      // 1) Gimbal já conectado ou pareado com o celular (ex.: pareado como "teclado"
      //    pro botão de gravar). Nesse estado ele não aparece na busca normal.
      _set('Procurando nos aparelhos pareados...');
      final known = <BluetoothDevice>[];
      try {
        known.addAll(await FlutterBluePlus.systemDevices([Guid('0000ffe0-0000-1000-8000-00805f9b34fb')]));
      } catch (_) {}
      try {
        known.addAll(await FlutterBluePlus.bondedDevices);
      } catch (_) {}
      AppLog.add('GIMBAL', 'Salvo: ${saved ?? '-'} | pareados/conectados: '
          '${known.map((d) => '${d.platformName.isEmpty ? '?' : d.platformName}(${d.remoteId.str})').join(', ')}');
      for (final d in known) {
        final n = d.platformName;
        if (d.remoteId.str == saved || n.toUpperCase().contains('M01')) {
          try {
            await _connect(d, n.isEmpty ? d.remoteId.str : n);
            if (connected) {
              await prefs.setString('gimbal_id', d.remoteId.str);
              return;
            }
          } catch (e) {
            _set('Pareado, mas falhou: $e');
          }
        }
      }

      // 2) Busca normal pelos anúncios Bluetooth
      _set('Procurando gimbal...');
      BluetoothDevice? found;
      String foundName = '';
      final seen = <String>{};
      final sub = FlutterBluePlus.onScanResults.listen((results) {
        for (final r in results) {
          final n = r.advertisementData.advName.isNotEmpty
              ? r.advertisementData.advName
              : r.device.platformName;
          if (seen.length < 25) seen.add('${n.isEmpty ? '?' : n}(${r.device.remoteId.str},${r.rssi}dBm)');
          final hasSvc =
              r.advertisementData.serviceUuids.any((g) => _is(g, 'ffe0'));
          final match = r.device.remoteId.str == saved ||
              n.toUpperCase().contains('M01') ||
              hasSvc;
          if (match && found == null) {
            found = r.device;
            foundName = n;
          }
        }
      });
      try {
        await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));
      } catch (e) {
        await sub.cancel();
        rethrow;
      }
      final end = DateTime.now().add(const Duration(seconds: 10));
      while (found == null && DateTime.now().isBefore(end)) {
        await Future.delayed(const Duration(milliseconds: 200));
      }
      await FlutterBluePlus.stopScan();
      await sub.cancel();
      AppLog.add('GIMBAL', 'Busca viu ${seen.length}: ${seen.join(', ')}');

      if (found == null) {
        _set('Não achei o gimbal (pareados: ${known.length}). Ligue-o e toque aqui.');
        return;
      }
      await _connect(found!, foundName);
      if (connected) await prefs.setString('gimbal_id', found!.remoteId.str);
    } catch (e, st) {
      AppLog.add('ERRO', 'autoConnect: $e\n${st.toString().split('\n').take(4).join('\n')}');
      _set('Erro ao conectar: $e');
    } finally {
      _connecting = false;
      if (!connected) _scheduleRetry();
    }
  }

  Future<void> _connect(BluetoothDevice d, String n) async {
    _set('Conectando em $n...');
    name = n;
    // M01 usa o pacote puro. Só usa o prefixo se o nome for conhecido e não for M01.
    usePrefix = n.isNotEmpty && !n.contains(':') && !n.toUpperCase().contains('M01');
    // mtu: null = não pede pacote maior (alguns gimbais derrubam a conexão)
    Object? last;
    for (var i = 0; i < 2; i++) {
      try {
        await d.connect(timeout: const Duration(seconds: 10), autoConnect: false, mtu: null);
        last = null;
        break;
      } catch (e) {
        last = e;
        AppLog.add('GIMBAL', 'Falha na conexão ${i + 1}: $e');
        _set('Tentativa ${i + 2} de conexão...');
        // limpa a conexão presa do Android antes de tentar de novo (erro 147)
        try {
          await d.disconnect();
        } catch (_) {}
        await Future.delayed(const Duration(milliseconds: 1200));
      }
    }
    if (last != null) {
      // último recurso: deixa o próprio Android esperar o gimbal aceitar
      try {
        AppLog.add('GIMBAL', 'Tentando conexão automática do Android...');
        _set('Esperando o gimbal aceitar a conexão...');
        await d.connect(autoConnect: true, mtu: null);
        await d.connectionState
            .where((s) => s == BluetoothConnectionState.connected)
            .first
            .timeout(const Duration(seconds: 25));
        last = null;
      } catch (e) {
        last = e;
        AppLog.add('GIMBAL', 'Conexão automática falhou: $e');
        try {
          await d.disconnect();
        } catch (_) {}
      }
    }
    if (last != null) throw last;
    device = d;

    final services = await d.discoverServices();
    AppLog.add('GIMBAL', 'Serviços: ${services.map((s) => s.uuid.toString()).join(', ')}');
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
      try {
        await nt.setNotifyValue(true);
        await _notifSub?.cancel();
        _notifSub = nt.onValueReceived.listen(_onData);
      } catch (_) {
        // sem ângulos na tela, mas o controle funciona igual
      }
    }
    _write = w;
    AppLog.add('GIMBAL', 'Escrita ${w.uuid.toString()} (sem resposta: ${w.properties.writeWithoutResponse}), '
        'notificação: ${nt?.uuid.toString() ?? 'nenhuma'}, prefixo: $usePrefix');
    _set('Conectado: $n');

    await _connSub?.cancel();
    _connSub = d.connectionState.listen((s) {
      if (s == BluetoothConnectionState.disconnected && _write != null) {
        _write = null;
        _pending = null;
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
    // estado (bateria, modo) a cada 3 s
    _statePoll?.cancel();
    requestState();
    _statePoll = Timer.periodic(const Duration(seconds: 3), (_) {
      if (_write != null) requestState();
    });
  }

  void _onData(List<int> v) {
    received++;
    if (received <= 5) AppLog.add('GIMBAL', 'Recebido: ${hex(v)}');
    var d = v;
    if (d.length > 3 && d[0] == 0x02 && d[1] == 0x08) d = d.sublist(3);
    if (d.length >= 6 && d[0] == 0x84 && d[2] == 0x02) {
      _parseState(d);
      return;
    }
    if (d.length >= 10 && d[0] == 0x84 && d[2] == 0x01) {
      int s16(int i) {
        final x = d[i] | (d[i + 1] << 8);
        return x >= 0x8000 ? x - 0x10000 : x;
      }

      final np = s16(3) / 10;
      final ny = s16(7) / 10;
      // leitura impossível ou salto enorme em 0,1 s: pacote de outro tipo, ignora
      double dYaw(double a, double b) {
        var d = a - b;
        while (d > 180) {
          d -= 360;
        }
        while (d < -180) {
          d += 360;
        }
        return d.abs();
      }

      final bad = np.abs() > 90 || (pitch != null && (np - pitch!).abs() > 30) || (yaw != null && dYaw(ny, yaw!) > 40);
      // 3 seguidas "estranhas" e plausíveis = o ângulo mudou de verdade (ou a anterior é que era ruim)
      _rejectRun = bad ? _rejectRun + 1 : 0;
      if (bad && (np.abs() > 90 || _rejectRun < 3)) {
        angleGlitches++;
        if (angleGlitches <= 5) AppLog.add('GIMBAL', 'Ângulo estranho ignorado: ${hex(v)}');
        return;
      }
      pitch = np;
      roll = s16(5) / 10;
      final newYaw = ny;
      if (yaw != null && yawUnwrapped != null) {
        var d = newYaw - yaw!;
        while (d > 180) {
          d -= 360;
        }
        while (d < -180) {
          d += 360;
        }
        yawUnwrapped = yawUnwrapped! + d;
      } else {
        yawUnwrapped = newYaw;
      }
      yaw = newYaw;
      angleCount++;
      final now = DateTime.now();
      _angleAt = now;
      _angleHist.add((now, yawUnwrapped!, pitch!));
      while (_angleHist.length > 40) {
        _angleHist.removeAt(0);
      }
      if (now.difference(_lastAngleNotify).inMilliseconds > 200) {
        _lastAngleNotify = now;
        notifyListeners();
      }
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
    if (_write == null) return;
    if (_busy) {
      // guarda só o mais novo; ele sai assim que o envio atual terminar
      _pending = bytes;
      return;
    }
    _busy = true;
    List<int>? next = bytes;
    try {
      while (next != null) {
        final w = _write;
        if (w == null) break;
        try {
          await w.write(next,
              withoutResponse: w.properties.writeWithoutResponse, timeout: 2);
          sent++;
          if (sent <= 3) AppLog.add('GIMBAL', 'Enviado: ${hex(next)}');
        } catch (e) {
          // um pacote perdido não importa: o próximo chega em ~60 ms
          AppLog.throttled('sendErr', const Duration(seconds: 5), 'ERRO', 'Envio ao gimbal: $e');
        }
        next = _pending;
        _pending = null;
      }
    } finally {
      _busy = false;
    }
  }
}
