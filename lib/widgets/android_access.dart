import 'package:flutter/material.dart';

import '../core/android_bridge.dart';
import '../i18n.dart';
import '../theme.dart';
import 'common.dart';

class AndroidAccessCard extends StatefulWidget {
  final bool install;
  const AndroidAccessCard({super.key, required this.install});

  @override
  State<AndroidAccessCard> createState() => _AndroidAccessCardState();
}

class _AndroidAccessCardState extends State<AndroidAccessCard>
    with WidgetsBindingObserver {
  bool _granted = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _check();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _check();
  }

  Future<void> _check() async {
    final access = await AndroidBridge.instance.permissionsStatus();
    if (mounted) {
      setState(
        () => _granted = widget.install ? access.install : access.storage,
      );
    }
  }

  Future<void> _openSettings() {
    return widget.install
        ? AndroidBridge.instance.openInstallSettings()
        : AndroidBridge.instance.openStorageSettings();
  }

  @override
  Widget build(BuildContext context) {
    if (_granted) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: EZColors.banner,
        border: Border.all(color: EZColors.bannerBorder),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.install
                ? t.androidInstallPermissionNeeded
                : t.androidStoragePermissionNeeded,
            style: const TextStyle(
              color: EZColors.warn,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          EZButton(
            t.allowAccess,
            height: 28,
            fontSize: 11,
            onPressed: _openSettings,
          ),
        ],
      ),
    );
  }
}
