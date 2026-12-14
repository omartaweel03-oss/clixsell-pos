import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Regression guard for the P-A2.2 S1 cleanup bug ("The property 'Count' cannot be found on this object"):
/// the release/service scripts run under Set-StrictMode 2.0, and PowerShell UNROLLS what a function or
/// pipeline returns (0 items -> $null, 1 item -> the item itself). Every value whose .Count is read must
/// therefore be collected with @(...) (or be a typed list returned with the unary comma). Checked on all
/// PowerShell scripts under tools/ on every test run.
void main() {
  final scripts =
      Directory('tools')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.ps1'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));

  /// Right-hand sides that are known to be real collections even with 0 or 1 item.
  final safeStarts = [
    '@(', // array subexpression
    'New-Object Collections.Generic.List', // typed list
    'Test-ReleaseFolder', // returns its List with the unary comma (checked below)
    'Get-S1Leftovers', // same
    'Test-ClixSellServiceInputs', // same (checked below)
    'Test-ClixSellServiceXml', // same (checked below)
    'Test-ClixSellUpdaterXml', // same (checked below)
    'New-Object Collections.Generic.Queue', // typed queue
    'Test-NativeDependencies', // returns its List with the unary comma (checked below)
    'Get-NeededVcRuntimeDlls', // returns its array with the unary comma (checked below)
    'Test-VcRuntimeSignatures', // same (checked below)
  ];

  test('there are PowerShell scripts to check', () {
    expect(
      scripts.map((f) => f.path),
      containsAll([
        'tools/windows_service_s1/Remove-ClixSellS1TestService.ps1',
        'tools/windows_service_s1/Test-ClixSellS1TestService.ps1',
        'tools/windows_release/Build-ClixSellRelease.ps1',
      ]),
    );
  });

  test(
    'every variable whose .Count is read is always assigned a real collection',
    () {
      final problems = <String>[];
      for (final f in scripts) {
        final lines = f.readAsLinesSync();
        final counted = RegExp(
          r'\$(\w+)\.Count\b',
        ).allMatches(lines.join('\n')).map((m) => m.group(1)!).toSet();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          if (line.contains('# intentional')) continue;
          for (final m in RegExp(
            r'(?:^|[;{(\s])\$(\w+)\s*=\s*([^=].*)$',
          ).allMatches(line)) {
            final name = m.group(1)!;
            if (!counted.contains(name) || name == 'script' || name == 'null') {
              continue;
            }
            final rhs = m.group(2)!.trim();
            if (!safeStarts.any(rhs.startsWith)) {
              problems.add('${f.path}:${i + 1}: \$$name = $rhs');
            }
          }
        }
      }
      expect(
        problems,
        isEmpty,
        reason:
            'assign with @(...) - PowerShell returns \$null for 0 items:\n${problems.join('\n')}',
      );
    },
  );

  test(
    'every "(...).Count" counts an @(...) collection, never a bare pipeline or call',
    () {
      final problems = <String>[];
      for (final f in scripts) {
        final text = f.readAsStringSync();
        for (final m in RegExp(r'\)\.Count\b').allMatches(text)) {
          // find the "(" that matches the ")" before .Count
          var depth = 0, i = m.start;
          for (; i >= 0; i--) {
            if (text[i] == ')') depth++;
            if (text[i] == '(' && --depth == 0) break;
          }
          final ok = i > 0 && text[i - 1] == '@';
          if (!ok) {
            problems.add(
              '${f.path}:${'\n'.allMatches(text.substring(0, m.start)).length + 1}',
            );
          }
        }
      }
      expect(
        problems,
        isEmpty,
        reason: 'use @(...).Count:\n${problems.join('\n')}',
      );
    },
  );

  test('Get-S1JavaProcesses is only ever called inside @(...)', () {
    for (final f in scripts) {
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final l = lines[i];
        if (l.trimLeft().startsWith('#') ||
            l.contains('function Get-S1JavaProcesses')) {
          continue;
        }
        for (final m in RegExp('Get-S1JavaProcesses').allMatches(l)) {
          expect(
            l.substring(0, m.start).endsWith('@('),
            isTrue,
            reason: '${f.path}:${i + 1}: $l',
          );
        }
      }
    }
  });

  test('functions returning lists keep them lists with the unary comma', () {
    final common = File(
      'tools/windows_release/ClixSellRelease.Common.ps1',
    ).readAsStringSync();
    final s1 = File(
      'tools/windows_service_s1/S1.Common.ps1',
    ).readAsStringSync();
    expect(common, contains(', \$problems'));
    expect(RegExp(r'^\s*, \$left', multiLine: true).hasMatch(s1), isTrue);
    final svc = File(
      'tools/windows_service/ClixSellService.Common.ps1',
    ).readAsStringSync();
    for (final fn in [
      'Test-ClixSellServiceInputs',
      'Test-ClixSellServiceXml',
      'Test-ClixSellUpdaterXml',
    ]) {
      final body = RegExp(
        'function $fn[\\s\\S]*?\\n\\}',
      ).firstMatch(svc)!.group(0)!;
      final returns = RegExp(
        r'^\s*(return\s+)?, \$\w+\s*$',
        multiLine: true,
      ).allMatches(body).length;
      expect(
        returns,
        greaterThan(0),
        reason: '$fn must return its list with the unary comma',
      );
      expect(
        RegExp(r'return \$p\b').hasMatch(body),
        isFalse,
        reason: '$fn returns a bare list',
      );
    }
    final native = File(
      'tools/windows_release/NativeDependencies.ps1',
    ).readAsStringSync();
    for (final fn in [
      'Test-NativeDependencies',
      'Get-NeededVcRuntimeDlls',
      'Test-VcRuntimeSignatures',
    ]) {
      final body = RegExp(
        'function $fn[\\s\\S]*?\\n\\}',
      ).firstMatch(native)!.group(0)!;
      expect(
        RegExp(r'^\s*(return\s+)?, \$\w+\s*$', multiLine: true).hasMatch(body),
        isTrue,
        reason: '$fn must return its list with the unary comma',
      );
      // every early return keeps the list a list too
      for (final r in RegExp(r'\breturn\b(.*)').allMatches(body)) {
        expect(
          r.group(1)!.trimLeft(),
          startsWith(','),
          reason: '$fn: ${r.group(0)}',
        );
      }
    }
  });

  test(
    'cleanup: deletes the trial folder only with the marker and nothing left; checks run when already uninstalled',
    () {
      final s1 = File(
        'tools/windows_service_s1/S1.Common.ps1',
      ).readAsStringSync();
      final remove = File(
        'tools/windows_service_s1/Remove-ClixSellS1TestService.ps1',
      ).readAsStringSync();
      final fn = RegExp(
        r'function Remove-S1TrialFolder[\s\S]*?\n\}',
      ).firstMatch(s1)!.group(0)!;
      // order matters: missing -> marker -> still running -> only then delete
      final marker = fn.indexOf('S1Marker'),
          running = fn.indexOf('LeftoverCount -gt 0'),
          delete = fn.indexOf('Remove-Item');
      expect(marker, greaterThan(0));
      expect(running, greaterThan(marker));
      expect(delete, greaterThan(running));
      expect(
        remove,
        contains('Remove-S1TrialFolder \$S1TrialRoot \$left.Count'),
      );
      // the leftover checks are outside "if ($svc) { ... }": they run when the service is already gone
      final checks = remove.indexOf('Get-S1Leftovers');
      expect(
        checks,
        greaterThan(remove.indexOf("} else { Write-Ok \"no service named")),
      );
      expect(remove, isNot(contains('\$java.Count')));
    },
  );

  test(
    'a list returned with the unary comma is never wrapped in @() (an empty list would count as 1)',
    () {
      for (final f in scripts) {
        final text = f.readAsStringSync();
        for (final fn in safeStarts.where(
          (s) => !s.startsWith('@(') && !s.startsWith('New-Object'),
        )) {
          expect(
            text.contains('@($fn'),
            isFalse,
            reason: '${f.path} wraps $fn in @()',
          );
        }
      }
    },
  );

  test(
    r'"$name:" in a string is a drive-qualified variable in PowerShell: use "${name}:" (parse error in 5.1)',
    () {
      final bad = RegExp(
        r'\$(?!env:|script:|global:|using:|local:|private:)[A-Za-z_][A-Za-z0-9_]*:(?![:\\/])',
      );
      for (final f in scripts) {
        final lines = f.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final code = lines[i].trimLeft();
          if (code.startsWith('#')) continue;
          expect(
            bad.hasMatch(lines[i]),
            isFalse,
            reason: '${f.path}:${i + 1}: ${lines[i].trim()}',
          );
        }
      }
    },
  );
}
