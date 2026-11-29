/// Multi-currency cash (V10): ILS is the accounting currency; USD, EUR and JOD are accepted as cash, change is ILS.
/// Every amount here is an exact integer of minor units (agorot, cents, fils); never floating point.
library;

/// Exact arithmetic, the same as the backend (FxMath) and the database checks.
class FxMath {
  static const foreign = ['USD', 'EUR', 'JOD'];

  /// Decimal places: JOD has 3 (fils), the others 2.
  static int units(String currency) => currency == 'JOD' ? 3 : 2;

  /// "100", "100.5", "100,50", Arabic-Indic digits too. Null when not a positive amount with at most
  /// [units] decimals (no rounding: 100.001 USD is refused, not rounded).
  static int? parseMinor(String input, String currency) {
    var v = input.trim();
    const arabic = '٠١٢٣٤٥٦٧٨٩';
    for (var i = 0; i < 10; i++) {
      v = v.replaceAll(arabic[i], '$i');
    }
    v = v.replaceAll('٫', '.').replaceAll(',', '.');
    final u = units(currency);
    final m = RegExp('^(\\d{1,7})(?:\\.(\\d{1,$u}))?\$').firstMatch(v);
    if (m == null) return null;
    final whole = int.parse(m.group(1)!);
    final frac = (m.group(2) ?? '').padRight(u, '0');
    var scale = 1;
    for (var i = 0; i < u; i++) {
      scale *= 10;
    }
    final minor = whole * scale + int.parse(frac);
    return minor > 0 ? minor : null;
  }

  /// The exact decimal text of a minor amount ("100.00", "40.020").
  static String format(int minor, String currency) {
    final u = units(currency);
    var scale = 1;
    for (var i = 0; i < u; i++) {
      scale *= 10;
    }
    final neg = minor < 0;
    final a = minor.abs();
    return '${neg ? '-' : ''}${a ~/ scale}.${(a % scale).toString().padLeft(u, '0')}';
  }

  /// A rate in ppm as text (at least 2 decimals, trailing zeros beyond them removed), as the backend shows it.
  static String ppmText(int ppm) {
    var frac = (ppm % 1000000).toString().padLeft(6, '0');
    while (frac.length > 2 && frac.endsWith('0')) {
      frac = frac.substring(0, frac.length - 1);
    }
    return '${ppm ~/ 1000000}.$frac';
  }

  /// ILS agorot for a foreign amount at a rate in ppm (ILS per unit × 10^6), rounded DOWN — as the backend.
  /// BigInt: tendered × ppm × 100 can exceed 2^53 (a web build's exact integer range).
  static int convertToIls(int foreignMinor, int ppm, String currency) {
    final scale = BigInt.from(units(currency) == 3 ? 1000 : 100);
    final r = BigInt.from(foreignMinor) * BigInt.from(ppm) * BigInt.from(100) ~/ (BigInt.from(1000000) * scale);
    return r.toInt();
  }
}

/// Today's applied rate of one currency, or why there is none (GET /api/fx/rates).
class FxRate {
  const FxRate({
    required this.currency,
    required this.available,
    this.unavailableReason,
    this.appliedRateId,
    this.rate,
    this.ppm,
    this.basis,
    this.businessDate,
    this.sourceText,
    this.publishedDate,
    this.ageDays,
    this.approvedBy,
  });

  factory FxRate.fromJson(Map<String, dynamic> j) => FxRate(
    currency: j['currency'] as String,
    available: j['available'] as bool? ?? false,
    unavailableReason: j['unavailableReason'] as String?,
    appliedRateId: (j['appliedRateId'] as num?)?.toInt(),
    rate: j['rate'] as String?,
    ppm: (j['ppm'] as num?)?.toInt(),
    basis: j['basis'] as String?,
    businessDate: j['businessDate'] as String?,
    sourceText: j['sourceText'] as String?,
    publishedDate: j['publishedDate'] as String?,
    ageDays: (j['ageDays'] as num?)?.toInt(),
    approvedBy: j['approvedBy'] as String?,
  );

  final String currency;
  final bool available;
  final String? unavailableReason;
  final int? appliedRateId;
  final String? rate;
  final int? ppm;

  /// MANUAL (a Store Admin) or POLICY_AUTO (generated from the published reference rate and the store policy).
  final String? basis;
  final String? businessDate;
  final String? sourceText;
  final String? publishedDate;
  final int? ageDays;
  final String? approvedBy;
}

class FxRates {
  const FxRates({required this.businessDate, required this.ilsChangeUnitMinor, required this.rates});

  factory FxRates.fromJson(Map<String, dynamic> j) => FxRates(
    businessDate: j['businessDate'] as String? ?? '',
    ilsChangeUnitMinor: (j['ilsChangeUnitMinor'] as num?)?.toInt() ?? 10,
    rates: [
      for (final r in (j['rates'] as List<dynamic>? ?? const []))
        FxRate.fromJson(r as Map<String, dynamic>),
    ],
  );

  static const none = FxRates(businessDate: '', ilsChangeUnitMinor: 10, rates: []);

  final String businessDate;

  /// The smallest ILS coin the store pays change with (agorot); change must be a whole multiple of it.
  final int ilsChangeUnitMinor;
  final List<FxRate> rates;

  List<FxRate> get usable => rates.where((r) => r.available).toList();
}

/// The locked conversion of a completed foreign-cash sale (SaleResponse.fx).
class FxQuote {
  const FxQuote({
    required this.currency,
    required this.tendered,
    required this.rate,
    required this.basis,
    required this.rateBusinessDate,
    required this.sourceText,
    required this.converted,
    required this.payable,
    required this.change,
    required this.appliedRateId,
  });

  factory FxQuote.fromJson(Map<String, dynamic> j) => FxQuote(
    currency: j['currency'] as String,
    tendered: j['tendered'] as String,
    rate: j['rate'] as String,
    basis: j['basis'] as String? ?? '',
    rateBusinessDate: j['rateBusinessDate'] as String? ?? '',
    sourceText: j['sourceText'] as String? ?? '',
    converted: j['converted'] as String,
    payable: j['payable'] as String,
    change: j['change'] as String,
    appliedRateId: (j['appliedRateId'] as num).toInt(),
  );

  final String currency;
  final String tendered;
  final String rate;
  final String basis;
  final String rateBusinessDate;
  final String sourceText;
  final String converted;
  final String payable;
  final String change;
  final int appliedRateId;
}

/// A store's policy for one currency (Store Admin).
class FxPolicy {
  const FxPolicy({
    required this.currency,
    required this.acceptCash,
    required this.mode,
    required this.marginBps,
    required this.maxRateAgeDays,
    required this.allowCachedOffline,
    required this.maxManualDeviationBps,
    required this.version,
  });

  factory FxPolicy.fromJson(Map<String, dynamic> j) => FxPolicy(
    currency: j['currency'] as String,
    acceptCash: j['acceptCash'] as bool? ?? false,
    mode: j['mode'] as String? ?? 'PUBLISHED_MINUS_MARGIN',
    marginBps: (j['marginBps'] as num?)?.toInt() ?? 0,
    maxRateAgeDays: (j['maxRateAgeDays'] as num?)?.toInt() ?? 4,
    allowCachedOffline: j['allowCachedOffline'] as bool? ?? true,
    maxManualDeviationBps: (j['maxManualDeviationBps'] as num?)?.toInt() ?? 500,
    version: (j['version'] as num?)?.toInt() ?? -1,
  );

  final String currency;
  final bool acceptCash;
  final String mode;
  final int marginBps;
  final int maxRateAgeDays;
  final bool allowCachedOffline;
  final int maxManualDeviationBps;
  final int version;

  Map<String, dynamic> toJson({
    bool? acceptCash,
    String? mode,
    int? marginBps,
    int? maxRateAgeDays,
  }) => {
    'acceptCash': acceptCash ?? this.acceptCash,
    'mode': mode ?? this.mode,
    'marginBps': marginBps ?? this.marginBps,
    'maxRateAgeDays': maxRateAgeDays ?? this.maxRateAgeDays,
    'allowCachedOffline': allowCachedOffline,
    'maxManualDeviationBps': maxManualDeviationBps,
    if (version >= 0) 'expectedVersion': version,
  };
}

/// One foreign currency in a shift (ShiftView.currencies).
class ShiftCurrency {
  const ShiftCurrency({
    required this.currency,
    required this.openingMinor,
    required this.expectedMinor,
    this.countedMinor,
    this.differenceMinor,
    this.note,
  });

  factory ShiftCurrency.fromJson(Map<String, dynamic> j) => ShiftCurrency(
    currency: j['currency'] as String,
    openingMinor: (j['openingMinor'] as num).toInt(),
    expectedMinor: (j['expectedMinor'] as num).toInt(),
    countedMinor: (j['countedMinor'] as num?)?.toInt(),
    differenceMinor: (j['differenceMinor'] as num?)?.toInt(),
    note: j['note'] as String?,
  );

  final String currency;
  final int openingMinor;
  final int expectedMinor;
  final int? countedMinor;
  final int? differenceMinor;
  final String? note;
}
