import 'package:clixsell_pos/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_product_backend.dart';

/// POS favorites as a product filter (owner-approved UI change): "Favorites" sits right after "All" in the category
/// row (no separate strip above it), filters like a category, keeps the Store Admin's order, and leaves search,
/// barcode lookup, stock rules and the cart unchanged. Arabic right to left and English left to right.

/// Store "Shini": ids 1..6. Favorites (Store Admin order): Tea (4), Milk (1), Juice (6, out of stock).
FakeProductBackend _backend({List<int> favorites = const [4, 1, 6]}) {
  final b = FakeProductBackend()
    ..seed(name: 'Milk', barcode: '11111111', price: 5, quantity: 20, minStock: 2, category: 'dairy')
    ..seed(name: 'Cheese', barcode: '22222222', price: 12, quantity: 20, minStock: 2, category: 'dairy')
    ..seed(name: 'Bread', barcode: '33333333', price: 3, quantity: 20, minStock: 2, category: 'bakery')
    ..seed(name: 'Tea', barcode: '44444444', price: 9, quantity: 20, minStock: 2, category: 'beverages')
    ..seed(name: 'Water', barcode: '55555555', price: 2, quantity: 20, minStock: 2, category: 'beverages')
    ..seed(name: 'Juice', barcode: '66666666', price: 7, quantity: 0, minStock: 2, category: 'beverages');
  b.favoriteIds = [...favorites];
  return b;
}

Future<void> _open(WidgetTester tester, FakeProductBackend backend,
    {Size size = const Size(1440, 1000), Locale? locale, String user = 'shini.cashier', String pass = 'Cashier-Pass-1'}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ClixSellApp(http: backend.newHttp(), initialLocale: locale));
  await tester.pumpAndSettle();
  await tester.enterText(find.byKey(const Key('loginUsername')), user);
  await tester.enterText(find.byKey(const Key('loginPassword')), pass);
  await tester.tap(find.byKey(const Key('loginButton')));
  await tester.pumpAndSettle();
}

Finder _k(String k) => find.byKey(Key(k));

Future<void> _tap(WidgetTester tester, String key) async {
  await tester.ensureVisible(_k(key));
  await tester.pumpAndSettle();
  await tester.tap(_k(key));
  await tester.pumpAndSettle();
}

bool _selected(WidgetTester tester, String key) => tester.widget<ChoiceChip>(_k(key)).selected;

/// The product cards on screen, in grid order (top to bottom, then reading direction).
List<String> _cards(WidgetTester tester, {bool rtl = false}) {
  final cards = find.byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('posProduct-'));
  final list = [
    for (final e in cards.evaluate())
      ((e.widget.key! as ValueKey<String>).value.substring('posProduct-'.length), tester.getCenter(find.byWidget(e.widget))),
  ]..sort((a, b) {
      final dy = a.$2.dy.compareTo(b.$2.dy);
      if (dy != 0) return dy;
      return rtl ? b.$2.dx.compareTo(a.$2.dx) : a.$2.dx.compareTo(b.$2.dx);
    });
  return [for (final c in list) c.$1];
}

void main() {
  testWidgets('English: Favorites is right after All, the old strip is gone, and it filters like a category', (tester) async {
    await _open(tester, _backend());
    expect(_k('posFavorites'), findsNothing); // no separate favorites strip any more
    expect(find.text('Favorites'), findsOneWidget);
    final all = tester.getRect(_k('category-all'));
    final fav = tester.getRect(_k('category-favorites'));
    final firstCategory = tester.getRect(_k('category-dairy'));
    // left to right: All, Favorites, then the categories, on ONE row
    expect(fav.left, greaterThan(all.right - 1));
    expect(firstCategory.left, greaterThan(fav.right - 1));
    expect(fav.center.dy, closeTo(all.center.dy, 1));
    // a star icon inside the Favorites filter
    expect(find.descendant(of: _k('category-favorites'), matching: find.byIcon(Icons.star_rounded)), findsOneWidget);

    // All (default): every product
    expect(_selected(tester, 'category-all'), isTrue);
    expect(_selected(tester, 'category-favorites'), isFalse);
    expect(_cards(tester).toSet(), {'1', '2', '3', '4', '5', '6'});

    // Favorites: only the favorites, in the Store Admin's order
    await _tap(tester, 'category-favorites');
    expect(_selected(tester, 'category-favorites'), isTrue);
    expect(_selected(tester, 'category-all'), isFalse);
    expect(_cards(tester), ['4', '1', '6']);
    // the selected style is the same purple as the other filters
    expect(tester.widget<ChoiceChip>(_k('category-favorites')).selectedColor,
        tester.widget<ChoiceChip>(_k('category-all')).selectedColor);

    // a category: only that category; Favorites is no longer selected
    await _tap(tester, 'category-beverages');
    expect(_selected(tester, 'category-beverages'), isTrue);
    expect(_selected(tester, 'category-favorites'), isFalse);
    expect(_cards(tester).toSet(), {'4', '5', '6'});

    // back to Favorites, then All
    await _tap(tester, 'category-favorites');
    expect(_cards(tester), ['4', '1', '6']);
    await _tap(tester, 'category-all');
    expect(_cards(tester).toSet(), {'1', '2', '3', '4', '5', '6'});
    expect(tester.takeException(), isNull);
  });

  testWidgets('Arabic: right to left — المفضلة comes right after الكل (to its left)', (tester) async {
    await _open(tester, _backend(), locale: const Locale('ar'));
    expect(find.text('المفضلة'), findsOneWidget);
    final all = tester.getRect(_k('category-all'));
    final fav = tester.getRect(_k('category-favorites'));
    final firstCategory = tester.getRect(_k('category-dairy'));
    expect(fav.right, lessThan(all.left + 1));
    expect(firstCategory.right, lessThan(fav.left + 1));
    await _tap(tester, 'category-favorites');
    expect(_cards(tester, rtl: true), ['4', '1', '6']);
    expect(Directionality.of(tester.element(_k('category-favorites'))), TextDirection.rtl);
    expect(tester.takeException(), isNull);
  });

  testWidgets('inside Favorites: search filters the favorites; a scanned barcode still finds ANY product; cart and stock unchanged',
      (tester) async {
    final backend = _backend();
    await _open(tester, backend);
    await _tap(tester, 'category-favorites');
    // search within the favorites
    await tester.enterText(_k('posSearchField'), 'mil');
    await tester.pumpAndSettle();
    expect(_cards(tester), ['1']);
    await tester.enterText(_k('posSearchField'), 'Bread'); // not a favorite
    await tester.pumpAndSettle();
    expect(_cards(tester), isEmpty);
    expect(_k('posProductsEmpty'), findsOneWidget);
    // a barcode of a NON-favorite product (scanner = text + Enter) is still added
    await tester.enterText(_k('posSearchField'), '33333333');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byType(ListView), matching: find.text('Bread')), findsWidgets);
    // a favorite added from the filtered grid
    await tester.enterText(_k('posSearchField'), '');
    await tester.pumpAndSettle();
    await _tap(tester, 'posProduct-4');
    await _tap(tester, 'posProduct-4');
    expect(find.descendant(of: find.byType(ListView), matching: find.text('Tea')), findsWidgets);
    // out of stock stays unavailable in the Favorites filter too
    final juice = tester.widget<InkWell>(_k('posProduct-6'));
    expect(juice.onTap, isNull);
    // checkout is unchanged: the backend receives Bread x1 and Tea x2
    await _tap(tester, 'completeSaleButton');
    final exact = find.byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('cashQuick-'));
    await tester.tap(exact.first); // the exact amount due
    await tester.pumpAndSettle();
    await _tap(tester, 'cashConfirm');
    final items = {for (final i in backend.sales.last['items'] as List) (i as Map)['productName']: i['quantity']};
    expect(items, {'Bread': 1, 'Tea': 2});
    expect(tester.takeException(), isNull);
  });

  testWidgets('the Store Admin adds and removes favorites: the POS Favorites filter follows', (tester) async {
    final backend = _backend(favorites: [4]);
    await _open(tester, backend, user: 'shini.admin', pass: 'Admin-Pass-1');
    await _tap(tester, 'nav-pos');
    await _tap(tester, 'category-favorites');
    expect(_cards(tester), ['4']);
    // Products → POS favorites: add Cheese, remove Tea, save
    await _tap(tester, 'nav-products');
    await _tap(tester, 'headerFavoritesButton');
    await tester.tap(_k('favoriteAddField'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cheese').last);
    await tester.pumpAndSettle();
    await _tap(tester, 'favoriteAddButton');
    await _tap(tester, 'favoriteRemove-4');
    await _tap(tester, 'favoritesSave');
    expect(backend.favoriteIds, [2]);
    // back on the POS: the Favorites filter shows the new list
    await _tap(tester, 'nav-pos');
    await _tap(tester, 'category-favorites');
    expect(_cards(tester), ['2']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('no favorites yet: the filter is still offered and explains how to add them; no extra row above the grid',
      (tester) async {
    await _open(tester, _backend(favorites: const []));
    await _tap(tester, 'category-favorites');
    expect(_cards(tester), isEmpty);
    expect(find.textContaining('No favorite products yet'), findsOneWidget);
    await _tap(tester, 'category-all');
    // the grid starts directly under the filter row (no strip, no empty space)
    final row = tester.getRect(_k('category-all'));
    expect(tester.getTopLeft(find.byType(GridView)).dy - row.bottom, lessThan(32));
  });

  testWidgets('with favorites: still no extra row — the grid starts directly under the filter row', (tester) async {
    await _open(tester, _backend());
    final row = tester.getRect(_k('category-all'));
    final gap = tester.getTopLeft(find.byType(GridView)).dy - row.bottom;
    expect(gap, lessThan(32));
    await _tap(tester, 'category-favorites');
    expect(tester.getTopLeft(find.byType(GridView)).dy - tester.getRect(_k('category-all')).bottom, gap);
  });

  for (final (size, locale) in const [
    (Size(1920, 1080), Locale('en')),
    (Size(1366, 768), Locale('ar')),
    (Size(1024, 600), Locale('en')),
    (Size(800, 1000), Locale('ar')),
    (Size(390, 844), Locale('en')),
  ]) {
    testWidgets('$size ${locale.languageCode}: the filter row fits (scrolls if needed) without overflow', (tester) async {
      await _open(tester, _backend(), size: size, locale: locale);
      expect(tester.takeException(), isNull);
      await _tap(tester, 'category-favorites');
      expect(_selected(tester, 'category-favorites'), isTrue);
      expect(_cards(tester, rtl: locale.languageCode == 'ar').toSet(), {'4', '1', '6'});
      await _tap(tester, 'category-all');
      expect(tester.takeException(), isNull);
    });
  }
}
