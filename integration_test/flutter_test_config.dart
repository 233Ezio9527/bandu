import 'dart:async';

import 'native_warm_up_binding.dart';

/// The SDK invokes this hook before _testMain calls ensureInitialized, so the
/// normal SDK runner and the test entry share one binding. Only completion and
/// selective restore request this flag; other native targets retain base SDK
/// binding behavior. No application or production code is changed.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  if (const bool.fromEnvironment('BANDU_NATIVE_WARM_UP_BINDING')) {
    ensureNativeWarmUpBinding();
  }
  await testMain();
}
