import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/updates/update_check.dart';
import 'package:nebula_mobile/core/updates/update_install.dart';
import 'package:nebula_mobile/features/account/update_dialog.dart';

import '../../support/localised_app.dart';

class _LockedFileInstaller extends UpdateInstaller {
  @override
  Future<void> install(
    AvailableUpdate update, {
    void Function(int received, int total)? onProgress,
    CancelToken? cancel,
  }) async => throw const FileSystemException('held by another program');
}

void main() {
  testWidgets('a download that cannot be read offers to try again', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      localisedApp(
        UpdateDownloadPage(
          update: AvailableUpdate(
            version: '9.9.9',
            page: Uri.parse('https://example.org/release'),
          ),
          installer: _LockedFileInstaller(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Try again'), findsOneWidget);
  });
}
