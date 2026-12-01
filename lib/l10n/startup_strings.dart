import 'package:flutter/widgets.dart';

/// Texts of the desktop start screen (P-A1: connecting to / starting the store server).
class StartupStrings {
  const StartupStrings._(this.isArabic);

  final bool isArabic;

  static StartupStrings of(BuildContext context) =>
      StartupStrings._(Localizations.localeOf(context).languageCode == 'ar');

  String _t(String en, String ar) => isArabic ? ar : en;

  String get checking =>
      _t('Connecting to the store server…', 'جارٍ الاتصال بخادم المتجر…');
  String get starting => _t(
    'Starting the store server… This can take up to a minute.',
    'جارٍ تشغيل خادم المتجر… قد يستغرق ذلك حتى دقيقة.',
  );
  String get retry => _t('Try again', 'إعادة المحاولة');
  String get address => _t('Server address', 'عنوان الخادم');
  String get settingsFile => _t('Settings file', 'ملف الإعدادات');
  String get lookedIn =>
      _t('Looked for the settings file in', 'بحثتُ عن ملف الإعدادات في');
  String get details => _t('Details', 'التفاصيل');
  String get logFile => _t('Server log', 'سجل الخادم');

  String get configErrorTitle => _t(
    'The ClixSell settings file has a problem',
    'يوجد خطأ في ملف إعدادات ClixSell',
  );
  String get configErrorBody => _t(
    'Nothing was started. Ask the store administrator to correct the file, then try again.',
    'لم يُشغَّل أي شيء. اطلب من مسؤول المتجر تصحيح الملف، ثم أعد المحاولة.',
  );

  String get cashierUnreachableTitle => _t(
    'Cannot reach the store\'s main computer',
    'لا يمكن الوصول إلى جهاز المتجر الرئيسي',
  );
  String get cashierUnreachableBody => _t(
    'Check that the main computer is switched on, that ClixSell is running on it, and that this '
        'computer is connected to the store network. Then try again.',
    'تأكد أن الجهاز الرئيسي يعمل، وأن ClixSell يعمل عليه، وأن هذا الجهاز متصل بشبكة المتجر. ثم أعد المحاولة.',
  );

  String get serverNotRunningTitle => _t(
    'The ClixSell server is not running on this computer',
    'خادم ClixSell لا يعمل على هذا الجهاز',
  );
  String get serverNotRunningBody => _t(
    'Start the ClixSell server on this computer (or ask the store administrator), then try again.',
    'شغّل خادم ClixSell على هذا الجهاز (أو اطلب ذلك من مسؤول المتجر)، ثم أعد المحاولة.',
  );

  String get javaMissing => _t(
    'The Java runtime of ClixSell was not found',
    'لم يُعثر على بيئة Java الخاصة بـ ClixSell',
  );
  String get jarMissing => _t(
    'The ClixSell server program was not found',
    'لم يُعثر على برنامج خادم ClixSell',
  );
  String get databaseFolderMissing => _t(
    'The store database folder does not exist',
    'مجلد قاعدة بيانات المتجر غير موجود',
  );
  String get processError => _t(
    'Windows could not start the ClixSell server',
    'لم يستطع Windows تشغيل خادم ClixSell',
  );
  String get notStartedBody => _t(
    'Nothing was started. Ask the store administrator to check the ClixSell installation.',
    'لم يُشغَّل أي شيء. اطلب من مسؤول المتجر فحص تثبيت ClixSell.',
  );
  String get timeoutTitle => _t(
    'The ClixSell server did not start in time',
    'لم يبدأ خادم ClixSell في الوقت المتوقع',
  );
  String get timeoutBody => _t(
    'It may still be starting: wait a moment and try again. If it keeps failing, the server log '
        'below explains why.',
    'قد يكون ما زال يبدأ: انتظر قليلاً ثم أعد المحاولة. إن تكرر ذلك، فسجل الخادم أدناه يوضح السبب.',
  );
}
