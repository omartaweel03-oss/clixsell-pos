/// How the native desktop app (Windows: `ClixSellPOS.exe`) finds its server — P-A1.
///
/// On the web this is never used: [loadDesktopStartup] returns null and the app keeps the address it
/// was built with (`API_BASE_URL`), exactly as before.
library;

export 'desktop_startup_stub.dart'
    if (dart.library.io) 'desktop_startup_io.dart';
export 'desktop_startup_types.dart';
