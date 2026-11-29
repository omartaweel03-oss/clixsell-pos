import 'package:flutter/widgets.dart';

/// Multi-currency cash texts (V10): foreign cash at checkout, per-currency shifts, rates, policies and report.
class FxStrings {
  const FxStrings._(this.isArabic);

  final bool isArabic;

  static FxStrings of(BuildContext context) =>
      FxStrings._(Localizations.localeOf(context).languageCode == 'ar');

  static FxStrings forLanguage({required bool arabic}) => FxStrings._(arabic);

  String _t(String en, String ar) => isArabic ? ar : en;

  String currencyName(String c) => switch (c) {
    'ILS' => _t('Shekel (ILS)', 'شيكل (ILS)'),
    'USD' => _t('US dollar (USD)', 'دولار أمريكي (USD)'),
    'EUR' => _t('Euro (EUR)', 'يورو (EUR)'),
    'JOD' => _t('Jordanian dinar (JOD)', 'دينار أردني (JOD)'),
    _ => c,
  };

  // ── checkout ──
  String get paidWith => _t('Cash currency', 'عملة النقد');
  String get changeInIls => _t('Change is always given in ILS.', 'الباقي يُعطى دائماً بالشيكل.');
  String rateLine(String c, String rate) => _t('1 $c = $rate ILS', '1 $c = $rate شيكل');
  String get manualRate => _t('Manual rate (Store Admin)', 'سعر يدوي (مدير المتجر)');
  String get autoRate => _t('From the published reference rate and the store policy', 'من السعر المرجعي المنشور وسياسة المتجر');
  String rateDate(String d) => _t('Rate for $d', 'سعر يوم $d');
  String publishedOn(String d, int age) =>
      _t('Published $d ($age day(s) old)', 'منشور $d (منذ $age يوم)');
  String amountIn(String c) => _t('Amount received ($c)', 'المبلغ المستلم ($c)');
  String get convertedIls => _t('Value in ILS', 'القيمة بالشيكل');
  String get changeIls => _t('Change (ILS)', 'الباقي (شيكل)');
  String get stillToPayIls => _t('Still to pay (ILS)', 'المتبقي (شيكل)');
  String changeNotPayable(String unit) => _t(
    'This change cannot be paid with ILS coins (smallest unit $unit). Nothing is rounded: take another amount or pay in ILS.',
    'لا يمكن دفع هذا الباقي بعملات الشيكل (أصغر وحدة $unit). لا تقريب: خذ مبلغاً آخر أو ادفع بالشيكل.',
  );
  String get noForeignRates => _t('No foreign currency is available today.', 'لا تتوفر عملة أجنبية اليوم.');
  String unavailable(String c, String? reason) => '$c: ${reasonText(reason)}';
  String reasonText(String? r) => switch (r) {
    'NO_PUBLISHED_RATE' => _t('no published reference rate yet', 'لا يوجد سعر مرجعي منشور بعد'),
    'PUBLISHED_RATE_TOO_OLD' => _t('the published rate is too old', 'السعر المنشور قديم جداً'),
    'MANUAL_RATE_REQUIRED' => _t("the Store Admin has not entered today's rate", 'لم يُدخل مدير المتجر سعر اليوم'),
    'NOT_ACCEPTED' => _t('not accepted', 'غير مقبولة'),
    _ => r ?? '',
  };

  // ── receipt ──
  String paidIn(String c) => _t('Paid in $c', 'دُفع بـ $c');
  String get rate => _t('Rate', 'السعر');

  // ── shifts ──
  String get foreignOpening => _t('Foreign cash in the drawer (optional)', 'نقد أجنبي في الدرج (اختياري)');
  String countedIn(String c) => _t('Counted $c', '$c المعدود');
  String expectedIn(String c) => _t('Expected $c', '$c المتوقع');
  String get addCurrency => _t('Add a currency', 'إضافة عملة');
  String get addCurrencyNote => _t(
    'Count the cash of this currency now in the drawer (0 if none). Allowed only before any activity in it.',
    'عُدّ نقد هذه العملة الموجود الآن في الدرج (0 إن لم يوجد). مسموح فقط قبل أي حركة عليها.',
  );
  String get foreignChangePaid => _t('ILS change for foreign cash', 'باقي بالشيكل لمبيعات بعملة أجنبية');

  // ── Store Admin: rates and policies ──
  String get title => _t('Foreign currencies', 'العملات الأجنبية');
  String get subtitle => _t(
    'USD, EUR and JOD cash; ILS stays the accounting currency.',
    'نقد بالدولار واليورو والدينار؛ يبقى الشيكل عملة المحاسبة.',
  );
  String get acceptCash => _t('Accept as cash', 'قبول كنقد');
  String get mode => _t('Daily rate', 'سعر اليوم');
  String get modeAuto => _t('Published rate minus margin', 'السعر المنشور ناقص الهامش');
  String get modeManual => _t('Entered manually every day', 'يُدخل يدوياً كل يوم');
  String get margin => _t('Margin (%)', 'الهامش (%)');
  String get maxAge => _t('Maximum rate age (days)', 'أقصى عمر للسعر (أيام)');
  String get enterRate => _t("Enter today's rate", 'إدخال سعر اليوم');
  String get rateField => _t('ILS for 1 unit', 'شيكل لكل وحدة');
  String get reason => _t('Reason', 'السبب');
  String get confirmDeviation => _t('Use this rate anyway', 'استخدام هذا السعر رغم ذلك');
  String get withdraw => _t('Withdraw', 'سحب');
  String get history => _t('Rate history', 'سجل الأسعار');
  String get today => _t('Today', 'اليوم');
  String get save => _t('Save', 'حفظ');
  String get changeUnit => _t('Smallest ILS coin for change', 'أصغر عملة شيكل للباقي');
  String get providerNote => _t(
    'Published reference rates: Bank of Israel representative rates, fetched by the store server only when the System Admin enables it. Without them, enter a manual rate each day.',
    'الأسعار المرجعية المنشورة: السعر اليمثّل لبنك إسرائيل، يجلبه خادم المتجر فقط عندما يفعّله مدير النظام. بدونها أدخل سعراً يدوياً كل يوم.',
  );

  // ── report ──
  String get report => _t('Foreign cash', 'النقد الأجنبي');
  String get sales => _t('Sales', 'المبيعات');
  String get received => _t('Received', 'المستلم');
  String get revenueIls => _t('Revenue (ILS)', 'الإيراد (شيكل)');
  String get refundedIls => _t('Refunded (ILS)', 'المرتجع (شيكل)');
  String get countedDifference => _t('Counted difference', 'فرق العدّ');
  String get noForeignSales => _t('No foreign cash in this period.', 'لا يوجد نقد أجنبي في هذه الفترة.');

  String? forCode(String? code) => switch (code) {
    'RATE_CHANGED' => _t(
      'The exchange rate changed. Check the new amount with the customer and confirm again.',
      'تغيّر سعر الصرف. راجع المبلغ الجديد مع الزبون وأكّد مرة أخرى.',
    ),
    'RATE_UNAVAILABLE' => _t('No rate can be used for this currency today.', 'لا يوجد سعر صالح لهذه العملة اليوم.'),
    'CHANGE_UNAVAILABLE' => _t(
      'The drawer does not have enough ILS for the change.',
      'لا يوجد في الدرج شيكل كافٍ للباقي.',
    ),
    'CHANGE_NOT_PAYABLE' => _t(
      'This change cannot be paid with ILS coins. Take another amount or pay in ILS.',
      'لا يمكن دفع هذا الباقي بعملات الشيكل. خذ مبلغاً آخر أو ادفع بالشيكل.',
    ),
    'SHIFT_CURRENCY_NOT_INITIALIZED' => _t(
      'Add this currency to your shift first (count it in the drawer).',
      'أضف هذه العملة إلى ورديتك أولاً (عُدّها في الدرج).',
    ),
    'SHIFT_CURRENCY_EXISTS' => _t('This currency is already in the shift.', 'هذه العملة موجودة في الوردية.'),
    'SHIFT_CURRENCY_NOT_ALLOWED' => _t(
      'This currency can no longer be added to this shift.',
      'لا يمكن إضافة هذه العملة إلى هذه الوردية الآن.',
    ),
    'SHIFT_CURRENCY_NOT_COUNTED' => _t('Count every currency of the shift.', 'عُدّ كل عملات الوردية.'),
    'CURRENCY_NOT_ACCEPTED' => _t('This currency is not accepted by the store.', 'هذه العملة غير مقبولة في المتجر.'),
    'RATE_DEVIATION_CONFIRM' => _t(
      'This rate is far from the published reference rate. Confirm to use it.',
      'هذا السعر بعيد عن السعر المرجعي المنشور. أكّد لاستخدامه.',
    ),
    'STALE_POLICY' => _t('The policy was changed meanwhile; reload it.', 'تغيّرت السياسة في هذه الأثناء؛ أعد تحميلها.'),
    'CASH_OUT_TOO_LARGE' => _t('The drawer does not hold that much of this currency.', 'لا يحتوي الدرج هذا المبلغ من هذه العملة.'),
    _ => null,
  };
}
