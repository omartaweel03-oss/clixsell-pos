import 'package:flutter/widgets.dart';

/// Arabic / English text of the Mobile ↔ Desktop POS link (desktop dialog and the Android companion).
class PosLinkStrings {
  const PosLinkStrings._(this.isArabic);

  final bool isArabic;

  static PosLinkStrings of(BuildContext context) =>
      PosLinkStrings._(Localizations.localeOf(context).languageCode == 'ar');

  String _t(String en, String ar) => isArabic ? ar : en;

  /// Keeps a value (address, name) in its own direction inside the other language.
  String iso(String v) => '\u2068$v\u2069';

  // ── Desktop ──────────────────────────────────────────────────────────────
  String get connectMobile => _t('Connect Mobile Device', 'ربط جهاز الجوال');
  String get phoneConnected => _t('Phone connected', 'الجوال متصل');
  String get waitingForPhone => _t('Waiting for the phone…', 'بانتظار الجوال…');
  String get disconnect => _t('Disconnect', 'قطع الاتصال');
  String get close => _t('Close', 'إغلاق');
  String get newCode => _t('Show a new code', 'عرض رمز جديد');
  String get dialogBody => _t(
    'On the phone, sign in with the SAME account as this POS, tap "Connect to Desktop POS" and scan this code.',
    'على الجوال، سجّل الدخول بنفس حساب نقطة البيع هذه، ثم اضغط "الربط مع نقطة البيع" وامسح هذا الرمز.',
  );
  String expiresIn(int seconds) => _t('Code valid for $seconds s', 'الرمز صالح لمدة $seconds ثانية');
  String get codeExpired => _t('The code expired. Show a new one.', 'انتهت صلاحية الرمز. اعرض رمزاً جديداً.');
  String get noTokenNote => _t(
    'The code is single use and holds no password or login token.',
    'الرمز يُستخدم مرة واحدة ولا يحتوي على كلمة مرور أو رمز دخول.',
  );
  String get serverAddressTitle => _t('Server address for the phone', 'عنوان الخادم للجوال');
  String get connectedBody => _t(
    'Products confirmed on the phone are added to the invoice open on this screen.',
    'المنتجات المؤكدة على الجوال تُضاف إلى الفاتورة المفتوحة على هذه الشاشة.',
  );
  String get serverUnreachable => _t('The server cannot be reached; retrying…', 'لا يمكن الوصول إلى الخادم؛ إعادة المحاولة…');
  String startFailed(String why) => _t('Could not create a code: $why', 'تعذّر إنشاء الرمز: $why');
  String fromPhoneAdded(String name, int q) => _t('From phone: $name × $q added', 'من الجوال: أُضيف $name × $q');
  String fromPhoneRefused(String name, String why) =>
      _t('From phone: $name not added ($why)', 'من الجوال: لم يُضف $name ($why)');

  String closeReason(String? r) => switch (r) {
    'EXPIRED' => _t('the code expired', 'انتهت صلاحية الرمز'),
    'LOGGED_OUT' => _t('signed out', 'تم تسجيل الخروج'),
    'PHONE_DISCONNECTED' => _t('the phone disconnected', 'قطع الجوال الاتصال'),
    'DESKTOP_DISCONNECTED' => _t('the desktop disconnected', 'قطعت نقطة البيع الاتصال'),
    'DESKTOP_GONE' => _t('the desktop stopped answering', 'توقفت نقطة البيع عن الاستجابة'),
    'PHONE_GONE' => _t('the phone was idle too long', 'الجوال غير نشط لمدة طويلة'),
    'SESSION_ENDED' => _t('a login session ended', 'انتهت جلسة دخول'),
    'SERVER_RESTARTED' => _t('the server restarted', 'أُعيد تشغيل الخادم'),
    'TOO_MANY_ATTEMPTS' => _t('too many wrong attempts', 'محاولات خاطئة كثيرة'),
    'REPLACED' => _t('replaced by a newer connection', 'استُبدل باتصال أحدث'),
    _ => _t('the connection ended', 'انتهى الاتصال'),
  };

  String connectionEnded(String? r) => _t('Connection ended: ${closeReason(r)}', 'انتهى الاتصال: ${closeReason(r)}');

  /// Why a product was not added (desktop and phone).
  String outcome(String? o) => switch (o) {
    'ADDED' => _t('added', 'أُضيف'),
    'STOCK_LIMIT' => _t('not enough stock', 'المخزون غير كافٍ'),
    'OUT_OF_STOCK' => _t('out of stock', 'نفد من المخزون'),
    'STALE_CART' => _t('the invoice on the desktop changed', 'تغيّرت الفاتورة على نقطة البيع'),
    'CART_BUSY' => _t('the desktop is taking a payment', 'نقطة البيع تستلم دفعة'),
    'NOT_FOUND' => _t('product not found', 'المنتج غير موجود'),
    'PACKAGE_INVALID' => _t('package not sold', 'العبوة غير متاحة للبيع'),
    _ => _t('unknown result', 'نتيجة غير معروفة'),
  };

  // ── Mobile app ───────────────────────────────────────────────────────────
  String get appTitle => 'ClixSell';
  String get companionSubtitle => _t('Mobile companion for the desktop POS', 'تطبيق مرافق لنقطة البيع المكتبية');
  String get demoBuildBadge => _t('TEST BUILD — DEMO', 'نسخة تجريبية — للعرض');

  // server setup
  String get serverTitle => _t('Connect to the store server', 'الاتصال بخادم المتجر');
  String get serverBody => _t(
    'Enter the address shown on the desktop POS (Connect Mobile Device). The phone and the computer must be on the same private network.',
    'أدخل العنوان الظاهر على نقطة البيع المكتبية (ربط جهاز الجوال). يجب أن يكون الجوال والكمبيوتر على نفس الشبكة الخاصة.',
  );
  String get serverAddress => _t('Server address', 'عنوان الخادم');
  String get serverHint => 'http://192.168.1.20:8080/api';
  String get testConnection => _t('Test connection', 'اختبار الاتصال');
  String get saveAndContinue => _t('Save and continue', 'حفظ ومتابعة');
  String get testing => _t('Testing…', 'جاري الاختبار…');
  String get serverOk => _t('Server is ready', 'الخادم جاهز');
  String get serverStarting => _t('The server is starting; wait a moment…', 'الخادم قيد التشغيل؛ انتظر قليلاً…');
  String get serverUnreachableMobile => _t(
    'Cannot reach the server. Check the address, that both devices are on the same network, and that the computer allows the connection.',
    'تعذّر الوصول إلى الخادم. تأكد من العنوان، ومن أن الجهازين على نفس الشبكة، ومن أن الكمبيوتر يسمح بالاتصال.',
  );
  String get serverNotClixSell => _t('This address does not answer like a ClixSell server.', 'هذا العنوان لا يستجيب كخادم ClixSell.');
  String get addressInvalid => _t(
    'Enter an address like http://192.168.1.20:8080/api',
    'أدخل عنواناً مثل http://192.168.1.20:8080/api',
  );
  String get httpsRequired => _t(
    'This build accepts HTTPS addresses only.',
    'هذه النسخة تقبل عناوين HTTPS فقط.',
  );
  String get httpLocalOnly => _t(
    'Plain HTTP is allowed only for private network addresses (demo build).',
    'يُسمح بـ HTTP العادي فقط لعناوين الشبكة الخاصة (نسخة العرض).',
  );
  String get changeServer => _t('Change server', 'تغيير الخادم');

  // login
  String get signIn => _t('Sign in', 'تسجيل الدخول');
  String get username => _t('Username', 'اسم المستخدم');
  String get password => _t('Password', 'كلمة المرور');
  String get signingIn => _t('Signing in…', 'جاري تسجيل الدخول…');
  String get wrongLogin => _t('Wrong username or password', 'اسم المستخدم أو كلمة المرور غير صحيحة');
  String get accountLocked => _t('Too many attempts. Try again later.', 'محاولات كثيرة. حاول لاحقاً.');
  String get systemAdminNotAllowed => _t(
    'The System Admin account cannot use the mobile app. Sign in with a store account.',
    'لا يمكن لحساب مدير النظام استخدام تطبيق الجوال. سجّل الدخول بحساب متجر.',
  );
  String get sessionExpired => _t('Your session ended. Sign in again.', 'انتهت الجلسة. سجّل الدخول من جديد.');

  // home
  String hello(String name) => _t('Hello, $name', 'مرحباً، $name');
  String storeLabel(String store) => _t('Store: $store', 'المتجر: $store');
  String get scanBarcode => _t('Scan Barcode', 'مسح الباركود');
  String get identifyByPhoto => _t('Identify by Photo', 'التعرف بالصورة');
  String get connectToDesktop => _t('Connect to Desktop POS', 'الربط مع نقطة البيع');
  String get myProductRequests => _t('My Product Requests', 'طلبات المنتجات');
  String get settings => _t('Settings', 'الإعدادات');
  String get logout => _t('Log out', 'تسجيل الخروج');
  String get notAvailableYet => _t('Not available yet', 'غير متاح بعد');
  String get notAvailableBody => _t(
    'This feature is planned for a later phase and is not part of this build.',
    'هذه الميزة مخططة لمرحلة لاحقة وليست جزءاً من هذه النسخة.',
  );
  String get notPaired => _t('Not connected to a desktop POS', 'غير مرتبط بنقطة بيع');
  String pairedWith(String name) => _t('Connected to the POS of $name', 'مرتبط بنقطة بيع $name');
  String get desktopOffline => _t('The desktop POS is not answering', 'نقطة البيع لا تستجيب');
  String get desktopBusy => _t('The desktop is taking a payment', 'نقطة البيع تستلم دفعة الآن');
  String get desktopReady => _t('Ready to receive products', 'جاهزة لاستقبال المنتجات');
  String get serverOffline => _t('No connection to the server — retrying', 'لا يوجد اتصال بالخادم — إعادة المحاولة');

  // pairing
  String get pairTitle => _t('Connect to Desktop POS', 'الربط مع نقطة البيع');
  String get pairHint => _t(
    'On the desktop POS, open "Connect Mobile Device" and scan the code shown there.',
    'على نقطة البيع افتح "ربط جهاز الجوال" وامسح الرمز الظاهر هناك.',
  );
  String get pairing => _t('Connecting…', 'جاري الربط…');
  String get notAPairingCode => _t('This is not a ClixSell connection code.', 'هذا ليس رمز ربط ClixSell.');
  String pairError(String? code) => switch (code) {
    'PAIRING_EXPIRED' => _t('The code expired. Show a new code on the desktop.', 'انتهت صلاحية الرمز. اعرض رمزاً جديداً على نقطة البيع.'),
    'PAIRING_USED' => _t('This code was already used. Show a new one.', 'هذا الرمز استُخدم من قبل. اعرض رمزاً جديداً.'),
    'PAIRING_INVALID' || 'PAIRING_NOT_FOUND' => _t('This code is not valid for your store.', 'هذا الرمز غير صالح لمتجرك.'),
    'DIFFERENT_ACCOUNT' => _t(
      'Sign in on the phone with the same account as the desktop POS.',
      'سجّل الدخول على الجوال بنفس حساب نقطة البيع.',
    ),
    'SAME_SESSION' => _t('Sign in on the phone separately.', 'سجّل الدخول على الجوال بشكل منفصل.'),
    _ => _t('Could not connect. Try again.', 'تعذّر الربط. حاول مرة أخرى.'),
  };
  String get disconnectFromDesktop => _t('Disconnect from desktop', 'قطع الربط مع نقطة البيع');
  String get pairAgain => _t('Connect again', 'الربط من جديد');
  String get mustPairFirst => _t('Connect to the desktop POS first.', 'اربط الجوال بنقطة البيع أولاً.');

  // scanning
  String get scanTitle => _t('Scan Barcode', 'مسح الباركود');
  String get scanHint => _t('Point the camera at the product barcode', 'وجّه الكاميرا نحو باركود المنتج');
  String get flash => _t('Flash', 'الفلاش');
  String get lookingUp => _t('Searching the store inventory…', 'جاري البحث في مخزون المتجر…');
  String notFound(String code) => _t('No product with barcode ${iso(code)} in your store.', 'لا يوجد منتج بالباركود ${iso(code)} في متجرك.');
  String invalidBarcode(String code) =>
      _t('${iso(code)} is not a product barcode (8–14 digits).', '${iso(code)} ليس باركود منتج (8–14 رقماً).');
  String get scanAgain => _t('Scan again', 'مسح مرة أخرى');
  String get cameraDenied => _t(
    'Camera permission is off. Allow it in the phone settings to scan.',
    'إذن الكاميرا مغلق. اسمح به من إعدادات الجوال للمسح.',
  );
  String get cameraUnavailable => _t('No camera is available on this device.', 'لا توجد كاميرا متاحة على هذا الجهاز.');
  String get cameraError => _t('The camera could not start.', 'تعذّر تشغيل الكاميرا.');
  String get retry => _t('Try again', 'إعادة المحاولة');
  String get openSettings => _t('Open settings', 'فتح الإعدادات');
  String get manualEntry => _t('Type the barcode', 'إدخال الباركود يدوياً');
  String get barcode => _t('Barcode', 'الباركود');
  String get search => _t('Search', 'بحث');

  // confirmation
  String get confirmTitle => _t('Confirm product', 'تأكيد المنتج');
  String get price => _t('Price', 'السعر');
  String get inStock => _t('In stock', 'في المخزون');
  String get quantity => _t('Quantity', 'الكمية');
  String get pieces => _t('Pieces', 'قطع');
  String get sendToDesktop => _t('Send to desktop invoice', 'إرسال إلى فاتورة نقطة البيع');
  String get sendToNewInvoice => _t('Send to the new invoice', 'إرسال إلى الفاتورة الجديدة');
  String get sending => _t('Sending…', 'جاري الإرسال…');
  String get waitingForDesktop => _t('Waiting for the desktop…', 'بانتظار نقطة البيع…');
  String addedToInvoice(String name, int q) =>
      _t('$name × $q was added to the desktop invoice.', 'أُضيف $name × $q إلى فاتورة نقطة البيع.');
  String notAdded(String why) => _t('Not added: $why', 'لم يُضف: $why');
  String get unconfirmed => _t(
    'The desktop has not confirmed yet. Check the desktop screen before sending again.',
    'لم تؤكد نقطة البيع بعد. تحقّق من شاشة نقطة البيع قبل الإرسال مرة أخرى.',
  );
  String get lostConnectionCheckDesktop => _t(
    'The connection ended. Check the desktop screen to see whether the product was added before sending it again.',
    'انتهى الاتصال. تحقّق من شاشة نقطة البيع لمعرفة إن كان المنتج قد أُضيف قبل إرساله مرة أخرى.',
  );
  String sendError(String? code) => switch (code) {
    'STALE_CART' => _t('The desktop invoice changed. Nothing was added; send again for the new invoice.',
        'تغيّرت فاتورة نقطة البيع. لم يُضف شيء؛ أرسل مرة أخرى للفاتورة الجديدة.'),
    'CART_BUSY' => _t('The desktop is taking a payment. Try again after it.', 'نقطة البيع تستلم دفعة. حاول بعد انتهائها.'),
    'DESKTOP_OFFLINE' => _t('The desktop POS is not answering.', 'نقطة البيع لا تستجيب.'),
    'OUT_OF_STOCK' => _t('This product is out of stock.', 'هذا المنتج نفد من المخزون.'),
    'PRODUCT_NOT_FOUND' => _t('This product is not in your store.', 'هذا المنتج غير موجود في متجرك.'),
    'QUEUE_FULL' => _t('Too many products are waiting. Wait a moment.', 'منتجات كثيرة بالانتظار. انتظر قليلاً.'),
    'LINK_CLOSED' || 'PAIRING_NOT_FOUND' => _t('The connection to the desktop ended. Connect again.',
        'انتهى الربط مع نقطة البيع. اربط من جديد.'),
    _ => _t('Could not send. Try again.', 'تعذّر الإرسال. حاول مرة أخرى.'),
  };
  String get done => _t('Done', 'تم');
  String get scanNext => _t('Scan next product', 'مسح المنتج التالي');

  // settings
  String get language => _t('Language', 'اللغة');
  String get server => _t('Server', 'الخادم');
  String get account => _t('Account', 'الحساب');
  String get buildInfo => _t('Build', 'النسخة');
}
