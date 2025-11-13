import 'dart:async';
import 'dart:io' show Platform;
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';

final serviceUuid = Guid('7e20c8a7-5f47-4a75-9a9e-2d7af5f6b001');
final charUuid    = Guid('7e20c8a7-5f47-4a75-9a9e-2d7af5f6b002');
const targetName  = 'Pico2W Duration';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: DurationApp()));
}

class DurationApp extends StatefulWidget {
  const DurationApp({super.key});
  @override
  State<DurationApp> createState() => _DurationAppState();
}

class _DurationAppState extends State<DurationApp> {
  BluetoothDevice? device;
  BluetoothCharacteristic? durationChar;

  StreamSubscription<List<int>>? notifySub;
  int? latestDurationMs;
  String status = 'Idle';
  String inputMs = '250';
  bool scanning = false;
  bool connecting = false;

  @override
  void dispose() {
    notifySub?.cancel();
    super.dispose();
  }

  Future<void> _ensurePermissions() async {
    if (Platform.isAndroid) {
      // Android 12+ の BLE 実行時権限
      final reqs = <Permission>[
        Permission.bluetoothScan,
        Permission.bluetoothConnect,
      ];
      // 互換: 一部端末でスキャンに位置情報が必要
      reqs.add(Permission.locationWhenInUse);

      final results = await reqs.request();
      if (results.values.any((s) => s.isDenied || s.isPermanentlyDenied)) {
        throw Exception('BLE permissions not granted');
      }
    }
  }

  Future<void> _scanAndConnect() async {
    setState(() { status = 'Requesting permissions...'; });
    await _ensurePermissions();

    setState(() { status = 'Scanning...'; scanning = true; });
    // 既存スキャン停止念のため
    await FlutterBluePlus.stopScan();

    // 名前かサービスUUIDでフィルタ
    final found = Completer<ScanResult?>();
    final sub = FlutterBluePlus.scanResults.listen((results) {
      for (final r in results) {
        final adv = r.advertisementData;
        final nameHit = adv.advName == targetName;
        final uuidHit = adv.serviceUuids.map((e) => e.str.toLowerCase()).contains(serviceUuid.str.toLowerCase());
        if (nameHit || uuidHit) {
          found.complete(r);
          break;
        }
      }
    });

    await FlutterBluePlus.startScan(
      withServices: [serviceUuid],
      timeout: const Duration(seconds: 6),
    );

    ScanResult? pick;
    try {
      pick = await found.future.timeout(const Duration(seconds: 6));
    } catch (_) {}
    await FlutterBluePlus.stopScan();
    await sub.cancel();
    setState(() { scanning = false; });

    if (pick == null) {
      setState(() { status = 'Not found'; });
      return;
    }

    setState(() { status = 'Connecting...'; connecting = true; });
    final dev = pick.device;
    try {
      await dev.connect(timeout: const Duration(seconds: 8));
    } on Exception catch (_) {
      // 既に接続済みならOK
      if (dev.isConnected == false) {
        setState(() { status = 'Connect failed'; connecting = false; });
        return;
      }
    }
    setState(() { device = dev; status = 'Discovering services...'; });

    // GATT探索
    final services = await dev.discoverServices();
    BluetoothCharacteristic? ch;
    for (final s in services) {
      if (s.serviceUuid == serviceUuid) {
        for (final c in s.characteristics) {
          if (c.characteristicUuid == charUuid) {
            ch = c;
            break;
          }
        }
      }
    }
    if (ch == null) {
      setState(() { status = 'Characteristic not found'; connecting = false; });
      return;
    }
    durationChar = ch;

    // Notify購読
    if (ch.properties.notify) {
      await ch.setNotifyValue(true);
      notifySub?.cancel();
      notifySub = ch.onValueReceived.listen((data) {
        if (data.length >= 4) {
          final v = _leBytesToU32(data);
          setState(() { latestDurationMs = v; });
        }
      });
    }

    setState(() {
      status = 'Connected';
      connecting = false;
    });
  }

  int _leBytesToU32(List<int> b) {
    // little-endian 4byte → int
    final bb = b.take(4).toList();
    return bb[0] | (bb[1] << 8) | (bb[2] << 16) | (bb[3] << 24);
  }

  List<int> _u32ToLeBytes(int v) {
    return [
      v & 0xff,
      (v >> 8) & 0xff,
      (v >> 16) & 0xff,
      (v >> 24) & 0xff,
    ];
  }

  Future<void> _writeDuration() async {
    final ch = durationChar;
    if (ch == null) return;
    final v = int.tryParse(inputMs) ?? 0;
    final safe = v.clamp(10, 10000);
    try {
      // Write With Response を優先（端末によっては without でもOK）
      await ch.write(_u32ToLeBytes(safe), withoutResponse: false);
      setState(() { status = 'Wrote $safe ms'; });
    } catch (e) {
      setState(() { status = 'Write failed: $e'; });
    }
  }

  Future<void> _disconnect() async {
    notifySub?.cancel();
    notifySub = null;
    final dev = device;
    if (dev != null) {
      try { await dev.disconnect(); } catch (_) {}
    }
    setState(() {
      device = null;
      durationChar = null;
      latestDurationMs = null;
      status = 'Disconnected';
    });
  }

  @override
  Widget build(BuildContext context) {
    final connected = device != null;
    return Scaffold(
      appBar: AppBar(title: const Text('Pico 2W Duration (BLE)')),
      body: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Status: $status'),
            const SizedBox(height: 8),
            Row(
              children: [
                ElevatedButton(
                  onPressed: (scanning || connecting || connected) ? null : _scanAndConnect,
                  child: const Text('Scan & Connect'),
                ),
                const SizedBox(width: 8),
                ElevatedButton(
                  onPressed: connected ? _disconnect : null,
                  child: const Text('Disconnect'),
                ),
              ],
            ),
            const Divider(),
            Text('Device: ${device?.platformName ?? "-"}'),
            Text('Service: $serviceUuid'),
            Text('Char   : $charUuid'),
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Latest duration (ms) from Pico (Notify):'),
                    Text(
                      latestDurationMs?.toString() ?? '—',
                      style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                const Text('Set duration (ms): '),
                Expanded(
                  child: TextField(
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(hintText: '10..10000'),
                    onChanged: (s) => inputMs = s,
                  ),
                ),
                const SizedBox(width: 8),
                ElevatedButton(onPressed: connected ? _writeDuration : null, child: const Text('Send')),
              ],
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }
}