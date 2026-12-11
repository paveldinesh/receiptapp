import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:receiptvault_flutter/core/constants/app_constants.dart';
import 'package:receiptvault_flutter/core/services/cloud_functions_service.dart';
import 'package:receiptvault_flutter/core/services/ocr_service.dart';
import 'package:receiptvault_flutter/features/auth/data/auth_repository.dart';
import 'package:receiptvault_flutter/features/auth/domain/user_model.dart';
import 'package:receiptvault_flutter/features/receipt/data/receipt_repository.dart';
import 'package:receiptvault_flutter/features/receipt/domain/receipt_model.dart';
import 'package:receiptvault_flutter/features/receipt/presentation/receipt_controller.dart';
import 'package:receiptvault_flutter/features/receipt/presentation/receipt_preview_screen.dart';

class _FakeReceiptRepository implements ReceiptRepository {
  @override
  Stream<List<ReceiptModel>> streamReceipts(String userId) => const Stream.empty();
  @override
  Future<void> addReceipt(ReceiptModel receipt) async {}
  @override
  Future<void> updateReceipt(ReceiptModel receipt) async {}
  @override
  Future<void> deleteReceipt(String receiptId) async {}
  @override
  Future<void> seedInitialData(String userId) async {}
}

class _FakeAuthRepository implements AuthRepository {
  @override
  Stream<UserModel?> get authStateChanges => const Stream.empty();
  @override
  Future<UserModel?> signIn(String email, String password) async => null;
  @override
  Future<UserModel?> signUp(String email, String password, String name) async => null;
  @override
  Future<void> signOut() async {}
  @override
  UserModel? get currentUser => null;
}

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
      expect(local['totalVerified'], isTrue);
      expect(local['tax'], equals(38.92));
      expect(local['invoiceNumber'], equals('54452'));
      expect(local['purchaseDate'], equals('2018-03-03'));
      expect(local['totalsMismatch'], isFalse);

      final items = (local['line_items'] as List).cast<Map<String, dynamic>>();
      expect(items.length, equals(4));
      expect(items[0]['name'], equals('DHE SPECIAL SHARBATH'));
      expect(items[0]['amount'], equals(60.00));
      expect(items[1]['name'], equals('PACKAGE DRINKING WATER'));
      expect(items[1]['amount'], equals(18.50));
      expect(items[2]['name'], equals('SPLENDOUR THALI'));
      expect(items[2]['amount'], equals(500.00));
      expect(items[3]['name'], equals('SQUID ULARTHIYATHU'));
      expect(items[3]['amount'], equals(200.00));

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

    test('validateVerifiedResult passes for 817.00 bill and fails for 278.50', () {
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
      final validAi = <String, dynamic>{
        'total': 817.00,
        'tax': 38.92,
        'roundOff': -0.42,
        'date': '2018-03-03',
        'invoiceNumber': '54452',
        'lineItems': [
          {'name': 'DHE SPECIAL SHARBATH', 'quantity': 1, 'rate': 60.0, 'amount': 60.0},
          {'name': 'PACKAGE DRINKING WATER', 'quantity': 1, 'rate': 18.5, 'amount': 18.5},
          {'name': 'SPLENDOUR THALI', 'quantity': 1, 'rate': 500.0, 'amount': 500.0},
          {'name': 'SQUID ULARTHIYATHU', 'quantity': 1, 'rate': 200.0, 'amount': 200.0},
        ],
      };
      final service = CloudFunctionsService();
      expect(service.validateVerifiedResult(validAi, bill, now: DateTime(2026, 1, 1)), isEmpty);

      final badTotalAi = {...validAi, 'total': 278.50};
      expect(service.validateVerifiedResult(badTotalAi, bill, now: DateTime(2026, 1, 1)), contains('total'));
    });

    test('ReceiptImageCache returns cached result for same SHA-256 hash', () {
      ReceiptImageCache.clear();
      final bytes = [1, 2, 3, 4, 5, 6];
      final hash = ReceiptImageCache.hashBytes(bytes);
      expect(ReceiptImageCache.get(hash), isNull);

      ReceiptImageCache.put(hash, {'totalAmount': 817.00, 'merchant': 'DHE PUTTU'});
      final hit = ReceiptImageCache.get(hash);
      expect(hit, isNotNull);
      expect(hit!['totalAmount'], equals(817.00));
      expect(hit['merchant'], equals('DHE PUTTU'));
    });

    test('items only with no total line returns null totalAmount and never computes from items', () async {
      final service = CloudFunctionsService();
      final result = await service.parseReceiptText(
        '1 DHE SPECIAL SHARBATH 1.00 NOS 60.00 60.00\n2 SPLENDOUR THALI 1.00 NOS 500.00 500.00',
        isFirebaseAvailable: false,
      );
      expect(result['totalAmount'], isNull);
      expect(result['totalSource'], equals('none'));
    });

    test('items 278.50 with printed total 817.00 triggers totalsMismatch warning', () async {
      final service = CloudFunctionsService();
      final result = await service.parseReceiptText(
        '1 ITEM A 1.00 NOS 278.50 278.50\nNet Amount 817.00',
        isFirebaseAvailable: false,
      );
      expect(result['totalAmount'], equals(817.00));
      expect(result['totalsMismatch'], isTrue);
    });

    test('A1: Net Amount on next line, Sub Total + Net Amount, and Amount Payable with comma', () async {
      final service = CloudFunctionsService();
      final nextLine = await service.parseReceiptText('Net Amount\n817.00', isFirebaseAvailable: false);
      expect(nextLine['totalAmount'], equals(817.00));

      final subAndNet = await service.parseReceiptText(
        'Sub Total 778.50\nNet Amount 817.00',
        isFirebaseAvailable: false,
      );
      expect(subAndNet['totalAmount'], equals(817.00));

      final payable = await service.parseReceiptText(
        'Amount Payable 1,128.50',
        isFirebaseAvailable: false,
      );
      expect(payable['totalAmount'], equals(1128.50));
    });

    test('A2: repairs O->0 in numbers and keeps row with missing amount flagged', () {
      const ocr = '''
3 SPLENDOUR THALI 1.00 NOS 5OO.00 500.00
3 SPLENDOUR THALI 1.00 NOS
''';
      final log = <String>[];
      final items = CloudFunctionsService().parseLineItems(ocr, decisionLog: log);
      expect(items.length, equals(2));
      expect(items[0]['rate'], equals(500.00));
      expect(items[0]['amount'], equals(500.00));
      expect(items[0]['needsCheck'], isFalse);

      expect(items[1]['name'], equals('SPLENDOUR THALI'));
      expect(items[1]['amount'], equals(0.0));
      expect(items[1]['needsCheck'], isTrue);
      expect(log.length, equals(2));
    });

    test('A6: ReceiptImageCache skips null total and includes kParserVersion in key', () {
      ReceiptImageCache.clear();
      final hash = ReceiptImageCache.hashBytes([9, 8, 7]);
      expect(hash.endsWith('_$kParserVersion'), isTrue);

      ReceiptImageCache.put(hash, {'totalAmount': null, 'merchant': 'TEST'});
      expect(ReceiptImageCache.get(hash), isNull);
    });

    test('B1: looksLikeWarrantyCard requires warranty signal and no bill signal', () {
      expect(
        CloudFunctionsService.looksLikeWarrantyCard('Warranty 1 Year, Serial No SN123, Model X200'),
        isTrue,
      );
      expect(
        CloudFunctionsService.looksLikeWarrantyCard('Net Amount 817.00\nwarranty not applicable'),
        isFalse,
      );
      expect(
        CloudFunctionsService.looksLikeWarrantyCard('SI Description Qty Rate Amnt\nTotal 778.50'),
        isFalse,
      );
      expect(CloudFunctionsService.extractWarrantyMonths('Warranty 1 Year'), equals(12));
      expect(CloudFunctionsService.extractWarrantyMonths('24 months warranty'), equals(24));
    });

    test('amount_in_words mismatch flags total', () {
      const bill = 'Net Amount 817.00\nInvoice No: 54452';
      final ai = <String, dynamic>{
        'total_amount': 817.00,
        'total': 817.00,
        'amount_in_words': 'Five Hundred Only',
        'invoiceNumber': '54452',
      };
      expect(CloudFunctionsService().validateVerifiedResult(ai, bill), contains('total'));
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
      expect(blurMetrics.failureHint, contains('move closer'));
    });

    test('glare image fails with reduce glare hint', () async {
      final glare = img.Image(width: 200, height: 200);
      img.fill(glare, color: img.ColorRgb8(255, 255, 255));
      final file = File('${tempDir.path}/glare.png')..writeAsBytesSync(img.encodePng(glare));

      final metrics = await OcrService.measureImageQuality(file);
      expect(metrics.hasGlare, isTrue);
      expect(metrics.isReadable, isFalse);
      expect(metrics.failureHint, contains('reduce glare'));
    });
  });

  group('Cascade & Daily Limit', () {
    test('With kGeminiOnly true, Gemini is called directly without ML Kit local parse', () async {
      expect(kGeminiOnly, isTrue);
      int geminiCalls = 0;
      final res = await CloudFunctionsService().parseReceiptText(
        '',
        isFirebaseAvailable: true,
        geminiCaller: (_, __) async {
          geminiCalls++;
          return {
            'merchant': 'DHE PUTTU',
            'bill_no': '54452',
            'date': '2018-03-03',
            'items': [
              {'name': 'DHE SPECIAL SHARBATH', 'quantity': 1, 'rate': 60.00, 'amount': 60.00},
              {'name': 'PACKAGE DRINKING WATER', 'quantity': 1, 'rate': 18.50, 'amount': 18.50},
              {'name': 'SPLENDOUR THALI', 'quantity': 1, 'rate': 500.00, 'amount': 500.00},
              {'name': 'SQUID ULARTHIYATHU', 'quantity': 1, 'rate': 200.00, 'amount': 200.00},
            ],
            'subtotal': 778.50,
            'tax': 38.92,
            'round_off': -0.42,
            'total_amount': 817.00,
            'amount_in_words': 'Eight Hundred Seventeen Only',
            'items_printed_count': 4,
          };
        },
      );
      expect(geminiCalls, equals(1));
      expect(res['source'], equals('gemini'));
      expect(res['totalAmount'], equals(817.00));
      expect(res['tax'], equals(38.92));
      final items = (res['line_items'] as List).cast<Map<String, dynamic>>();
      expect(items.length, equals(4));
      expect(items[0]['name'], equals('DHE SPECIAL SHARBATH'));
      expect(items[0]['amount'], equals(60.00));
      expect(items[1]['name'], equals('PACKAGE DRINKING WATER'));
      expect(items[1]['amount'], equals(18.50));
      expect(items[2]['name'], equals('SPLENDOUR THALI'));
      expect(items[2]['amount'], equals(500.00));
      expect(items[3]['name'], equals('SQUID ULARTHIYATHU'));
      expect(items[3]['amount'], equals(200.00));
    });

    test('Gemini is NOT called when geminiOnly is false and ML Kit verifies total and all items', () async {
      const bill = '''
1 DHE SPECIAL SHARBATH 1.00 NOS 60.00 60.00
2 SPLENDOUR THALI 1.00 NOS 500.00 500.00
Net Amount 560.00
''';
      int geminiCalls = 0;
      final res = await CloudFunctionsService().parseReceiptText(
        bill,
        isFirebaseAvailable: true,
        geminiOnly: false,
        geminiCaller: (_, __) async {
          geminiCalls++;
          return {'total_amount': 560.00};
        },
      );
      expect(geminiCalls, equals(0));
      expect(res['totalAmount'], equals(560.00));
      expect(res['totalVerified'], isTrue);
    });

    test('Gemini IS called when total is missing', () async {
      const bill = '''
1 DHE SPECIAL SHARBATH 1.00 NOS 60.00 60.00
2 SPLENDOUR THALI 1.00 NOS 500.00 500.00
''';
      int geminiCalls = 0;
      final res = await CloudFunctionsService().parseReceiptText(
        bill,
        isFirebaseAvailable: true,
        geminiOnly: false,
        geminiCaller: (_, __) async {
          geminiCalls++;
          return {
            'total_amount': 560.00,
            'items': [
              {'name': 'DHE SPECIAL SHARBATH', 'amount': 60.00},
              {'name': 'SPLENDOUR THALI', 'amount': 500.00},
            ],
          };
        },
      );
      expect(geminiCalls, equals(1));
      expect(res['totalAmount'], equals(560.00));
      expect(res['totalSource'], equals('gemini'));
    });

    test('Daily limit: 101st call returns daily limit reached message', () {
      final limit = DailyGeminiLimit();
      final day = DateTime.utc(2026, 12, 11, 10, 0);
      for (int i = 0; i < DailyGeminiLimit.maxCallsPerDay; i++) {
        expect(limit.tryConsume('user_1', now: day), isNull);
      }
      expect(
        limit.tryConsume('user_1', now: day),
        equals('daily limit reached, use manual entry'),
      );
    });
  });

  group('ReceiptPreviewScreen widget tests', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    testWidgets('null total_amount shows "Total not in photo" and leaves field empty, tax is shown', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            receiptRepositoryProvider.overrideWithValue(_FakeReceiptRepository()),
            authRepositoryProvider.overrideWithValue(_FakeAuthRepository()),
          ],
          child: const MaterialApp(
            home: ReceiptPreviewScreen(
              parsedData: {
                'source': 'gemini',
                'parseDurationMs': 850,
                'merchant': 'DHE PUTTU',
                'totalAmount': null,
                'tax': 38.92,
                'line_items': [
                  {'name': 'DHE SPECIAL SHARBATH', 'quantity': 1, 'rate': 60.00, 'amount': 60.00},
                ],
              },
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.textContaining('Total not in photo'), findsOneWidget);
      final totalField = tester.widget<TextFormField>(find.byKey(const Key('total-amount-field')));
      expect(totalField.controller?.text, isEmpty);

      expect(find.text('Tax (CGST+SGST)'), findsOneWidget);
      final taxField = tester.widget<TextFormField>(find.byKey(const Key('tax-field')));
      expect(taxField.controller?.text, equals('38.92'));
      expect(find.textContaining('Read by Gemini'), findsOneWidget);
    });

    testWidgets('tapping thumbnail opens full-bill InteractiveViewer', (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('bill_viewer_test_');
      try {
        final image = img.Image(width: 100, height: 150);
        img.fill(image, color: img.ColorRgb8(230, 230, 230));
        final file = File('${tempDir.path}/bill.png')..writeAsBytesSync(img.encodePng(image));

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              receiptRepositoryProvider.overrideWithValue(_FakeReceiptRepository()),
              authRepositoryProvider.overrideWithValue(_FakeAuthRepository()),
            ],
            child: MaterialApp(
              home: ReceiptPreviewScreen(
                imagePath: file.path,
                parsedData: const {
                  'source': 'gemini',
                  'merchant': 'DHE PUTTU',
                  'totalAmount': 817.00,
                  'tax': 38.92,
                  'line_items': <Map<String, dynamic>>[],
                },
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        await tester.tap(find.byKey(const Key('bill-thumbnail')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        expect(find.byType(InteractiveViewer), findsOneWidget);
        expect(find.byKey(const Key('close-bill-viewer')), findsOneWidget);
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });
  });
}
