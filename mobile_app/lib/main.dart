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
  runApp(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData.dark(useMaterial3: true),
    home: const GantryHomePage(),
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
  XFile? _currentPhoto;
  String _status = "Connecting to gantry...";
  String _lastAnswer = "Take a photo of a document to get started.";
  bool _busy = false;
  bool _connected = false;

  @override
  void initState() {
    super.initState();
    _tts.awaitSpeakCompletion(true);
    _tts.setSpeechRate(0.48);
    _initAndAutoConnect();
  }

  Future<void> _speak(String text) async {
    await _tts.stop();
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
          if (!mounted) return;
          setState(() {
            _connected = true;
            _status = "Gantry Connected";
          });
          await _speak("Ready. Tap Take New Photo to begin.");
          return;
        }
      }
    });

    Future.delayed(const Duration(seconds: 7), () {
      if (!_connected && mounted) {
        setState(() => _status = "Gantry not found (offline mode)");
      }
    });
  }

  Future<void> _sendBle(String cmd) async {
    if (_txChar == null) return;
    await _txChar!.write(utf8.encode("$cmd\n"), withoutResponse: true);
  }

  Future<void> _captureAndAsk() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = "Opening camera...";
    });
    try {
      final XFile? photo = await _picker.pickImage(source: ImageSource.camera);
      if (photo == null) {
        setState(() {
          _busy = false;
          _status = _connected ? "Gantry Connected" : "Ready";
        });
        return;
      }
      setState(() => _currentPhoto = photo);
      await _askQuestionOnCurrentPhoto(alreadyBusy: true);
    } catch (e) {
      setState(() {
        _busy = false;
        _lastAnswer = "Camera error: $e";
      });
    }
  }

  Future<void> _askQuestionOnCurrentPhoto({bool alreadyBusy = false, bool findBall = false}) async {
    if (_busy && !alreadyBusy) return;
    if (_currentPhoto == null) {
      await _speak("Please take a photo first.");
      return;
    }

    setState(() {
      _busy = true;
      _status = findBall ? "Finding colored ball..." : "Listening...";
    });

    try {
      String question = "Where do I sign?";
      if (!findBall) {
        await _speak("Ask your question now.");
        final available = await _stt.initialize();
        if (available) {
          await _stt.listen(
            onResult: (res) {
              if (res.recognizedWords.isNotEmpty) {
                question = res.recognizedWords;
              }
            },
            listenFor: const Duration(seconds: 6),
          );
          await Future.delayed(const Duration(seconds: 6));
          await _stt.stop();
        }
      }

      setState(() => _status = "Analyzing document...");
      final req = http.MultipartRequest("POST", Uri.parse(backendUrl))
        ..fields["question"] = question
        ..fields["find_ball"] = findBall.toString()
        ..files.add(await http.MultipartFile.fromPath("image", File(_currentPhoto!.path).path));

      final streamed = await req.send();
      final body = await streamed.stream.bytesToString();
      final data = jsonDecode(body) as Map<String, dynamic>;

      final answer = (data["spoken_answer"] ?? "Done.") as String;
      setState(() {
        _lastAnswer = answer;
        _status = _connected ? "Gantry Connected" : "Done";
      });
      await _speak(answer);

      if (data["move_magnet"] == true && data["x"] != null && data["y"] != null) {
        final x = (data["x"] as num).toDouble();
        final y = (data["y"] as num).toDouble();
        await _sendBle("GOTO ${x.toStringAsFixed(4)} ${y.toStringAsFixed(4)}");
      }
    } catch (e) {
      setState(() {
        _lastAnswer = "Error: $e";
        _status = "Error";
      });
      await _speak("Sorry, something went wrong. Please try again.");
    } finally {
      setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0F172A),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Status Bar
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: BoxDecoration(
                  color: const Color(0xFF1E293B),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: _connected ? Colors.greenAccent : Colors.white24,
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      _connected ? Icons.bluetooth_connected : Icons.bluetooth_searching,
                      color: _connected ? Colors.greenAccent : Colors.amber,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        _status,
                        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                      ),
                    ),
                    if (_busy)
                      const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2.5),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // Answer + Photo Preview Card
              Expanded(
                flex: 3,
                child: Container(
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: const Color(0xFF1E293B),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_currentPhoto != null) ...[
                        ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: Image.file(
                            File(_currentPhoto!.path),
                            height: 110,
                            width: double.infinity,
                            fit: BoxFit.cover,
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      Expanded(
                        child: SingleChildScrollView(
                          child: Text(
                            _lastAnswer,
                            style: const TextStyle(fontSize: 20, height: 1.4, color: Colors.white),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // Button 1: Take New Photo & Ask
              Expanded(
                flex: 2,
                child: ElevatedButton.icon(
                  onPressed: _busy ? null : _captureAndAsk,
                  icon: const Icon(Icons.camera_alt, size: 36),
                  label: const Text(
                    "Take New Photo & Ask",
                    style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF2563EB),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                  ),
                ),
              ),
              const SizedBox(height: 12),

              // Button 2: Ask Follow-up Question on Current Photo
              Expanded(
                flex: 2,
                child: ElevatedButton.icon(
                  onPressed: (_busy || _currentPhoto == null)
                      ? null
                      : () => _askQuestionOnCurrentPhoto(),
                  icon: const Icon(Icons.mic, size: 36),
                  label: const Text(
                    "Ask About Current Photo",
                    style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF059669),
                    foregroundColor: Colors.white,
                    disabledBackgroundColor: Colors.white12,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                  ),
                ),
              ),
              const SizedBox(height: 12),

              // Button 3: Find Colored Ball
              SizedBox(
                height: 56,
                child: OutlinedButton.icon(
                  onPressed: (_busy || _currentPhoto == null)
                      ? null
                      : () => _askQuestionOnCurrentPhoto(findBall: true),
                  icon: const Icon(Icons.gps_fixed),
                  label: const Text("Re-Lock Magnet to Colored Ball", style: TextStyle(fontSize: 16)),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.amber,
                    side: const BorderSide(color: Colors.amber),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
