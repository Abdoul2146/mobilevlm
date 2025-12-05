import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:camera/camera.dart';
import 'package:cactus/cactus.dart';
import 'package:image/image.dart' as img_lib;
import 'package:path_provider/path_provider.dart';
import 'package:flutter_tts/flutter_tts.dart'; // For reliable TTS
import 'package:permission_handler/permission_handler.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ObstacleChatApp());
}

class ObstacleChatApp extends StatefulWidget {
  const ObstacleChatApp({super.key});
  @override
  State<ObstacleChatApp> createState() => _ObstacleChatAppState();
}

class _ObstacleChatAppState extends State<ObstacleChatApp> {
  // Request storage permission for Android 11+ (MANAGE_EXTERNAL_STORAGE) and fallback to legacy storage
  Future<bool> _requestStoragePermission() async {
    if (Platform.isAndroid) {
      // Try MANAGE_EXTERNAL_STORAGE first (Android 11+)
      if (await Permission.manageExternalStorage.isGranted) return true;
      if (await Permission.storage.isGranted) return true;

      var status = await Permission.manageExternalStorage.request();
      if (status.isGranted) return true;

      // Fallback to legacy storage
      status = await Permission.storage.request();
      return status.isGranted;
    }
    return true; // Not Android, allow
  }

  late CameraController _cameraController;
  late Future<void> _cameraFuture;
  Timer? _frameTimer;
  CactusVLM? _vlm;
  final FlutterTts _tts = FlutterTts();
  bool _isLoaded = false;
  bool _isProcessing = false;
  String _status = "Initializing...";
  final List<ChatMessage> _chatHistory = [];
  final TextEditingController _textController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  // Vision/task control
  bool _visionActive = false; // user toggles this
  int _visionErrorCount = 0;
  static const int _visionErrorStopThreshold = 3;

  // Model URLs
  static const String modelUrl =
      "https://huggingface.co/second-state/SmolVLM2-500M-Video-Instruct-GGUF/resolve/main/SmolVLM2-500M-Video-Instruct-Q4_K_M.gguf";
  static const String mmprojUrl =
      "https://huggingface.co/second-state/SmolVLM2-500M-Video-Instruct-GGUF/resolve/main/SmolVLM2-500M-Video-Instruct-mmproj-f16.gguf";

  @override
  void initState() {
    super.initState();
    _initTTS();
    _cameraFuture = _setupCamera(); // <-- assign here
    // Request storage permission before model detection/copy/init
    _initWithPermissions();
  }

  Future<void> _initWithPermissions() async {
    if (!await _requestStoragePermission()) {
      setState(() {
        _status = 'Storage permission denied. Cannot load model.';
      });
      return;
    }
    // Now safe to proceed with model detection/copy/init
    await _initCactus();
    return;
  }

  Future<void> _initTTS() async {
    await _tts.setLanguage("en-NG");
    await _tts.setSpeechRate(0.5);
  }

  Future<void> _setupCamera() async {
    final cameras = await availableCameras();
    final camera = cameras.firstWhere(
      (c) => c.lensDirection == CameraLensDirection.back,
      orElse: () => cameras.first,
    );
    _cameraController = CameraController(camera, ResolutionPreset.medium);
    await _cameraController.initialize();
  }

  Future<void> _initCactus() async {
    try {
      setState(() => _status = "Checking OBB for model...");

      // Request MANAGE_EXTERNAL_STORAGE (preferred) then fallback to storage
      if (Platform.isAndroid) {
        if (!await Permission.manageExternalStorage.isGranted) {
          final status = await Permission.manageExternalStorage.request();
          if (!status.isGranted) {
            // try legacy storage permission as fallback
            final legacy = await Permission.storage.request();
            if (!legacy.isGranted) {
              setState(
                () => _status = "Storage permission denied. Cannot load model.",
              );
              return;
            }
          }
        }
      } else {
        // non-Android: ensure storage permission if needed
        if (!await Permission.storage.request().isGranted) {
          setState(
            () => _status = "Storage permission denied. Cannot load model.",
          );
          return;
        }
      }

      const modelFilename = "SmolVLM2-500M-Video-Instruct-Q4_K_M.gguf";
      const mmprojFilename = "SmolVLM2-500M-Video-Instruct-mmproj-f16.gguf";

      final obbDirPath = '/storage/emulated/0/Android/obb/mobilevlm';
      final obbModelPath = '$obbDirPath/$modelFilename';
      final obbMmprojPath = '$obbDirPath/$mmprojFilename';

      final obbModelFile = File(obbModelPath);
      final obbMmprojFile = File(obbMmprojPath);

      _vlm ??= CactusVLM();

      // If present in OBB, init directly from absolute paths
      if (await obbModelFile.exists() && await obbMmprojFile.exists()) {
        setState(
          () => _status =
              "Found model in Android/obb/mobilevlm — initializing from OBB...",
        );
        final ok = await _vlm!.init(
          modelPath: obbModelPath,
          mmprojPath: obbMmprojPath,
          contextSize: 2048,
          gpuLayers: 0,
          threads: 2,
        );
        if (!ok) throw Exception("Cactus init returned false for OBB paths");
      } else {
        // Not in OBB -> download then try to copy into OBB and init from OBB when possible
        setState(() => _status = "Model not in OBB. Downloading (~500MB)...");
        final downloaded = await _vlm!.download(
          modelUrl: modelUrl,
          mmprojUrl: mmprojUrl,
        );
        if (!downloaded) throw Exception("Model download failed");

        final appDocDir = await getApplicationDocumentsDirectory();
        final downloadedModelPath = '${appDocDir.path}/$modelFilename';
        final downloadedMmprojPath = '${appDocDir.path}/$mmprojFilename';
        final downloadedModelFile = File(downloadedModelPath);
        final downloadedMmprojFile = File(downloadedMmprojPath);

        if (!await downloadedModelFile.exists() ||
            !await downloadedMmprojFile.exists()) {
          throw Exception(
            "Downloaded files not found at expected app document paths",
          );
        }

        // Try creating OBB folder and copy files there (best-effort)
        var copiedToObb = false;
        try {
          final obbDir = Directory(obbDirPath);
          if (!await obbDir.exists()) {
            await obbDir.create(recursive: true);
          }
          if (!await obbModelFile.exists()) {
            await downloadedModelFile.copy(obbModelPath);
          }
          if (!await obbMmprojFile.exists()) {
            await downloadedMmprojFile.copy(obbMmprojPath);
          }
          copiedToObb =
              await obbModelFile.exists() && await obbMmprojFile.exists();
        } catch (e) {
          debugPrint("Failed to copy downloaded files to OBB: $e");
        }

        if (copiedToObb) {
          setState(
            () => _status =
                "Downloaded and copied to Android/obb/mobilevlm — initializing from OBB...",
          );
          final ok = await _vlm!.init(
            modelPath: obbModelPath,
            mmprojPath: obbMmprojPath,
            contextSize: 2048,
            gpuLayers: 0,
            threads: 2,
          );
          if (!ok) {
            throw Exception(
              "Cactus init returned false for OBB paths after copy",
            );
          }
        } else {
          // fallback: initialize from app documents where downloads reside
          setState(
            () => _status =
                "Downloaded (could not copy to OBB). Initializing from app storage...",
          );
          final ok = await _vlm!.init(
            modelPath: downloadedModelPath,
            mmprojPath: downloadedMmprojPath,
            contextSize: 2048,
            gpuLayers: 0,
            threads: 2,
          );
          if (!ok) {
            throw Exception("Cactus init returned false for app storage paths");
          }
        }
      }

      setState(() {
        _isLoaded = true;
        _status = "Ready! Camera + Chat active. Tap ▶ to start vision.";
      });

      // don't auto-start vision — user toggles it with the UI button
    } catch (e) {
      setState(() => _status = "Error: $e");
    }
  }

  // Start periodic vision capture/analysis. Will await camera init and protect against overlapping runs.
  void _startObstacleDetection() {
    if (_visionActive) return; // already running
    _visionActive = true;
    _visionErrorCount = 0;
    setState(() => _status = "Vision active — analyzing every 2s");

    _frameTimer = Timer.periodic(const Duration(seconds: 2), (timer) async {
      // safety: don't run if not loaded or already processing
      if (!_visionActive || !_isLoaded || _isProcessing) return;

      // ensure camera initialization completed
      try {
        await _cameraFuture;
      } catch (e) {
        debugPrint("Camera future failed: $e");
        return;
      }

      if (!mounted) return;
      if (!_cameraController.value.isInitialized) {
        debugPrint("Camera not initialized yet.");
        return;
      }

      _isProcessing = true;
      try {
        final xFile = await _cameraController.takePicture();
        final imagePath = await _preprocessImage(xFile.path);
        final response = await _queryVLM(
          prompt:
              "Are there any obstacles in front of me? Be concise. 1 sentence.",
          imagePaths: [imagePath],
        );
        await _speakIfNeeded(response);
        _visionErrorCount = 0; // success resets error counter
      } catch (e) {
        debugPrint("Vision error: $e");
        _visionErrorCount++;
        setState(() => _status = "Vision error (${_visionErrorCount}) — ${e}");
        if (_visionErrorCount >= _visionErrorStopThreshold) {
          // stop to avoid crash loops
          _stopObstacleDetection();
          setState(() => _status = "Vision stopped due to repeated errors.");
        }
      } finally {
        _isProcessing = false;
      }
    });
  }

  void _stopObstacleDetection() {
    if (!_visionActive) return;
    _frameTimer?.cancel();
    _frameTimer = null;
    _visionActive = false;
    _isProcessing = false;
    setState(() => _status = "Vision paused. Tap ▶ to resume.");
  }

  Future<String> _preprocessImage(String path) async {
    final bytes = await File(path).readAsBytes();
    final image = img_lib.decodeImage(bytes)!;
    final resized = img_lib.copyResize(image, width: 224, height: 224);
    final tempDir = await getTemporaryDirectory();
    final outPath =
        '${tempDir.path}/frame_${DateTime.now().millisecondsSinceEpoch}.jpg';
    await File(
      outPath,
    ).writeAsBytes(Uint8List.fromList(img_lib.encodeJpg(resized, quality: 85)));
    return outPath;
  }

  Future<String> _queryVLM({
    required String prompt,
    List<String> imagePaths = const [],
  }) async {
    final messages = [ChatMessage(role: 'user', content: prompt)];

    final result = await _vlm!.completion(
      messages,
      imagePaths: imagePaths,
      maxTokens: imagePaths.isEmpty ? 256 : 64,
      temperature: imagePaths.isEmpty ? 0.7 : 0.3,
    );

    return result.text.trim();
  }

  Future<void> _speakIfNeeded(String text) async {
    final clean = text.split('\n').first;
    if (clean.length > 5 &&
        clean.toLowerCase().contains(
          RegExp(r'obstacle|person|chair|wall|stop|watch'),
        )) {
      await _tts.speak(clean);
    }
  }

  Future<void> _sendTextMessage() async {
    final text = _textController.text.trim();
    if (text.isEmpty || _isProcessing || !_isLoaded) return;

    setState(() {
      _chatHistory.add(ChatMessage(role: 'user', content: text));
      _isProcessing = true;
    });
    _textController.clear();

    try {
      final response = await _queryVLM(prompt: text);
      setState(() {
        _chatHistory.add(ChatMessage(role: 'assistant', content: response));
      });
      _scrollToBottom();
    } catch (e) {
      setState(() {
        _chatHistory.add(ChatMessage(role: 'assistant', content: "Error: $e"));
      });
    } finally {
      setState(() => _isProcessing = false);
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  void dispose() {
    _frameTimer?.cancel();
    _cameraController.dispose();
    _vlm?.dispose();
    _tts.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        appBar: AppBar(
          title: const Text("SmolVLM2: Vision + Chat"),
          backgroundColor: Colors.deepPurple,
          foregroundColor: Colors.white,
          actions: [
            IconButton(
              icon: Icon(_visionActive ? Icons.pause : Icons.play_arrow),
              tooltip: _visionActive ? "Stop vision" : "Start vision",
              onPressed: !_isLoaded
                  ? null
                  : () {
                      if (_visionActive) {
                        _stopObstacleDetection();
                      } else {
                        _startObstacleDetection();
                      }
                    },
            ),
          ],
        ),
        body: Column(
          children: [
            // Camera Preview
            Expanded(
              flex: 3,
              child: FutureBuilder(
                future: _cameraFuture,
                builder: (context, snapshot) {
                  if (snapshot.connectionState == ConnectionState.done) {
                    return Stack(
                      fit: StackFit.expand,
                      children: [
                        CameraPreview(_cameraController),
                        Positioned(
                          bottom: 16,
                          left: 16,
                          child: Container(
                            padding: EdgeInsets.all(8),
                            color: Colors.black54,
                            child: Text(
                              _status,
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        ),
                        // vision toggle as overlay button (redundant with appbar action)
                        Positioned(
                          bottom: 16,
                          right: 16,
                          child: FloatingActionButton(
                            mini: true,
                            onPressed: !_isLoaded
                                ? null
                                : () {
                                    if (_visionActive) {
                                      _stopObstacleDetection();
                                    } else {
                                      _startObstacleDetection();
                                    }
                                  },
                            child: Icon(
                              _visionActive ? Icons.pause : Icons.play_arrow,
                            ),
                          ),
                        ),
                        if (_isProcessing)
                          Center(
                            child: CircularProgressIndicator(
                              color: Colors.white,
                            ),
                          ),
                      ],
                    );
                  }
                  return Center(child: CircularProgressIndicator());
                },
              ),
            ),

            // Chat History
            Expanded(
              flex: 2,
              child: Container(
                color: Colors.grey[100],
                child: ListView.builder(
                  controller: _scrollController,
                  padding: EdgeInsets.all(8),
                  itemCount: _chatHistory.length,
                  itemBuilder: (context, i) {
                    final msg = _chatHistory[i];
                    final isUser = msg.role == 'user';
                    return Align(
                      alignment: isUser
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      child: Container(
                        margin: EdgeInsets.symmetric(
                          vertical: 4,
                          horizontal: 8,
                        ),
                        padding: EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: isUser ? Colors.deepPurple : Colors.grey[300],
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Text(
                          msg.content,
                          style: TextStyle(
                            color: isUser ? Colors.white : Colors.black,
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),

            // Text Input
            Container(
              padding: EdgeInsets.all(8),
              color: Colors.white,
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _textController,
                      decoration: InputDecoration(
                        hintText: "Ask anything (text-only)...",
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(24),
                        ),
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 8,
                        ),
                      ),
                      onSubmitted: (_) => _sendTextMessage(),
                    ),
                  ),
                  SizedBox(width: 8),
                  FloatingActionButton(
                    mini: true,
                    onPressed: _isProcessing ? null : _sendTextMessage,
                    child: Icon(Icons.send),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
