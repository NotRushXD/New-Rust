import 'package:flutter/material.dart';
import '../theme/hud_theme.dart';

class BottomInputBar extends StatefulWidget {
  final String hintText;
  final Color accent;
  final bool isListening;
  final void Function(String text) onSend;
  final VoidCallback onMicTap;

  const BottomInputBar({
    super.key,
    required this.hintText,
    required this.accent,
    required this.isListening,
    required this.onSend,
    required this.onMicTap,
  });

  @override
  State<BottomInputBar> createState() => _BottomInputBarState();
}

class _BottomInputBarState extends State<BottomInputBar> {
  final TextEditingController _ctrl = TextEditingController();

  void _submit() {
    final t = _ctrl.text.trim();
    if (t.isEmpty) return;
    _ctrl.clear();
    widget.onSend(t);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: HudTheme.glassSolid,
        border: Border(top: BorderSide(color: widget.accent.withValues(alpha: 0.25))),
      ),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            Expanded(
              child: TextField(
                controller: _ctrl,
                style: const TextStyle(color: HudTheme.textMain, fontSize: 14),
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => _submit(),
                decoration: InputDecoration(
                  hintText: widget.hintText,
                  hintStyle: const TextStyle(color: HudTheme.textDim, fontSize: 13.5),
                  filled: true,
                  fillColor: HudTheme.bgDeep,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(22),
                    borderSide: BorderSide(color: widget.accent.withValues(alpha: 0.30)),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(22),
                    borderSide: BorderSide(color: widget.accent.withValues(alpha: 0.30)),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(22),
                    borderSide: BorderSide(color: widget.accent, width: 1.4),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: widget.accent,
                foregroundColor: Colors.black,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              ),
              onPressed: _submit,
              child: const Text('SEND', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 12)),
            ),
            const SizedBox(width: 6),
            InkWell(
              onTap: widget.onMicTap,
              borderRadius: BorderRadius.circular(22),
              child: Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: widget.isListening ? HudTheme.coralRed : widget.accent.withValues(alpha: 0.18),
                  border: Border.all(color: widget.isListening ? HudTheme.coralRed : widget.accent),
                ),
                child: Icon(
                  widget.isListening ? Icons.stop_rounded : Icons.mic_rounded,
                  color: widget.isListening ? Colors.white : widget.accent,
                  size: 21,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
