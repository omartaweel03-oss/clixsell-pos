import 'package:flutter/widgets.dart';

/// Arabic / English text of product requests (phone: request and "My requests"; desktop: manager review).
class ProductRequestStrings {
  const ProductRequestStrings._(this.isArabic);

  final bool isArabic;

  static ProductRequestStrings of(BuildContext context) =>
      ProductRequestStrings._(
        Localizations.localeOf(context).languageCode == 'ar',
      );

  String _t(String en, String ar) => isArabic ? ar : en;

  /// Keeps product text (any language) in its own direction.
  String iso(String v) => '\u2068$v\u2069';

  // ── general ─────────────────────────────────────────────────────────────
  String get myRequests => _t('My product requests', 'طلباتي للمنتجات');
  String get requestsTitle => _t('Product requests', 'طلبات المنتجات');
  String get newRequest => _t('New product request', 'طلب منتج جديد');
  String get requestThisProduct =>
      _t('Request this product', 'اطلب إضافة هذا المنتج');
  String get noneOfThese => _t(
    'None of these — request a new product',
    'ليس أيٌّ منها — اطلب منتجاً جديداً',
  );
  String get refresh => _t('Refresh', 'تحديث');
  String get close => _t('Close', 'إغلاق');
  String get cancel => _t('Cancel', 'إلغاء');
  String get back => _t('Back', 'رجوع');
  String get retry => _t('Try again', 'إعادة المحاولة');
  String get loading => _t('Loading…', 'جارٍ التحميل…');
  String get empty => _t('No requests yet', 'لا توجد طلبات بعد');
  String get emptyFiltered => _t('No requests match', 'لا توجد طلبات مطابقة');

  String status(String s) => switch (s) {
    'PENDING' => _t('Waiting for the manager', 'بانتظار المدير'),
    'APPROVED' => _t('Approved — product added', 'تمت الموافقة — أُضيف المنتج'),
    'REJECTED' => _t('Rejected', 'مرفوض'),
    'CANCELED' => _t('Cancelled', 'ملغى'),
    _ => s,
  };

  String shortStatus(String s) => switch (s) {
    'PENDING' => _t('Pending', 'معلّق'),
    'APPROVED' => _t('Approved', 'مقبول'),
    'REJECTED' => _t('Rejected', 'مرفوض'),
    'CANCELED' => _t('Cancelled', 'ملغى'),
    _ => s,
  };

  String source(String s) => switch (s) {
    'PHOTO_AI' => _t('From a photo', 'من صورة'),
    'BARCODE_SCAN' => _t('From a barcode scan', 'من مسح باركود'),
    _ => _t('Typed by hand', 'مُدخل يدوياً'),
  };

  String event(String a) => switch (a) {
    'SUBMITTED' => _t('Sent', 'أُرسل'),
    'APPROVED' => _t('Approved', 'تمت الموافقة'),
    'REJECTED' => _t('Rejected', 'رُفض'),
    'CANCELED' => _t('Cancelled', 'أُلغي'),
    'IMAGE_PURGED' => _t('Photo removed', 'حُذفت الصورة'),
    _ => a,
  };

  String pendingCount(int n) => isArabic
      ? (n == 0 ? 'لا طلبات معلّقة' : 'طلبات معلّقة: $n')
      : (n == 0 ? 'No pending requests' : '$n pending');

  // ── availability ────────────────────────────────────────────────────────
  String unavailable(String state) => switch (state) {
    'DISABLED' => _t(
      'Product requests are not switched on for this store. Ask the Store Admin. Selling works as usual.',
      'طلبات المنتجات غير مفعّلة في هذا المتجر. اسأل مدير المتجر. البيع يعمل كالمعتاد.',
    ),
    'OUTDATED_SERVER' => _t(
      'The store server is an older version without product requests. It must be updated first. Selling works as usual.',
      'خادم المتجر إصدار أقدم لا يدعم طلبات المنتجات ويجب تحديثه أولاً. البيع يعمل كالمعتاد.',
    ),
    'OFFLINE' => _t(
      'The store server cannot be reached on the store network (Wi-Fi). This does not depend on the internet.',
      'لا يمكن الوصول إلى خادم المتجر عبر شبكة المتجر (الواي فاي). هذا لا يعتمد على الإنترنت.',
    ),
    _ => _t(
      'Product requests are not available right now.',
      'طلبات المنتجات غير متاحة الآن.',
    ),
  };

  /// One line under the home action.
  String shortUnavailable(String state) => switch (state) {
    'DISABLED' => _t(
      'Not switched on for this store',
      'غير مفعّلة في هذا المتجر',
    ),
    'OUTDATED_SERVER' => _t(
      'Store server must be updated',
      'يلزم تحديث خادم المتجر',
    ),
    'OFFLINE' => _t('Store server not reachable', 'خادم المتجر غير متاح'),
    _ => _t('Not available right now', 'غير متاحة الآن'),
  };

  // ── request form (phone) ────────────────────────────────────────────────
  String get formIntro => _t(
    'Describe the product so the manager can add it. You do not set a price or stock: the manager decides.',
    'صف المنتج ليتمكن المدير من إضافته. لا تحدد سعراً ولا كمية: المدير هو من يقرر.',
  );
  String get name => _t('Product name', 'اسم المنتج');
  String get nameEn =>
      _t('English name (optional)', 'الاسم بالإنجليزية (اختياري)');
  String get brand => _t('Brand (optional)', 'العلامة التجارية (اختياري)');
  String get size =>
      _t('Size (optional, e.g. 500 ml)', 'الحجم (اختياري، مثل 500 مل)');
  String get flavor =>
      _t('Flavour / variant (optional)', 'النكهة / النوع (اختياري)');
  String get barcode => _t('Barcode (optional)', 'الباركود (اختياري)');
  String get note =>
      _t('Note for the manager (optional)', 'ملاحظة للمدير (اختياري)');
  String get nameRequired => _t('Enter the product name', 'أدخل اسم المنتج');
  String get barcodeInvalid =>
      _t('A barcode has 8 to 14 digits', 'الباركود من 8 إلى 14 رقماً');
  String tooLong(int max) =>
      _t('At most $max characters', 'بحد أقصى $max حرفاً');
  String get photo => _t('Photo (optional)', 'الصورة (اختيارية)');
  String get photoNote => _t(
    'The photo is sent only to your store server for the manager to see. It is not sent to the AI or to anyone else.',
    'تُرسل الصورة إلى خادم متجرك فقط ليراها المدير، ولا تُرسل إلى الذكاء الاصطناعي ولا إلى أي جهة أخرى.',
  );
  String get attachPhoto => _t('Attach the photo', 'إرفاق الصورة');
  String get removePhoto => _t('Remove photo', 'إزالة الصورة');
  String get retakePhoto => _t('Take another photo', 'التقاط صورة أخرى');
  String get noPhoto => _t('No photo will be sent', 'لن تُرسل أي صورة');
  String get review => _t('Review and send', 'مراجعة وإرسال');
  String get confirmTitle => _t('Send this request?', 'إرسال هذا الطلب؟');
  String get confirmBody => _t(
    'The manager will review it. It does not add the product or change any stock or price by itself.',
    'سيراجعه المدير. الطلب وحده لا يضيف المنتج ولا يغيّر أي كمية أو سعر.',
  );
  String get send => _t('Send request', 'إرسال الطلب');
  String get sending => _t('Sending…', 'جارٍ الإرسال…');
  String get sentTitle => _t('Request sent', 'تم إرسال الطلب');
  String get sentBody => _t(
    'The store server saved your request. You can follow it in "My product requests".',
    'حفظ خادم المتجر طلبك. يمكنك متابعته في "طلباتي للمنتجات".',
  );
  String get alreadySent => _t(
    'Your earlier attempt had already arrived: this is the same request (nothing was sent twice).',
    'كانت محاولتك السابقة قد وصلت بالفعل: هذا هو الطلب نفسه (لم يُرسل مرتين).',
  );
  String get notSentNetwork => _t(
    'NOT sent: the store server did not answer on the store network. Your request is kept on this phone; try again (it will not be duplicated).',
    'لم يُرسل: لم يرد خادم المتجر عبر شبكة المتجر. طلبك محفوظ على هذا الهاتف؛ أعد المحاولة (لن يتكرر).',
  );
  String get draftRestored =>
      _t('Your unsent request was restored.', 'استُعيد طلبك غير المُرسل.');
  String get discardDraft => _t('Discard', 'تجاهل');
  String get sessionExpired => _t(
    'Your session ended. Sign in again; your unsent request is kept on this phone.',
    'انتهت جلستك. سجّل الدخول مجدداً؛ طلبك غير المُرسل محفوظ على هذا الهاتف.',
  );

  String error(String? code) => switch (code) {
    'PRODUCT_ALREADY_EXISTS' => _t(
      'This product is already in the store. Scan it or search for it instead.',
      'هذا المنتج موجود في المتجر بالفعل. امسحه أو ابحث عنه بدلاً من ذلك.',
    ),
    'REQUEST_ALREADY_PENDING_FOR_BARCODE' => _t(
      'A request for this barcode is already waiting for the manager.',
      'يوجد طلب لهذا الباركود بانتظار المدير بالفعل.',
    ),
    'TOO_MANY_PENDING_REQUESTS' => _t(
      'You already have 10 requests waiting. Wait for the manager, or cancel one.',
      'لديك 10 طلبات بانتظار المدير. انتظر قراره أو ألغِ أحدها.',
    ),
    'DAILY_REQUEST_LIMIT' => _t(
      'You reached today\'s limit of 20 requests.',
      'بلغت حدّ اليوم وهو 20 طلباً.',
    ),
    'IMAGE_TOO_LARGE' => _t(
      'The photo is too large (1.5 MB at most).',
      'الصورة كبيرة جداً (1.5 ميغابايت كحد أقصى).',
    ),
    'IMAGE_INVALID' ||
    'IMAGE_UNSUPPORTED' ||
    'IMAGE_TOO_SMALL' ||
    'IMAGE_MISSING' => _t(
      'The photo could not be used. Remove it or take another one.',
      'تعذر استخدام الصورة. أزلها أو التقط صورة أخرى.',
    ),
    'CLIENT_REQUEST_ID_REUSED' => _t(
      'An earlier version of this request had already reached the server. Check "My product requests" before sending this edited one.',
      'كانت نسخة سابقة من هذا الطلب قد وصلت إلى الخادم بالفعل. راجع "طلباتي للمنتجات" قبل إرسال هذه النسخة المعدّلة.',
    ),
    'PRODUCT_REQUESTS_DISABLED' => unavailable('DISABLED'),
    'PRODUCT_REQUEST_ALREADY_DECIDED' => _t(
      'This request has already been decided. The list was refreshed.',
      'تم البت في هذا الطلب بالفعل. حُدّثت القائمة.',
    ),
    'PRODUCT_REQUEST_CHANGED' => _t(
      'Someone changed this request meanwhile. It was reloaded: check it again.',
      'غيّر شخص آخر هذا الطلب في الأثناء. أُعيد تحميله: راجعه مجدداً.',
    ),
    'PRODUCT_REQUEST_NOT_FOUND' ||
    'NOT_FOUND' => _t('This request is not available.', 'هذا الطلب غير متاح.'),
    'FORBIDDEN' => _t(
      'You are not allowed to do this.',
      'غير مسموح لك بهذا الإجراء.',
    ),
    'BARCODE_REQUIRED' => _t(
      'Enter the barcode or choose "Generate".',
      'أدخل الباركود أو اختر "توليد".',
    ),
    'BARCODE_INVALID' => barcodeInvalid,
    'REJECTION_REASON_REQUIRED' => _t(
      'Write a reason (3 to 300 characters) so the cashier knows what to do.',
      'اكتب سبباً (من 3 إلى 300 حرف) ليعرف الكاشير ما يفعل.',
    ),
    'NETWORK_ERROR' => unavailable('OFFLINE'),
    _ => _t('Something went wrong ($code).', 'حدث خطأ ($code).'),
  };

  // ── my requests (phone) ─────────────────────────────────────────────────
  String get cancelRequest => _t('Cancel request', 'إلغاء الطلب');
  String get cancelConfirmTitle =>
      _t('Cancel this request?', 'إلغاء هذا الطلب؟');
  String get cancelConfirmBody => _t(
    'The manager will no longer see it as waiting. This cannot be undone.',
    'لن يظهر للمدير كطلب معلّق بعد الآن. لا يمكن التراجع عن ذلك.',
  );
  String get keepRequest => _t('Keep it', 'إبقاء الطلب');
  String get rejectionReason => _t('Manager\'s reason', 'سبب المدير');
  String get addedProduct =>
      _t('Product added by the manager', 'المنتج الذي أضافه المدير');
  String get productRemovedSince => _t(
    'The product was added, but has since been removed from the store.',
    'أُضيف المنتج ثم حُذف من المتجر لاحقاً.',
  );
  String get sellApproved => _t('Find it to sell', 'ابحث عنه للبيع');
  String get approvedNotASale => _t(
    'Approval does not add anything to an invoice. Find the product and confirm it as usual.',
    'الموافقة لا تضيف شيئاً إلى أي فاتورة. ابحث عن المنتج وأكّده كالمعتاد.',
  );
  String get history => _t('History', 'السجل');
  String sentOn(String at) => _t('Sent $at', 'أُرسل $at');
  String price(double p) =>
      _t('Price ${p.toStringAsFixed(2)}', 'السعر ${p.toStringAsFixed(2)}');
  String stock(int q) => _t('In stock: $q', 'المتوفر: $q');

  // ── manager review (desktop) ────────────────────────────────────────────
  String get all => _t('All', 'الكل');
  String get search =>
      _t('Search name, brand or barcode', 'ابحث بالاسم أو العلامة أو الباركود');
  String get requestedBy => _t('Requested by', 'مقدّم الطلب');
  String get proposed => _t(
    'Proposed by the cashier (not verified)',
    'مقترح من الكاشير (غير مُتحقق منه)',
  );
  String get authoritative =>
      _t('Product to create (your decision)', 'المنتج الذي سيُنشأ (قرارك)');
  String get similarTitle => _t(
    'Similar products already in the store',
    'منتجات مشابهة موجودة في المتجر',
  );
  String get similarNote => _t(
    'A warning only: check that the product is really new before approving.',
    'تحذير فقط: تأكد أن المنتج جديد فعلاً قبل الموافقة.',
  );
  String get sameBarcodeTitle => _t(
    'A product with this barcode was added since the request',
    'أُضيف منتج بهذا الباركود منذ تقديم الطلب',
  );
  String get noSimilar =>
      _t('No similar product found', 'لم يُعثر على منتج مشابه');
  String get approve => _t('Approve and add product', 'موافقة وإضافة المنتج');
  String get reject => _t('Reject', 'رفض');
  String get rejectTitle => _t('Reject this request', 'رفض هذا الطلب');
  String get rejectReasonLabel => _t('Reason for the cashier', 'السبب للكاشير');
  String get generateBarcode =>
      _t('Generate a store barcode', 'توليد باركود للمتجر');
  String get useRequestPhoto => _t(
    'Use the request photo as the product photo',
    'استخدم صورة الطلب كصورة للمنتج',
  );
  String get finalReviewTitle => _t('Add this product?', 'إضافة هذا المنتج؟');
  String finalReview(String name, String barcode, String price, int qty) => _t(
    'Name: $name\nBarcode: $barcode\nSelling price: $price\nOpening stock: $qty\n\nThe product is created and the request closed in one step.',
    'الاسم: $name\nالباركود: $barcode\nسعر البيع: $price\nالكمية الافتتاحية: $qty\n\nيُنشأ المنتج ويُغلق الطلب في خطوة واحدة.',
  );
  String get approvedDone => _t(
    'Product added and request approved',
    'أُضيف المنتج وتمت الموافقة على الطلب',
  );
  String get rejectedDone => _t('Request rejected', 'رُفض الطلب');
  String get selectRequest =>
      _t('Select a request to review it', 'اختر طلباً لمراجعته');
  String get noPhotoAttached => _t('No photo attached', 'لا توجد صورة مرفقة');
  String get photoPrivacy => _t(
    'Cashier photo: shown to the Store Admin only, never synced.',
    'صورة الكاشير: تظهر لمدير المتجر فقط ولا تُزامن.',
  );
  String get decided => _t('Decided', 'تم البت');
  String get decidedBy => _t('Decided by', 'بتّ فيه');
  String get openingQty => _t('Opening stock', 'الكمية الافتتاحية');
  String get generated => _t('(generated)', '(مولَّد)');
}
