import 'package:flutter/widgets.dart';

/// Arabic / English text of photo product identification (Android companion).
class AiStrings {
  const AiStrings._(this.isArabic);

  final bool isArabic;

  static AiStrings of(BuildContext context) =>
      AiStrings._(Localizations.localeOf(context).languageCode == 'ar');

  String _t(String en, String ar) => isArabic ? ar : en;

  /// Keeps product text in its own direction inside the other language.
  String iso(String v) => '\u2068$v\u2069';

  // ── availability ─────────────────────────────────────────────────────────
  String get title => _t('Identify by Photo', 'التعرف بالصورة');
  String get unavailableTitle =>
      _t('Photo identification is unavailable', 'التعرف بالصورة غير متاح');
  String unavailableReason(String? state) => switch (state) {
    'NOT_CONFIGURED' => _t(
      'Photo identification is not set up on the store server yet. The Store Admin can add the AI key on the server. Barcode scanning works as usual.',
      'التعرف بالصورة غير مُعدّ على خادم المتجر بعد. يمكن لمدير المتجر إضافة مفتاح الذكاء الاصطناعي على الخادم. مسح الباركود يعمل كالمعتاد.',
    ),
    'DISABLED' => _t(
      'Photo identification is turned off on the store server. Use the barcode scanner.',
      'التعرف بالصورة مُعطّل على خادم المتجر. استخدم ماسح الباركود.',
    ),
    'KEY_REFUSED' => _t(
      'The AI service refused the server\'s key. Ask the Store Admin to check it. Barcode scanning works as usual.',
      'رفضت خدمة الذكاء الاصطناعي مفتاح الخادم. اطلب من مدير المتجر التحقق منه. مسح الباركود يعمل كالمعتاد.',
    ),
    'TEMPORARILY_UNAVAILABLE' => _t(
      'The AI service is temporarily unavailable. Try again in a minute, or use the barcode.',
      'خدمة الذكاء الاصطناعي غير متاحة مؤقتاً. حاول بعد دقيقة أو استخدم الباركود.',
    ),
    'UNSUPPORTED_SERVER' => _t(
      'This store server version does not support photo identification. Update the server, or use the barcode.',
      'إصدار خادم المتجر هذا لا يدعم التعرف بالصورة. حدّث الخادم أو استخدم الباركود.',
    ),
    'OFFLINE' => _t(
      'The store server cannot be reached. Check the Wi-Fi connection.',
      'لا يمكن الوصول إلى خادم المتجر. تحقق من اتصال الواي فاي.',
    ),
    _ => _t(
      'Photo identification is not available right now. Use the barcode.',
      'التعرف بالصورة غير متاح الآن. استخدم الباركود.',
    ),
  };

  /// One line under the home action.
  String shortState(String state) => switch (state) {
    'NOT_CONFIGURED' => _t(
      'Not set up on the store server',
      'غير مُعدّ على خادم المتجر',
    ),
    'DISABLED' => _t(
      'Turned off on the store server',
      'مُعطّل على خادم المتجر',
    ),
    'OFFLINE' => _t('Store server not reachable', 'خادم المتجر غير متاح'),
    'UNSUPPORTED_SERVER' => _t(
      'Needs a newer store server',
      'يحتاج إصداراً أحدث من الخادم',
    ),
    _ => _t('Unavailable right now', 'غير متاح الآن'),
  };
  String get checking => _t('Checking…', 'جارٍ التحقق…');

  // ── consent ──────────────────────────────────────────────────────────────
  String get consentTitle => _t('Before the first photo', 'قبل الصورة الأولى');
  String get consentBody => _t(
    'The photo is sent to your store server, which sends it to an external AI service (Google Gemini) to read the product name, brand and size. Photograph only the product: no people, documents or screens. Location data is removed from the photo first. The AI only suggests products; you always choose and confirm.',
    'تُرسل الصورة إلى خادم متجرك، والذي يرسلها إلى خدمة ذكاء اصطناعي خارجية (Google Gemini) لقراءة اسم المنتج وعلامته وحجمه. صوّر المنتج فقط: بدون أشخاص أو مستندات أو شاشات. تُحذف بيانات الموقع من الصورة أولاً. الذكاء الاصطناعي يقترح فقط، وأنت من يختار ويؤكد دائماً.',
  );
  String get consentAccept => _t('I understand, continue', 'فهمت، متابعة');
  String get cancel => _t('Cancel', 'إلغاء');

  // ── camera ───────────────────────────────────────────────────────────────
  String get photoHint => _t(
    'Fill the frame with the product, with its name and size visible.',
    'اجعل المنتج يملأ الإطار، مع ظهور اسمه وحجمه.',
  );
  String get capture => _t('Take photo', 'التقاط صورة');
  String get retake => _t('Retake', 'إعادة التصوير');
  String get usePhoto => _t('Identify this product', 'تعرّف على هذا المنتج');
  String get cameraDenied => _t(
    'Camera permission is off. Allow the camera for ClixSell in the phone settings.',
    'إذن الكاميرا مُغلق. اسمح لتطبيق ClixSell باستخدام الكاميرا من إعدادات الجوال.',
  );
  String get cameraUnavailable => _t(
    'The camera cannot be opened on this device.',
    'لا يمكن فتح الكاميرا على هذا الجهاز.',
  );
  String get preparingPhoto => _t('Preparing the photo…', 'جارٍ تجهيز الصورة…');
  String get photoUnreadable => _t(
    'The photo could not be read. Take it again.',
    'تعذّرت قراءة الصورة. التقطها من جديد.',
  );

  // ── sending ──────────────────────────────────────────────────────────────
  String get identifying =>
      _t('Identifying the product…', 'جارٍ التعرف على المنتج…');
  String get identifyingHint => _t(
    'This can take a few seconds. Nothing is added to the invoice until you confirm.',
    'قد يستغرق ذلك بضع ثوانٍ. لا يُضاف شيء إلى الفاتورة قبل تأكيدك.',
  );
  String get tryAgain => _t('Try again', 'حاول مجدداً');
  String get scanInstead =>
      _t('Scan barcode instead', 'امسح الباركود بدلاً من ذلك');

  String error(String? code) => switch (code) {
    'NETWORK_ERROR' => _t(
      'The store server did not answer. Check the Wi-Fi, then try again.',
      'لم يستجب خادم المتجر. تحقق من الواي فاي ثم حاول مجدداً.',
    ),
    'AI_NOT_CONFIGURED' => unavailableReason('NOT_CONFIGURED'),
    'AI_DISABLED' => unavailableReason('DISABLED'),
    'AI_KEY_REFUSED' => unavailableReason('KEY_REFUSED'),
    'AI_UNAVAILABLE' => _t(
      'The AI service cannot be reached right now (the server may have no internet). Use the barcode, or try again later.',
      'تعذّر الوصول إلى خدمة الذكاء الاصطناعي الآن (قد لا يتوفر إنترنت على الخادم). استخدم الباركود أو حاول لاحقاً.',
    ),
    'AI_TIMEOUT' => _t(
      'The AI service took too long. Try again.',
      'استغرقت خدمة الذكاء الاصطناعي وقتاً طويلاً. حاول مجدداً.',
    ),
    'AI_BUSY' || 'AI_RATE_LIMITED' => _t(
      'Too many photos in a short time. Wait a moment, or use the barcode.',
      'صور كثيرة في وقت قصير. انتظر قليلاً أو استخدم الباركود.',
    ),
    'AI_DAILY_LIMIT' => _t(
      'The store\'s daily photo identification limit is reached. Use the barcode.',
      'تم بلوغ الحد اليومي للتعرف بالصورة في المتجر. استخدم الباركود.',
    ),
    'AI_DUPLICATE_IN_PROGRESS' => _t(
      'This photo is still being identified. Wait a moment.',
      'ما زال التعرف على هذه الصورة جارياً. انتظر قليلاً.',
    ),
    'AI_BAD_RESPONSE' => _t(
      'The AI answer could not be used. Take the photo again.',
      'تعذّر استخدام إجابة الذكاء الاصطناعي. التقط الصورة من جديد.',
    ),
    'AI_IMAGE_REFUSED' => _t(
      'The AI service refused this photo. Photograph only the product.',
      'رفضت خدمة الذكاء الاصطناعي هذه الصورة. صوّر المنتج فقط.',
    ),
    'AI_MODEL_UNAVAILABLE' => _t(
      'The AI model configured on the server is not available. Ask the Store Admin.',
      'نموذج الذكاء الاصطناعي المُعدّ على الخادم غير متاح. راجع مدير المتجر.',
    ),
    'IMAGE_TOO_LARGE' ||
    'IMAGE_TOO_SMALL' ||
    'IMAGE_INVALID' ||
    'IMAGE_UNSUPPORTED' ||
    'IMAGE_MISSING' => photoUnreadable,
    _ => _t(
      'Identification failed. Try again, or use the barcode.',
      'فشل التعرف. حاول مجدداً أو استخدم الباركود.',
    ),
  };

  // ── results ──────────────────────────────────────────────────────────────
  String get resultsTitle => _t('Suggested products', 'المنتجات المقترحة');
  String outcome(String outcome) => switch (outcome) {
    'MATCHED' => _t(
      'Best match in your store. Check it before sending.',
      'أفضل تطابق في متجرك. تحقّق منه قبل الإرسال.',
    ),
    'AMBIGUOUS' => _t(
      'Several products could match. Choose the right one.',
      'قد تتطابق عدة منتجات. اختر المنتج الصحيح.',
    ),
    'NO_MATCH' => _t(
      'No matching product in this store. Scan the barcode, or ask the Store Admin to add the product.',
      'لا يوجد منتج مطابق في هذا المتجر. امسح الباركود أو اطلب من مدير المتجر إضافة المنتج.',
    ),
    'INSUFFICIENT_INFO' => _t(
      'The photo does not show enough of the product. Take it closer, with the name visible.',
      'الصورة لا تُظهر ما يكفي من المنتج. التقطها عن قرب مع ظهور الاسم.',
    ),
    'NOT_A_PRODUCT' => _t(
      'This does not look like a store product.',
      'لا يبدو هذا منتجاً من منتجات المتجر.',
    ),
    _ => _t('Unknown result.', 'نتيجة غير معروفة.'),
  };
  String get aiReadAs => _t('The AI read:', 'قرأ الذكاء الاصطناعي:');
  String get aiMayBeWrong => _t(
    'AI suggestions can be wrong. Prices and stock come from your store.',
    'قد تخطئ اقتراحات الذكاء الاصطناعي. الأسعار والمخزون من بيانات متجرك.',
  );
  String matchScore(int s) => _t('Match score $s/100', 'درجة التطابق $s/100');
  String get scoreNote => _t(
    'The score ranks the suggestions; it is not a probability.',
    'الدرجة لترتيب الاقتراحات وليست نسبة احتمال.',
  );
  String level(String level) => switch (level) {
    'STRONG' => _t('Strong', 'قوي'),
    'POSSIBLE' => _t('Possible', 'محتمل'),
    _ => _t('Weak', 'ضعيف'),
  };
  String price(double p) => '₪ ${p.toStringAsFixed(2)}';
  String stock(int q) => q <= 0
      ? _t('Out of stock', 'نفد من المخزون')
      : _t('In stock: $q', 'المخزون: $q');
  String get choose => _t('Choose', 'اختيار');
  String get newPhoto => _t('New photo', 'صورة جديدة');
  String get productChanged => _t(
    'This product changed or was removed. Take the photo again or scan the barcode.',
    'تغيّر هذا المنتج أو حُذف. التقط الصورة من جديد أو امسح الباركود.',
  );

  /// The server's explanation phrases (English, fixed formats) in the chosen language.
  String reason(String r) {
    if (!isArabic) return r;
    String after(String prefix) => r.substring(prefix.length).trim();
    if (r == 'same barcode') return 'نفس الباركود';
    if (r == 'same brand') return 'نفس العلامة التجارية';
    if (r == 'name words in common') return 'كلمات مشتركة في الاسم';
    if (r == 'same category') return 'نفس الفئة';
    // size NUMBER (nappies, shoes...) and product-type conflicts: checked before the generic size phrases
    if (r.startsWith('same size number')) {
      return 'نفس رقم المقاس ${iso(after('same size number'))}';
    }
    final hidden = RegExp(
      r'^size number (.+) not visible in the photo: check it$',
    ).firstMatch(r);
    if (hidden != null) {
      return 'رقم المقاس ${iso(hidden.group(1)!)} غير ظاهر في الصورة: تحقّق منه';
    }
    if (r.startsWith('different size number:')) {
      return 'رقم مقاس مختلف: ${iso(after('different size number:'))}';
    }
    if (r.startsWith('different product type:')) {
      return 'نوع منتج مختلف: ${iso(after('different product type:'))}';
    }
    final says = RegExp(
      r'^photo says (.+), product is the regular one$',
    ).firstMatch(r);
    if (says != null) {
      return 'الصورة تذكر ${iso(says.group(1)!)} والمنتج هو العادي';
    }
    if (r.startsWith('same size')) {
      return 'نفس الحجم ${iso(after('same size'))}';
    }
    if (r.startsWith('same variant')) {
      return 'نفس النوع ${iso(after('same variant'))}';
    }
    if (r.startsWith('different size:')) {
      return 'حجم مختلف: ${iso(after('different size:'))}';
    }
    if (r.startsWith('different pack:')) {
      return 'عبوة مختلفة: ${iso(after('different pack:'))}';
    }
    if (r == 'size in a different unit') return 'الحجم بوحدة مختلفة';
    if (r.startsWith('different variant:')) {
      return 'نوع مختلف: ${iso(after('different variant:'))}';
    }
    if (r == 'variant partly different') return 'النوع مختلف جزئياً';
    return iso(r);
  }
}
