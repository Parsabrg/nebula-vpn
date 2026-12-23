import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/account/account_repository.dart';
import 'package:nebula_mobile/core/auth/auth_notifier.dart';
import 'package:nebula_mobile/features/account/account_controller.dart';

import '../../core/account/fake_account_repository.dart';

/// Holds its answer until told to go on.
class _SlowRepository extends FakeAccountRepository {
  Completer<void>? hold;

  @override
  Future<AccountSummary> fetchAccount() async {
    final AccountSummary answer = await super.fetchAccount();
    await hold?.future;
    return answer;
  }
}

AccountSummary _account(String name) => AccountSummary(
  email: '$name@example.org',
  username: name,
  state: 'active',
  deviceLimit: 5,
  devicesInUse: 0,
  usedBytes: 0,
);

void main() {
  late _SlowRepository repository;
  late ProviderContainer container;

  AccountState read() => container.read(accountControllerProvider);
  Future<void> load() =>
      container.read(accountControllerProvider.notifier).load();
  void signOut() => container.read(sessionCountProvider.notifier).next();

  setUp(() {
    repository = _SlowRepository()..account = _account('first');
    container = ProviderContainer(
      overrides: <Override>[
        accountRepositoryProvider.overrideWithValue(repository),
      ],
    );
    addTearDown(container.dispose);
  });

  test('after signing out the account is gone', () async {
    await load();
    expect(read().account?.username, 'first');

    signOut();

    expect(read().account, isNull);
    expect(read().loadStatus, AccountLoadStatus.loading);
  });

  test('an answer for the account that signed out is not shown', () async {
    final Completer<void> hold = repository.hold = Completer<void>();
    final Future<void> first = load();
    await pumpEventQueue();
    signOut();

    // The next one signs in and loads before the first answer is back.
    repository
      ..hold = null
      ..account = _account('second');
    await load();
    hold.complete();
    await first;

    expect(read().account?.username, 'second');
  });
}
