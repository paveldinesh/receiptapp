import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:receiptvault_flutter/core/services/cloud_functions_service.dart';
import 'package:receiptvault_flutter/core/services/ocr_service.dart';
import 'package:receiptvault_flutter/features/receipt/presentation/page_review_screen.dart';

class _PickerGuard {
  bool isPicking = false;
  int pickCalls = 0;

  Future<void> pick(Future<void> Function() onPick) async {
    if (isPicking) return;
    isPicking = true;
    try {
      pickCalls++;
      await onPick();
    } finally {
      isPicking = false;
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Picker guard', () {
    test('second pick while active does not call pickImage again', () async {
      final guard = _PickerGuard();
      final completer = Completer<void>();

      final first = guard.pick(() => completer.future);
      final second = guard.pick(() async {});

      expect(guard.pickCalls, equals(1));
      completer.complete();
      await Future.wait([first, second]);
      expect(guard.isPicking, isFalse);
    });
  });

  group('CloudFunctionsService local parser', () {
    test('returns null totalAmount when no total is found', () async {
      final service = CloudFunctionsService();
      final result = await service.parseReceiptText(
        'COFFEE SHOP\nLatte 1\nThank you!',
        isFirebaseAvailable: false,
      );
      expect(result['totalAmount'], isNull);
    });

    test('parseLineItems parses 4 regular rows with qty 1 and correct rates', () {
      const ocr = '''
SI Description Qty Rate Amnt
DHE SPECIAL SHARBATH   1.00 NOS   60.00   60.00
PACKAGE DRINKING WATER 1.00 NOS   18.50   18.50
SPLENDOUR THALI        1.00 NOS  500.00  500.00
SOUJI ULARTHIYATHU     1.00 NOS  200.00  200.00
TOTAL 778.50
''';
      final items = CloudFunctionsService().parseLineItems(ocr);
      expect(items.length, equals(4));
      expect(items.map((e) => e['quantity']).toList(), equals([1, 1, 1, 1]));
      expect(items.map((e) => e['rate']).toList(), equals([60.00, 18.50, 500.00, 200.00]));
      expect(items[0]['name'], equals('DHE SPECIAL SHARBATH'));
      expect(items[1]['name'], equals('PACKAGE DRINKING WATER'));
      expect(items[2]['name'], equals('SPLENDOUR THALI'));
      expect(items[3]['name'], equals('SOUJI ULARTHIYATHU'));
    });

    test('parseLineItems strips optional leading serial numbers', () {
      const ocr = '''
1 DHE SPECIAL SHARBATH 1.00 NOS 60.00 60.00
2 PACKAGE DRINKING 1.00 NOS 18.50 18.50
3 SPLENDOUR THALI 1.00 NOS 500.00 500.00
4 SOUJI ULARTHIYATHU 1.00 NOS 200.00 200.00
''';
      final items = CloudFunctionsService().parseLineItems(ocr);
      expect(items.length, equals(4));
      expect(
        items.map((e) => e['name']).toList(),
        equals([
          'DHE SPECIAL SHARBATH',
          'PACKAGE DRINKING',
          'SPLENDOUR THALI',
          'SOUJI ULARTHIYATHU',
        ]),
      );
      expect(items.map((e) => e['quantity']).toList(), equals([1, 1, 1, 1]));
      expect(items.map((e) => e['rate']).toList(), equals([60.00, 18.50, 500.00, 200.00]));
      expect(items.map((e) => e['amount']).toList(), equals([60.00, 18.50, 500.00, 200.00]));
    });

    test('parseLineItems skips header line and joins wrapped continuation name', () {
      const ocr = '''
SI Description Qty Rate Amnt
PACKAGE DRINKING 1.00 NOS 18.50 18.50
WATER
''';
      final items = CloudFunctionsService().parseLineItems(ocr);
      expect(items.length, equals(1));
      expect(items[0]['name'], equals('PACKAGE DRINKING WATER'));
    });

    test('parseLineItems does not join mixed-case address line after item row', () {
      const ocr = '''
PACKAGE DRINKING 1.00 NOS 18.50 18.50
Nh Byepass
''';
      final items = CloudFunctionsService().parseLineItems(ocr);
      expect(items.length, equals(1));
      expect(items[0]['name'], equals('PACKAGE DRINKING'));
    });

    test('returns total 778.50 with computed false when TOTAL line is present', () async {
      final result = await CloudFunctionsService().parseReceiptText(
        'DHE SPECIAL SHARBATH 1.00 NOS 60.00 60.00\nTOTAL 778.50',
        isFirebaseAvailable: false,
      );
      expect(result['totalAmount'], equals(778.50));
      expect(result['computed'], isFalse);
    });

    test('real bill gives Net Amount 817.00 and rejects hallucinated AI total 278.50', () async {
      const bill = '''
DHE PUTTU
BillNo:54452 OrderNos:107996
Dt:03/03/2018 09:54 PM
1 DHE SPECIAL SHARBATH 1.00 NOS 60.00 60.00
2 PACKAGE DRINKING 1.00 NOS 18.50 18.50
WATER
3 SPLENDOUR THALI 1.00 NOS 500.00 500.00
4 SQUID ULARTHIYATHU 1.00 NOS 200.00 200.00
Total: 778.50
CGST @ 2.50 % 19.46
SGST @ 2.50 % 19.46
RoundOff -0.42
Net Amount 817.00
''';
      final service = CloudFunctionsService();
      final local = await service.parseReceiptText(bill, isFirebaseAvailable: false);
      expect(local['totalAmount'], equals(817.00));
      expect(local['totalSource'], equals('net'));
      expect(local['tax'], equals(38.92));
      expect(local['invoiceNumber'], equals('54452'));
      expect(local['purchaseDate'], equals('2018-03-03'));
      expect(local['totalsMismatch'], isFalse);

      final aiMap = <String, dynamic>{'source': 'gemini', 'totalAmount': 278.50};
      service.finalizeParsedResult(aiMap, bill);
      expect(aiMap['totalAmount'], equals(817.00));
      expect(aiMap['totalSource'], equals('net'));
    });

    test('future date is rejected with dateLooksWrong', () async {
      final service = CloudFunctionsService();
      final future = await service.parseReceiptText(
        'SHOP\nDt:01/01/2099\nTotal: 100.00',
        isFirebaseAvailable: false,
      );
      expect(future['purchaseDate'], isNull);
      expect(future['dateLooksWrong'], isTrue);
    });
  });

  group('OcrService.isImageReadable', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('ocr_quality_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('flat dark image fails on luminance', () async {
      final dark = img.Image(width: 200, height: 200);
      img.fill(dark, color: img.ColorRgb8(10, 10, 10));
      final file = File('${tempDir.path}/dark.png')..writeAsBytesSync(img.encodePng(dark));

      final metrics = await OcrService.measureImageQuality(file);
      expect(metrics.luminance, lessThan(kMinLuminance));
      expect(metrics.isReadable, isFalse);
    });

    test('sharp synthetic image with edges passes and blurred copy fails', () async {
      final sharp = img.Image(width: 800, height: 800);
      img.fill(sharp, color: img.ColorRgb8(240, 240, 240));
      // Draw high-contrast checkerboard/bars to simulate crisp text edges
      for (int y = 100; y < 700; y += 20) {
        img.fillRect(
          sharp,
          x1: 100,
          y1: y,
          x2: 700,
          y2: y + 6,
          color: img.ColorRgb8(20, 20, 20),
        );
      }
      final sharpFile = File('${tempDir.path}/sharp.png')..writeAsBytesSync(img.encodePng(sharp));
      final sharpMetrics = await OcrService.measureImageQuality(sharpFile);
      expect(sharpMetrics.isReadable, isTrue);

      final blurred = img.gaussianBlur(sharp, radius: 12);
      final blurFile = File('${tempDir.path}/blur.png')..writeAsBytesSync(img.encodePng(blurred));
      final blurMetrics = await OcrService.measureImageQuality(blurFile);
      expect(blurMetrics.variance, lessThan(sharpMetrics.variance));
      expect(blurMetrics.isReadable, isFalse);
    });
  });
}
