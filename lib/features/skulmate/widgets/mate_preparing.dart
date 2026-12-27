import 'dart:async';
import 'package:flutter/material.dart';
import 'package:prepskul/core/widgets/alive_mate.dart';
import 'package:prepskul/core/theme/app_theme.dart';

/// Keeps Mate present while a response is pending, without inventing progress.
class MatePreparing extends StatefulWidget {
  const MatePreparing({super.key, this.french = false});
  final bool french;
  @override
  State<MatePreparing> createState() => _MatePreparingState();
}

class _MatePreparingState extends State<MatePreparing> {
  Timer? _timer;
  bool _takingLonger = false;
  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(seconds: 12), () {
      if (mounted) setState(() => _takingLonger = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Container(
      margin: const EdgeInsets.symmetric(vertical: 16),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppTheme.primaryColor.withValues(alpha: .04),
        borderRadius: BorderRadius.circular(28),
      ),
      child: Row(
        children: [
          ExcludeSemantics(
            child: AliveMate(mood: Mood.thinking, size: 80,
              state: _takingLonger ? MascotState.studying : MascotState.thinking),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.french
                      ? 'Je réfléchis avec toi'
                      : 'Let’s work this out',
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  _takingLonger
                      ? (widget.french
                            ? 'Cela prend un peu plus de temps.'
                            : 'This is taking a little longer.')
                      : (widget.french
                            ? 'Un instant, je prépare la suite.'
                            : 'One moment while I prepare your next step.'),
                  style: const TextStyle(fontSize: 14, height: 1.4),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
