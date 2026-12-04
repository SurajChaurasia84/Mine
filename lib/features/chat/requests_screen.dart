import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../app/theme.dart';
import '../../core/utils/avatar_colors.dart';
import '../../core/utils/confirm_bottom_sheet.dart';
import '../../data/models/conversation_model.dart';
import '../../data/repositories/chat_repository.dart';
import '../../data/repositories/contact_repository.dart';
import '../../services/connection_manager/connection_manager.dart';
import '../../services/connection_manager/peer_connection_state.dart';
import 'chat_conversation_screen.dart';

class RequestsScreen extends StatefulWidget {
  const RequestsScreen({super.key});

  @override
  State<RequestsScreen> createState() => _RequestsScreenState();
}

class _RequestsScreenState extends State<RequestsScreen> {
  List<ConversationModel> _requests = [];
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _loadRequests();
  }

  Future<void> _loadRequests() async {
    final chatRepo = context.read<ChatRepository>();
    final connManager = context.read<ConnectionManager>();

    final all = await chatRepo.getConversations();
    final reqs = all.where((c) => c.isRequest).toList();

    for (final conv in reqs) {
      final lastMsg = await chatRepo.getLastMessage(conv.id);
      if (lastMsg != null && conv.contact != null) {
        await connManager.decryptMessageContent(lastMsg, conv.contact!);
        conv.lastMessageSnippet = lastMsg.decryptedContent ?? 'New message request';
      }
    }

    if (mounted) {
      setState(() {
        _requests = reqs;
        _isLoading = false;
      });
    }
  }

  Future<void> _openRequest(ConversationModel conv) async {
    if (conv.contact == null) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ChatConversationScreen(
          contact: conv.contact!,
          conversation: conv,
        ),
      ),
    );
    if (mounted) {
      _loadRequests();
    }
  }

  Future<void> _deleteRequest(ConversationModel conv) async {
    final confirmed = await showMineConfirmSheet(
      context: context,
      title: 'Delete Request?',
      message: 'This message request will be deleted.',
      confirmLabel: 'Delete',
      icon: Icons.delete_outline_rounded,
    );
    if (!confirmed || !mounted) return;

    final chatRepo = context.read<ChatRepository>();
    final contactRepo = context.read<ContactRepository>();
    final connManager = context.read<ConnectionManager>();

    final msgs = await chatRepo.getMessages(conv.id);
    await connManager.ephemeralMediaService.deleteMessagesMedia(msgs);
    await chatRepo.deleteConversation(conv.id);
    if (conv.contact != null) {
      await contactRepo.deleteContact(conv.contact!.id);
    }
    _loadRequests();
  }

  @override
  Widget build(BuildContext context) {
    final connManager = context.watch<ConnectionManager>();

    return Scaffold(
      backgroundColor: MineTheme.backgroundDark,
      appBar: AppBar(
        title: const Text('Requests'),
        backgroundColor: MineTheme.backgroundDark,
        elevation: 0,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1.0),
          child: Container(height: 1.0, color: Colors.white.withAlpha(24)),
        ),
      ),
      body: _isLoading
          ? const Center(
              child: CircularProgressIndicator(color: MineTheme.accentGreen),
            )
          : _requests.isEmpty
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.mark_chat_unread_outlined,
                        size: 46,
                        color: MineTheme.textMuted.withAlpha(110),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'No message requests',
                        style: TextStyle(color: MineTheme.textMuted, fontSize: 15),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Requests auto-delete after 24 hours',
                        style: TextStyle(
                          color: MineTheme.textMuted.withAlpha(160),
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                )
              : Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          'Reply to move to Home • Auto-deletes after 24h',
                          style: TextStyle(
                            color: MineTheme.textMuted.withAlpha(180),
                            fontSize: 11.5,
                          ),
                        ),
                      ),
                    ),
                    Expanded(
                      child: ListView.builder(
                        itemCount: _requests.length,
                        itemBuilder: (context, index) {
                          final conv = _requests[index];
                          final contact = conv.contact;
                          if (contact == null) return const SizedBox.shrink();
                          final isOnline = connManager.getPeerState(contact.peerDeviceId) == PeerConnectionState.online;

                          return ListTile(
                            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                            leading: UserAvatar(
                              nameOrId: contact.nickname,
                              colorKey: contact.peerDeviceId,
                              radius: 24,
                              isOnline: isOnline,
                            ),
                            title: Text(
                              contact.nickname,
                              style: const TextStyle(
                                color: MineTheme.textLight,
                                fontWeight: FontWeight.w600,
                                fontSize: 16,
                              ),
                            ),
                            subtitle: Text(
                              conv.lastMessageSnippet ?? 'New message request',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: MineTheme.textMuted,
                                fontSize: 13,
                              ),
                            ),
                            trailing: IconButton(
                              icon: const Icon(Icons.close_rounded, size: 20, color: MineTheme.textMuted),
                              tooltip: 'Delete request',
                              onPressed: () => _deleteRequest(conv),
                            ),
                            onTap: () => _openRequest(conv),
                          );
                        },
                      ),
                    ),
                  ],
                ),
    );
  }
}
