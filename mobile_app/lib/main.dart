import 'dart:convert';
import 'dart:io';
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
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

  CameraController? _camController;
  BluetoothCharacteristic? _txChar;
  XFile? _currentPhoto;
  String _status = "Connecting to gantry...";
  String _lastAnswer = "Say 'Start' or tap anywhere to begin.";
  bool _busy = false;
  bool _connected = false;
  bool _ballLocked = false;

  @override
  void initState() {
    super.initState();
    _tts.awaitSpeakCompletion(true);
    _tts.setSpeechRate(0.48);
    _initCamera();
    _initAndAutoConnect();
  }

  Future<void> _initCamera() async {
    try {
      final cams = await availableCameras();
      if (cams.isNotEmpty) {
        _camController = CameraController(cams.first, ResolutionPreset.high, enableAudio: false);
        await _camController!.initialize();
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _camController?.dispose();
    super.dispose();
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
          await _speak("Ready. Tap anywhere and say Start.");
          return;
        }
      }
    });

    Future.delayed(const Duration(seconds: 7), () {
      if (!_connected && mounted) {
        setState(() => _status = "Offline mode (no gantry)");
      }
    });
  }

  Future<void> _sendBle(String cmd) async {
    if (_txChar == null) return;
    await _txChar!.write(utf8.encode("$cmd\n"), withoutResponse: true);
  }

  Future<String> _listenOnce({int seconds = 5}) async {
    String spoken = "";
    final available = await _stt.initialize();
    if (!available) return spoken;
    await _stt.listen(
      onResult: (res) {
        if (res.recognizedWords.isNotEmpty) {
          spoken = res.recognizedWords;
        }
      },
      listenFor: Duration(seconds: seconds),
    );
    await Future.delayed(Duration(seconds: seconds));
    await _stt.stop();
    return spoken.trim();
  }

  Future<Map<String, dynamic>> _callBackend(XFile photo, {required String question, required bool findBall}) async {
    final req = http.MultipartRequest("POST", Uri.parse(backendUrl))
      ..fields["question"] = question
      ..fields["find_ball"] = findBall.toString()
      ..files.add(await http.MultipartFile.fromPath("image", File(photo.path).path));

    final streamed = await req.send();
    final body = await streamed.stream.bytesToString();
    return jsonDecode(body) as Map<String, dynamic>;
  }

  Future<void> _captureAndLockBall() async {
    setState(() {
      _status = "Auto-capturing photo...";
      _ballLocked = false;
    });

    if (_camController == null || !_camController!.value.isInitialized) {
      await _initCamera();
    }
    if (_camController == null || !_camController!.value.isInitialized) {
      setState(() => _status = "Camera unavailable");
      await _speak("Camera is not ready. Please allow camera permission.");
      return;
    }

    final XFile photo = await _camController!.takePicture();

    setState(() {
      _currentPhoto = photo;
      _status = "Locating colored ball...";
    });
    await _speak("Checking ball position.");

    final data = await _callBackend(photo, question: "Find ball", findBall: true);
    if (data["move_magnet"] == true && data["x"] != null && data["y"] != null) {
      final x = (data["x"] as num).toDouble();
      final y = (data["y"] as num).toDouble();
      await _sendBle("GOTO ${x.toStringAsFixed(4)} ${y.toStringAsFixed(4)}");
      setState(() {
        _ballLocked = true;
        _lastAnswer = "Ball locked! Ask a question, or say New Photo or Reanalyze.";
        _status = "Ball Locked";
      });
      await _speak("Ball locked. Tap anywhere and ask your question.");
    } else {
      setState(() {
        _ballLocked = false;
        _lastAnswer = "Ball not found. Please place the colored ball on the board and say Start.";
        _status = "Ball Not Found";
      });
      await _speak("Ball not found. Please place the ball on the board, then tap and say Start.");
    }
  }

  Future<void> _onTapAnywhere() async {
    if (_busy) return;
    setState(() => _busy = true);

    try {
      if (_currentPhoto == null || !_ballLocked) {
        await _speak("Say Start to take a photo, or I will open the camera now.");
        final cmd = (await _listenOnce(seconds: 4)).toLowerCase();
        if (cmd.isEmpty || cmd.contains("start") || cmd.contains("photo") || cmd.contains("click")) {
          await _captureAndLockBall();
        } else {
          await _speak("Say Start to begin.");
        }
        return;
      }

      setState(() => _status = "Listening...");
      await _speak("Listening. Ask your question, or say New Photo or Reanalyze.");
      final spoken = await _listenOnce(seconds: 6);
      final lower = spoken.toLowerCase();

      if (lower.isEmpty) {
        await _speak("I didn't hear anything. Tap anywhere to try again.");
        return;
      }

      if (lower.contains("new photo") || lower.contains("another photo") || lower.contains("click photo") || lower.contains("start")) {
        await _captureAndLockBall();
        return;
      }

      if (lower.contains("reanalyze") || lower.contains("find ball") || lower.contains("locate ball")) {
        setState(() => _status = "Reanalyzing ball...");
        final data = await _callBackend(_currentPhoto!, question: "Find ball", findBall: true);
        if (data["move_magnet"] == true && data["x"] != null && data["y"] != null) {
          final x = (data["x"] as num).toDouble();
          final y = (data["y"] as num).toDouble();
          await _sendBle("GOTO ${x.toStringAsFixed(4)} ${y.toStringAsFixed(4)}");
          await _speak("Re-locked onto the ball.");
        } else {
          await _speak("Could not find the ball. Place it on the board and say New Photo.");
        }
        return;
      }

      // Normal question about the current document
      setState(() => _status = "Thinking...");
      final data = await _callBackend(_currentPhoto!, question: spoken, findBall: false);
      final answer = (data["spoken_answer"] ?? "Done.") as String;
      setState(() {
        _lastAnswer = answer;
        _status = _connected ? "Gantry Connected" : "Ready";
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
      await _speak("Sorry, something went wrong. Tap anywhere to try again.");
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0F172A),
      body: SafeArea(
        child: InkWell(
          onTap: _onTapAnywhere,
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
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
                const SizedBox(height: 24),
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1E293B),
                      borderRadius: BorderRadius.circular(24),
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          _busy ? Icons.graphic_eq : Icons.touch_app,
                          size: 84,
                          color: _ballLocked ? Colors.greenAccent : Colors.amber,
                        ),
                        const SizedBox(height: 20),
                        if (_currentPhoto != null) ...[
                          ClipRRect(
                            borderRadius: BorderRadius.circular(12),
                            child: Image.file(
                              File(_currentPhoto!.path),
                              height: 120,
                              width: double.infinity,
                              fit: BoxFit.cover,
                            ),
                          ),
                          const SizedBox(height: 16),
                        ],
                        Text(
                          _lastAnswer,
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 21, height: 1.4, color: Colors.white),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                const Text(
                  "Tap anywhere • Say 'Start', 'New Photo', 'Reanalyze', or ask a question",
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white60, fontSize: 14),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
