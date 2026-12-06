import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:speech_to_text/speech_to_text.dart';

const String backendUrl = "https://gantry-keue.onrender.com/analyze";
const String targetDeviceName = "MAGNET_GANTRY_01";

void main() {
  runApp(const MaterialApp(
    debugShowCheckedModeBanner: false,
    home: GantryHomePage(),
  ));
}

class GantryHomePage extends StatefulWidget {
  const GantryHomePage({super.key});

  @override
  State<GantryHomePage> createState() => _GantryHomePageState();
}

class _GantryHomePageState extends State<GantryHomePage> {
  final FlutterTts _tts = FlutterTts();
  final SpeechToText _stt = SpeechToText();
  final ImagePicker _picker = ImagePicker();

  BluetoothCharacteristic? _txChar;
  String _status = "Connecting to gantry...";
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _initAndAutoConnect();
  }

  Future<void> _speak(String text) async {
    await _tts.speak(text);
  }

  Future<void> _initAndAutoConnect() async {
    await _speak("Connecting to gantry.");
    await FlutterBluePlus.startScan(timeout: const Duration(seconds: 6));

    FlutterBluePlus.scanResults.listen((results) async {
      for (final r in results) {
        if (r.device.platformName == targetDeviceName) {
          await FlutterBluePlus.stopScan();
          await r.device.connect();
          final services = await r.device.discoverServices();
          for (final s in services) {
            for (final c in s.characteristics) {
              if (c.properties.write || c.properties.writeWithoutResponse) {
                _txChar = c;
                break;
              }
            }
          }
          await _sendBle("HOME");
          setState(() => _status = "Ready! Tap anywhere to ask.");
          await _speak("Ready. Tap the screen to take a photo and ask.");
          return;
        }
      }
    });
  }

  Future<void> _sendBle(String cmd) async {
    if (_txChar == null) return;
    await _txChar!.write(utf8.encode("$cmd\n"), withoutResponse: true);
  }

  Future<void> _onBigButtonPressed() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = "Taking photo...";
    });

    try {
      final XFile? photo = await _picker.pickImage(source: ImageSource.camera);
      if (photo == null) {
        setState(() {
          _busy = false;
          _status = "Cancelled. Tap to try again.";
        });
        return;
      }

      setState(() => _status = "Listening for your question...");
      await _speak("Ask your question now.");

      String question = "Where do I sign?";
      final available = await _stt.initialize();
      if (available) {
        await _stt.listen(
          onResult: (res) {
            if (res.recognizedWords.isNotEmpty) {
              question = res.recognizedWords;
            }
          },
          listenFor: const Duration(seconds: 5),
        );
        await Future.delayed(const Duration(seconds: 5));
        await _stt.stop();
      }

      setState(() => _status = "Analyzing...");
      final req = http.MultipartRequest("POST", Uri.parse(backendUrl))
        ..fields["question"] = question
        ..files.add(await http.MultipartFile.fromPath("image", File(photo.path).path));

      final streamed = await req.send();
      final body = await streamed.stream.bytesToString();
      final data = jsonDecode(body) as Map<String, dynamic>;

      final answer = (data["spoken_answer"] ?? "Done.") as String;
      setState(() => _status = answer);
      await _speak(answer);

      if (data["move_magnet"] == true && data["x"] != null && data["y"] != null) {
        final x = (data["x"] as num).toDouble();
        final y = (data["y"] as num).toDouble();
        await _sendBle("GOTO ${x.toStringAsFixed(4)} ${y.toStringAsFixed(4)}");
      }
    } catch (e) {
      setState(() => _status = "Error: $e");
      await _speak("Sorry, something went wrong. Please try again.");
    } finally {
      setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: InkWell(
          onTap: _onBigButtonPressed,
          child: Container(
            width: double.infinity,
            height: double.infinity,
            padding: const EdgeInsets.all(24),
            alignment: Alignment.center,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  _busy ? Icons.hourglass_top : Icons.mic,
                  size: 120,
                  color: Colors.amber,
                ),
                const SizedBox(height: 32),
                Text(
                  _status,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 26,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
