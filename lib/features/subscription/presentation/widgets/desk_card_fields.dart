import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:webview_windows/webview_windows.dart';

import '../../../../core/desktop/desk_glass.dart';

/// Lets the page start a payment in the card fields.
class DeskCardFieldsController {
  _DeskCardFieldsState? _state;

  /// Confirms the card with Stripe for this PaymentIntent (3-D Secure, if
  /// the bank asks, opens inside the fields' own view).
  Future<void> pay(String clientSecret) async => _state?._pay(clientSecret);
}

/// The computer's card fields (owner 11-12, round 3: pay INSIDE the app,
/// never out to a website). Stripe's own secure fields (Stripe.js) in an
/// embedded WebView2, styled in the liver glass: the card goes straight to
/// Stripe — never through FYONA's code or server (same as the phones'
/// CardField). Only on Windows; anywhere else [onUnavailable] fires.
class DeskCardFields extends StatefulWidget {
  const DeskCardFields({
    super.key,
    required this.controller,
    required this.frameUrl,
    required this.publishableKey,
    required this.lang,
    required this.labels,
    required this.onComplete,
    required this.onResult,
    required this.onUnavailable,
    this.preview = false,
  });

  final DeskCardFieldsController controller;
  final String frameUrl;
  final String publishableKey;
  final String lang;

  /// number / exp / cvc.
  final Map<String, String> labels;
  final ValueChanged<bool> onComplete;
  final void Function(bool ok, String message) onResult;
  final VoidCallback onUnavailable;

  /// The test machine (not Windows): the same fields drawn, not live.
  final bool preview;

  /// Whether this PC can show the live fields.
  static bool get supported => Platform.isWindows;

  @override
  State<DeskCardFields> createState() => _DeskCardFieldsState();
}

class _DeskCardFieldsState extends State<DeskCardFields> {
  WebviewController? _web;
  StreamSubscription<dynamic>? _messages;
  bool _ready = false;
  bool _expanded = false;

  static const double _height = 214;
  static const double _challengeHeight = 600;

  @override
  void initState() {
    super.initState();
    widget.controller._state = this;
    if (!widget.preview) unawaited(_start());
  }

  Future<void> _start() async {
    try {
      final web = WebviewController();
      await web.initialize();
      await web.setBackgroundColor(Colors.transparent);
      await web.setPopupWindowPolicy(WebviewPopupWindowPolicy.deny);
      _messages = web.webMessage.listen(_onMessage, onError: (_) {});
      await web.loadUrl(widget.frameUrl);
      if (!mounted) {
        await web.dispose();
        return;
      }
      setState(() => _web = web);
    } catch (_) {
      // No WebView2 runtime on this PC.
      if (mounted) widget.onUnavailable();
    }
  }

  void _onMessage(dynamic m) {
    if (m is! Map || !mounted) return;
    switch (m['type']) {
      case 'loaded':
        final cfg = jsonEncode({
          'publishableKey': widget.publishableKey,
          'lang': widget.lang,
          'labels': widget.labels,
        });
        unawaited(_web?.executeScript('fyonaInit($cfg)'));
      case 'ready':
        setState(() => _ready = true);
      case 'state':
        widget.onComplete(m['complete'] == true);
      case 'busy':
        setState(() => _expanded = true);
      case 'result':
        setState(() => _expanded = false);
        widget.onResult(m['ok'] == true, '${m['message'] ?? ''}');
      case 'fatal':
        widget.onUnavailable();
    }
  }

  Future<void> _pay(String clientSecret) async {
    await _web?.executeScript('fyonaPay(${jsonEncode(clientSecret)})');
  }

  @override
  void dispose() {
    if (identical(widget.controller._state, this)) widget.controller._state = null;
    unawaited(_messages?.cancel());
    unawaited(_web?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.preview) return _Preview(labels: widget.labels);
    final web = _web;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 320),
      curve: Curves.easeOutCubic,
      height: _expanded ? _challengeHeight : _height,
      child: Stack(
        children: [
          if (web != null)
            Positioned.fill(
              child: AnimatedOpacity(
                opacity: _ready ? 1 : 0,
                duration: const Duration(milliseconds: 260),
                child: Webview(web),
              ),
            ),
          if (!_ready) Positioned.fill(child: _Preview(labels: widget.labels, loading: true)),
        ],
      ),
    );
  }
}

/// The fields as the live page draws them: while it loads, and on the test
/// machine (no WebView2 there).
class _Preview extends StatelessWidget {
  const _Preview({required this.labels, this.loading = false});
  final Map<String, String> labels;
  final bool loading;

  Widget _box(String label, String hint, {Widget? lead}) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 4, bottom: 7),
            child: Text(label, style: DeskGlass.text(13, weight: FontWeight.w700, alpha: .82)),
          ),
          Container(
            height: 52,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            decoration: BoxDecoration(
              color: Colors.white.withAlpha(23),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Colors.white.withAlpha(66), width: 1.3),
            ),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Row(
                children: [
                  if (lead != null) ...[lead, const SizedBox(width: 12)],
                  Text(hint, style: DeskGlass.text(16.5, weight: FontWeight.w600, alpha: .5).copyWith(letterSpacing: .6)),
                ],
              ),
            ),
          ),
        ],
      );

  @override
  Widget build(BuildContext context) => SizedBox(
        height: _DeskCardFieldsState._height,
        child: Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _box(labels['number'] ?? '', '1234 1234 1234 1234',
                    lead: Icon(Icons.credit_card_rounded, size: 22, color: Colors.white.withAlpha(200))),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(child: _box(labels['exp'] ?? '', 'MM / YY')),
                    const SizedBox(width: 12),
                    Expanded(child: _box(labels['cvc'] ?? '', 'CVC')),
                  ],
                ),
              ],
            ),
            if (loading)
              const Positioned(
                top: 0,
                left: 4,
                child: SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                ),
              ),
          ],
        ),
      );
}
