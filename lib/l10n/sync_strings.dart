import 'package:flutter/widgets.dart';

/// Central synchronization status texts (Offline & Sync Phase 2/3).
class SyncStrings {
  const SyncStrings._(this.isArabic);

  final bool isArabic;

  static SyncStrings of(BuildContext context) =>
      SyncStrings._(Localizations.localeOf(context).languageCode == 'ar');

  String _t(String en, String ar) => isArabic ? ar : en;

  String get title => _t('Central synchronization', 'المزامنة المركزية');
  String get refresh => _t('Refresh', 'تحديث');
  String get notConfigured => _t('Not set up', 'غير مُعدّة');
  String notConfiguredDetail(int n) => _t(
    'No central server is set up. Everything is saved safely on this store server; '
        '$n ${n == 1 ? 'record is' : 'records are'} kept ready to send once synchronization is set up.',
    'لا يوجد خادم مركزي مُعدّ. كل شيء محفوظ بأمان على خادم المتجر هذا؛ '
        '$n سجلاً جاهزاً للإرسال عند إعداد المزامنة.',
  );
  String get synced => _t('Synchronized', 'متزامن');
  String get syncedDetail => _t(
    'The central server has confirmed every record.',
    'أكّد الخادم المركزي استلام كل السجلات.',
  );
  String get pending => _t('Waiting to send', 'بانتظار الإرسال');
  String pendingDetail(int n) => _t(
    '$n ${n == 1 ? 'record is' : 'records are'} waiting for the central server\'s confirmation.',
    '$n سجلاً بانتظار تأكيد الخادم المركزي.',
  );
  String get error =>
      _t('Cannot reach the central server', 'تعذّر الوصول إلى الخادم المركزي');
  String errorDetail(int n, String code) => _t(
    'Sales continue normally on this store server. $n ${n == 1 ? 'record waits' : 'records wait'}; '
        'the server keeps retrying (last error: $code).',
    'البيع مستمر بشكل طبيعي على خادم المتجر. $n سجلاً بالانتظار؛ والخادم يعيد المحاولة (آخر خطأ: $code).',
  );
  String get blocked => _t('Stopped at a record', 'متوقفة عند سجل');
  String blockedDetail(bool own) => own
      ? _t(
          'The central server stopped at a record of this store and will not skip it. '
              'Nothing is lost; the System Admin must resolve it.',
          'توقّف الخادم المركزي عند سجل من هذا المتجر ولن يتجاوزه. لم يُفقد شيء؛ يجب أن يعالجه مدير النظام.',
        )
      : _t(
          'Synchronization of this installation stopped at a record of another store. '
              'Your records are kept safely and wait; the System Admin must resolve it.',
          'توقّفت مزامنة هذا التثبيت عند سجل من متجر آخر. سجلاتك محفوظة بأمان وبالانتظار؛ يجب أن يعالجه مدير النظام.',
        );
  String get quarantined => _t('Needs review', 'يحتاج مراجعة');
  String quarantinedDetail(int n) => _t(
    '$n ${n == 1 ? 'record was' : 'records were'} held back by the central server for review. '
        'They were not applied; the System Admin must review them.',
    'احتجز الخادم المركزي $n سجلاً للمراجعة ولم يطبّقها؛ يجب أن يراجعها مدير النظام.',
  );
  String get cannotRead => _t('Status unavailable', 'الحالة غير متاحة');
  String get cannotReadDetail => _t(
    'The synchronization status could not be read from the store server.',
    'تعذّرت قراءة حالة المزامنة من خادم المتجر.',
  );
  String counts(int pending, int sent, int acked) => _t(
    'Waiting $pending · Sent $sent · Confirmed $acked',
    'بالانتظار $pending · مُرسلة $sent · مؤكّدة $acked',
  );
  String lastSuccess(String at) =>
      _t('Last confirmation: $at', 'آخر تأكيد: $at');
}
