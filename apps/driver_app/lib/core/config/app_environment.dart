/// Which Supabase project this build may talk to.
///
/// Release builds are made with `--flavor <env> --dart-define=APP_ENV=<env>`
/// (see scripts/release/build-android.sh), which also bundles
/// `env/<env>.env` as `assets/default.env`. [assertBackend] refuses to start
/// when the bundled config and the compiled-in environment disagree, so a
/// staging build can never read or write the production database.
class AppEnvironment {
  AppEnvironment._();

  static const String name =
      String.fromEnvironment('APP_ENV', defaultValue: 'development');

  static const Map<String, String> _projectRefs = {
    'staging': 'twemeqotfdbgfbrrztcd',
    'production': 'uizzvjborqiclmuzadgq',
  };

  static bool get isProduction => name == 'production';
  static bool get isStaging => name == 'staging';

  /// Throws [StateError] when [supabaseUrl] is not the project for [name].
  static void assertBackend({
    required String? supabaseUrl,
    required String? bundledEnv,
  }) {
    final host = Uri.tryParse(supabaseUrl ?? '')?.host ?? '';
    final expectedRef = _projectRefs[name];

    if (expectedRef != null) {
      if (host != '$expectedRef.supabase.co') {
        throw StateError('APP_ENV=$name build points at "$host"; refusing to start.');
      }
      if (bundledEnv != name) {
        throw StateError('APP_ENV=$name build bundled "$bundledEnv" config; refusing to start.');
      }
      return;
    }

    // Local/dev builds without a flavor must never reach production.
    if (host == '${_projectRefs['production']}.supabase.co') {
      throw StateError('Development build points at production; refusing to start.');
    }
  }
}
