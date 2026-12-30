import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

void main() => runApp(const MyApp());

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'P10 Timer',
        debugShowCheckedModeBanner: false,
        theme: ThemeData.dark(useMaterial3: true),
        home: const HomePage(),
      );
}

class Frame {
  Frame(this.columns, this.rtl);
  final List<int> columns; // هر ستون ۱۶ بیت
  final bool rtl;
}

Future<Frame?> renderText(String text) async {
  final first = RegExp(r'[A-Za-z\u0600-\u06FF\uFB50-\uFEFF]').firstMatch(text);
  final rtl = first != null && first[0]!.codeUnitAt(0) >= 0x0600;

  for (double size = 16; size >= 8; size -= 0.5) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
            fontSize: size, color: Colors.white, fontWeight: FontWeight.bold),
      ),
      textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
    )..layout();

    final w = painter.width.ceil() + 8;
    final h = painter.height.ceil() + 16;
    if (w > 1100) return null;

    final recorder = ui.PictureRecorder();
    painter.paint(Canvas(recorder), const Offset(4, 8));
    final picture = recorder.endRecording();
    final image = await picture.toImage(w, h);
    final bytes = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    picture.dispose();
    image.dispose();

    bool lit(int x, int y) => bytes.getUint8((y * w + x) * 4 + 3) > 110;

    var minX = w, maxX = -1, minY = h, maxY = -1;
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        if (lit(x, y)) {
          minX = min(minX, x);
          maxX = max(maxX, x);
          minY = min(minY, y);
          maxY = max(maxY, y);
        }
      }
    }
    if (maxX < 0) return null;

    final inkHeight = maxY - minY + 1;
    if (inkHeight > 16 && size > 8) continue; // فونت کوچک‌تر

    final top = (16 - inkHeight) ~/ 2;
    final columns = <int>[0];
    for (var x = minX; x <= maxX; x++) {
      var column = 0;
      for (var y = 0; y < 16; y++) {
        final sy = minY + y - top;
        if (sy >= 0 && sy < h && lit(x, sy)) column |= 1 << y;
      }
      columns.add(column);
    }
    columns.add(0);
    return columns.length > 1024 ? null : Frame(columns, rtl);
  }
  return null;
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  static final serviceId = Guid('6E400001-B5A3-F393-E0A9-E50E24DCCA9E');
  static final rxId = Guid('6E400002-B5A3-F393-E0A9-E50E24DCCA9E');
  static final txId = Guid('6E400003-B5A3-F393-E0A9-E50E24DCCA9E');

  final password = TextEditingController();
  final input = TextEditingController();
  final lines = <String>[];

  BluetoothDevice? device;
  BluetoothCharacteristic? rx;
  StreamSubscription? messageSub, stateSub;
  Future<void> queue = Future.value();
  Frame? frame;
  bool busy = false;
  bool ready = false;

  void log(String message) {
    if (!mounted) return;
    setState(() {
      lines.insert(0, message);
      if (lines.length > 100) lines.removeLast();
    });
  }

  Future<void> connect() async {
    if (password.text.isEmpty) {
      log('رمز را وارد کنید');
      return;
    }
    setState(() => busy = true);
    try {
      await FlutterBluePlus.adapterState
          .where((s) => s == BluetoothAdapterState.on)
          .first
          .timeout(const Duration(seconds: 4),
              onTimeout: () => throw 'بلوتوث گوشی را روشن کنید');

      log('در حال جستجو...');
      final found = Completer<BluetoothDevice>();
      final scanSub = FlutterBluePlus.onScanResults.listen((results) {
        if (results.isNotEmpty && !found.isCompleted) {
          found.complete(results.first.device);
        }
      });
      try {
        await FlutterBluePlus.startScan(
            withServices: [serviceId], timeout: const Duration(seconds: 10));
        device = await found.future.timeout(const Duration(seconds: 11),
            onTimeout: () => throw 'برد پیدا نشد');
      } finally {
        await FlutterBluePlus.stopScan();
        await scanSub.cancel();
      }

      await device!.connect(timeout: const Duration(seconds: 10));
      final services = await device!.discoverServices();
      final service = services.firstWhere((s) => s.uuid == serviceId);
      rx = service.characteristics.firstWhere((c) => c.uuid == rxId);
      final tx = service.characteristics.firstWhere((c) => c.uuid == txId);

      messageSub = tx.onValueReceived.listen((value) {
        final message = utf8.decode(value, allowMalformed: true);
        log('< $message');
        if (message == 'AUTH:OK') setState(() => ready = true);
        if (message == 'AUTH:FAIL') {
          log('رمز اشتباه است');
          disconnect();
        }
      });
      await tx.setNotifyValue(true);

      stateSub = device!.connectionState.listen((state) {
        if (state == BluetoothConnectionState.disconnected) disconnect();
      });
      send(utf8.encode('AUTH:${password.text}'));
    } catch (e) {
      log('خطا: $e');
      await disconnect();
    }
  }

  Future<void> disconnect() async {
    final old = device;
    device = null;
    rx = null;
    messageSub?.cancel();
    stateSub?.cancel();
    if (mounted) {
      setState(() {
        busy = false;
        ready = false;
      });
    }
    if (old != null) {
      await old.disconnect();
      log('اتصال قطع شد');
    }
  }

  void send(List<int> data) {
    final target = rx;
    if (target == null) return;
    queue = queue
        .then((_) => target.write(data))
        .catchError((e) => log('خطا در ارسال: $e'));
  }

  void command(String name) {
    send(utf8.encode('CMD:$name'));
    log('> $name');
  }

  Future<void> sendText() async {
    final text = input.text.trim().replaceAll('\n', ' ');
    if (text.isEmpty) return;
    final result = await renderText(text);
    if (result == null) {
      log('متن قابل نمایش نیست یا خیلی طولانی است');
      return;
    }
    if (rx == null) return;
    setState(() => frame = result);

    final width = result.columns.length;
    send([1, width >> 8, width & 255, result.rtl ? 1 : 0]);
    final data = [
      for (final c in result.columns) ...[c >> 8, c & 255]
    ];
    final size = device!.mtuNow - 4;
    for (var i = 0; i < data.length; i += size) {
      send([2, ...data.sublist(i, min(i + size, data.length))]);
    }
    send([3]);
    log('> $text');
  }

  Widget commandRow(List<String> names) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Row(
          textDirection: TextDirection.ltr,
          children: [
            for (final name in names)
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: FilledButton(
                    onPressed: ready ? () => command(name) : null,
                    child: Text(name),
                  ),
                ),
              ),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('P10 Timer')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Container(
              height: 180,
              padding: const EdgeInsets.all(10),
              color: Colors.black,
              child: ListView(
                children: [
                  for (final line in lines)
                    Text(line,
                        style: const TextStyle(
                            color: Colors.greenAccent,
                            fontFamily: 'monospace')),
                ],
              ),
            ),
            TextField(
              controller: password,
              obscureText: true,
              textAlign: TextAlign.center,
              decoration: const InputDecoration(hintText: 'رمز برد'),
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              icon: const Icon(Icons.bluetooth),
              label: Text(busy ? 'قطع اتصال' : 'اتصال به برد'),
              onPressed: busy ? disconnect : connect,
            ),
            commandRow(const ['START', 'STOP', 'RESET']),
            commandRow(const ['ON', 'OFF']),
            const SizedBox(height: 16),
            TextField(
              controller: input,
              decoration: const InputDecoration(
                  hintText: 'متن فارسی یا English',
                  border: OutlineInputBorder()),
            ),
            const SizedBox(height: 8),
            FilledButton(
              onPressed: ready ? sendText : null,
              child: const Text('ارسال به تابلو'),
            ),
            const SizedBox(height: 12),
            if (frame != null)
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: CustomPaint(
                  size: Size(frame!.columns.length * 6, 96),
                  painter: LedPainter(frame!.columns),
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    messageSub?.cancel();
    stateSub?.cancel();
    device?.disconnect();
    password.dispose();
    input.dispose();
    super.dispose();
  }
}

class LedPainter extends CustomPainter {
  LedPainter(this.columns);
  final List<int> columns;

  @override
  void paint(Canvas canvas, Size size) {
    final on = Paint()..color = Colors.red;
    final off = Paint()..color = const Color(0xFF330000);
    for (var x = 0; x < columns.length; x++) {
      for (var y = 0; y < 16; y++) {
        canvas.drawCircle(Offset(x * 6 + 3, y * 6 + 3), 2.4,
            (columns[x] >> y) & 1 == 1 ? on : off);
      }
    }
  }

  @override
  bool shouldRepaint(LedPainter old) => old.columns != columns;
}
