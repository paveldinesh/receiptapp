import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:image/image.dart' as img;

/// Minimum mean luminance (0-255) for an image to be considered bright enough for OCR.
const double kMinLuminance = 35.0;

/// Minimum Laplacian variance at ~800px width for an image to be considered sharp enough for OCR.
const double kMinLaplacianVariance = 15.0;

/// Pixel luminance (0-255) above which a pixel is considered blown-out glare.
const int kGlareLuminanceThreshold = 250;

/// Maximum fraction of blown-out pixels before flagging glare.
const double kMaxGlareRatio = 0.25;

/// Maximum long side in pixels for preprocessed receipt images.
const int kMaxReceiptLongSide = 1600;

class ImageQualityMetrics {
  final double luminance;
  final double variance;
  final double glareRatio;
  final bool isReadable;
  const ImageQualityMetrics({
    required this.luminance,
    required this.variance,
    this.glareRatio = 0.0,
    required this.isReadable,
  });

  bool get isTooDark => luminance < kMinLuminance;
  bool get isTooBlurry => variance < kMinLaplacianVariance;
  bool get hasGlare => glareRatio > kMaxGlareRatio;

  /// Specific user-facing hint when a capture fails quality checks.
  String? get failureHint {
    if (isTooDark) return 'Too dark — move to better light and retake';
    if (hasGlare) return 'Too much glare — reduce glare and tilt slightly';
    if (isTooBlurry) return 'Too blurry — move closer and hold steady';
    return null;
  }
}

ImageQualityMetrics _measureImageQualitySync(String path) {
  try {
    final bytes = File(path).readAsBytesSync();
    final decoded = img.decodeImage(bytes);
    if (decoded == null) {
      return const ImageQualityMetrics(luminance: 255, variance: 999, glareRatio: 0.0, isReadable: true);
    }

    // Separate luminance & glare check on a fast 200px-wide grayscale copy
    final lumSample = img.grayscale(img.copyResize(decoded, width: min(200, decoded.width)));
    double sumLum = 0;
    int glareCount = 0;
    final lumCount = lumSample.width * lumSample.height;
    for (int y = 0; y < lumSample.height; y++) {
      for (int x = 0; x < lumSample.width; x++) {
        final r = lumSample.getPixel(x, y).r;
        sumLum += r;
        if (r >= kGlareLuminanceThreshold) {
          glareCount++;
        }
      }
    }
    final meanLum = lumCount > 0 ? sumLum / lumCount : 255.0;
    final glareRatio = lumCount > 0 ? glareCount / lumCount : 0.0;

    // Sharpness check at ~800px wide so blur isn't smoothed away by downscaling
    final sharpSample = img.grayscale(
      decoded.width > 800 ? img.copyResize(decoded, width: 800) : decoded,
    );
    double sumLap = 0;
    double sumLapSq = 0;
    int interior = 0;
    for (int y = 1; y < sharpSample.height - 1; y++) {
      for (int x = 1; x < sharpSample.width - 1; x++) {
        final c = sharpSample.getPixel(x, y).r;
        final lap = (sharpSample.getPixel(x - 1, y).r +
                sharpSample.getPixel(x + 1, y).r +
                sharpSample.getPixel(x, y - 1).r +
                sharpSample.getPixel(x, y + 1).r -
                4 * c)
            .toDouble();
        sumLap += lap;
        sumLapSq += lap * lap;
        interior++;
      }
    }
    final variance = interior > 0
        ? (sumLapSq / interior) - pow(sumLap / interior, 2).toDouble()
        : 999.0;

    final readable = meanLum >= kMinLuminance &&
        variance >= kMinLaplacianVariance &&
        glareRatio <= kMaxGlareRatio;
    return ImageQualityMetrics(
      luminance: meanLum,
      variance: variance,
      glareRatio: glareRatio,
      isReadable: readable,
    );
  } catch (_) {
    return const ImageQualityMetrics(luminance: 255, variance: 999, glareRatio: 0.0, isReadable: true);
  }
}

String _preprocessImageSync(String originalPath) {
  try {
    final originalFile = File(originalPath);
    final bytes = originalFile.readAsBytesSync();
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return originalPath;

    img.Image resized = decoded;
    final longSide = max(decoded.width, decoded.height);
    if (longSide > kMaxReceiptLongSide) {
      if (decoded.width >= decoded.height) {
        resized = img.copyResize(decoded, width: kMaxReceiptLongSide);
      } else {
        resized = img.copyResize(decoded, height: kMaxReceiptLongSide);
      }
    }

    // Apply Grayscale and Contrast enhancement filter
    img.grayscale(resized);
    img.adjustColor(resized, contrast: 1.2);

    final processedBytes = img.encodeJpg(resized, quality: 85);
    final String tempPath = '${originalPath}_processed.jpg';
    File(tempPath).writeAsBytesSync(processedBytes);
    return tempPath;
  } catch (_) {
    return originalPath;
  }
}

class OcrService {
  /// Measures luminance and Laplacian variance in a background isolate.
  static Future<ImageQualityMetrics> measureImageQuality(File file) async {
    try {
      return await compute(_measureImageQualitySync, file.path);
    } catch (_) {
      return const ImageQualityMetrics(luminance: 255, variance: 999, isReadable: true);
    }
  }

  /// Returns false if the image is too dark or too blurry for reliable OCR.
  static Future<bool> isImageReadable(File file) async {
    final metrics = await measureImageQuality(file);
    return metrics.isReadable;
  }

  /// Resizes to 1600px long side, converts to grayscale, boosts contrast, and encodes JPEG at quality 85.
  static Future<File> preprocessReceiptImage(File originalFile) async {
    try {
      final outPath = await compute(_preprocessImageSync, originalFile.path);
      return File(outPath);
    } catch (_) {
      return originalFile;
    }
  }

  /// Runs Google ML Kit local OCR pipeline on a preprocessed receipt image.
  static Future<RecognizedText> recognizeReceiptText(
    File imageFile, {
    bool skipPreprocess = false,
  }) async {
    final File processedFile =
        skipPreprocess ? imageFile : await preprocessReceiptImage(imageFile);

    // Instantiate local ML Kit text recognizer
    final textRecognizer = TextRecognizer(script: TextRecognitionScript.latin);
    final InputImage inputImage = InputImage.fromFile(processedFile);

    try {
      final RecognizedText recognizedText = await textRecognizer.processImage(inputImage);
      return recognizedText;
    } finally {
      await textRecognizer.close();
    }
  }
}

class ReceiptProcessingError implements Exception {
  final String code;
  final String message;
  final bool isTransient;

  ReceiptProcessingError({
    required this.code,
    required this.message,
    this.isTransient = false,
  });

  @override
  String toString() => 'ReceiptProcessingError[$code]: $message';
}

enum ReceiptProcessingState {
  idle,
  capturing,
  preparingImage,
  readingText,
  analysingReceipt,
  validating,
  completed,
  failed,
  cancelled,
}

class ReceiptItem {
  final String name;
  final int quantity;
  final double price;

  ReceiptItem({required this.name, this.quantity = 1, required this.price});

  factory ReceiptItem.fromJson(Map<String, dynamic> json) {
    return ReceiptItem(
      name: json['name'] as String? ?? 'Unknown Item',
      quantity: json['quantity'] as int? ?? 1,
      price: (json['price'] as num?)?.toDouble() ?? 0.0,
    );
  }
}

class ReceiptData {
  final String? merchantName;
  final String? purchaseDate;
  final double? total;
  final double? tax;
  final List<ReceiptItem> items;

  ReceiptData({
    this.merchantName,
    this.purchaseDate,
    this.total,
    this.tax,
    this.items = const [],
  });

  factory ReceiptData.fromJson(Map<String, dynamic> json) {
    final rawItems = json['items'] as List<dynamic>? ?? [];
    return ReceiptData(
      merchantName: json['merchantName'] as String?,
      purchaseDate: json['purchaseDate'] as String?,
      total: (json['total'] as num?)?.toDouble(),
      tax: (json['tax'] as num?)?.toDouble(),
      items: rawItems.map((e) => ReceiptItem.fromJson(e as Map<String, dynamic>)).toList(),
    );
  }

  ReceiptData copyWith({
    String? merchantName,
    String? purchaseDate,
    double? total,
    double? tax,
    List<ReceiptItem>? items,
  }) {
    return ReceiptData(
      merchantName: merchantName ?? this.merchantName,
      purchaseDate: purchaseDate ?? this.purchaseDate,
      total: total ?? this.total,
      tax: tax ?? this.tax,
      items: items ?? this.items,
    );
  }
}

class LocalReceiptParser {
  static bool isUsableReceiptText(String text) {
    final normalized = text.trim();
    if (normalized.length < 20) return false;
    
    final containsAmount = RegExp(r'\d+[.,]\d{2}').hasMatch(normalized);
    final containsKeyword = RegExp(
      r'(total|subtotal|tax|amount|invoice|receipt|bill|gst|vat)', 
      caseSensitive: false
    ).hasMatch(normalized);

    return containsAmount || containsKeyword;
  }

  static ReceiptData parseReceiptLocally(String rawText) {
    final lines = rawText.split('\n');
    double? detectedTotal;
    String? detectedDate;

    final dateRegex = RegExp(r'(\d{2}[-/.]\d{2}[-/.]\d{2,4})');
    final totalRegex = RegExp(r'(?:total|grand\s+total|amt\s+due)[:\s$]+(\d+[.,]\d{2})', caseSensitive: false);

    for (final line in lines) {
      if (detectedDate == null) {
        final dateMatch = dateRegex.firstMatch(line);
        if (dateMatch != null) detectedDate = dateMatch.group(1);
      }
      if (detectedTotal == null) {
        final totalMatch = totalRegex.firstMatch(line);
        if (totalMatch != null) {
          final matchedStr = totalMatch.group(1)!.replaceAll(',', '.');
          detectedTotal = double.tryParse(matchedStr);
        }
      }
    }

    return ReceiptData(
      total: detectedTotal,
      purchaseDate: detectedDate,
      merchantName: lines.isNotEmpty ? lines.first.trim() : null,
      items: const [],
    );
  }
}

class ReceiptProcessingManager {
  ReceiptProcessingState _state = ReceiptProcessingState.idle;
  String? _errorMessage;
  String? _warningMessage;
  bool _isProcessingLock = false;
  String? _currentScanId;

  // Configuration parameters
  final Duration ocrTimeout = const Duration(seconds: 15);
  final Duration geminiTimeout = const Duration(seconds: 30);
  
  // Callbacks hooked to your Flutter State management notifier
  void Function(ReceiptProcessingState state)? onStateChanged;
  void Function(String? error, String? warning)? onMessagesChanged;
  void Function(ReceiptData data)? onScanSuccess;

  ReceiptProcessingState get state => _state;
  String? get errorMessage => _errorMessage;
  String? get warningMessage => _warningMessage;

  void _updateState(ReceiptProcessingState newState) {
    _state = newState;
    onStateChanged?.call(_state);
  }

  void _updateMessages({String? error, String? warning}) {
    _errorMessage = error;
    _warningMessage = warning;
    onMessagesChanged?.call(_errorMessage, _warningMessage);
  }

  Future<void> processReceipt({
    required String? imageUri,
    required Future<String> Function(String) ocrEngine,
    required bool Function() isMountedCheck,
  }) async {
    // 1. Strict concurrency block check
    if (_isProcessingLock) return;

    final scanId = Random().nextInt(1000000).toString();
    _currentScanId = scanId;
    _isProcessingLock = true;

    _updateState(ReceiptProcessingState.preparingImage);
    _updateMessages(error: null, warning: null);

    ReceiptData localFallback = ReceiptData();

    try {
      // 2. Preprocessing verification stage
      if (imageUri == null || imageUri.isEmpty) {
        throw ReceiptProcessingError(code: 'MISSING_URI', message: 'Target image locator reference is invalid');
      }

      if (!isMountedCheck()) return;

      // 3. Document text extraction stage
      _updateState(ReceiptProcessingState.readingText);
      final String ocrText = await ocrEngine(imageUri).timeout(
        ocrTimeout,
        onTimeout: () => throw ReceiptProcessingError(
          code: 'MLKIT_TIMEOUT', 
          message: 'Local machine character scanning exceeded performance threshold',
          isTransient: true,
        ),
      );

      if (_currentScanId != scanId || !isMountedCheck()) return;

      if (!LocalReceiptParser.isUsableReceiptText(ocrText)) {
        throw ReceiptProcessingError(
          code: 'INSUFFICIENT_OCR_TEXT', 
          message: 'Insufficient transaction validation parameters found within raw document data',
        );
      }

      localFallback = LocalReceiptParser.parseReceiptLocally(ocrText);

      // 4. Cloud Enrichment Layer
      _updateState(ReceiptProcessingState.analysingReceipt);
      ReceiptData? enhancedResult;

      try {
        final response = await http.post(
          Uri.parse('https://your-backend.api/api/receipts/extract'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'scanId': scanId,
            'ocrText': ocrText,
            'currencyHint': 'INR',
          }),
        ).timeout(geminiTimeout);

        if (response.statusCode == 200) {
          final decodedBody = jsonDecode(response.body) as Map<String, dynamic>;
          if (decodedBody['receipt'] != null) {
            enhancedResult = ReceiptData.fromJson(decodedBody['receipt'] as Map<String, dynamic>);
          }
        } else {
          throw Exception('Http Server Error Status: ${response.statusCode}');
        }
      } catch (geminiException) {
        // Safe contextual recovery fallthrough handling
        if (isMountedCheck() && _currentScanId == scanId) {
          _updateMessages(warning: 'Advanced structural inference was unavailable. Populating standard data matrices.');
        }
      }

      if (_currentScanId != scanId || !isMountedCheck()) return;

      // 5. Context Merging & Finalization State
      _updateState(ReceiptProcessingState.validating);
      
      final finalData = localFallback.copyWith(
        merchantName: enhancedResult?.merchantName ?? localFallback.merchantName,
        purchaseDate: enhancedResult?.purchaseDate ?? localFallback.purchaseDate,
        total: enhancedResult?.total ?? localFallback.total,
        tax: enhancedResult?.tax ?? localFallback.tax,
        items: enhancedResult?.items != null && enhancedResult!.items.isNotEmpty 
            ? enhancedResult.items 
            : localFallback.items,
      );

      _updateState(ReceiptProcessingState.completed);
      onScanSuccess?.call(finalData);

    } on ReceiptProcessingError catch (customError) {
      if (_currentScanId == scanId && isMountedCheck()) {
        _updateState(ReceiptProcessingState.failed);
        _updateMessages(error: customError.message);
      }
    } catch (genericException) {
      if (_currentScanId == scanId && isMountedCheck()) {
        _updateState(ReceiptProcessingState.failed);
        _updateMessages(error: 'System core execution faulted during asset conversion pipelines');
      }
    } finally {
      // 6. Mandatory processing safety release ring
      if (_currentScanId == scanId) {
        _isProcessingLock = false;
      }
    }
  }

  void cancelProcessing() {
    _currentScanId = null;
    _isProcessingLock = false;
    _updateState(ReceiptProcessingState.cancelled);
  }
}
