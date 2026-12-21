import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:window_manager/window_manager.dart';

import 'i18n.dart';
import 'app.dart';
import 'settings.dart';
import 'theme.dart';
import 'core/devices.dart';
import 'core/catalog.dart';
import 'core/downloads.dart';
import 'core/mcp_server.dart';
import 'core/translator.dart';
import 'core/updater.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Settings.instance.init();
  EZColors.applyAccent(Settings.instance.get('accent', 'Green'));

  final desktop = Platform.isWindows || Platform.isMacOS || Platform.isLinux;
  final window = desktop ? WindowManager.instance.getCurrent() : null;
  if (window != null) {
    window.setSize(const Size(1280, 800).toNative(), false);
    window.minimumSize = const Size(560, 480).toNative();
    window.center();
    window.backgroundColor = EZColors.page.toNative();
    window.isVisibleInTaskbar = true;
    window.titleBarStyle = TitleBarStyle.hidden;
    window.title = 'SMPico';
    window.show();
    window.focus();
  }

  Devices.instance.start();
  Catalog.instance.init();
  Downloads.instance.init();
  McpServer.instance.init();
  Translator.instance.init();
  Updater.instance.init();
  if (Settings.instance.get('check_updates', true)) {
    Updater.instance.check();
  }

  runApp(TranslationProvider(child: const SMPicoApp()));
}

class SMPicoApp extends StatelessWidget {
  const SMPicoApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Settings.instance,
      builder: (context, _) => MaterialApp(
        title: 'SMPico',
        debugShowCheckedModeBanner: false,
        locale: TranslationProvider.of(context).locale.flutterLocale,
        supportedLocales: AppLocaleUtils.supportedLocales,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: buildEZTheme(),
        home: const MainWindow(),
      ),
    );
  }
}
