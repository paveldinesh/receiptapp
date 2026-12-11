// lib/features/receipt/presentation/scan_receipt_screen.dart

import 'dart:io';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';
import 'package:camera/camera.dart';
import 'package:google_mlkit_document_scanner/google_mlkit_document_scanner.dart';
import 'receipt_controller.dart';
import 'page_review_screen.dart';
import '../../auth/data/auth_repository.dart';
import '../../../core/services/ocr_service.dart';
import '../../../theme/app_colors.dart';
import '../../../core/constants/spacing.dart';

class ScanReceiptScreen extends ConsumerStatefulWidget {
  final bool startInGallery;
  const ScanReceiptScreen({super.key, this.startInGallery = false});

  @override
  ConsumerState<ScanReceiptScreen> createState() => _ScanReceiptScreenState();
}

class _ScanReceiptScreenState extends ConsumerState<ScanReceiptScreen> with WidgetsBindingObserver {
  final ImagePicker _picker = ImagePicker();
  
  CameraController? _cameraController;
  List<CameraDescription>? _cameras;
  bool _isCameraInitialized = false;
  bool _isProcessing = false;
  bool _isPicking = false;
  bool _isFlashOn = false;

  final List<String> _capturedPages = [];
  final List<String> _ocrResults = [];
  Map<String, dynamic>? _lastParsedData;
  String? _qualityHint;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initializeLiveCamera();
    if (widget.startInGallery) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _capturePage(source: ImageSource.gallery));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused) {
      _cameraController?.dispose();
      _cameraController = null;
      if (mounted) setState(() => _isCameraInitialized = false);
    } else if (state == AppLifecycleState.resumed) {
      if (_cameraController == null || !_cameraController!.value.isInitialized) {
        _initializeLiveCamera();
      }
    }
  }

  Future<void> _reviewAndProcess(File file) async {
    if (!mounted) return;
    final action = await Navigator.of(context).push<PageReviewAction>(
      MaterialPageRoute(builder: (_) => PageReviewScreen(imagePath: file.path)),
    );
    if (!mounted || action == null || action == PageReviewAction.retake) {
      return;
    }
    await _handleImageFile(file);
  }

  Future<void> _capturePage({required ImageSource source}) async {
    if (_isPicking || _isProcessing) return;
    setState(() => _isPicking = true);
    try {
      final pickedFile = await _picker.pickImage(source: source);
      if (pickedFile == null) return;
      await _reviewAndProcess(File(pickedFile.path));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to analyze image: $e'), backgroundColor: AppColors.error));
      }
    } finally {
      if (mounted) setState(() => _isPicking = false);
      if (mounted && (_cameraController == null || !_cameraController!.value.isInitialized)) {
        _initializeLiveCamera();
      }
    }
  }

  Future<void> _handleImageFile(File file) async {
    setState(() {
      _isProcessing = true;
      _qualityHint = null;
    });
    try {
      final metrics = await OcrService.measureImageQuality(file);
      if (!metrics.isReadable) {
        if (mounted) {
          setState(() {
            _qualityHint = metrics.failureHint ?? 'Move closer and retake';
          });
        }
        return;
      }
      final isFirebase = ref.read(firebaseAvailableProvider);
      final parsedData = await ref.read(receiptControllerProvider.notifier).processReceiptImage(file, isFirebase);

      if (!mounted) return;
      
      setState(() {
        _capturedPages.add(file.path);
        _ocrResults.add(parsedData['ocrText'] ?? 'Page ${_capturedPages.length} OCR');
        final prev = _lastParsedData;
        if (prev == null) {
          _lastParsedData = parsedData;
        } else {
          final prevTotal = (prev['totalAmount'] as num?)?.toDouble();
          final nextTotal = (parsedData['totalAmount'] as num?)?.toDouble();
          final mergedTotal = (nextTotal != null && nextTotal > 0) ? nextTotal : prevTotal;
          _lastParsedData = {
            ...parsedData,
            'merchant': prev['merchant'],
            'merchantCandidates': prev['merchantCandidates'],
            'merchantKey': prev['merchantKey'],
            'invoiceNumber': prev['invoiceNumber'],
            'totalAmount': mergedTotal,
            'products': [...?(prev['products'] as List?), ...?(parsedData['products'] as List?)],
            'line_items': [...?(prev['line_items'] as List?), ...?(parsedData['line_items'] as List?)],
          };
        }
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to process receipt: $e'), backgroundColor: AppColors.error));
      }
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  Future<void> _initializeLiveCamera() async {
    try {
      _cameras = await availableCameras();
      if (_cameras != null && _cameras!.isNotEmpty) {
        _cameraController = CameraController(
          _cameras!.first,
          ResolutionPreset.high,
          enableAudio: false);

        await _cameraController!.initialize();
        if (mounted) {
          setState(() => _isCameraInitialized = true);
        }
      }
    } catch (e) {
      debugPrint('Live camera initialization failed: $e');
    }
  }

  Future<bool> _tryDocumentScanner() async {
    if (!Platform.isAndroid) return false;
    try {
      final scanner = DocumentScanner(
        options: DocumentScannerOptions(
          documentFormat: DocumentFormat.jpeg,
          mode: ScannerMode.filter,
          pageLimit: 5,
          isGalleryImport: false,
        ),
      );
      final result = await scanner.scanDocument();
      await scanner.close();
      if (result.images.isNotEmpty) {
        for (final path in result.images) {
          await _handleImageFile(File(path));
        }
        return true;
      }
    } catch (e) {
      debugPrint('DocumentScanner unavailable, falling back to camera: $e');
    }
    return false;
  }

  Future<void> _captureLiveViewfinderPage() async {
    if (_isPicking || _isProcessing) return;

    if (await _tryDocumentScanner()) return;

    if (_cameraController == null || !_cameraController!.value.isInitialized) {
      await _initializeLiveCamera();
    }
    if (_cameraController == null || !_cameraController!.value.isInitialized) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text('Camera is not ready. Please try again.'),
            backgroundColor: AppColors.error,
            action: SnackBarAction(
              label: 'Retry',
              textColor: Colors.white,
              onPressed: _captureLiveViewfinderPage,
            ),
          ),
        );
      }
      return;
    }

    try {
      final XFile capturedFile = await _cameraController!.takePicture();
      await _reviewAndProcess(File(capturedFile.path));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text('Could not capture photo. Please try again.'),
            backgroundColor: AppColors.error,
            action: SnackBarAction(
              label: 'Retry',
              textColor: Colors.white,
              onPressed: _captureLiveViewfinderPage,
            ),
          ),
        );
      }
    }
  }

  Future<void> _importFromGallery() async {
    await _capturePage(source: ImageSource.gallery);
  }

  void _toggleFlash() async {
    if (_cameraController == null || !_isCameraInitialized) return;
    try {
      if (_isFlashOn) {
        await _cameraController!.setFlashMode(FlashMode.off);
      } else {
        await _cameraController!.setFlashMode(FlashMode.torch);
      }
      setState(() => _isFlashOn = !_isFlashOn);
    } catch (e) {
      debugPrint('Flash controller error: $e');
    }
  }

  Future<void> _openPageViewer(int index) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (ctx) => Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            backgroundColor: Colors.black,
            foregroundColor: Colors.white,
            title: Text('Page ${index + 1} of ${_capturedPages.length}'),
            actions: [
              IconButton(
                tooltip: 'Retake',
                icon: const Icon(Icons.refresh_rounded),
                onPressed: () {
                  Navigator.pop(ctx);
                  setState(() {
                    _capturedPages.removeAt(index);
                    if (index < _ocrResults.length) _ocrResults.removeAt(index);
                    if (_capturedPages.isEmpty) _lastParsedData = null;
                  });
                },
              ),
              IconButton(
                tooltip: 'Delete page',
                icon: const Icon(Icons.delete_outline_rounded, color: AppColors.error),
                onPressed: () {
                  Navigator.pop(ctx);
                  setState(() {
                    _capturedPages.removeAt(index);
                    if (index < _ocrResults.length) _ocrResults.removeAt(index);
                    if (_capturedPages.isEmpty) _lastParsedData = null;
                  });
                },
              ),
            ],
          ),
          body: Center(
            child: InteractiveViewer(
              minScale: 0.8,
              maxScale: 4.0,
              child: Image.file(File(_capturedPages[index])),
            ),
          ),
        ),
      ),
    );
  }

  void _finishAndGoToPreview() {
    if (_capturedPages.isEmpty) return;
    context.pushReplacement(
      '/preview',
      extra: {
        'imagePath': _capturedPages.first,
        'imagePaths': _capturedPages,
        'ocrText': _ocrResults.join('\n\n--- Next Page ---\n\n'),
        'parsedData': _lastParsedData,
      });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cameraController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final topPadding = MediaQuery.of(context).padding.top;
    final bottomPadding = MediaQuery.of(context).padding.bottom;
    final doneLabel = _capturedPages.length > 1
        ? 'Done (${_capturedPages.length})'
        : 'Done';
    final statusText = _qualityHint ??
        (_lastParsedData?['source'] == 'gemini' ? 'Read by Gemini' : null);

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Column(
            children: [
              // ── Live Camera Preview Viewfinder (no overlapping bottom controls) ──
              Expanded(
                child: Stack(
                  children: [
                    _isCameraInitialized && _cameraController != null
                        ? SizedBox.expand(
                            child: FittedBox(
                              fit: BoxFit.cover,
                              child: SizedBox(
                                width: _cameraController!.value.previewSize!.height,
                                height: _cameraController!.value.previewSize!.width,
                                child: CameraPreview(_cameraController!),
                              ),
                            ),
                          )
                        : Container(color: Colors.black),

                    // ── Document-edge guide overlay ──
                    IgnorePointer(
                      child: Center(
                        child: Container(
                          margin: const EdgeInsets.symmetric(horizontal: 28, vertical: 80),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.45),
                              width: 1.5,
                            ),
                          ),
                        ),
                      ),
                    ),

                    // ── Top Bar: Close & Flash only ──
                    Positioned(
                      top: topPadding + 16,
                      left: 16,
                      child: GestureDetector(
                        onTap: () => context.pop(),
                        child: Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: Colors.black54,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: Colors.white24),
                          ),
                          child: const Icon(Icons.close_rounded, color: Colors.white, size: 22),
                        ),
                      ),
                    ),
                    Positioned(
                      top: topPadding + 16,
                      right: 16,
                      child: GestureDetector(
                        onTap: _toggleFlash,
                        child: Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: _isFlashOn
                                ? AppColors.warningBorder.withValues(alpha: 0.3)
                                : Colors.black54,
                            borderRadius: BorderRadius.circular(10),
                            border: _isFlashOn
                                ? Border.all(color: AppColors.warningBorder, width: 1.5)
                                : Border.all(color: Colors.white24),
                          ),
                          child: Icon(
                            _isFlashOn ? Icons.flash_on_rounded : Icons.flash_off_rounded,
                            color: _isFlashOn ? AppColors.warningBorder : Colors.white,
                            size: 22,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              // ── Status / Hint & Page Thumbnails ABOVE the bottom row ──
              if (statusText != null || _capturedPages.isNotEmpty)
                Container(
                  width: double.infinity,
                  color: const Color(0xFF141414),
                  padding: const EdgeInsets.symmetric(horizontal: spaceMd, vertical: spaceSm),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (statusText != null)
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              _qualityHint != null
                                  ? Icons.warning_amber_rounded
                                  : Icons.auto_awesome,
                              size: 16,
                              color: _qualityHint != null ? AppColors.warning : AppColors.primary,
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                statusText,
                                textAlign: TextAlign.center,
                                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                      color: _qualityHint != null
                                          ? AppColors.warning
                                          : Colors.white,
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                            ),
                          ],
                        ),
                      if (_capturedPages.isNotEmpty) ...[
                        if (statusText != null) const SizedBox(height: spaceSm),
                        SizedBox(
                          height: 44,
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            itemCount: _capturedPages.length,
                            separatorBuilder: (_, __) => const SizedBox(width: 8),
                            itemBuilder: (context, index) => GestureDetector(
                              onTap: () => _openPageViewer(index),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Image.file(
                                  File(_capturedPages[index]),
                                  width: 44,
                                  height: 44,
                                  fit: BoxFit.cover,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),

              // ── Bottom Action Control Deck: Gallery, Capture, Done (equal spacing) ──
              Container(
                color: const Color(0xFF1A1A1A),
                padding: EdgeInsets.only(
                  left: spaceMd,
                  right: spaceMd,
                  top: spaceMd,
                  bottom: bottomPadding + spaceMd,
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: GestureDetector(
                        onTap: (_isPicking || _isProcessing) ? null : _importFromGallery,
                        child: Opacity(
                          opacity: (_isPicking || _isProcessing) ? 0.4 : 1.0,
                          child: const _ControlBtn(
                            icon: Icons.photo_library_outlined,
                            label: 'Gallery',
                          ),
                        ),
                      ),
                    ),
                    Expanded(
                      child: Center(
                        child: GestureDetector(
                          onTap: (_isPicking || _isProcessing) ? null : _captureLiveViewfinderPage,
                          child: Opacity(
                            opacity: (_isPicking || _isProcessing) ? 0.4 : 1.0,
                            child: Container(
                              width: 72,
                              height: 72,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(color: Colors.white, width: 4),
                              ),
                              padding: const EdgeInsets.all(4),
                              child: Container(
                                decoration: const BoxDecoration(
                                  color: Colors.white,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Expanded(
                      child: GestureDetector(
                        onTap: (_capturedPages.isNotEmpty && !_isProcessing)
                            ? _finishAndGoToPreview
                            : null,
                        child: Opacity(
                          opacity: (_capturedPages.isNotEmpty && !_isProcessing) ? 1.0 : 0.4,
                          child: _ControlBtn(
                            icon: Icons.check_circle_outline_rounded,
                            label: doneLabel,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),

          // Processing Pipeline Overlay
          if (_isProcessing)
            _ProcessingOverlay(
              isFirebaseAvailable: ref.watch(firebaseAvailableProvider),
            ),
        ],
      ),
    );
  }
}

class _ProcessingOverlay extends StatefulWidget {
  final bool isFirebaseAvailable;
  const _ProcessingOverlay({required this.isFirebaseAvailable});

  @override
  State<_ProcessingOverlay> createState() => _ProcessingOverlayState();
}

class _ProcessingOverlayState extends State<_ProcessingOverlay> with SingleTickerProviderStateMixin {
  late AnimationController _pulseController;
  late Timer _fallbackTimer;
  bool _showFallbackMessage = false;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat(reverse: true);

    _fallbackTimer = Timer(const Duration(seconds: 8), () {
      if (mounted) {
        setState(() {
          _showFallbackMessage = true;
        });
      }
    });
  }

  @override
  void dispose() {
    _pulseController.dispose();
    _fallbackTimer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Consumer(
      builder: (context, ref, _) {
        final stage = ref.watch(receiptScanStageProvider);
        
        // Define stage text and progress
        String message = "Analyzing Layout…";
        double progress = 0.1;
        
        // Total stages: 2 (if local only) or 3 (if Gemini AI is available)
        final int totalStages = widget.isFirebaseAvailable ? 3 : 2;
        int currentStageNum = 1;

        switch (stage) {
          case ReceiptScanStage.readingText:
            message = "Reading receipt...";
            currentStageNum = 1;
            progress = 1.0 / totalStages;
            break;
          case ReceiptScanStage.enhancingWithAi:
            message = "Enhancing with AI...";
            currentStageNum = 2;
            progress = 2.0 / totalStages;
            break;
          case ReceiptScanStage.organizingDetails:
            message = "Organizing details...";
            currentStageNum = widget.isFirebaseAvailable ? 3 : 2;
            progress = 1.0; // 100%
            break;
          default:
            message = "Reading receipt...";
            currentStageNum = 1;
            progress = 0.1;
        }

        return Container(
          color: Colors.black.withValues(alpha: 0.75),
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: spaceLg),
          child: Container(
            constraints: const BoxConstraints(maxWidth: 320),
            padding: const EdgeInsets.all(spaceLg),
            decoration: BoxDecoration(
              color: Theme.of(context).brightness == Brightness.dark 
                  ? AppColors.surfaceDark 
                  : Colors.white,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: Theme.of(context).brightness == Brightness.dark 
                    ? AppColors.outlineDark 
                    : AppColors.outlineLight,
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Soft pulsing neonCyan document icon
                AnimatedBuilder(
                  animation: _pulseController,
                  builder: (context, child) {
                    return Container(
                      padding: const EdgeInsets.all(spaceMd),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppColors.neonCyan.withValues(alpha: 0.1 + (_pulseController.value * 0.15)),
                      ),
                      child: Icon(
                        Icons.receipt_long_rounded,
                        color: AppColors.neonCyan,
                        size: 40 + (_pulseController.value * 4),
                      ),
                    );
                  },
                ),
                const SizedBox(height: spaceLg),
                
                // Stage Text
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: spaceSm),
                
                // Stage indicator index (e.g. Stage 1 of 3)
                Text(
                  "Stage $currentStageNum of $totalStages",
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: AppColors.textSecondaryLight,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: spaceMd),

                // Determinate progress bar
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: SizedBox(
                    height: 4,
                    child: LinearProgressIndicator(
                      value: progress,
                      backgroundColor: AppColors.softLightFill,
                      valueColor: const AlwaysStoppedAnimation<Color>(AppColors.neonCyan),
                    ),
                  ),
                ),
                
                // Timeout Fallback Alert
                if (_showFallbackMessage) ...[
                  const SizedBox(height: spaceMd),
                  AnimatedOpacity(
                    opacity: 1.0,
                    duration: const Duration(milliseconds: 300),
                    child: Container(
                      padding: const EdgeInsets.all(spaceSm),
                      decoration: BoxDecoration(
                        color: AppColors.warning.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: AppColors.warning.withValues(alpha: 0.2),
                        ),
                      ),
                      child: Text(
                        "Still working — this can take a few extra seconds for tricky receipts",
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: AppColors.warning,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ControlBtn extends StatelessWidget {
  final IconData icon;
  final String label;
  const _ControlBtn({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: Colors.white70, size: 26),
        const SizedBox(height: spaceXs),
        Text(label, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Colors.white70, fontWeight: FontWeight.w500)),
      ]);
  }
}
