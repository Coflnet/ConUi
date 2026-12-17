import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';
import 'l10n/gen/app_localizations.dart';
import 'services/app_settings_service.dart';
import 'services/auth_service.dart';
import 'services/database_service.dart';
import 'services/sync_service.dart';
import 'services/interaction_feedback.dart';
import 'services/startup_language_stub.dart'
    if (dart.library.js_interop) 'services/startup_language_web.dart';
import 'screens/home_screen.dart';
import 'screens/view_routes.dart';
import 'services/view_history.dart';
import 'sharing/invite_link.dart';
import 'sharing/sharing_service.dart';
import 'widgets/app_page_transitions.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Use Flutter's selection toolbar so the Dia correction action works on web.
  if (kIsWeb) await BrowserContextMenu.disableContextMenu();

  final invite = InviteLink.restore();
  final createInvite = InviteLink.resumeCreation();
  final signInCallback = kIsWeb && Uri.base.queryParameters.containsKey('code');
  final dbService = DatabaseService();
  final authService = AuthService();
  final appSettings = AppSettingsService();
  await Future.wait([
    dbService.initialize(),
    authService.initialize(),
    appSettings.initialize(),
  ]);
  if (kIsWeb) {
    Future<void> applyRequestedLanguage() async {
      final language = Uri.base.queryParameters['lang'];
      if (language == 'de' || language == 'en') {
        await appSettings.setLanguageOverride(Locale(language!));
      }
    }

    // The startup overlay can still change the URL before the first frame.
    listenForStartupLanguage(() => unawaited(applyRequestedLanguage()));
    await applyRequestedLanguage();
  }

  final syncService = SyncService(dbService, authService);
  final signedIn = signInCallback && authService.isAuthenticated &&
      !authService.signInFailed && !authService.signInUnavailable;
  final sharing = SharingService(authService, dbService, syncService,
      initialInvite: invite,
      createInvite: createInvite && signedIn);
  syncService.syncSharedRecords = sharing.syncWhenReady;

  runApp(
    MultiProvider(
      providers: [
        if (kIsWeb)
          Provider.value(value: ViewHistory(
            authService.userId,
            restore: invite == null && !createInvite,
            signedIn: signedIn,
          )),
        ChangeNotifierProvider.value(value: dbService),
        ChangeNotifierProvider.value(value: authService),
        ChangeNotifierProvider.value(value: syncService),
        ChangeNotifierProvider.value(value: sharing),
        ChangeNotifierProvider.value(value: appSettings),
        Provider<InteractionFeedback>(
          create: (_) => InteractionFeedback(appSettings),
          dispose: (_, feedback) => feedback.dispose(),
        ),
      ],
      child: const RelationshipManagerApp(),
    ),
  );
}

class RelationshipManagerApp extends StatelessWidget {
  const RelationshipManagerApp({super.key});

  @override
  Widget build(BuildContext context) {
    final appSettings = context.watch<AppSettingsService>();
    final history = context.read<ViewHistory?>();
    return MaterialApp(
      navigatorObservers: [?history],
      onGenerateInitialRoutes: history == null ? null : (_) => initialViews(history),
      onGenerateTitle: (context) => AppLocalizations.of(context).appTitle,
      locale: appSettings.languageOverride,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      // English first, not AppLocalizations.supportedLocales (which lists
      // them alphabetically, German first): Flutter's default resolution
      // falls back to supportedLocales.first for a device language that
      // matches neither, and that fallback must be English, per the
      // brief ("German for de*, English otherwise").
      supportedLocales: const [Locale('en'), Locale('de')],
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        // Roboto itself is bundled as an asset (see assets/fonts/README.md),
        // so Material's default "Roboto" family resolves locally; this
        // fallback only covers the rare glyph Roboto itself doesn't have
        // (e.g. certain symbols/arrows), so web never needs to reach
        // fonts.gstatic.com for either.
        fontFamilyFallback: const ['Noto Sans Symbols'],
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.indigo,
          brightness: Brightness.light,
        ),
        useMaterial3: true,
        pageTransitionsTheme: appPageTransitionsTheme,
        appBarTheme: const AppBarTheme(
          centerTitle: true,
          elevation: 0,
        ),
        cardTheme: CardThemeData(
          elevation: 2,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          filled: true,
        ),
      ),
      darkTheme: ThemeData(
        fontFamilyFallback: const ['Noto Sans Symbols'],
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.indigo,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
        pageTransitionsTheme: appPageTransitionsTheme,
        appBarTheme: const AppBarTheme(
          centerTitle: true,
          elevation: 0,
        ),
        cardTheme: CardThemeData(
          elevation: 2,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          filled: true,
        ),
      ),
      home: const HomeScreen(),
    );
  }
}
