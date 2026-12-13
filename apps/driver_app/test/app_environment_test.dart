import 'package:flutter_test/flutter_test.dart';
import 'package:taxi_assist_driver/core/config/app_environment.dart';

void main() {
  // Tests run without --dart-define=APP_ENV, i.e. as a development build.
  test('development build defaults to development', () {
    expect(AppEnvironment.name, 'development');
  });

  test('development build may use staging', () {
    AppEnvironment.assertBackend(
      supabaseUrl: 'https://twemeqotfdbgfbrrztcd.supabase.co',
      bundledEnv: 'staging',
    );
  });

  test('development build refuses production', () {
    expect(
      () => AppEnvironment.assertBackend(
        supabaseUrl: 'https://uizzvjborqiclmuzadgq.supabase.co',
        bundledEnv: 'production',
      ),
      throwsStateError,
    );
  });
}
