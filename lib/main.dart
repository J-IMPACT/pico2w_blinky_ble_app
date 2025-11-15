import 'dart:async';
import 'dart:io' show Platform;
import 'package:flutter/material.dart';
// BLEを扱う
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
// Bluetoothの使用権限を得る
import 'package:permission_handler/permission_handler.dart';

// 接続対象のGATTサービスUUID・GATT特性UUID・デバイス名
final serviceUuid = Guid('7e20c8a7-5f47-4a75-9a9e-2d7af5f6b001');
final charUuid    = Guid('7e20c8a7-5f47-4a75-9a9e-2d7af5f6b002');
const targetName  = 'Pico2W Duration';

// main関数
// DurationAppを起動
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: DurationApp()));
}

class DurationApp extends StatefulWidget {
  const DurationApp({super.key});
  @override
  State<DurationApp> createState() => _DurationAppState();
}

// DurationAppの定義・設定
// DurationAppがこのアプリ全体に相当（ただの外枠として考える）
class _DurationAppState extends State<DurationApp> {
  // 今つながっているBLEデバイス
  BluetoothDevice? device;
  // Duration情報（読み書き可能=更新可能）
  BluetoothCharacteristic? durationChar;

  // Notifyの購読
  StreamSubscription<List<int>>? notifySub;
  // Notifyで受信した現在のDuration情報
  int? latestDurationMs;
  // 画面に表示する接続状態
  String status = 'Idle';
  // 入力欄のDurationの値
  String inputMs = '250';

  // 今スキャン中か/接続中か
  bool scanning = false;
  bool connecting = false;

  // 画面が破棄されるとき、Notify購読を止める
  @override
  void dispose() {
    notifySub?.cancel();
    super.dispose();
  }

  // BLEを使用するための権限を要求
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

  // BLEデバイスのスキャンと接続
  Future<void> _scanAndConnect() async {
    setState(() { status = 'Requesting permissions...'; });
    await _ensurePermissions();

    // BLE使用権限があればスキャンに移れる
    setState(() { status = 'Scanning...'; scanning = true; });
    // 既存のスキャン停止は停止しておく（念のため）
    await FlutterBluePlus.stopScan();

    // 名前かGATTサービスUUIDが一致するBLEデバイスを見つけるよう設定
    final found = Completer<ScanResult?>();
    final sub = FlutterBluePlus.scanResults.listen((results) {
      for (final r in results) {
        final adv = r.advertisementData;
        // 広告が公表している名前
        final nameHit = adv.advName == targetName;
        // 広告が公表しているGATTサービスUUID
        final uuidHit = adv.serviceUuids.map((e) => e.str.toLowerCase()).contains(serviceUuid.str.toLowerCase());
        if (nameHit || uuidHit) {
          found.complete(r);
          break;
        }
      }
    });

    // スキャン開始
    await FlutterBluePlus.startScan(
      withServices: [serviceUuid],
      timeout: const Duration(seconds: 6),
    );

    // タイムアウト待ち（最大6秒）
    ScanResult? pick;
    try {
      pick = await found.future.timeout(const Duration(seconds: 6));
    } catch (_) {}
    await FlutterBluePlus.stopScan();
    await sub.cancel();
    setState(() { scanning = false; });

    // BLEデバイスが見つからない場合
    if (pick == null) {
      setState(() { status = 'Not found'; });
      return;
    }

    // BLEデバイスが見つかったので接続
    setState(() { status = 'Connecting...'; connecting = true; });
    final dev = pick.device;
    try {
      await dev.connect(timeout: const Duration(seconds: 8));
    } on Exception catch (_) {
      // 失敗しても、既に接続済みならOK
      if (dev.isConnected == false) {
        setState(() { status = 'Connect failed'; connecting = false; });
        return;
      }
    }
    setState(() { device = dev; status = 'Discovering services...'; });

    // GATTサービスとGATT特性の探索
    final services = await dev.discoverServices();
    BluetoothCharacteristic? ch;
    for (final s in services) {
      // GATTサービスのUUIDが一致
      if (s.serviceUuid == serviceUuid) {
        for (final c in s.characteristics) {
          // GATT特性のUUIDが一致（見つかった）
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
    // durationCharがDuration情報を書き込む窓口になる
    durationChar = ch;

    // Notify購読を開始
    if (ch.properties.notify) {
      await ch.setNotifyValue(true);
      notifySub?.cancel();
      notifySub = ch.onValueReceived.listen((data) {
        // Notifyで受け取ったデータが4バイト=32ビット以上のとき
        if (data.length >= 4) {
          // リトルエンディアンでU32に変換して記録
          final v = _leBytesToU32(data);
          setState(() { latestDurationMs = v; });
        }
      });
    }

    // 接続完了
    setState(() {
      status = 'Connected';
      connecting = false;
    });
  }

  // リトルエンディアンで4バイト列をU32に変換
  int _leBytesToU32(List<int> b) {
    // little-endian 4byte → int
    final bb = b.take(4).toList();
    return bb[0] | (bb[1] << 8) | (bb[2] << 16) | (bb[3] << 24);
  }

  // リトルエンディアンでU32を4バイト列に変換
  List<int> _u32ToLeBytes(int v) {
    return [
      v & 0xff,
      (v >> 8) & 0xff,
      (v >> 16) & 0xff,
      (v >> 24) & 0xff,
    ];
  }

  // 入力されたDuration情報を送信
  Future<void> _writeDuration() async {
    final ch = durationChar;
    if (ch == null) return;
    final v = int.tryParse(inputMs) ?? 0;
    // 10～10,000msの範囲に収める
    final safe = v.clamp(10, 10000);
    try {
      // リトルエンディアンで4バイト列に変換して送信
      // Write With Response を優先（端末によっては without でもOK）
      // Write With Response: Peripheralから「受け取った」通知が届く
      // Write Without Response: Peripheralに投げっぱなし
      await ch.write(_u32ToLeBytes(safe), withoutResponse: false);
      setState(() { status = 'Wrote $safe ms'; });
    } catch (e) {
      setState(() { status = 'Write failed: $e'; });
    }
  }

  // 通信を切断
  Future<void> _disconnect() async {
    // Notify購読を切る
    notifySub?.cancel();
    notifySub = null;
    // BLE接続を切る
    final dev = device;
    if (dev != null) {
      try { await dev.disconnect(); } catch (_) {}
    }
    // 画面用の状態をリセット
    // 「Scan & Connect」ボタンをまた押せる状態になる
    setState(() {
      device = null;
      durationChar = null;
      latestDurationMs = null;
      status = 'Disconnected';
    });
  }

  // 画面の描画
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
            // === ステータス・「Scan & Connect」ボタン（ここから） ===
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
            // === ステータス・「Scan & Connect」ボタン（ここまで） ===
            const Divider(),
            // === 接続中デバイス情報（ここから） ===
            Text('Device: ${device?.platformName ?? "-"}'),
            Text('Service: $serviceUuid'),
            Text('Char   : $charUuid'),
            // === 接続中デバイス情報（ここまで） ===
            const SizedBox(height: 12),
            // === 最新のDuration情報（ここから） ===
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
            // === 最新のDuration情報（ここまで） ===
            const SizedBox(height: 12),
            // === Duration情報の入力・送信（ここから）===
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
            // === Duration情報の入力・送信（ここまで）===
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }
}