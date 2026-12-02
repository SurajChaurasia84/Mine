import 'package:flutter/material.dart';
import '../../app/theme.dart';
import '../../core/utils/confirm_bottom_sheet.dart';
import '../../data/models/contact_model.dart';
import '../../data/repositories/contact_repository.dart';
import '../chat/widgets/emoji_picker_widget.dart';

class NicknameEditDialog extends StatefulWidget {
  final ContactModel contact;
  final ContactRepository contactRepository;
  final Function(String newNickname) onNicknameUpdated;

  const NicknameEditDialog({
    super.key,
    required this.contact,
    required this.contactRepository,
    required this.onNicknameUpdated,
  });

  static Future<void> show({
    required BuildContext context,
    required ContactModel contact,
    required ContactRepository contactRepository,
    required Function(String newNickname) onNicknameUpdated,
  }) {
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: mineSheetSurfaceColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => NicknameEditDialog(
        contact: contact,
        contactRepository: contactRepository,
        onNicknameUpdated: onNicknameUpdated,
      ),
    );
  }

  @override
  State<NicknameEditDialog> createState() => _NicknameEditDialogState();
}

class _NicknameEditDialogState extends State<NicknameEditDialog> {
  late final TextEditingController _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.contact.nickname);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onEmojiSelected(String emoji) {
    final text = _controller.text;
    final selection = _controller.selection;
    final start = selection.start >= 0 ? selection.start : text.length;
    final end = selection.end >= 0 ? selection.end : text.length;
    final newText = text.replaceRange(start, end, emoji);
    _controller.text = newText;
    _controller.selection = TextSelection.collapsed(offset: start + emoji.length);
    setState(() {});
  }

  void _onEmojiBackspace() {
    final text = _controller.text;
    if (text.isNotEmpty) {
      _controller.text = text.characters.skipLast(1).toString();
      _controller.selection = TextSelection.collapsed(offset: _controller.text.length);
      setState(() {});
    }
  }

  void _showEmojiPicker() {
    FocusScope.of(context).unfocus();
    showModalBottomSheet(
      context: context,
      backgroundColor: MineTheme.surfaceDark,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SizedBox(
        height: 310,
        child: Column(
          children: [
            Container(
              margin: const EdgeInsets.only(top: 8, bottom: 4),
              width: 38,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.white24,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Expanded(
              child: EmojiPickerWidget(
                onEmojiSelected: _onEmojiSelected,
                onBackspace: _onEmojiBackspace,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _save() async {
    final text = _controller.text.trim();
    if (text.isEmpty) {
      setState(() => _error = 'Nickname cannot be empty');
      return;
    }

    await widget.contactRepository.updateNickname(
      contactId: widget.contact.id,
      newNickname: text,
    );

    if (mounted) {
      Navigator.pop(context);
      widget.onNicknameUpdated(text);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final bottomPadding = MediaQuery.viewPaddingOf(context).bottom;

    return Container(
      decoration: BoxDecoration(
        color: mineSheetSurfaceColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        border: Border(
          top: BorderSide(color: Colors.white.withAlpha(24), width: 0.8),
        ),
      ),
      padding: EdgeInsets.fromLTRB(20, 12, 20, 20 + bottomInset + bottomPadding),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 38,
              height: 4,
              decoration: BoxDecoration(
                color: MineTheme.textMuted.withAlpha(85),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const SizedBox(height: 16),
          const Row(
            children: [
              Icon(Icons.badge_outlined, color: MineTheme.primaryTeal),
              SizedBox(width: 10),
              Text(
                'Edit Nickname',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: MineTheme.textLight),
              ),
            ],
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _controller,
            textCapitalization: TextCapitalization.words,
            autofocus: true,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: Colors.white),
            decoration: InputDecoration(
              hintText: 'Enter nickname',
              hintStyle: const TextStyle(color: MineTheme.textMuted),
              filled: true,
              fillColor: MineTheme.backgroundDark,
              prefixIcon: const Icon(Icons.person_outline_rounded, color: MineTheme.primaryTeal, size: 20),
              suffixIcon: IconButton(
                icon: const Icon(Icons.emoji_emotions_outlined, color: MineTheme.primaryTeal, size: 22),
                tooltip: 'Emoji',
                onPressed: _showEmojiPicker,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide.none,
              ),
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(_error!, style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
          ],
          const SizedBox(height: 20),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => Navigator.pop(context),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: MineTheme.textLight,
                    side: BorderSide(color: Colors.white.withAlpha(30)),
                    padding: const EdgeInsets.symmetric(vertical: 13),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                  child: const Text('Cancel', style: TextStyle(fontWeight: FontWeight.w600)),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  onPressed: _save,
                  style: FilledButton.styleFrom(
                    backgroundColor: MineTheme.primaryTeal,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 13),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                  child: const Text('Save', style: TextStyle(fontWeight: FontWeight.w600)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
