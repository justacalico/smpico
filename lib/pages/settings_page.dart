import 'dart:io';

import 'package:flutter/material.dart';

import '../core/adb.dart';
import '../core/catalog.dart';
import '../core/downloads.dart';
import '../core/packages.dart';
import '../core/paths.dart';
import '../core/torbox.dart';
import '../core/translator.dart';
import '../core/mcp_server.dart';
import '../core/updater.dart';
import '../i18n.dart';
import '../settings.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/update_dialog.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  bool _testingTorBox = false;
  String? _torboxTestMessage;
  bool? _torboxTestValid;

  @override
  void initState() {
    super.initState();
    // the catalog, updater and MCP rows all show live singleton state —
    // rebuild when any of it changes instead of going stale
    Catalog.instance.addListener(_refresh);
    Updater.instance.addListener(_refresh);
    McpServer.instance.addListener(_refresh);
  }

  @override
  void dispose() {
    Catalog.instance.removeListener(_refresh);
    Updater.instance.removeListener(_refresh);
    McpServer.instance.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      color: EZColors.page,
      padding: const EdgeInsets.all(12),
      child: ListView(
        children: [
          _section(t.interface),
          _row(t.language, t.interfaceLanguageAppliedInstantly, _langPicker()),
          _row(
            t.accentColour,
            t.buttonsHighlightsAndSelectionBatteryAndStatus,
            _accentPicker(),
          ),
          if (!runningOnHeadset) ...[
            _switch(
              t.keepTheHeadsetAwake,
              t.theHeadsetDoesNotFallAsleepWhile,
              'keep_awake',
              true,
            ),
            _switch(
              t.windowsNotifications,
              t.showPopUpNotificationsAboutInstallsBackups,
              'notifications',
              true,
            ),
          ],
          _section(t.files),
          if (!runningOnHeadset)
            _row(
              t.downloadsFolder,
              t.archivesAndUnpackedFoldersDownloadedBySMPico,
              EZButton(
                t.openFolder,
                height: 30,
                onPressed: () async {
                  final d = await AppPaths.downloads();
                  if (context.mounted) {
                    openExternalUrl(context, Uri.file(d.path).toString());
                  }
                },
              ),
            ),
          _row(
            t.appIconsCache,
            t.namesAndIconsOfHeadsetAppsClear,
            EZButton(
              t.clear,
              height: 30,
              onPressed: () => Packages.instance.clearIconCache(),
            ),
          ),
          if (!runningOnHeadset)
            _row(
              t.toolsFolder,
              '',
              EZButton(
                t.openFolder,
                height: 30,
                onPressed: () async {
                  final d = await AppPaths.tools();
                  if (context.mounted) {
                    openExternalUrl(context, Uri.file(d.path).toString());
                  }
                },
              ),
            ),
          _switch(
            t.deleteAfterInstall,
            t.deleteAfterInstallHint,
            'delete_after_install',
            true,
          ),
          _row(
            t.maxConcurrentDownloads,
            t.maxConcurrentDownloadsHint,
            _concurrencyPicker(),
          ),
          _switch(
            t.confirmRemoveDownload,
            t.confirmRemoveDownloadHint,
            'confirm_remove_download',
            true,
          ),
          _section(t.torbox),
          _switch(
            t.torboxEnabled,
            t.torboxEnabledHint,
            'torbox_enabled',
            Settings.torboxEnabledDefault,
            warning: t.torboxExperimentalNote,
          ),
          _row(t.torboxApiKey, t.torboxApiKeyHint, _torboxKeyField()),
          _row(t.torboxOnMiss, t.torboxOnMissHint, _torboxOnMissPicker()),
          if (!runningOnHeadset) ...[
            _section(t.aiAgents),
            _row(
              t.mcpServer,
              t.letsAiAgentsControlSmpicoThrough,
              Switch(
                value: Settings.instance.get('mcp_enabled', false),
                activeThumbColor: EZColors.accent,
                onChanged: (v) {
                  Settings.instance.set('mcp_enabled', v);
                  McpServer.instance.setEnabled(v);
                  setState(() {});
                },
              ),
            ),
            _row(
              t.mcpAddress,
              t.pointYourAgentAtThis,
              SelectableText(
                McpServer.instance.running ? McpServer.instance.url : '—',
                style: EZText.hint,
              ),
            ),
          ],
          _section(t.translation),
          _switch(
            t.translateGamePages,
            t.translateGamePagesHint,
            'translate_enabled',
            true,
          ),
          _row(
            t.translationService,
            t.translationServiceHint,
            _translationProviderPicker(),
          ),
          if (Settings.instance.get('translate_provider', 'google') ==
                  'libre' ||
              Settings.instance.get('translate_libre_url', '').isNotEmpty)
            _row(
              t.libreTranslateAddress,
              t.libreTranslateAddressHint,
              _libreAddress(),
            ),
          _section(t.picolandCatalog),
          _switch(
            t.showGamesWithoutDownloadLinks,
            t.offByDefaultMostEntriesCanOnly,
            'catalog_show_undownloadable',
            false,
          ),
          _row(
            t.catalogAddress,
            t.folderWithManifestJsonCatalogDbAnd,
            _catalogAddress(),
          ),
          _row(
            t.catalogVersion,
            Catalog.instance.version.isEmpty
                ? t.versionIsUnknown
                : Catalog.instance.version,
            EZButton(
              t.checkNow,
              height: 30,
              onPressed: () => Catalog.instance.checkUpdates(),
            ),
          ),
          _row(
            t.downloadedGames,
            t.deleteDownloadedArchivesAndUnpackedGameFolders,
            EZButton(t.clear, height: 30, onPressed: _clearDownloads),
          ),
          _section(t.updates),
          _switch(
            t.checkForUpdatesOnStartup,
            t.newVersionsAreDownloadedAndInstalledWithout,
            'check_updates',
            true,
          ),
          _row(
            t.version,
            Updater.appVersion,
            EZButton(
              _updateActionLabel(),
              height: 30,
              onPressed: _updatesPressed,
            ),
          ),
          _section(t.helpAndReset),
          _row(
            t.resetAllSettings,
            t.languageColourTogglesFoldersSavedCommandsEverything,
            EZButton(
              t.reset,
              color: EZColors.bad,
              textColor: Colors.white,
              height: 30,
              onPressed: _resetAll,
            ),
          ),
          if (!runningOnHeadset) ...[
            _section(t.developer),
            _row(
              t.report,
              t.savesEverythingAboutThisSessionHeadsetInfo,
              EZButton(t.createReport, height: 30, onPressed: _report),
            ),
          ],
          const SizedBox(height: 24),
        ],
      ),
    );
  }

  String _updateActionLabel() {
    final updater = Updater.instance;
    return switch (updater.stage) {
      UpdateStage.downloading => '${(updater.downloadProgress * 100).round()}%',
      UpdateStage.ready => t.installUpdate,
      UpdateStage.available => t.downloadAndInstall,
      UpdateStage.error when updater.available != null => t.retry,
      _ => t.checkNow,
    };
  }

  Future<void> _updatesPressed() async {
    final updater = Updater.instance;
    if (updater.available != null &&
        updater.stage != UpdateStage.idle &&
        updater.stage != UpdateStage.checking) {
      await showDialog<void>(
        context: context,
        builder: (_) => const UpdateDialog(),
      );
      return;
    }
    await updater.check();
    if (!mounted) return;
    if (updater.available != null) {
      await showDialog<void>(
        context: context,
        builder: (_) => const UpdateDialog(),
      );
      return;
    }
    toast(
      context,
      updater.error != null ? updater.error! : t.youHaveTheLatestVersion,
    );
  }

  Widget _section(String t) => Padding(
    padding: const EdgeInsets.only(top: 18, bottom: 8),
    child: Text(t.toUpperCase(), style: EZText.group),
  );

  Widget _row(String label, String hint, Widget trailing, {String? warning}) {
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: cardDecoration(),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: const TextStyle(
                    color: Color(0xFFE4E4E4),
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (hint.isNotEmpty) Text(hint, style: EZText.hint),
                if (warning != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.science_outlined,
                          size: 13,
                          color: EZColors.warn,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            warning,
                            style: const TextStyle(
                              color: EZColors.warn,
                              fontSize: 11,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          trailing,
        ],
      ),
    );
  }

  Widget _concurrencyPicker() {
    final v = Settings.instance.get<int>('max_concurrent_downloads', 3);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        EZIconButton(
          Icons.remove,
          size: 26,
          onPressed: v <= 1
              ? null
              : () {
                  Settings.instance.set('max_concurrent_downloads', v - 1);
                  setState(() {});
                },
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Text('$v', style: EZText.section),
        ),
        EZIconButton(
          Icons.add,
          size: 26,
          onPressed: () {
            Settings.instance.set('max_concurrent_downloads', v + 1);
            setState(() {});
          },
        ),
      ],
    );
  }

  Widget _switch(
    String label,
    String hint,
    String key,
    bool def, {
    String? warning,
  }) {
    final v = Settings.instance.get(key, def);
    return _row(
      label,
      hint,
      warning: warning,
      Switch(
        value: v,
        activeThumbColor: EZColors.accent,
        onChanged: (nv) {
          Settings.instance.set(key, nv);
          setState(() {});
        },
      ),
    );
  }

  Widget _langPicker() {
    return DropdownButton<String>(
      value: Settings.instance.get('language', 'system'),
      dropdownColor: EZColors.card,
      underline: const SizedBox(),
      style: const TextStyle(fontSize: 12, color: EZColors.text),
      items: [
        DropdownMenuItem(value: 'system', child: Text(t.systemLanguage)),
        const DropdownMenuItem(value: 'en', child: Text('English')),
        const DropdownMenuItem(value: 'ru', child: Text('Русский')),
        const DropdownMenuItem(value: 'zh-CN', child: Text('简体中文')),
      ],
      onChanged: (v) {
        if (v == null) return;
        I18n.instance.applySaved(v);
        Settings.instance.set('language', v);
        setState(() {});
      },
    );
  }

  String _colorName(String k) => switch (k) {
    'Green' => t.green,
    'Blue' => t.blue,
    'Purple' => t.purple,
    'Pink' => t.pink,
    'Orange' => t.orange,
    'Teal' => t.teal,
    'Yellow' => t.yellow,
    'Red' => t.red,
    _ => k,
  };

  Widget _accentPicker() {
    final cur = Settings.instance.get('accent', 'Green');
    return DropdownButton<String>(
      value: EZColors.accentChoices.containsKey(cur) ? cur : 'Green',
      dropdownColor: EZColors.card,
      underline: const SizedBox(),
      style: const TextStyle(fontSize: 12),
      items: EZColors.accentChoices.keys
          .map(
            (k) => DropdownMenuItem(
              value: k,
              child: Row(
                children: [
                  Container(
                    width: 12,
                    height: 12,
                    decoration: BoxDecoration(
                      color: EZColors.accentChoices[k],
                      borderRadius: BorderRadius.circular(6),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(_colorName(k)),
                ],
              ),
            ),
          )
          .toList(),
      onChanged: (v) {
        if (v == null) return;
        EZColors.applyAccent(v);
        Settings.instance.set('accent', v);
        setState(() {});
      },
    );
  }

  Widget _translationProviderPicker() {
    final cur = Settings.instance.get('translate_provider', 'google');
    return DropdownButton<String>(
      value: Translator.providerIds.contains(cur) ? cur : 'google',
      dropdownColor: EZColors.card,
      underline: const SizedBox(),
      style: const TextStyle(fontSize: 12, color: EZColors.text),
      items: [
        DropdownMenuItem(value: 'google', child: Text(t.translationGoogle)),
        DropdownMenuItem(value: 'mymemory', child: Text(t.translationMyMemory)),
        DropdownMenuItem(value: 'libre', child: Text(t.translationLibre)),
      ],
      onChanged: (v) {
        if (v == null) return;
        Settings.instance.set('translate_provider', v);
        setState(() {});
      },
    );
  }

  Widget _libreAddress() {
    return SizedBox(
      width: 240,
      child: TextFormField(
        initialValue: Settings.instance.get('translate_libre_url', ''),
        style: const TextStyle(fontSize: 12, color: EZColors.textBright),
        decoration: InputDecoration(
          isDense: true,
          hintText: 'http://localhost:5000',
          hintStyle: EZText.hint,
          filled: true,
          fillColor: EZColors.consoleBg,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: const BorderSide(color: Color(0xFF2C2C2C)),
          ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 8,
            vertical: 8,
          ),
        ),
        onChanged: (v) =>
            Settings.instance.set('translate_libre_url', v.trim()),
      ),
    );
  }

  Widget _torboxOnMissPicker() {
    final cur = Settings.instance.get<String>('torbox_on_miss', 'fetch');
    return DropdownButton<String>(
      value: cur == 'original' ? 'original' : 'fetch',
      dropdownColor: EZColors.card,
      underline: const SizedBox(),
      style: const TextStyle(fontSize: 12, color: EZColors.text),
      items: [
        DropdownMenuItem(value: 'fetch', child: Text(t.torboxOnMissFetch)),
        DropdownMenuItem(
          value: 'original',
          child: Text(t.torboxOnMissOriginal),
        ),
      ],
      onChanged: (v) {
        if (v == null) return;
        Settings.instance.set('torbox_on_miss', v);
        setState(() {});
      },
    );
  }

  Widget _torboxKeyField() {
    final key = Settings.instance.get<String>('torbox_api_key', '');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 200,
              child: TextFormField(
                initialValue: key,
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                style: const TextStyle(
                  fontSize: 12,
                  color: EZColors.textBright,
                ),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '••••••••',
                  hintStyle: EZText.hint,
                  filled: true,
                  fillColor: EZColors.consoleBg,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: const BorderSide(color: Color(0xFF2C2C2C)),
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 8,
                  ),
                ),
                onChanged: (v) {
                  Settings.instance.set('torbox_api_key', v.trim());
                  Downloads.instance.syncTorBoxKey();
                  if (_torboxTestMessage != null || _torboxTestValid != null) {
                    setState(() {
                      _torboxTestMessage = null;
                      _torboxTestValid = null;
                    });
                  }
                },
              ),
            ),
            const SizedBox(width: 8),
            EZButton(
              _testingTorBox ? t.torboxTesting : t.torboxTest,
              height: 30,
              onPressed: _testingTorBox ? null : _testTorBoxKey,
            ),
          ],
        ),
        if (_torboxTestMessage != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              _torboxTestMessage!,
              style: EZText.hint.copyWith(
                color: _torboxTestValid == true ? EZColors.ok : EZColors.bad,
              ),
            ),
          ),
      ],
    );
  }

  Future<void> _testTorBoxKey() async {
    final key = Settings.instance.get<String>('torbox_api_key', '').trim();
    if (key.isEmpty) {
      setState(() {
        _torboxTestValid = false;
        _torboxTestMessage = t.torboxKeyInvalid;
      });
      return;
    }
    setState(() {
      _testingTorBox = true;
      _torboxTestMessage = null;
      _torboxTestValid = null;
    });
    final res = await Downloads.instance.torbox.checkKey(apiKey: key);
    if (!mounted) return;
    setState(() {
      _testingTorBox = false;
      if (res.isOk && res.data != null) {
        _torboxTestValid = true;
        _torboxTestMessage = t.torboxKeyValid(arg1: res.data!.planName);
      } else if (res.outcome == TorBoxOutcome.keyUnusable) {
        _torboxTestValid = false;
        _torboxTestMessage = t.torboxKeyInvalid;
      } else {
        _torboxTestValid = false;
        _torboxTestMessage = res.detail ?? t.torboxKeyInvalid;
      }
    });
  }

  Widget _catalogAddress() {
    final cur = Settings.instance.get('catalog_address', '');
    return SizedBox(
      width: 240,
      child: TextFormField(
        initialValue: cur,
        style: const TextStyle(fontSize: 12, color: EZColors.textBright),
        decoration: InputDecoration(
          isDense: true,
          hintText: Catalog.upstreamBase,
          hintStyle: EZText.hint,
          filled: true,
          fillColor: EZColors.consoleBg,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: const BorderSide(color: Color(0xFF2C2C2C)),
          ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 8,
            vertical: 8,
          ),
        ),
        onChanged: (v) => Settings.instance.set('catalog_address', v),
      ),
    );
  }

  Future<void> _clearDownloads() async {
    final d = await AppPaths.downloads();
    var freed = 0;
    var count = 0;
    if (await d.exists()) {
      await for (final e in d.list()) {
        // leave in-flight .part files — deleting one mid-write breaks the job
        if (e.path.endsWith('.part')) continue;
        try {
          if (e is File) freed += await e.length();
          await e.delete(recursive: true);
          count++;
        } catch (_) {}
      }
    }
    if (mounted) {
      toast(context, t.freedFolders(arg1: _fmtBytes(freed), arg2: count));
    }
  }

  Future<void> _resetAll() async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: EZColors.panel,
        title: Text(t.resetAllSettings, style: EZText.section),
        content: Text(
          t.allSMPicoSettingsWillReturnToDefaults,
          style: EZText.label,
        ),
        actions: [
          EZButton(t.cancel, onPressed: () => Navigator.pop(context, false)),
          EZButton(
            t.reset,
            color: EZColors.bad,
            textColor: Colors.white,
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );
    if (yes == true) {
      EZColors.applyAccent('Green');
      I18n.instance.applySaved('system');
      await Settings.instance.resetAll();
      if (mounted) setState(() {});
    }
  }

  Future<void> _report() async {
    final f = await Packages.instance.createReport();
    if (mounted) {
      toast(context, t.reportSaved(arg1: f.path));
    }
  }

  String _fmtBytes(int b) {
    const u = ['B', 'KB', 'MB', 'GB'];
    var v = b.toDouble();
    var i = 0;
    while (v >= 1024 && i < u.length - 1) {
      v /= 1024;
      i++;
    }
    return '${v.toStringAsFixed(1)} ${u[i]}';
  }
}
