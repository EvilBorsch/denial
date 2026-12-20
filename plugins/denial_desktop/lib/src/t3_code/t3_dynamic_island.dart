import 'dart:async';
import 'dart:math' as math;

import 'package:denial_flutter_sdk/effects.dart';
import 'package:denial_flutter_sdk/input.dart';
import 'package:denial_flutter_sdk/motion.dart';
import 'package:denial_flutter_sdk/rendering.dart';
import 'package:denial_flutter_sdk/settings.dart';
import 'package:denial_flutter_sdk/shell_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 't3_code_controller.dart';
import 't3_code_models.dart';

/// Theme-adaptive Liquid Glass tokens derived from Denial's active
/// [ShellThemeData] so every T3 Bubble surface belongs natively to both Light
/// and Dark modes.
@immutable
class _T3BubblePalette {
  const _T3BubblePalette({
    required this.isDark,
    required this.glassBg,
    required this.glassElevated,
    required this.subtleFill,
    required this.border,
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    required this.shadow,
    required this.accent,
    required this.accentSoft,
    required this.accentBorder,
    required this.onAccent,
    required this.success,
    required this.successSoft,
    required this.coral,
    required this.coralSoft,
    required this.amber,
  });

  factory _T3BubblePalette.of(BuildContext context) {
    final theme = context.shellTheme;
    final colors = context.shellColors;
    final isDark = colors.brightness == Brightness.dark;
    final accent = theme.accentPalette.primary;
    final alpha = theme.effectivePanelOpacity.clamp(0.78, 0.96);

    return _T3BubblePalette(
      isDark: isDark,
      glassBg: colors.panelBackground.withValues(alpha: alpha),
      glassElevated: colors.panelBackgroundBottom.withValues(
        alpha: (alpha + 0.06).clamp(0.86, 0.98),
      ),
      subtleFill: isDark
          ? const Color(0x14FFFFFF)
          : const Color(0x0D1B1B24),
      border: isDark
          ? const Color(0x28FFFFFF)
          : const Color(0x221B1B24),
      textPrimary: colors.textPrimary,
      textSecondary: colors.textSecondary,
      textTertiary: colors.textTertiary,
      shadow: colors.shadow,
      accent: accent,
      accentSoft: accent.withValues(alpha: isDark ? 0.22 : 0.14),
      accentBorder: accent.withValues(alpha: isDark ? 0.52 : 0.36),
      onAccent: theme.accentPalette.onPrimary,
      success: isDark ? const Color(0xFF4ADE80) : const Color(0xFF16A34A),
      successSoft: isDark
          ? const Color(0x284ADE80)
          : const Color(0x1F16A34A),
      coral: isDark ? const Color(0xFFF87171) : const Color(0xFFDC2626),
      coralSoft: isDark
          ? const Color(0x28EF4444)
          : const Color(0x1FDC2626),
      amber: isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706),
    );
  }

  final bool isDark;
  final Color glassBg;
  final Color glassElevated;
  final Color subtleFill;
  final Color border;
  final Color textPrimary;
  final Color textSecondary;
  final Color textTertiary;
  final Color shadow;
  final Color accent;
  final Color accentSoft;
  final Color accentBorder;
  final Color onAccent;
  final Color success;
  final Color successSoft;
  final Color coral;
  final Color coralSoft;
  final Color amber;

  BoxDecoration glassDecoration({
    required BorderRadius borderRadius,
    Color? borderColor,
    Color? fillColor,
    double shadowBlur = 24,
    double shadowOffsetY = 10,
  }) {
    return BoxDecoration(
      color: fillColor ?? glassBg,
      borderRadius: borderRadius,
      border: Border.all(color: borderColor ?? border, width: 1),
      boxShadow: <BoxShadow>[
        BoxShadow(
          color: shadow.withValues(alpha: isDark ? 0.50 : 0.16),
          blurRadius: shadowBlur,
          offset: Offset(0, shadowOffsetY),
        ),
      ],
    );
  }
}

/// Dedicated record/mic pill button for the desktop taskbar.
class T3TopBarVoiceButton extends ConsumerStatefulWidget {
  const T3TopBarVoiceButton({required this.horizontal, super.key});

  final bool horizontal;

  @override
  ConsumerState<T3TopBarVoiceButton> createState() =>
      _T3TopBarVoiceButtonState();
}

class _T3TopBarVoiceButtonState extends ConsumerState<T3TopBarVoiceButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final enabled = ref.watch(
      shellSettingsProvider.select((s) => s.t3Code.enabled),
    );
    if (!enabled) return const SizedBox.shrink();

    final voicePhase = ref.watch(
      t3CodeControllerProvider.select((s) => s.voicePhase),
    );
    final recording = voicePhase == T3VoicePhase.recording;
    final busy =
        voicePhase == T3VoicePhase.connecting ||
        voicePhase == T3VoicePhase.finishing ||
        voicePhase == T3VoicePhase.sending;
    final theme = context.shellTheme;
    final colors = context.shellColors;
    final p = _T3BubblePalette.of(context);

    final bg = recording
        ? p.coral
        : busy
        ? p.accentSoft
        : _hovered
        ? colors.surfaceContainerHighest
        : theme.cardColor(colors.surfaceContainerHigh);
    final fg = recording
        ? Colors.white
        : busy
        ? p.accent
        : colors.textPrimary;

    return Semantics(
      button: true,
      label: recording
          ? 'Остановить и отправить голосовой запрос T3'
          : 'Голосовой запрос в T3 Code',
      child: MouseRegion(
        cursor: ShellMouseCursors.link,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => unawaited(
            ref.read(t3CodeControllerProvider.notifier).toggleVoice(),
          ),
          onSecondaryTap: () =>
              ref.read(t3CodeControllerProvider.notifier).toggleExpanded(),
          onLongPress: () =>
              ref.read(t3CodeControllerProvider.notifier).toggleExpanded(),
          child: AnimatedContainer(
            duration: Motion.pill,
            curve: Motion.standard,
            padding: widget.horizontal
                ? const EdgeInsets.symmetric(horizontal: 10)
                : const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: recording
                    ? p.coral.withValues(alpha: 0.6)
                    : busy
                    ? p.accentBorder
                    : colors.hairlineSoft,
              ),
            ),
            child: Center(
              child: Icon(
                recording
                    ? Icons.stop_rounded
                    : busy
                    ? Icons.graphic_eq_rounded
                    : Icons.mic_rounded,
                size: 16,
                color: fg,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Top-bar Dynamic Island bubble mounted strictly in the empty center of the
/// tablet status bar / desktop top bar.
///
/// Zero pixels overlap application windows or fullscreen video. Stays
/// completely hidden when idle and never runs a continuous 120 Hz ticker during
/// background agent runs (preserving stepped 30 Hz VRR idle).
class T3DynamicIslandPill extends ConsumerStatefulWidget {
  const T3DynamicIslandPill({
    required this.compact,
    this.horizontal = true,
    super.key,
  });

  /// True in the tablet status bar (narrow height); false in the desktop bar.
  final bool compact;
  final bool horizontal;

  @override
  ConsumerState<T3DynamicIslandPill> createState() =>
      _T3DynamicIslandPillState();
}

class _T3DynamicIslandPillState extends ConsumerState<T3DynamicIslandPill> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final enabled = ref.watch(
      shellSettingsProvider.select((s) => s.t3Code.enabled),
    );
    if (!enabled) return const SizedBox.shrink();

    final state = ref.watch(t3CodeControllerProvider);
    final controller = ref.read(t3CodeControllerProvider.notifier);
    final running = state.runningThreads;
    final hasUnread = state.unreadCompletedThreadIds.isNotEmpty;
    final peek = state.peekThread;
    final primary = peek ?? state.primaryThread;

    final p = _T3BubblePalette.of(context);
    final pillHeight = widget.compact ? 25.0 : 31.0;
    final maxWidth = state.isVoiceActive
        ? (widget.compact ? 360.0 : 440.0)
        : (widget.compact ? 280.0 : 360.0);

    Widget inner;
    Color borderColor = p.border;
    VoidCallback onTap = controller.toggleExpanded;

    if (state.isVoiceActive) {
      final isRecording = state.voicePhase == T3VoicePhase.recording;
      borderColor = isRecording
          ? p.coral.withValues(alpha: 0.62)
          : p.accentBorder;
      final committed = state.voiceCommitted.trim();
      final tentative = state.voiceTentative.trim();
      final fallbackLabel = switch (state.voicePhase) {
        T3VoicePhase.connecting => 'Подключаю GigaAM...',
        T3VoicePhase.finishing => 'Распознавание...',
        T3VoicePhase.sending => 'Отправляю в T3...',
        _ => 'Слушаю...',
      };
      onTap = () {
        if (isRecording) {
          unawaited(controller.finishVoiceAndSend());
        }
      };
      inner = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _OrganicWaveform(
            bars: state.voiceWaveform,
            height: widget.compact ? 12 : 15,
            barWidth: widget.compact ? 2.2 : 2.6,
            gap: widget.compact ? 1.8 : 2.2,
            color: isRecording ? p.coral : p.accent,
          ),
          const SizedBox(width: 8),
          Flexible(
            child: (committed.isEmpty && tentative.isEmpty)
                ? Text(
                    fallbackLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: p.textSecondary,
                      fontSize: widget.compact ? 11.5 : 12.5,
                      fontWeight: FontWeight.w500,
                      decoration: TextDecoration.none,
                    ),
                  )
                : Text.rich(
                    TextSpan(
                      children: [
                        if (committed.isNotEmpty)
                          TextSpan(
                            text: committed,
                            style: TextStyle(
                              color: p.textPrimary,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        if (committed.isNotEmpty && tentative.isNotEmpty)
                          const TextSpan(text: ' '),
                        if (tentative.isNotEmpty)
                          TextSpan(
                            text: tentative,
                            style: TextStyle(
                              color: p.textSecondary,
                              fontWeight: FontWeight.w400,
                            ),
                          ),
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: widget.compact ? 11.5 : 12.5,
                      decoration: TextDecoration.none,
                    ),
                  ),
          ),
          if (isRecording) ...[
            const SizedBox(width: 7),
            _PillActionDot(
              icon: Icons.arrow_forward_rounded,
              background: p.success,
              foreground: const Color(0xFF062812),
              tooltip: 'Отправить',
              size: widget.compact ? 19 : 22,
              onTap: () => unawaited(controller.finishVoiceAndSend()),
            ),
            const SizedBox(width: 4),
            _PillActionDot(
              icon: Icons.close_rounded,
              background: p.subtleFill,
              foreground: p.textSecondary,
              tooltip: 'Отмена',
              size: widget.compact ? 19 : 22,
              onTap: () => unawaited(controller.cancelVoice()),
            ),
          ],
        ],
      );
    } else if (state.errorMessage != null || state.statusNotice != null) {
      final isErr = state.errorMessage != null;
      borderColor = isErr
          ? p.coral.withValues(alpha: 0.60)
          : p.accentBorder;
      inner = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isErr ? Icons.error_outline_rounded : Icons.auto_awesome_rounded,
            size: 13.5,
            color: isErr ? p.coral : p.accent,
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              state.errorMessage ?? state.statusNotice ?? '',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: p.textPrimary,
                fontSize: widget.compact ? 11.5 : 12,
                fontWeight: FontWeight.w500,
                decoration: TextDecoration.none,
              ),
            ),
          ),
        ],
      );
    } else if (peek != null) {
      // Non-intrusive completion bloom strictly inside the top bar (0 px over
      // windows/video). Tapping opens the thread; otherwise settles cleanly.
      final isErr = peek.status == T3ThreadStatus.failed;
      final isWait = peek.needsAttention;
      final color = isErr
          ? p.coral
          : isWait
          ? p.amber
          : p.success;
      borderColor = color.withValues(alpha: 0.62);
      onTap = () => controller.expand(threadId: peek.id);
      final tag = isErr
          ? 'Ошибка'
          : isWait
          ? 'Вопрос'
          : 'Готово';
      inner = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isErr
                ? Icons.error_outline_rounded
                : isWait
                ? Icons.help_outline_rounded
                : Icons.check_circle_rounded,
            size: 13.5,
            color: color,
          ),
          const SizedBox(width: 6),
          Text(
            '$tag · ',
            style: TextStyle(
              color: color,
              fontSize: widget.compact ? 11.5 : 12.5,
              fontWeight: FontWeight.w600,
              decoration: TextDecoration.none,
            ),
          ),
          Flexible(
            child: Text(
              peek.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: p.textPrimary,
                fontSize: widget.compact ? 11.5 : 12.5,
                fontWeight: FontWeight.w500,
                decoration: TextDecoration.none,
              ),
            ),
          ),
        ],
      );
    } else if (running.isNotEmpty) {
      final lead = running.first;
      borderColor = p.accentBorder;
      final stepText =
          state.selectedThreadDetail?.threadId == lead.id &&
              (state.selectedThreadDetail?.activeStepSummary?.isNotEmpty ??
                  false)
          ? state.selectedThreadDetail!.activeStepSummary!
          : lead.title;
      inner = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: p.accent,
            ),
          ),
          const SizedBox(width: 7),
          Flexible(
            child: Text(
              stepText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: p.textPrimary,
                fontSize: widget.compact ? 11.5 : 12.5,
                fontWeight: FontWeight.w500,
                decoration: TextDecoration.none,
              ),
            ),
          ),
          if (running.length > 1) ...[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: p.accentSoft,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                '${running.length}',
                style: TextStyle(
                  color: p.accent,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  decoration: TextDecoration.none,
                ),
              ),
            ),
          ],
        ],
      );
    } else if (hasUnread && primary != null) {
      borderColor = p.success.withValues(alpha: 0.52);
      inner = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.check_circle_rounded,
            size: 13.5,
            color: p.success,
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              primary.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: p.textPrimary,
                fontSize: widget.compact ? 11.5 : 12.5,
                fontWeight: FontWeight.w600,
                decoration: TextDecoration.none,
              ),
            ),
          ),
        ],
      );
    } else {
      return const SizedBox.shrink();
    }

    return MouseRegion(
      cursor: ShellMouseCursors.link,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 220),
          curve: Motion.standard,
          height: pillHeight,
          constraints: BoxConstraints(
            minWidth: widget.compact ? 42 : 68,
            maxWidth: maxWidth,
          ),
          padding: EdgeInsets.symmetric(
            horizontal: state.isVoiceActive
                ? (widget.compact ? 8 : 10)
                : (widget.compact ? 10 : 12),
          ),
          decoration: p.glassDecoration(
            borderRadius: BorderRadius.circular(999),
            borderColor: borderColor,
            fillColor: _hovered ? p.glassElevated : p.glassBg,
            shadowBlur: 12,
            shadowOffsetY: 3,
          ),
          child: Center(widthFactor: 1, child: inner),
        ),
      ),
    );
  }
}

class _PillActionDot extends StatelessWidget {
  const _PillActionDot({
    required this.icon,
    required this.background,
    required this.foreground,
    required this.tooltip,
    required this.onTap,
    this.size = 20,
  });

  final IconData icon;
  final Color background;
  final Color foreground;
  final String tooltip;
  final VoidCallback onTap;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: tooltip,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            color: background,
            shape: BoxShape.circle,
          ),
          child: Icon(icon, size: size * 0.64, color: foreground),
        ),
      ),
    );
  }
}

/// Custom-painted smooth capsule waveform driven directly by microphone RMS
/// levels (zero per-bar widget animations).
class _OrganicWaveform extends StatelessWidget {
  const _OrganicWaveform({
    required this.bars,
    required this.height,
    required this.color,
    this.barWidth = 2.6,
    this.gap = 2.0,
  });

  final List<double> bars;
  final double height;
  final Color color;
  final double barWidth;
  final double gap;

  @override
  Widget build(BuildContext context) {
    final count = math.min(bars.length, 8);
    if (count == 0) return const SizedBox.shrink();
    final width = count * barWidth + (count - 1) * gap;
    return SizedBox(
      width: width,
      height: height,
      child: CustomPaint(
        painter: _WaveformPainter(
          bars: bars.length > count
              ? bars.sublist(bars.length - count)
              : bars,
          color: color,
          barWidth: barWidth,
          gap: gap,
        ),
      ),
    );
  }
}

class _WaveformPainter extends CustomPainter {
  const _WaveformPainter({
    required this.bars,
    required this.color,
    required this.barWidth,
    required this.gap,
  });

  final List<double> bars;
  final Color color;
  final double barWidth;
  final double gap;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    final radius = Radius.circular(barWidth / 2);
    for (var i = 0; i < bars.length; i++) {
      final level = bars[i].clamp(0.14, 1.0);
      final h = math.max(barWidth, level * size.height);
      final left = i * (barWidth + gap);
      final top = (size.height - h) / 2;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(left, top, barWidth, h),
          radius,
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _WaveformPainter oldDelegate) =>
      oldDelegate.color != color || !identical(oldDelegate.bars, bars);
}

/// Expanded Liquid Glass Bubble Sheet that drops down cleanly from the
/// top-center Dynamic Island pill **only when explicitly tapped by the user**.
///
/// Draws zero widgets and captures zero input while collapsed so windows and
/// fullscreen video are never obstructed.
class T3DynamicIslandOverlay extends ConsumerStatefulWidget {
  const T3DynamicIslandOverlay({super.key, this.mobile = false});

  final bool mobile;

  @override
  ConsumerState<T3DynamicIslandOverlay> createState() =>
      _T3DynamicIslandOverlayState();
}

class _T3DynamicIslandOverlayState extends ConsumerState<T3DynamicIslandOverlay>
    with SingleTickerProviderStateMixin {
  final TextEditingController _replyController = TextEditingController();
  final FocusNode _replyFocus = FocusNode(debugLabel: 't3-bubble-reply');
  final ScrollController _scrollController = ScrollController();

  late final AnimationController _sheetAnim = AnimationController.unbounded(
    vsync: this,
    value: 0,
  );
  bool _sheetVisible = false;

  @override
  void dispose() {
    _sheetAnim.dispose();
    _replyController.dispose();
    _replyFocus.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _syncSheetAnimation(bool expanded) {
    if (expanded) {
      if (!_sheetVisible) {
        _sheetVisible = true;
      }
      if (_sheetAnim.value < 0.99 || _sheetAnim.velocity <= 0) {
        springTo(
          _sheetAnim,
          1.0,
          spring: Motion.snappy,
          telemetryLabel: 't3-bubble-open',
        );
      }
    } else if (_sheetVisible) {
      springTo(
        _sheetAnim,
        0.0,
        spring: Motion.snappy,
        telemetryLabel: 't3-bubble-close',
      ).whenCompleteOrCancel(() {
        if (mounted &&
            !ref.read(t3CodeControllerProvider).expanded &&
            _sheetAnim.value <= 0.02) {
          setState(() => _sheetVisible = false);
        }
      });
    }
  }

  void _sendReply(String? threadId) {
    final text = _replyController.text.trim();
    if (text.isEmpty) return;
    _replyController.clear();
    unawaited(
      ref
          .read(t3CodeControllerProvider.notifier)
          .sendTextPrompt(text, replyToThreadId: threadId),
    );
  }

  @override
  Widget build(BuildContext context) {
    final enabled = ref.watch(
      shellSettingsProvider.select((s) => s.t3Code.enabled),
    );
    if (!enabled) return const SizedBox.shrink();

    final state = ref.watch(t3CodeControllerProvider);
    _syncSheetAnimation(state.expanded);

    if (!state.expanded && !_sheetVisible) {
      return const SizedBox.shrink();
    }

    final controller = ref.read(t3CodeControllerProvider.notifier);
    final p = _T3BubblePalette.of(context);
    final theme = context.shellTheme;
    final size = MediaQuery.sizeOf(context);
    final topPad = MediaQuery.paddingOf(context).top;
    final topOffset = widget.mobile ? (topPad + 36.0) : 50.0;
    final cardWidth = math.min(540.0, math.max(300.0, size.width - 32.0));
    final maxHeight = math.min(560.0, math.max(280.0, size.height * 0.66));

    final threads = state.islandThreads;
    final selected = state.primaryThread;
    final detail =
        (selected != null && state.selectedThreadDetail?.threadId == selected.id)
        ? state.selectedThreadDetail
        : null;

    return Positioned.fill(
      child: ShellInputRegion(
        debugLabel: 'T3 Dynamic Island',
        active: state.expanded,
        pointerPolicy: state.expanded
            ? ShellPointerPolicy.fullScene
            : ShellPointerPolicy.none,
        keyboardPolicy: state.expanded
            ? ShellKeyboardPolicy.capture
            : ShellKeyboardPolicy.none,
        child: Focus(
          autofocus: state.expanded,
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape) {
              controller.collapse();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: AnimatedBuilder(
            animation: _sheetAnim,
            builder: (context, child) {
              final t = _sheetAnim.value;
              final opacity = t.clamp(0.0, 1.0);
              final scale = 0.88 + 0.12 * t;
              final dy = (1.0 - t) * -18.0;
              return Stack(
                fit: StackFit.expand,
                children: [
                  if (state.expanded)
                    Positioned.fill(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: controller.collapse,
                        child: ColoredBox(
                          color: Colors.black.withValues(
                            alpha: (p.isDark ? 0.22 : 0.10) * opacity,
                          ),
                        ),
                      ),
                    ),
                  Positioned(
                    top: topOffset,
                    left: (size.width - cardWidth) / 2,
                    width: cardWidth,
                    child: Opacity(
                      opacity: opacity,
                      child: Transform.translate(
                        offset: Offset(0, dy),
                        child: Transform.scale(
                          scale: scale,
                          alignment: Alignment.topCenter,
                          child: child,
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxHeight),
              child: ShellBackdropBlur(
                blur: theme.effectivePanelOpacity < 1.0,
                separateChild: true,
                borderRadius: BorderRadius.circular(26),
                child: Container(
                  decoration: p.glassDecoration(
                    borderRadius: BorderRadius.circular(26),
                    borderColor: selected?.isRunning == true
                        ? p.accentBorder
                        : p.border,
                    fillColor: p.glassElevated,
                    shadowBlur: 32,
                    shadowOffsetY: 14,
                  ),
                  child: Material(
                    type: MaterialType.transparency,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _BubbleHeader(
                          selected: selected,
                          connectionState: state.connectionState,
                          palette: p,
                          onOpenInT3: () => unawaited(
                            controller.openInT3Code(threadId: selected?.id),
                          ),
                          onStop: selected?.isRunning == true
                              ? () => unawaited(
                                  controller.stopThread(selected!.id),
                                )
                              : null,
                          onClose: controller.collapse,
                        ),
                        if (threads.length > 1)
                          _BubbleThreadStrip(
                            threads: threads,
                            selectedId: selected?.id,
                            unreadIds: state.unreadCompletedThreadIds,
                            palette: p,
                            onSelect: controller.selectThread,
                          ),
                        Divider(height: 1, color: p.border),
                        Flexible(
                          child: _BubbleBody(
                            state: state,
                            selected: selected,
                            detail: detail,
                            palette: p,
                            scrollController: _scrollController,
                          ),
                        ),
                        Divider(height: 1, color: p.border),
                        _BubbleComposer(
                          controller: _replyController,
                          focusNode: _replyFocus,
                          selected: selected,
                          isVoiceActive: state.isVoiceActive,
                          palette: p,
                          onSend: () => _sendReply(selected?.id),
                          onVoice: () => unawaited(
                            controller.toggleVoice(
                              replyToThreadId: selected?.id,
                            ),
                          ),
                          onNewVoiceThread: selected != null
                              ? () => unawaited(controller.toggleVoice())
                              : null,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CircleAction extends StatelessWidget {
  const _CircleAction({
    required this.icon,
    required this.tooltip,
    required this.background,
    required this.foreground,
    required this.onTap,
    this.size = 36,
  });

  final IconData icon;
  final String tooltip;
  final Color background;
  final Color foreground;
  final VoidCallback onTap;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: tooltip,
      child: MouseRegion(
        cursor: ShellMouseCursors.link,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: background,
              shape: BoxShape.circle,
            ),
            child: Icon(icon, size: size * 0.48, color: foreground),
          ),
        ),
      ),
    );
  }
}

class _BubbleHeader extends StatelessWidget {
  const _BubbleHeader({
    required this.selected,
    required this.connectionState,
    required this.palette,
    required this.onOpenInT3,
    required this.onStop,
    required this.onClose,
  });

  final T3ThreadSummary? selected;
  final T3ConnectionState connectionState;
  final _T3BubblePalette palette;
  final VoidCallback onOpenInT3;
  final VoidCallback? onStop;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final statusColor = switch (selected?.status) {
      T3ThreadStatus.running ||
      T3ThreadStatus.starting ||
      T3ThreadStatus.preparing ||
      T3ThreadStatus.queued => palette.accent,
      T3ThreadStatus.waiting => palette.amber,
      T3ThreadStatus.completed => palette.success,
      T3ThreadStatus.failed => palette.coral,
      _ => palette.textTertiary,
    };
    final subtitleParts = <String>[
      if (selected?.projectTitle != null && selected!.projectTitle!.isNotEmpty)
        selected!.projectTitle!,
      if (selected?.model != null && selected!.model!.isNotEmpty)
        selected!.model!,
      if (selected == null)
        switch (connectionState) {
          T3ConnectionState.connected => 'Подключено к T3 Code',
          T3ConnectionState.notInstalled => 'T3 Code не установлен',
          T3ConnectionState.serverStopped => 'T3 Code не запущен',
          T3ConnectionState.connecting => 'Подключение...',
          T3ConnectionState.error => 'Ошибка подключения',
        },
    ];

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 13, 12, 11),
      child: Row(
        children: [
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: statusColor,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  selected?.title ?? 'T3 Code',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: palette.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (subtitleParts.isNotEmpty)
                  Text(
                    subtitleParts.join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: palette.textSecondary,
                      fontSize: 11.5,
                    ),
                  ),
              ],
            ),
          ),
          if (onStop != null) ...[
            _CircleAction(
              icon: Icons.stop_rounded,
              tooltip: 'Остановить',
              background: palette.coralSoft,
              foreground: palette.coral,
              size: 30,
              onTap: onStop!,
            ),
            const SizedBox(width: 6),
          ],
          MouseRegion(
            cursor: ShellMouseCursors.link,
            child: Semantics(
              button: true,
              label: 'Открыть в T3 Code',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onOpenInT3,
                child: Container(
                  height: 30,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: palette.subtleFill,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: palette.border),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'T3 Code',
                        style: TextStyle(
                          color: palette.textPrimary,
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        Icons.north_east_rounded,
                        size: 13,
                        color: palette.textSecondary,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          _CircleAction(
            icon: Icons.close_rounded,
            tooltip: 'Свернуть',
            background: palette.subtleFill,
            foreground: palette.textSecondary,
            size: 30,
            onTap: onClose,
          ),
        ],
      ),
    );
  }
}

class _BubbleThreadStrip extends StatelessWidget {
  const _BubbleThreadStrip({
    required this.threads,
    required this.selectedId,
    required this.unreadIds,
    required this.palette,
    required this.onSelect,
  });

  final List<T3ThreadSummary> threads;
  final String? selectedId;
  final Set<String> unreadIds;
  final _T3BubblePalette palette;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 38,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(14, 0, 14, 9),
        itemCount: threads.length,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (context, index) {
          final thread = threads[index];
          final active = thread.id == selectedId;
          final unread = unreadIds.contains(thread.id);
          final dotColor = thread.isRunning
              ? palette.accent
              : thread.status == T3ThreadStatus.failed
              ? palette.coral
              : unread || thread.status == T3ThreadStatus.completed
              ? palette.success
              : palette.textTertiary;
          return GestureDetector(
            onTap: () => onSelect(thread.id),
            child: Container(
              constraints: const BoxConstraints(maxWidth: 170),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: active ? palette.accentSoft : palette.subtleFill,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: active ? palette.accentBorder : palette.border,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: dotColor,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      thread.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: active
                            ? palette.textPrimary
                            : palette.textSecondary,
                        fontSize: 11.5,
                        fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

sealed class _DisplayEntry {
  const _DisplayEntry();
}

final class _MessageEntry extends _DisplayEntry {
  const _MessageEntry(this.item);
  final T3TurnActivity item;
}

final class _StepGroupEntry extends _DisplayEntry {
  const _StepGroupEntry(this.steps);
  final List<T3TurnActivity> steps;
}

class _BubbleBody extends StatelessWidget {
  const _BubbleBody({
    required this.state,
    required this.selected,
    required this.detail,
    required this.palette,
    required this.scrollController,
  });

  final T3IslandState state;
  final T3ThreadSummary? selected;
  final T3ThreadDetail? detail;
  final _T3BubblePalette palette;
  final ScrollController scrollController;

  List<_DisplayEntry> _groupItems(List<T3TurnActivity> items) {
    final entries = <_DisplayEntry>[];
    final pendingSteps = <T3TurnActivity>[];

    void flushSteps() {
      if (pendingSteps.isNotEmpty) {
        entries.add(_StepGroupEntry(List<T3TurnActivity>.of(pendingSteps)));
        pendingSteps.clear();
      }
    }

    for (final item in items) {
      if (item.kind == T3ActivityKind.tool ||
          item.kind == T3ActivityKind.reasoning) {
        pendingSteps.add(item);
      } else if (item.text.trim().isNotEmpty) {
        flushSteps();
        entries.add(_MessageEntry(item));
      }
    }
    flushSteps();
    return entries;
  }

  @override
  Widget build(BuildContext context) {
    if (selected == null) {
      return Padding(
        padding: const EdgeInsets.all(20),
        child: Text(
          state.installed
              ? 'Нажмите на микрофон (или дважды Громкость−) либо напишите запрос ниже — тред откроется в ~ и появится в T3 Code.'
              : 'T3 Code ещё не установлен. Откройте Настройки → T3 Code, чтобы установить его из EvilBorsch/t3code.',
          style: TextStyle(
            color: palette.textSecondary,
            fontSize: 13.5,
            height: 1.48,
          ),
        ),
      );
    }

    final items = detail?.items ?? const <T3TurnActivity>[];
    if (items.isEmpty) {
      final fallback = selected!.lastError ??
          selected!.latestVisibleMessage ??
          (selected!.isRunning
              ? 'Агент работает над запросом...'
              : 'Загрузка содержимого треда...');
      return Padding(
        padding: const EdgeInsets.all(20),
        child: Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: selected!.lastError != null
                    ? palette.coral
                    : palette.accent,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                fallback,
                style: TextStyle(
                  color: selected!.lastError != null
                      ? palette.coral
                      : palette.textSecondary,
                  fontSize: 13.5,
                  height: 1.45,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final grouped = _groupItems(items);
    final visible = grouped.length > 14
        ? grouped.sublist(grouped.length - 14)
        : grouped;

    return SingleChildScrollView(
      controller: scrollController,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final entry in visible)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: switch (entry) {
                _MessageEntry(:final item) => _MessageRow(
                    item: item,
                    palette: palette,
                  ),
                _StepGroupEntry(:final steps) => _CompactStepLine(
                    steps: steps,
                    palette: palette,
                  ),
              },
            ),
          if (selected!.isRunning)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: palette.accent,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      detail?.activeStepSummary ?? 'T3 Code работает...',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: palette.accent,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (selected!.lastError != null)
            Container(
              margin: const EdgeInsets.only(top: 6),
              padding: const EdgeInsets.all(11),
              decoration: BoxDecoration(
                color: palette.coralSoft,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: palette.coral.withValues(alpha: 0.45),
                ),
              ),
              child: SelectableText(
                selected!.lastError!,
                style: TextStyle(
                  color: palette.coral,
                  fontSize: 12.5,
                  height: 1.4,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _MessageRow extends StatelessWidget {
  const _MessageRow({required this.item, required this.palette});

  final T3TurnActivity item;
  final _T3BubblePalette palette;

  @override
  Widget build(BuildContext context) {
    switch (item.kind) {
      case T3ActivityKind.user:
        return Align(
          alignment: Alignment.centerRight,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 400),
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
            decoration: BoxDecoration(
              color: palette.accentSoft,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(18),
                topRight: Radius.circular(18),
                bottomLeft: Radius.circular(18),
                bottomRight: Radius.circular(6),
              ),
              border: Border.all(color: palette.accentBorder),
            ),
            child: SelectableText(
              item.text,
              style: TextStyle(
                color: palette.textPrimary,
                fontSize: 13.5,
                height: 1.4,
              ),
            ),
          ),
        );

      case T3ActivityKind.assistant:
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
          child: SelectableText(
            item.text,
            style: TextStyle(
              color: palette.textPrimary,
              fontSize: 13.5,
              height: 1.52,
            ),
          ),
        );

      case T3ActivityKind.notification:
        return Text(
          item.text,
          style: TextStyle(
            color: palette.textSecondary,
            fontSize: 12,
          ),
        );

      case T3ActivityKind.tool:
      case T3ActivityKind.reasoning:
        return const SizedBox.shrink();
    }
  }
}

class _CompactStepLine extends StatelessWidget {
  const _CompactStepLine({required this.steps, required this.palette});

  final List<T3TurnActivity> steps;
  final _T3BubblePalette palette;

  @override
  Widget build(BuildContext context) {
    final last = steps.last;
    final running = steps.any((s) => s.streaming);
    final label = last.title.isNotEmpty
        ? last.title
        : (last.kind == T3ActivityKind.reasoning ? 'Размышляет' : last.text);
    final summary = steps.length > 1
        ? '${steps.length} шагов · $label'
        : label;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: palette.subtleFill,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(
            running ? Icons.play_arrow_rounded : Icons.check_rounded,
            size: 14,
            color: running ? palette.accent : palette.success,
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              summary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: palette.textSecondary,
                fontSize: 12,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _BubbleComposer extends StatelessWidget {
  const _BubbleComposer({
    required this.controller,
    required this.focusNode,
    required this.selected,
    required this.isVoiceActive,
    required this.palette,
    required this.onSend,
    required this.onVoice,
    this.onNewVoiceThread,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final T3ThreadSummary? selected;
  final bool isVoiceActive;
  final _T3BubblePalette palette;
  final VoidCallback onSend;
  final VoidCallback onVoice;
  final VoidCallback? onNewVoiceThread;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
      child: Row(
        children: [
          Expanded(
            child: Container(
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: palette.subtleFill,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: palette.border),
              ),
              alignment: Alignment.centerLeft,
              child: TextField(
                controller: controller,
                focusNode: focusNode,
                style: TextStyle(
                  color: palette.textPrimary,
                  fontSize: 13.5,
                ),
                cursorColor: palette.accent,
                onSubmitted: (_) => onSend(),
                decoration: InputDecoration.collapsed(
                  hintText: selected != null
                      ? 'Ответить в этот тред...'
                      : 'Спросить T3 Code (~)...',
                  hintStyle: TextStyle(
                    color: palette.textTertiary,
                    fontSize: 13.5,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          _CircleAction(
            icon: isVoiceActive ? Icons.stop_rounded : Icons.mic_rounded,
            tooltip: selected != null
                ? 'Ответить голосом'
                : 'Голосовой запрос',
            background: isVoiceActive ? palette.coral : palette.subtleFill,
            foreground: isVoiceActive ? Colors.white : palette.textPrimary,
            size: 38,
            onTap: onVoice,
          ),
          const SizedBox(width: 6),
          _CircleAction(
            icon: Icons.arrow_forward_rounded,
            tooltip: 'Отправить',
            background: palette.accent,
            foreground: palette.onAccent,
            size: 38,
            onTap: onSend,
          ),
          if (onNewVoiceThread != null) ...[
            const SizedBox(width: 6),
            _CircleAction(
              icon: Icons.add_comment_outlined,
              tooltip: 'Новый голосовой тред в ~',
              background: palette.subtleFill,
              foreground: palette.textSecondary,
              size: 38,
              onTap: onNewVoiceThread!,
            ),
          ],
        ],
      ),
    );
  }
}
