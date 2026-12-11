import 'dart:convert';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import '../constants/app_constants.dart';

/// Tracks per-user daily Gemini call counts (max 100/day while testing).
class DailyGeminiLimit {
  static const int maxCallsPerDay = kDailyGeminiLimit;
  static const String limitReachedMessage = 'daily limit reached, use manual entry';

  final Map<String, int> _counts = {};

  String _key(String userId, DateTime now) {
    final d = now.toUtc();
    final day =
        '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    return '$userId:$day';
  }

  /// Increments the counter for [userId] and returns `null` if allowed,
  /// or [limitReachedMessage] when the 31st+ call is attempted.
  String? tryConsume(String userId, {DateTime? now}) {
    final k = _key(userId, now ?? DateTime.now());
    final current = _counts[k] ?? 0;
    if (current >= maxCallsPerDay) {
      return limitReachedMessage;
    }
    _counts[k] = current + 1;
    return null;
  }

  int countFor(String userId, {DateTime? now}) =>
      _counts[_key(userId, now ?? DateTime.now())] ?? 0;

  void reset() => _counts.clear();
}

class CloudFunctionsService {
  static final _warrantySignal = RegExp(
    r'\b(warranty|guarantee|warrenty|serial\s*no|s/n|imei|model\s*no|valid\s*till|year\s*warranty|months\s*warranty|authorised\s*service\s*centre)\b',
    caseSensitive: false,
  );

  static final _billSignal = RegExp(
    r'\b(qty|rate|total|net\s*amount|grand\s*total|bill\s*no|billno|invoice\s*no|gstin|cgst|sgst|tax)\b',
    caseSensitive: false,
  );

  static bool looksLikeWarrantyCard(String? ocrText) {
    if (ocrText == null || ocrText.isEmpty) return false;
    return _warrantySignal.hasMatch(ocrText) && !_billSignal.hasMatch(ocrText);
  }

  static int? extractWarrantyMonths(String? ocrText) {
    if (ocrText == null || ocrText.isEmpty) return null;
    final yr = RegExp(r'(\d+)\s*years?', caseSensitive: false).firstMatch(ocrText);
    if (yr != null) {
      final n = int.tryParse(yr.group(1)!);
      if (n != null && n > 0) return n * 12;
    }
    final mo = RegExp(r'(\d+)\s*months?', caseSensitive: false).firstMatch(ocrText);
    if (mo != null) {
      final n = int.tryParse(mo.group(1)!);
      if (n != null && n > 0) return n;
    }
    return null;
  }

  static final _skipRow = RegExp(
    r'\b(description|qty|rate|amnt|bill|total|tax|gst|thank|tel|mob|date|invoice)\b',
    caseSensitive: false,
  );

  static final _rowPattern = RegExp(
    r'^(?:\d{1,2}[.)]?\s+)?([A-Za-z][A-Za-z0-9\s\./\-&]*?)\s+(\d+(?:\.\d+)?)\s*(?:[A-Za-z]{1,6})?\s+(\d+(?:,\d{3})*\.\d{1,2})\s+(\d+(?:,\d{3})*\.\d{1,2})\s*$',
  );

  static final _rowNoAmountPattern = RegExp(
    r'^(?:\d{1,2}[.)]?\s+)?([A-Za-z][A-Za-z0-9\s\./\-&]*?)\s+(\d+(?:\.\d+)?)\s*(?:[A-Za-z]{1,6})\s*$',
  );

  String _repairOcrNumbers(String line) {
    // Repair O->0 and S->5 inside numeric tokens, and remove spaces around decimal dots
    return line
        .replaceAllMapped(RegExp(r'(?<=\d)[Oo]+'), (m) => '0' * m[0]!.length)
        .replaceAllMapped(RegExp(r'[Oo]+(?=\d)'), (m) => '0' * m[0]!.length)
        .replaceAllMapped(RegExp(r'(?<=\d)[Ss]+'), (m) => '5' * m[0]!.length)
        .replaceAllMapped(RegExp(r'(\d)\s+\.\s*(\d)'), (m) => '${m[1]}.${m[2]}')
        .replaceAllMapped(RegExp(r'(\d)\.\s+(\d)'), (m) => '${m[1]}.${m[2]}');
  }

  /// Parses itemized rows from OCR text into `{name, quantity, rate, amount}`.
  List<Map<String, dynamic>> parseLineItems(String ocrText, {List<String>? decisionLog}) {
    final lines = ocrText.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    final items = <Map<String, dynamic>>[];
    bool lastWasItem = false;

    for (final rawLine in lines) {
      if (_skipRow.hasMatch(rawLine)) {
        decisionLog?.add('SKIP(header/footer): $rawLine');
        lastWasItem = false;
        continue;
      }

      final line = _repairOcrNumbers(rawLine);
      final match = _rowPattern.firstMatch(line);
      if (match != null) {
        final name = match.group(1)!.trim();
        final qty = double.tryParse(match.group(2)!) ?? 1.0;
        final rate = double.tryParse(match.group(3)!.replaceAll(',', '')) ?? 0.0;
        final amount = double.tryParse(match.group(4)!.replaceAll(',', '')) ?? 0.0;
        if (name.isNotEmpty && amount > 0) {
          items.add({
            'name': name,
            'quantity': qty == qty.roundToDouble() ? qty.toInt() : qty,
            'rate': rate,
            'amount': amount,
            'needsCheck': false,
            'source': 'device',
          });
          decisionLog?.add('ACCEPT(row): $rawLine');
          lastWasItem = true;
          continue;
        }
      }

      final noAmtMatch = _rowNoAmountPattern.firstMatch(line);
      if (noAmtMatch != null) {
        final name = noAmtMatch.group(1)!.trim();
        final qty = double.tryParse(noAmtMatch.group(2)!) ?? 1.0;
        if (name.isNotEmpty) {
          items.add({
            'name': name,
            'quantity': qty == qty.roundToDouble() ? qty.toInt() : qty,
            'rate': 0.0,
            'amount': 0.0,
            'needsCheck': true,
            'source': 'device',
          });
          decisionLog?.add('ACCEPT(check, no amount): $rawLine');
          lastWasItem = true;
          continue;
        }
      }

      if (lastWasItem &&
          items.isNotEmpty &&
          !RegExp(r'\d').hasMatch(rawLine) &&
          RegExp(r'[A-Za-z]').hasMatch(rawLine) &&
          rawLine.split(RegExp(r'\s+')).length <= 3 &&
          rawLine == rawLine.toUpperCase()) {
        items.last['name'] = '${items.last['name']} $rawLine';
        decisionLog?.add('JOIN(wrapped): $rawLine');
      } else {
        decisionLog?.add('REJECT(no match): $rawLine');
      }
      lastWasItem = false;
    }
    return items;
  }

  double? _extractLineAmount(String text, RegExp keyword) {
    final money = RegExp(r'(\d{1,3}(?:,\d{2,3})+(?:\.\d{1,2})?|\d+(?:\.\d{1,2})?)');
    final lines = text.split('\n');
    for (int i = lines.length - 1; i >= 0; i--) {
      final l = lines[i].toLowerCase();
      if (l.contains('subtotal') || l.contains('sub total')) continue;
      if (keyword.hasMatch(l)) {
        final all = money.allMatches(lines[i]).toList();
        if (all.isNotEmpty) {
          final val = double.tryParse(all.last.group(1)!.replaceAll(',', ''));
          if (val != null && val > 0) return val;
        }
        // Label had no amount on its line — check the next line
        if (i + 1 < lines.length) {
          final nextAll = money.allMatches(lines[i + 1]).toList();
          if (nextAll.isNotEmpty) {
            final val = double.tryParse(nextAll.first.group(1)!.replaceAll(',', ''));
            if (val != null && val > 0) return val;
          }
        }
      }
    }
    return null;
  }

  bool _numberAppearsInText(double value, String text) {
    final fixed2 = value.toStringAsFixed(2);
    final noTrail = value == value.roundToDouble() ? value.toInt().toString() : value.toString();
    return text.contains(fixed2) || text.contains(noTrail);
  }

  void _resolveTotal(Map<String, dynamic> map, String ocrText, {String? rebuiltText}) {
    final netKeyword = RegExp(
      r'\b(net\s*amount|net\s*payable|grand\s*total|amount\s*payable|payable|to\s*pay|bill\s*amount)\b',
    );
    final totalKeyword = RegExp(r'\b(total|amt)\b');

    final netTotal = _extractLineAmount(ocrText, netKeyword) ??
        (rebuiltText != null ? _extractLineAmount(rebuiltText, netKeyword) : null);
    if (netTotal != null) {
      map['totalAmount'] = netTotal;
      map['computed'] = false;
      map['totalSource'] = 'net';
      return;
    }

    final printedTotal = _extractLineAmount(ocrText, totalKeyword) ??
        (rebuiltText != null ? _extractLineAmount(rebuiltText, totalKeyword) : null);
    if (printedTotal != null) {
      map['totalAmount'] = printedTotal;
      map['computed'] = false;
      map['totalSource'] = 'total';
      return;
    }

    final aiTotal = (map['totalAmount'] as num?)?.toDouble();
    if (aiTotal != null && aiTotal > 0) {
      if (_numberAppearsInText(aiTotal, ocrText)) {
        map['totalAmount'] = aiTotal;
        map['computed'] = false;
        map['totalSource'] = 'ai';
        return;
      } else {
        map['totalRejectedReason'] = 'AI total $aiTotal not found in OCR text';
      }
    }

    map['totalAmount'] = null;
    map['computed'] = false;
    map['totalSource'] = 'none';
  }

  double extractTaxFromText(String text) {
    final money = RegExp(r'(\d{1,3}(?:,\d{2,3})*(?:\.\d{1,2})?)');
    double sum = 0.0;
    for (final line in text.split('\n')) {
      final l = line.toLowerCase();
      if (RegExp(r'\b(cgst|sgst|igst|vat|gst)\b').hasMatch(l) && !l.contains('gstin')) {
        final all = money.allMatches(line).toList();
        if (all.isNotEmpty) {
          sum += double.tryParse(all.last.group(1)!.replaceAll(',', '')) ?? 0.0;
        }
      }
    }
    return double.parse(sum.toStringAsFixed(2));
  }

  double extractRoundOffFromText(String text) {
    final money = RegExp(r'(-?\d+(?:\.\d{1,2})?)');
    for (final line in text.split('\n')) {
      final l = line.toLowerCase();
      if (RegExp(r'\bround\s*off\b').hasMatch(l)) {
        final all = money.allMatches(line).toList();
        if (all.isNotEmpty) {
          return double.tryParse(all.last.group(1)!) ?? 0.0;
        }
      }
    }
    return 0.0;
  }

  String? extractInvoiceFromText(String text) {
    final invRegex = RegExp(
      r'(?:bill\s*no|invoice\s*no|inv(?:\s*no)?|receipt\s*#?)[:\s.\-]*([A-Za-z0-9][A-Za-z0-9\-/]*)',
      caseSensitive: false,
    );
    final match = invRegex.firstMatch(text);
    return match?.group(1)?.trim();
  }

  void _resolveInvoice(Map<String, dynamic> map, String ocrText) {
    final aiInv = (map['invoiceNumber'] as String?)?.trim();
    if (aiInv != null && aiInv.isNotEmpty && ocrText.contains(aiInv)) {
      map['invoiceNumber'] = aiInv;
      map['invoiceSource'] = 'ai';
      return;
    }
    final ocrInv = extractInvoiceFromText(ocrText);
    if (ocrInv != null && ocrInv.isNotEmpty) {
      map['invoiceNumber'] = ocrInv;
      map['invoiceSource'] = 'ocr';
      return;
    }
    map['invoiceNumber'] = '';
    map['invoiceSource'] = 'none';
  }

  bool _isDatePlausible(DateTime d, {DateTime? now}) {
    final ref = now ?? DateTime.now();
    final endOfToday = DateTime(ref.year, ref.month, ref.day, 23, 59, 59);
    final tenYearsAgo = DateTime(ref.year - 10, ref.month, ref.day);
    return !d.isAfter(endOfToday) && !d.isBefore(tenYearsAgo);
  }

  DateTime? extractDateFromText(String text) {
    final indianRegex = RegExp(r'\b(\d{1,2})[-/.](\d{1,2})[-/.](\d{4})\b');
    final match = indianRegex.firstMatch(text);
    if (match != null) {
      final day = int.tryParse(match.group(1)!);
      final month = int.tryParse(match.group(2)!);
      final year = int.tryParse(match.group(3)!);
      if (day != null && month != null && year != null && month >= 1 && month <= 12 && day >= 1 && day <= 31) {
        return DateTime(year, month, day);
      }
    }
    return null;
  }

  void _resolveDate(Map<String, dynamic> map, String ocrText, {DateTime? now}) {
    final ocrDate = extractDateFromText(ocrText);
    if (ocrDate != null) {
      if (!_isDatePlausible(ocrDate, now: now)) {
        map['purchaseDate'] = null;
        map['dateLooksWrong'] = true;
        map['dateSource'] = 'rejected_ocr';
        return;
      }
      map['purchaseDate'] =
          '${ocrDate.year.toString().padLeft(4, '0')}-${ocrDate.month.toString().padLeft(2, '0')}-${ocrDate.day.toString().padLeft(2, '0')}';
      map['dateLooksWrong'] = false;
      map['dateSource'] = 'ocr';
      return;
    }

    final aiStr = map['purchaseDate'] as String?;
    final aiDate = aiStr != null ? DateTime.tryParse(aiStr) : null;
    if (aiDate != null) {
      final ddMmYyyy =
          '${aiDate.day.toString().padLeft(2, '0')}/${aiDate.month.toString().padLeft(2, '0')}/${aiDate.year}';
      final iso =
          '${aiDate.year.toString().padLeft(4, '0')}-${aiDate.month.toString().padLeft(2, '0')}-${aiDate.day.toString().padLeft(2, '0')}';
      if ((ocrText.contains(ddMmYyyy) || ocrText.contains(iso)) && _isDatePlausible(aiDate, now: now)) {
        map['purchaseDate'] = iso;
        map['dateLooksWrong'] = false;
        map['dateSource'] = 'ai';
        return;
      }
      map['purchaseDate'] = null;
      map['dateLooksWrong'] = true;
      map['dateSource'] = 'rejected_ai';
      return;
    }

    map['purchaseDate'] = null;
    map['dateLooksWrong'] = false;
    map['dateSource'] = 'none';
  }

  /// Applies local fallbacks and validation to a parsed result map (AI or local).
  void finalizeParsedResult(Map<String, dynamic> map, String ocrText) {
    var localItems = parseLineItems(ocrText);
    final aiItems = map['line_items'] as List?;
    if (aiItems == null || aiItems.isEmpty) {
      if (localItems.isNotEmpty) map['line_items'] = localItems;
    }
    final localTax = extractTaxFromText(ocrText);
    if (localTax > 0) {
      map['tax'] = localTax;
    }
    map['roundOff'] = extractRoundOffFromText(ocrText);
    _resolveTotal(map, ocrText);
    _resolveInvoice(map, ocrText);
    _resolveDate(map, ocrText);
    _checkTotalsMatch(map);
  }

  void _checkTotalsMatch(Map<String, dynamic> map) {
    final total = (map['totalAmount'] as num?)?.toDouble();
    final items = map['line_items'] as List?;
    if (total == null || items == null || items.isEmpty) {
      map['totalsMismatch'] = false;
      return;
    }
    double itemsSum = 0.0;
    for (final item in items) {
      if (item is Map) {
        itemsSum += (item['amount'] as num?)?.toDouble() ?? 0.0;
      }
    }
    final tax = (map['tax'] as num?)?.toDouble() ?? 0.0;
    final roundOff = (map['roundOff'] as num?)?.toDouble() ?? 0.0;
    map['totalsMismatch'] = (total - (itemsSum + tax + roundOff)).abs() > 1.00;
  }

  /// Rebuilds rows from ML Kit line bounding boxes when OCR splits table cells across lines.
  String rebuildRowsFromBoxes(RecognizedText recognizedText) {
    final lines = [for (final b in recognizedText.blocks) ...b.lines];
    if (lines.isEmpty) return '';

    lines.sort((a, b) => a.boundingBox.center.dy.compareTo(b.boundingBox.center.dy));
    final rows = <List<TextLine>>[];
    for (final line in lines) {
      final cy = line.boundingBox.center.dy;
      final halfH = (line.boundingBox.height > 0 ? line.boundingBox.height : 12.0) * 0.5;
      if (rows.isNotEmpty) {
        final prevCy = rows.last.first.boundingBox.center.dy;
        if ((cy - prevCy).abs() <= halfH) {
          rows.last.add(line);
          continue;
        }
      }
      rows.add([line]);
    }

    return rows.map((row) {
      row.sort((a, b) => a.boundingBox.left.compareTo(b.boundingBox.left));
      return row.map((l) => l.text.trim()).where((t) => t.isNotEmpty).join(' ');
    }).join('\n');
  }

  static double? amountInWordsToNumber(String? words) {
    if (words == null || words.trim().isEmpty) return null;
    const ones = <String, int>{
      'zero': 0, 'one': 1, 'two': 2, 'three': 3, 'four': 4, 'five': 5,
      'six': 6, 'seven': 7, 'eight': 8, 'nine': 9, 'ten': 10, 'eleven': 11,
      'twelve': 12, 'thirteen': 13, 'fourteen': 14, 'fifteen': 15,
      'sixteen': 16, 'seventeen': 17, 'eighteen': 18, 'nineteen': 19,
    };
    const tens = <String, int>{
      'twenty': 20, 'thirty': 30, 'forty': 40, 'fifty': 50,
      'sixty': 60, 'seventy': 70, 'eighty': 80, 'ninety': 90,
    };
    const scales = <String, int>{
      'hundred': 100, 'thousand': 1000, 'lakh': 100000, 'crore': 10000000,
    };
    final tokens = words
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z\s]'), ' ')
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty && t != 'and' && t != 'rupees' && t != 'only');

    int total = 0;
    int current = 0;
    bool matched = false;
    for (final t in tokens) {
      if (ones.containsKey(t)) {
        current += ones[t]!;
        matched = true;
      } else if (tens.containsKey(t)) {
        current += tens[t]!;
        matched = true;
      } else if (t == 'hundred') {
        current = (current == 0 ? 1 : current) * 100;
        matched = true;
      } else if (scales.containsKey(t)) {
        current = (current == 0 ? 1 : current) * scales[t]!;
        total += current;
        current = 0;
        matched = true;
      }
    }
    return matched ? (total + current).toDouble() : null;
  }

  /// Deterministic validation of an AI-verified receipt result against OCR text.
  /// Returns a list of failing field names (empty list means all checks passed).
  List<String> validateVerifiedResult(
    Map<String, dynamic> ai,
    String ocrText, {
    DateTime? now,
  }) {
    final failures = <String>[];

    final total = (ai['total'] ?? ai['totalAmount'] as num?)?.toDouble();
    final items = (ai['lineItems'] ?? ai['line_items']) as List?;
    final tax = (ai['tax'] as num?)?.toDouble() ?? 0.0;
    final roundOff = (ai['roundOff'] as num?)?.toDouble() ?? 0.0;

    if (total == null || !_numberAppearsInText(total, ocrText)) {
      failures.add('total');
    } else if (items != null && items.isNotEmpty) {
      double itemsSum = 0.0;
      for (final item in items) {
        if (item is Map) {
          itemsSum += (item['amount'] as num?)?.toDouble() ?? 0.0;
        }
      }
      if ((total - (itemsSum + tax + roundOff)).abs() > 1.00) {
        failures.add('total');
      }
    }

    final dateStr = (ai['date'] ?? ai['purchaseDate']) as String?;
    if (dateStr != null && dateStr.isNotEmpty) {
      final parsed = DateTime.tryParse(dateStr);
      if (parsed == null || !_isDatePlausible(parsed, now: now)) {
        failures.add('date');
      }
    }

    final inv = (ai['invoiceNumber'] as String?)?.trim();
    if (inv != null && inv.isNotEmpty && !ocrText.contains(inv)) {
      failures.add('invoiceNumber');
    }

    final wordsTotal = amountInWordsToNumber((ai['amount_in_words'] ?? ai['amountInWords']) as String?);
    if (wordsTotal != null && total != null && (wordsTotal - total).abs() > 1.00) {
      if (!failures.contains('total')) failures.add('total');
    }

    return failures;
  }

  static const int maxImageBytes = 500 * 1024;
  static const int maxImageLongSide = 1600;

  String? _extractAmountInWordsFromText(String text) {
    final match = RegExp(
      r'(?:amount\s+in\s+words|rupees|inr)[:\s\-]*([A-Za-z\s]+?\bonly\b)',
      caseSensitive: false,
    ).firstMatch(text);
    return match?.group(1)?.trim();
  }

  /// Total is verified when it appears in the OCR text and, if amount_in_words exists, matches it.
  bool isTotalVerified(Map<String, dynamic> result, String ocrText) {
    final total = (result['totalAmount'] as num?)?.toDouble();
    if (total == null || total <= 0) return false;
    if (!_numberAppearsInText(total, ocrText)) return false;

    final words = (result['amount_in_words'] ??
            result['amountInWords'] ??
            _extractAmountInWordsFromText(ocrText))
        as String?;
    final wordsTotal = amountInWordsToNumber(words);
    if (wordsTotal != null && (wordsTotal - total).abs() > 1.00) {
      return false;
    }
    return true;
  }

  /// Step 2 gate: call Gemini ONLY IF total is missing/unverified, or any item price is missing.
  bool needsGeminiFallback(Map<String, dynamic> localResult, String ocrText) {
    if (!isTotalVerified(localResult, ocrText)) return true;
    final items = localResult['line_items'] as List?;
    if (items != null) {
      for (final item in items) {
        if (item is Map) {
          final amt = (item['amount'] as num?)?.toDouble() ?? 0.0;
          if (item['needsCheck'] == true || amt <= 0) return true;
        }
      }
    }
    return false;
  }

  Future<Map<String, dynamic>> _callParseReceiptWithGemini(
    String ocrText,
    String? imageBase64,
  ) async {
    if (imageBase64 != null) {
      final byteLen = base64Decode(imageBase64).length;
      if (byteLen > maxImageBytes) {
        throw Exception('Image exceeds 500KB limit');
      }
    }
    final result = await FirebaseFunctions.instance
        .httpsCallable('parseReceiptWithGemini')
        .call({
          'text': ocrText,
          if (imageBase64 != null) 'imageBase64': imageBase64,
        })
        .timeout(const Duration(seconds: 20));

    final dynamic rawData = result.data;
    if (rawData is Map) {
      return Map<String, dynamic>.from(rawData);
    } else if (rawData is String) {
      return Map<String, dynamic>.from(json.decode(rawData) as Map);
    }
    throw Exception('Invalid response from parseReceiptWithGemini');
  }

  List<Map<String, dynamic>> _normalizeGeminiItems(dynamic rawItems) {
    if (rawItems is! List) return [];
    final out = <Map<String, dynamic>>[];
    for (final entry in rawItems) {
      if (entry is! Map) continue;
      final m = Map<String, dynamic>.from(entry);
      final name = (m['name'] as String?)?.trim() ?? '';
      if (name.isEmpty) continue;
      final rawAmt = (m['amount'] as num?)?.toDouble();
      final missing = rawAmt == null || rawAmt <= 0;
      final qtyNum = m['quantity'] as num?;
      final qty = qtyNum != null ? qtyNum.round() : 1;
      final rate = (m['rate'] as num?)?.toDouble() ?? (rawAmt ?? 0.0);
      out.add({
        'name': name,
        'quantity': qty > 0 ? qty : 1,
        'rate': rate,
        'amount': rawAmt,
        'needsCheck': missing,
        'source': 'gemini',
      });
    }
    return out;
  }

  Map<String, dynamic> _mapGeminiOnlyResult(
    Map<String, dynamic> aiRaw,
    String ocrText,
    int elapsedMs,
  ) {
    final aiTotalNum = (aiRaw['total_amount'] ?? aiRaw['totalAmount'] ?? aiRaw['total']) as num?;
    final aiTotal = (aiTotalNum != null && aiTotalNum.toDouble() > 0) ? aiTotalNum.toDouble() : null;
    final items = _normalizeGeminiItems(aiRaw['items'] ?? aiRaw['line_items']);
    final tax = (aiRaw['tax'] as num?)?.toDouble();
    final subtotal = (aiRaw['subtotal'] as num?)?.toDouble();
    final roundOff = (aiRaw['round_off'] ?? aiRaw['roundOff']) as num?;
    final printedCount = (aiRaw['items_printed_count'] as num?)?.toInt();

    final mapped = <String, dynamic>{
      'source': 'gemini',
      'parseDurationMs': elapsedMs,
      'merchant': (aiRaw['merchant'] as String?)?.trim() ?? '',
      'invoiceNumber': (aiRaw['bill_no'] ?? aiRaw['invoiceNumber'] ?? '') as String,
      'purchaseDate': aiRaw['date'] as String?,
      'subtotal': subtotal,
      'tax': tax,
      'roundOff': roundOff?.toDouble(),
      'totalAmount': aiTotal,
      'totalSource': aiTotal != null ? 'gemini' : 'none',
      'totalVerified': aiTotal != null,
      'computed': false,
      'checkTotal': aiTotal == null,
      'amount_in_words': aiRaw['amount_in_words'],
      'items_printed_count': printedCount,
      'line_items': items,
      'category': aiRaw['category'] ?? 'Other',
      'paymentMethod': aiRaw['paymentMethod'] ?? 'UPI',
      'currency': '₹',
    };

    if (mapped['purchaseDate'] != null) {
      _resolveDate(mapped, ocrText);
    }

    if (aiTotal != null) {
      _checkTotalsMatch(mapped);
    }
    if (printedCount != null && items.isNotEmpty && printedCount != items.length) {
      mapped['totalsMismatch'] = true;
    }
    return mapped;
  }

  Future<Map<String, dynamic>> parseReceiptText(
    String ocrText, {
    bool isFirebaseAvailable = false,
    bool geminiOnly = kGeminiOnly,
    RecognizedText? recognizedText,
    String? imageBase64,
    int? imageLongSide,
    Future<Map<String, dynamic>> Function(String ocrText, String? imageBase64)?
        geminiCaller,
  }) async {
    if (geminiOnly && isFirebaseAvailable) {
      if (imageLongSide != null && imageLongSide > maxImageLongSide) {
        final fallback = ocrText.trim().isNotEmpty
            ? _parseOcrTextLocally(ocrText, recognizedText: recognizedText)
            : <String, dynamic>{'source': 'device', 'line_items': <Map<String, dynamic>>[]};
        fallback['cloudError'] = 'Image exceeds 1600px limit';
        fallback['checkTotal'] = true;
        return fallback;
      }

      try {
        final sw = Stopwatch()..start();
        final aiRaw = await (geminiCaller != null
                ? geminiCaller(ocrText, imageBase64)
                : _callParseReceiptWithGemini(ocrText, imageBase64))
            .timeout(const Duration(seconds: 20));
        sw.stop();
        return _mapGeminiOnlyResult(aiRaw, ocrText, sw.elapsedMilliseconds);
      } catch (e) {
        debugPrint('Gemini-only call failed: $e. Falling back to ML Kit.');
        final msg = e.toString();
        final errStr = msg.contains(DailyGeminiLimit.limitReachedMessage)
            ? DailyGeminiLimit.limitReachedMessage
            : msg;
        if (ocrText.trim().isNotEmpty) {
          final local = _parseOcrTextLocally(ocrText, recognizedText: recognizedText);
          local['source'] = 'device';
          local['cloudError'] = errStr;
          local['totalVerified'] = isTotalVerified(local, ocrText);
          local['checkTotal'] = !(local['totalVerified'] as bool);
          return local;
        }
        return {
          'source': 'device',
          'cloudError': errStr,
          'totalAmount': null,
          'totalSource': 'none',
          'totalVerified': false,
          'computed': false,
          'checkTotal': true,
          'line_items': <Map<String, dynamic>>[],
        };
      }
    }

    // Step 1: ML Kit on the phone (free).
    final local = _parseOcrTextLocally(ocrText, recognizedText: recognizedText);
    local['totalVerified'] = isTotalVerified(local, ocrText);
    local['checkTotal'] = !(local['totalVerified'] as bool);

    // Step 2: Call Gemini ONLY IF total is missing/unverified, or any item price is missing.
    if (!isFirebaseAvailable || !needsGeminiFallback(local, ocrText)) {
      return local;
    }

    if (imageLongSide != null && imageLongSide > maxImageLongSide) {
      local['cloudError'] = 'Image exceeds 1600px limit';
      local['checkTotal'] = true;
      return local;
    }

    try {
      final aiRaw = await (geminiCaller != null
              ? geminiCaller(ocrText, imageBase64)
              : _callParseReceiptWithGemini(ocrText, imageBase64))
          .timeout(const Duration(seconds: 20));

      final merged = Map<String, dynamic>.from(local);
      merged['source'] = 'gemini';
      if (aiRaw['bill_type'] != null) {
        merged['bill_type'] = aiRaw['bill_type'];
      }
      if (aiRaw['amount_in_words'] != null) {
        merged['amount_in_words'] = aiRaw['amount_in_words'];
      }
      if (aiRaw['confidence'] != null) {
        merged['confidence'] = aiRaw['confidence'];
      }

      final aiTotal = (aiRaw['total_amount'] ?? aiRaw['totalAmount'] ?? aiRaw['total']) as num?;
      final localTotal = (local['totalAmount'] as num?)?.toDouble();
      final localVerified = local['totalVerified'] == true;

      if (localVerified && localTotal != null && localTotal > 0) {
        merged['totalAmount'] = localTotal;
        merged['totalSource'] = local['totalSource'] ?? 'device';
        merged['totalVerified'] = true;
      } else if (aiTotal != null && aiTotal.toDouble() > 0) {
        merged['totalAmount'] = aiTotal.toDouble();
        merged['totalSource'] = 'gemini';
        merged['totalVerified'] = isTotalVerified(merged, ocrText);
      } else {
        merged['totalAmount'] = null;
        merged['totalSource'] = 'none';
        merged['totalVerified'] = false;
      }
      merged['computed'] = false;
      merged['checkTotal'] = !(merged['totalVerified'] as bool);

      final aiItemsRaw = aiRaw['items'] ?? aiRaw['line_items'];
      final aiItems = _normalizeGeminiItems(aiItemsRaw);
      final localItems = (local['line_items'] as List?)?.cast<Map<String, dynamic>>() ?? [];
      final localHasMissingItem = localItems.any(
        (it) => it['needsCheck'] == true || ((it['amount'] as num?)?.toDouble() ?? 0.0) <= 0,
      );
      if (aiItems.isNotEmpty && (localItems.isEmpty || localHasMissingItem)) {
        merged['line_items'] = aiItems;
      }

      if ((merged['purchaseDate'] == null || (merged['purchaseDate'] as String).isEmpty) &&
          aiRaw['date'] != null) {
        merged['purchaseDate'] = aiRaw['date'];
        _resolveDate(merged, ocrText);
      }
      _checkTotalsMatch(merged);
      return merged;
    } catch (e) {
      debugPrint('Cloud Function call failed: $e. Keeping ML Kit result.');
      final msg = e.toString();
      local['cloudError'] = msg.contains(DailyGeminiLimit.limitReachedMessage)
          ? DailyGeminiLimit.limitReachedMessage
          : msg;
      local['checkTotal'] = true;
      return local;
    }
  }

  Map<String, dynamic> _parseOcrTextLocally(String text, {RecognizedText? recognizedText}) {
    final lowerText = text.toLowerCase();
    
    // Guess Category
    String category = 'Other';
    if (lowerText.contains('restaurant') || lowerText.contains('ramen') || lowerText.contains('food') || lowerText.contains('cafe') || lowerText.contains('starbucks') || lowerText.contains('coffee')) {
      category = 'Food';
    } else if (lowerText.contains('croma') || lowerText.contains('digital') || lowerText.contains('reliance') || lowerText.contains('electronics')) {
      category = 'Electronics';
    } else if (lowerText.contains('zara') || lowerText.contains('fashion')) {
      category = 'Fashion';
    } else if (lowerText.contains('grocery') || lowerText.contains('zepto') || lowerText.contains('bigbasket')) {
      category = 'Grocery';
    } else if (lowerText.contains('uber') || lowerText.contains('travel') || lowerText.contains('flight')) {
      category = 'Travel';
    } else if (lowerText.contains('health') || lowerText.contains('medical') || lowerText.contains('pharmacy')) {
      category = 'Health';
    }

    final totalAmount = _extractLineAmount(text, RegExp(r'\b(net\s*amount|grand\s*total|payable|total|amt)\b'));

    final currency = lowerText.contains('\$') ? '\$' : '₹';
    final invNumber = extractInvoiceFromText(text) ?? '';
    int? warrantyMonths;

    var lineItems = parseLineItems(text);
    if (lineItems.isEmpty && recognizedText != null) {
      lineItems = parseLineItems(rebuildRowsFromBoxes(recognizedText));
    }

    final tax = extractTaxFromText(text);
    final roundOff = extractRoundOffFromText(text);

    final result = <String, dynamic>{
      'source': 'local',
      'merchant': '',
      'category': category,
      'purchaseDate': null,
      'currency': currency,
      'subtotal': totalAmount,
      'tax': tax,
      'roundOff': roundOff,
      'totalAmount': totalAmount,
      'paymentMethod': lowerText.contains('card') ? 'Credit Card' : 'UPI',
      'invoiceNumber': invNumber,
      'invoiceSource': invNumber.isNotEmpty ? 'ocr' : 'none',
      'warrantyMonths': warrantyMonths,
      'products': [],
      'line_items': lineItems,
    };
    _resolveTotal(result, text);
    _resolveDate(result, text);
    _checkTotalsMatch(result);
    return result;
  }
}
