import 'package:flutter/material.dart';

import '../core/translator.dart';
import '../i18n.dart';
import '../settings.dart';

/// Shows [text] and, when it isn't in the interface language, swaps in a
/// lazily fetched translation once it arrives. The original stays on screen while
/// the translation loads, or when it fails, or when the user flips
/// "show original".
class TranslatedText extends StatefulWidget {
  const TranslatedText(this.text, {super.key, required this.builder});

  final String text;
  final Widget Function(BuildContext context, String text) builder;

  @override
  State<TranslatedText> createState() => _TranslatedTextState();
}

class _TranslatedTextState extends State<TranslatedText> {
  String? _translated;
  bool _requested = false;
  String? _lang;

  @override
  void didUpdateWidget(TranslatedText old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text) {
      _translated = null;
      _requested = false;
    }
  }

  void _ensureRequested() {
    final lang = Translator.interfaceLanguage();
    if (_lang != lang) {
      // interface language changed: the old translation is for the old one
      _lang = lang;
      _translated = null;
      _requested = false;
    }
    if (_requested) return;
    _requested = true;
    final text = widget.text;
    if (!Translator.needsTranslation(text, lang)) return;
    final hit = Translator.instance.cached(text);
    if (hit != null) {
      _translated = hit;
      return;
    }
    Translator.instance.translate(text).then((r) {
      if (mounted &&
          r != null &&
          widget.text == text &&
          Translator.interfaceLanguage() == lang) {
        setState(() => _translated = r);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        showOriginalText,
        Settings.instance,
        I18n.instance,
      ]),
      builder: (context, _) {
        final on = Translator.enabled && !showOriginalText.value;
        if (on) _ensureRequested();
        return widget.builder(
          context,
          on ? (_translated ?? widget.text) : widget.text,
        );
      },
    );
  }
}
