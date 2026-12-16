import 'package:flutter/widgets.dart';

/// Settings → Software updates (automatic update of the store server computer).
class UpdateStrings {
  const UpdateStrings._(this.isArabic);

  final bool isArabic;

  static UpdateStrings of(BuildContext context) =>
      UpdateStrings._(Localizations.localeOf(context).languageCode == 'ar');

  String _t(String en, String ar) => isArabic ? ar : en;

  String get title => _t('Software updates', 'تحديثات البرنامج');
  String get refresh => _t('Refresh', 'تحديث');
  String get currentVersion => _t('Installed version', 'الإصدار المثبّت');
  String versionLine(String version, int? build, String commit) => _t(
    'ClixSell $version (build ${build ?? '-'}) · $commit',
    'ClixSell $version (البناء ${build ?? '-'}) · $commit',
  );
  String get devRun => _t(
    'Running from the sources (development): no release information.',
    'يعمل من الكود المصدري (تطوير): لا توجد معلومات إصدار.',
  );
  String schemaLine(String schema) => _t('Database schema $schema', 'مخطط قاعدة البيانات $schema');
  String lastUpdate(String from, String when, bool auto) => _t(
    'Last update: from $from on $when${auto ? ' (automatic)' : ''}',
    'آخر تحديث: من $from في $when${auto ? ' (تلقائي)' : ''}',
  );

  String get cannotRead => _t('Update status unavailable', 'حالة التحديث غير متاحة');
  String get cannotReadDetail => _t(
    'The store server did not answer. If an update is being installed, the server restarts and this page '
        'refreshes by itself.',
    'لم يُجب خادم المتجر. إذا كان تحديث قيد التثبيت فالخادم يُعاد تشغيله وتتحدّث هذه الصفحة وحدها.',
  );
  String get restarting => _t('Store server restarting', 'خادم المتجر يُعاد تشغيله');
  String get restartingDetail => _t(
    'The update is being installed: the server was stopped safely and is starting the new version. '
        'Nothing is lost; this page refreshes by itself.',
    'التحديث قيد التثبيت: أُوقف الخادم بأمان ويجري تشغيل الإصدار الجديد. لا يضيع شيء، وتتحدّث هذه الصفحة وحدها.',
  );

  String get noReport => _t('No report from the updater', 'لا تقرير من خدمة التحديث');
  String get noReportDetail => _t(
    'The updater service on the store server computer has not reported to this server yet (an older '
        'updater does not report). Its log: ProgramData\\ClixSell\\updates\\updater.log.',
    'لم ترسل خدمة التحديث على جهاز خادم المتجر أي تقرير لهذا الخادم بعد (الخدمة الأقدم لا ترسل تقارير). '
        'سجلها: ProgramData\\ClixSell\\updates\\updater.log.',
  );
  String get notLive => _t(
    'Last report is older than two minutes: the updater service may be stopped.',
    'آخر تقرير أقدم من دقيقتين: قد تكون خدمة التحديث متوقفة.',
  );

  String stateLabel(String key) => switch (key) {
    'idle' => _t('Waiting', 'بالانتظار'),
    'disabled' => _t('Automatic updates off', 'التحديث التلقائي متوقف'),
    'checking' => _t('Checking for updates', 'جارٍ البحث عن تحديث'),
    'upToDate' => _t('Up to date', 'محدّث'),
    'available' => _t('Update available', 'يوجد تحديث'),
    'downloading' => _t('Downloading', 'جارٍ التنزيل'),
    'verifying' => _t('Verifying', 'جارٍ التحقق'),
    'waitingForSafeTime' => _t('Waiting for a safe moment', 'بانتظار وقت آمن'),
    'postponed' => _t('Postponed', 'مؤجّل'),
    'installing' => _t('Installing', 'جارٍ التثبيت'),
    'installed' => _t('Update installed', 'تم تثبيت التحديث'),
    'rolledBack' => _t('Update failed, previous version restored', 'فشل التحديث وأُعيد الإصدار السابق'),
    'aborted' => _t('Update not installed', 'لم يُثبَّت التحديث'),
    'rejected' => _t('Update refused (security check)', 'رُفض التحديث (فحص أمان)'),
    'needsAttention' => _t('Needs an administrator', 'يحتاج إلى مسؤول'),
    'busy' => _t('Busy', 'مشغول'),
    'error' => _t('Update error', 'خطأ في التحديث'),
    'repaired' => _t('Interrupted update repaired', 'أُصلح تحديث منقطع'),
    'resolved' => _t('Resolved', 'تمت المعالجة'),
    _ => _t('Unknown state', 'حالة غير معروفة'),
  };

  String stateExplain(String key) => switch (key) {
    'disabled' => _t(
      'This computer accepts only updates signed by an approved key, and none is set up for its update '
          'channel, so it does not look for updates (by design, nothing is downloaded).',
      'هذا الجهاز يقبل فقط تحديثات موقّعة بمفتاح معتمد، ولا يوجد مفتاح مُعدّ لقناته، لذلك لا يبحث عن تحديثات '
          '(مقصود: لا يُنزَّل شيء).',
    ),
    'waitingForSafeTime' => _t(
      'The update waits until no cash shift is open, no sale is being saved and the store has been quiet '
          'for a while. Sales are never interrupted.',
      'ينتظر التحديث حتى لا تكون أي وردية نقدية مفتوحة، ولا عملية بيع قيد الحفظ، وأن يهدأ المتجر لفترة. '
          'لا يُقاطَع البيع أبداً.',
    ),
    'installing' => _t(
      'The server is stopped safely, the database is backed up and verified, then the new version starts.',
      'يُوقَف الخادم بأمان، وتُنسخ قاعدة البيانات احتياطياً ويُتحقق منها، ثم يبدأ الإصدار الجديد.',
    ),
    'rolledBack' => _t(
      'The new version did not start correctly, so the previous version was started again automatically. '
          'Store data is unchanged and that version will not be retried.',
      'لم يبدأ الإصدار الجديد بشكل صحيح، فأُعيد تشغيل الإصدار السابق تلقائياً. بيانات المتجر لم تتغير ولن '
          'تُعاد محاولة ذلك الإصدار.',
    ),
    'rejected' => _t(
      'The offered update failed a security check (signature, version or integrity) and was not installed.',
      'فشل التحديث المعروض في فحص أمان (التوقيع أو الإصدار أو السلامة) ولم يُثبَّت.',
    ),
    'needsAttention' => _t(
      'An update that changed the database did not start. The server is held for safety; an administrator '
          'must resolve it (see docs/AUTO_UPDATE.md).',
      'تحديث غيّر قاعدة البيانات لم يبدأ. الخادم موقوف للسلامة، ويجب أن يعالجه مسؤول (docs/AUTO_UPDATE.md).',
    ),
    _ => '',
  };

  String target(String from, String to, int? build) => _t(
    '$from → $to${build == null ? '' : ' (build $build)'}',
    'من $from إلى $to${build == null ? '' : ' (البناء $build)'}',
  );
  String downloaded(String done, String total, int percent) =>
      _t('$done of $total ($percent%)', '$done من $total ($percent%)');
  String nextCheck(String when) => _t('Next check: $when', 'الفحص التالي: $when');
  String updaterDetail(String d) => _t('Updater: $d', 'خدمة التحديث: $d');
  String reportedAgo(int s) => _t('reported $s s ago', 'آخر تقرير قبل $s ث');
  String channel(String env) =>
      env == 'test' ? _t('TEST channel', 'قناة اختبار (TEST)') : _t('Production channel', 'قناة الإنتاج');
  String postponedUntil(String when, String? by) => _t(
    'Postponed until $when${by == null ? '' : ' by $by'}',
    'مؤجّل حتى $when${by == null ? '' : ' بواسطة $by'}',
  );
  String get checkRequested => _t(
    'Check requested: the updater starts it within about 30 seconds.',
    'طُلب الفحص: تبدأه خدمة التحديث خلال 30 ثانية تقريباً.',
  );

  String get checkNow => _t('Check for updates', 'البحث عن تحديثات');
  String get postpone => _t('Postpone 24 hours', 'تأجيل 24 ساعة');
  String get resume => _t('Allow updates now', 'السماح بالتحديث الآن');
  String get actionFailed => _t('The store server refused or did not answer.', 'رفض خادم المتجر أو لم يُجب.');
  String get safetyNote => _t(
    'Checking never skips a safety check: only signed, newer releases install, and only when no shift is open.',
    'البحث لا يتجاوز أي فحص أمان: لا يُثبَّت إلا إصدار موقّع وأحدث، وفقط عندما لا تكون أي وردية مفتوحة.',
  );
  String get holdWarning => _t(
    'The store server is ON HOLD after a failed update: an administrator must resolve it.',
    'خادم المتجر موقوف بعد تحديث فاشل: يجب أن يعالجه مسؤول.',
  );
}
