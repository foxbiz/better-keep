import 'package:better_keep/services/external_sync/storage_authorization.dart';
import 'package:better_keep/services/external_sync/storage_authorization_native.dart';
import 'package:better_keep/services/external_sync/sync_provider_adapter.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';

class AuthorizationSdk extends GoogleSignInPlatform {
  final calls = <String>[];
  AuthorizationRequestDetails? request;
  ClientAuthorizationTokenData? result = const ClientAuthorizationTokenData(
    accessToken: 'local-token',
  );
  @override
  Future<void> init(InitParameters params) async {
    calls.add('init');
  }

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async {
    calls.add('authorize');
    request = params.request;
    return result;
  }

  @override
  Future<void> clearAuthorizationToken(
    ClearAuthorizationTokenParams params,
  ) async {
    calls.add('clear:${params.accessToken}');
  }

  // Any authentication, sign-out, or server-code request is a test failure.
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected SDK method: ${invocation.memberName}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Drive can retry with the default browser and a fresh PKCE request',
    (tester) async {
      final client = StorageAuthorizationClient(
        exchangeCall: (name, _) async {
          expect(name, 'prepareStorageTokenExchange');
          return {
            'clientId': 'test-client',
            'redirectUri': 'https://example.test/oauth/storage/callback',
          };
        },
      );
      addTearDown(client.dispose);
      final browsers = <Object?>[];
      final challenges = <String>{};
      const channel = MethodChannel('flutter_web_auth_2');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'cleanUpDanglingCalls') return null;
        expect(call.method, 'authenticate');
        final options = call.arguments['options'] as Map;
        browsers.add(options['customTabsPackageOrder']);
        expect(options['preferEphemeral'], isFalse);
        expect(call.arguments['callbackUrlScheme'], 'betterkeep-storage');
        final uri = Uri.parse(call.arguments['url']);
        expect(uri.host, 'accounts.google.com');
        expect(uri.queryParameters['prompt'], 'select_account consent');
        expect(uri.queryParameters['access_type'], 'offline');
        expect(uri.queryParameters['code_challenge_method'], 'S256');
        challenges.add(uri.queryParameters['code_challenge']!);
        throw PlatformException(code: 'CANCELED');
      });
      for (final retry in [false, true]) {
        final flow = await client.prepare(
          'google_drive',
          useDefaultBrowser: retry,
        );
        await expectLater(
          flow.authorize(),
          throwsA(isA<StorageAuthorizationCancelled>()),
        );
      }
      expect(browsers, [
        ['com.android.chrome'],
        null,
      ]);
      expect(challenges, hasLength(2));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  test('Android uses authorization only and pins silent renewal to the Drive owner', () async {
    final old = GoogleSignInPlatform.instance;
    final sdk = AuthorizationSdk();
    GoogleSignInPlatform.instance = sdk;
    addTearDown(() => GoogleSignInPlatform.instance = old);
    final initial = await androidGoogleGrant(prompt: true);
    expect(initial['grant'], 'google_device');
    expect(initial.containsKey('refreshToken'), isFalse);
    expect(sdk.request!.scopes, googleStorageScopes);
    expect(sdk.request!.promptIfUnauthorized, isTrue);
    sdk.calls.clear();
    await androidGoogleGrant(
      prompt: false,
      credentials: {
        'accountId': 'owner-id',
        'accountLabel': 'owner@example.test',
      },
      rejectedToken: 'expired',
    );
    expect(sdk.calls, ['clear:expired', 'authorize']);
    expect(sdk.request!.userId, 'owner-id');
    expect(sdk.request!.email, 'owner@example.test');
    expect(sdk.request!.promptIfUnauthorized, isFalse);
    sdk.result = null;
    await expectLater(
      androidGoogleGrant(prompt: false),
      throwsA(isA<SyncProviderFailure>()),
    );
  });
}
