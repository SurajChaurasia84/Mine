import 'dart:async';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';
import '../../app/theme.dart';
import '../../core/crypto/key_pair_bundle.dart';
import '../../core/storage/secure_key_store.dart';
import '../../core/utils/avatar_colors.dart';
import '../../core/utils/confirm_bottom_sheet.dart';
import '../../core/utils/date_formatter.dart';
import '../../data/models/contact_model.dart';
import '../../data/models/conversation_model.dart';
import '../../data/models/message_model.dart';
import '../../data/repositories/chat_repository.dart';
import '../../data/repositories/contact_repository.dart';
import '../../services/connection_manager/connection_manager.dart';
import '../../services/connection_manager/peer_connection_state.dart';
import '../../services/media/ephemeral_media_service.dart';
import '../../services/media/video_thumbnail_manager.dart';
import '../../services/signaling/signaling_client.dart';
import '../contacts/add_contact_screen.dart';
import '../contacts/qr_display_screen.dart';
import '../settings/settings_screen.dart';
import 'chat_conversation_screen.dart';
import 'requests_screen.dart';
import 'widgets/message_bubble.dart';

class ChatListScreen extends StatefulWidget {
  final KeyPairBundle identity;

  const ChatListScreen({super.key, required this.identity});

  @override
  State<ChatListScreen> createState() => _ChatListScreenState();
}

class _ChatListScreenState extends State<ChatListScreen> with SingleTickerProviderStateMixin {
  // In-memory cache preserved across widget rebuilds and screen transitions
  static List<ConversationModel> _cachedConversations = [];
  static bool _hasLoadedInitial = false;
  static final Map<String, String> _snippetCache = {};
  static final Map<String, MessageStatus> _statusCache = {};
  static final Map<String, bool> _isMeCache = {};
  static final Map<String, int> _unreadCache = {};

  late final TabController _tabController;
  late List<ConversationModel> _conversations;
  late bool _isLoading;
  StreamSubscription? _messageSub;
  StreamSubscription? _receiptSub;
  StreamSubscription? _readReceiptSub;
  StreamSubscription? _findUsersSub;
  List<Map<String, String>> _findUsers = [];
  ConnectionManager? _connManager;
  VoidCallback? _connListener;

  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  String _searchQuery = '';

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _tabController.addListener(() {
      if (!mounted) return;
      if (_tabController.index == 1) {
        _connManager?.subscribeToFind();
      }
      setState(() {});
    });
    _conversations = List.from(_cachedConversations);
    _isLoading = !_hasLoadedInitial && _cachedConversations.isEmpty;
    _loadConversations();

    _searchFocusNode.addListener(() {
      if (mounted) setState(() {});
    });

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      _connManager = context.read<ConnectionManager>();
      final keyStore = context.read<SecureKeyStore>();
      final discoverable = await keyStore.isDiscoverableInFind();
      if (!mounted) return;
      if (discoverable) {
        _connManager?.syncDiscoverablePresence(true);
      }
      setState(() {
        _findUsers = _connManager?.currentFindUsers ?? [];
      });
      _findUsersSub = _connManager?.onFindUsersChanged.listen((users) {
        if (mounted) {
          setState(() => _findUsers = users);
        }
      });
      _messageSub = _connManager?.onMessageReceived.listen((_) {
        _loadConversations();
      });
      _receiptSub = _connManager?.onDeliveryReceipt.listen((_) {
        _loadConversations();
      });
      _readReceiptSub = _connManager?.onReadReceipt.listen((_) {
        _loadConversations();
      });
      _connListener = () {
        if (mounted) _loadConversations();
      };
      _connManager?.addListener(_connListener!);
    });
  }

  @override
  void dispose() {
    _tabController.dispose();
    _findUsersSub?.cancel();
    _messageSub?.cancel();
    _receiptSub?.cancel();
    _readReceiptSub?.cancel();
    if (_connListener != null) {
      _connManager?.removeListener(_connListener!);
    }
    _searchFocusNode.dispose();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadConversations() async {
    final chatRepo = context.read<ChatRepository>();
    final connManager = context.read<ConnectionManager>();

    try {
      final convs = await chatRepo.getConversations();

      // 1. Immediately attach cached metadata so conversations render complete with previews instantly
      for (final conv in convs) {
        if (_snippetCache.containsKey(conv.id)) {
          conv.lastMessageSnippet = _snippetCache[conv.id];
        }
        if (_statusCache.containsKey(conv.id)) {
          conv.lastMessageStatus = _statusCache[conv.id];
        }
        if (_isMeCache.containsKey(conv.id)) {
          conv.lastMessageIsMe = _isMeCache[conv.id] ?? false;
        }
        if (_unreadCache.containsKey(conv.id)) {
          conv.unreadCount = _unreadCache[conv.id] ?? 0;
        }
      }

      // 2. Immediately render conversations with available cached metadata (0ms cold start delay)
      if (mounted) {
        setState(() {
          _conversations = List.from(convs);
          _isLoading = false;
        });
      }

      // 3. Fetch/decrypt updated last messages and unread counts in background
      await Future.wait(convs.map((conv) async {
        if (conv.contact != null) {
          final lastMsg = await chatRepo.getLastMessage(conv.id);
          if (lastMsg != null) {
            final decrypted = await connManager.decryptMessageContent(lastMsg, conv.contact!);
            String displaySnippet = decrypted ?? '';
            final ephemeral = EphemeralMediaPayload.tryParse(displaySnippet);
            if (ephemeral != null) {
              displaySnippet = ephemeral.mediaType == 'video' ? '🎥 Video' : '📷 Photo';
            } else if (lastMsg.messageType == MessageType.image) {
              displaySnippet = '📷 Photo';
            } else if (lastMsg.messageType == MessageType.video) {
              displaySnippet = '🎥 Video';
            }
            conv.lastMessageSnippet = displaySnippet;
            conv.lastMessageStatus = lastMsg.status;
            conv.lastMessageIsMe = lastMsg.senderId.trim().toUpperCase() == widget.identity.deviceId.trim().toUpperCase();

            _snippetCache[conv.id] = displaySnippet;
            _statusCache[conv.id] = lastMsg.status;
            _isMeCache[conv.id] = conv.lastMessageIsMe;

            // Background pre-warm latest media bytes into RAM for instant chat open
            if (lastMsg.messageType == MessageType.image || lastMsg.messageType == MessageType.video) {
              final ep = EphemeralMediaPayload.tryParse(displaySnippet);
              if (ep != null) {
                final cacheKey = ep.mediaKeyBase64.isNotEmpty ? ep.mediaKeyBase64 : lastMsg.id;
                connManager.ephemeralMediaService.getCachedMediaAsync(cacheKey).then((b) {
                  if (b != null) {
                    if (lastMsg.messageType == MessageType.image) {
                      ImageDimensionResolver.getCachedAspect(b);
                    } else if (lastMsg.messageType == MessageType.video) {
                      VideoThumbnailManager.loadThumbnail(b, messageId: lastMsg.id);
                    }
                  }
                });
              }
            }
          } else {
            conv.lastMessageSnippet = null;
            _snippetCache.remove(conv.id);
            _statusCache.remove(conv.id);
          }

          final unread = await chatRepo.getUnreadCount(conv.id, widget.identity.deviceId);
          conv.unreadCount = unread;
          _unreadCache[conv.id] = unread;
        }
      }));

      _cachedConversations = List.from(convs);
      _hasLoadedInitial = true;

      if (mounted) {
        setState(() {
          _conversations = List.from(convs);
          _isLoading = false;
        });
      }
    } catch (e) {
      debugPrint('[ChatList] Error loading conversations: $e');
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  void _openChat(ConversationModel conv) async {
    if (conv.contact == null) return;
    _searchFocusNode.unfocus();
    FocusScope.of(context).unfocus();
    setState(() {
      conv.unreadCount = 0; // Immediate UI update to hide badge
    });

    // Fast parallel pre-fetch messages and pre-warm media RAM cache + aspect ratios + video thumbnails
    final chatRepo = context.read<ChatRepository>();
    final connManager = context.read<ConnectionManager>();
    final msgs = await chatRepo.getMessages(conv.id);

    await Future.wait(msgs.map((m) async {
      await connManager.decryptMessageContent(m, conv.contact!);
      if (m.messageType == MessageType.image || m.messageType == MessageType.video) {
        final payload = EphemeralMediaPayload.tryParse(m.decryptedContent ?? '');
        if (payload != null) {
          final cacheKey = payload.mediaKeyBase64.isNotEmpty ? payload.mediaKeyBase64 : m.id;
          final bytes = await connManager.ephemeralMediaService.getCachedMediaAsync(cacheKey);
          if (bytes != null && bytes.isNotEmpty) {
            if (m.messageType == MessageType.image) {
              ImageDimensionResolver.getCachedAspect(bytes);
            } else if (m.messageType == MessageType.video) {
              VideoThumbnailManager.loadThumbnail(bytes, messageId: m.id);
            }
          }
        }
      }
    }));

    if (!mounted) return;

    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ChatConversationScreen(
          contact: conv.contact!,
          conversation: conv,
          initialMessages: msgs,
        ),
      ),
    );
    _loadConversations();
  }

  void _openAddContactScreen({String? initialCode}) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => AddContactScreen(
          initialCode: initialCode,
          contactRepository: context.read<ContactRepository>(),
          chatRepository: context.read<ChatRepository>(),
          onContactAdded: (newContact) async {
            final chatRepo = context.read<ChatRepository>();
            final conv = await chatRepo.getOrCreateConversation(newContact.id);
            if (!mounted) return;
            conv.contact = newContact;
            _searchController.clear();
            _searchFocusNode.unfocus();
            setState(() => _searchQuery = '');
            _loadConversations();
            _openChat(conv);
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Listen to ConnectionManager to refresh when new messages arrive
    final connManager = context.watch<ConnectionManager>();
    final signalingClient = context.watch<SignalingClient>();
    final isSignalingConnected = signalingClient.state == SignalingServerState.connected;

    final detectedDeviceId = ConnectionManager.normalizeDeviceId(_searchQuery);
    final isOwnDevice = detectedDeviceId != null &&
        detectedDeviceId == widget.identity.deviceId.trim().toUpperCase();
    final alreadyExists = detectedDeviceId != null &&
        _conversations.any((c) => c.contact?.peerDeviceId.trim().toUpperCase() == detectedDeviceId);

    final homeConvs = _conversations.where((c) => !c.isRequest).toList();
    final requestCount = _conversations.where((c) => c.isRequest).length;

    final filteredConvs = _searchQuery.isEmpty
        ? homeConvs
        : homeConvs.where((conv) {
            final name = conv.contact?.nickname.toLowerCase() ?? '';
            final snippet = conv.lastMessageSnippet?.toLowerCase() ?? '';
            final peerId = conv.contact?.peerDeviceId.toLowerCase() ?? '';
            return name.contains(_searchQuery) ||
                snippet.contains(_searchQuery) ||
                peerId.contains(_searchQuery);
          }).toList();

    return Scaffold(
      appBar: AppBar(
        title: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Text(
              'Mine',
              style: GoogleFonts.inter(
                fontSize: 23,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.3,
                color: Colors.white,
                textStyle: const TextStyle(
                  fontFamilyFallback: [
                    '-apple-system',
                    'BlinkMacSystemFont',
                    'Segoe UI',
                    'Roboto',
                    'Helvetica Neue',
                    'Arial',
                    'sans-serif',
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            AnimatedContainer(
              duration: const Duration(milliseconds: 300),
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: isSignalingConnected
                    ? const Color(0xFF25D366)
                    : const Color(0xFFFF5252),
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: (isSignalingConnected
                            ? const Color(0xFF25D366)
                            : const Color(0xFFFF5252))
                        .withAlpha(140),
                    blurRadius: 4,
                    spreadRadius: 1,
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Message Requests',
            onPressed: () async {
              await Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const RequestsScreen()),
              );
              if (mounted) _loadConversations();
            },
            icon: Stack(
              clipBehavior: Clip.none,
              children: [
                const Icon(Icons.inbox_rounded),
                if (requestCount > 0)
                  Positioned(
                    right: -3,
                    top: -3,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                      constraints: const BoxConstraints(minWidth: 15, minHeight: 15),
                      decoration: BoxDecoration(
                        color: MineTheme.accentGreen,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        requestCount > 9 ? '9+' : '$requestCount',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Color(0xFF00382B),
                          fontSize: 9.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.qr_code_2),
            tooltip: 'My QR Code',
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => QrDisplayScreen(identity: widget.identity),
                ),
              );
            },
          ),
          Padding(
            padding: const EdgeInsets.only(right: 14.0, left: 4.0),
            child: Center(
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: () async {
                  await Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => SettingsScreen(identity: widget.identity),
                    ),
                  );
                  if (mounted) setState(() {});
                },
                child: UserAvatar(
                  nameOrId: (connManager.myDisplayName != null && connManager.myDisplayName!.isNotEmpty)
                      ? connManager.myDisplayName!
                      : '',
                  colorKey: widget.identity.deviceId,
                  radius: 17,
                  fontSize: 14,
                  iconSize: 19,
                ),
              ),
            ),
          ),
        ],
        bottom: TabBar(
          controller: _tabController,
          indicatorColor: MineTheme.accentGreen,
          indicatorWeight: 2.5,
          labelColor: MineTheme.textLight,
          unselectedLabelColor: MineTheme.textMuted,
          dividerColor: Colors.white.withAlpha(18),
          labelStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          tabs: const [
            Tab(text: 'Chats'),
            Tab(text: 'Discover'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () => FocusScope.of(context).unfocus(),
            child: Column(
          children: [
            // WhatsApp-style Search Bar Pill
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Container(
                height: 44,
                decoration: BoxDecoration(
                  color: const Color(0xFF1F2C34),
                  borderRadius: BorderRadius.circular(24),
                ),
                alignment: Alignment.center,
                child: TextField(
                  controller: _searchController,
                  focusNode: _searchFocusNode,
                  textAlignVertical: TextAlignVertical.center,
                  textInputAction: TextInputAction.search,
                  cursorColor: MineTheme.accentGreen,
                  onChanged: (val) {
                    setState(() {
                      _searchQuery = val.trim().toLowerCase();
                    });
                  },
                  style: const TextStyle(color: MineTheme.textLight, fontSize: 15),
                  decoration: InputDecoration(
                    hintText: 'Search chats or User ID...',
                    hintStyle: const TextStyle(color: Color(0xFF8696A0), fontSize: 14),
                    prefixIcon: const Icon(Icons.search, color: Color(0xFF8696A0), size: 20),
                    prefixIconConstraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                    suffixIconConstraints: const BoxConstraints(minWidth: 38, minHeight: 44),
                    suffixIcon: (_searchQuery.isNotEmpty || _searchFocusNode.hasFocus)
                        ? IconButton(
                            icon: const Icon(Icons.close, color: Color(0xFF8696A0), size: 18),
                            padding: EdgeInsets.zero,
                            onPressed: () {
                              _searchController.clear();
                              _searchFocusNode.unfocus();
                              FocusScope.of(context).unfocus();
                              setState(() => _searchQuery = '');
                            },
                          )
                        : null,
                    border: InputBorder.none,
                    isDense: true,
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
              ),
            ),
            // Quick "Add & Chat" Banner if a 12-digit User ID is entered
            if (detectedDeviceId != null && !isOwnDevice && !alreadyExists)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                child: Material(
                  color: const Color(0xFF1F2C34),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                    side: BorderSide(color: MineTheme.accentGreen.withValues(alpha: 0.35)),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                    leading: CircleAvatar(
                      radius: 20,
                      backgroundColor: MineTheme.accentGreen.withValues(alpha: 0.15),
                      child: const Icon(Icons.person_add_rounded, color: MineTheme.accentGreen, size: 22),
                    ),
                    title: Text(
                      'Chat with $detectedDeviceId',
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15, color: MineTheme.textLight),
                    ),
                    subtitle: const Text(
                      '12-digit User ID • Tap to enter Passcode & chat',
                      style: TextStyle(fontSize: 12, color: Color(0xFF8696A0)),
                    ),
                    trailing: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: MineTheme.accentGreen,
                        foregroundColor: const Color(0xFF00382B),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                        minimumSize: Size.zero,
                      ),
                      onPressed: () => _openAddContactScreen(initialCode: detectedDeviceId),
                      child: const Text('Add', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                    ),
                    onTap: () => _openAddContactScreen(initialCode: detectedDeviceId),
                  ),
                ),
              )
            else if (isOwnDevice)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 20, vertical: 6),
                child: Row(
                  children: [
                    Icon(Icons.info_outline, size: 16, color: MineTheme.accentGreen),
                    SizedBox(width: 8),
                    Text(
                      'This is your own User ID',
                      style: TextStyle(color: MineTheme.textMuted, fontSize: 13),
                    ),
                  ],
                ),
              ),
            // Conversation list or tabs
            Expanded(
              child: _isLoading && filteredConvs.isEmpty
                  ? const SizedBox.shrink()
                  : filteredConvs.isEmpty
                      ? (_searchQuery.isNotEmpty
                          ? Center(
                              child: Text(
                                detectedDeviceId != null && !isOwnDevice && !alreadyExists
                                    ? 'Tap "Add" above to message this device'
                                    : 'No chats found for "$_searchQuery"',
                                style: const TextStyle(color: MineTheme.textMuted, fontSize: 14),
                              ),
                            )
                          : _buildEmptyState())
                      : RefreshIndicator(
                          onRefresh: _loadConversations,
                          color: MineTheme.primaryTeal,
                          backgroundColor: MineTheme.surfaceDark,
                          child: Theme(
                            data: Theme.of(context).copyWith(
                              splashFactory: NoSplash.splashFactory,
                              splashColor: Colors.transparent,
                              highlightColor: Colors.transparent,
                            ),
                            child: ListView.builder(
                              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                              itemCount: filteredConvs.length,
                              itemBuilder: (context, index) {
                                final conv = filteredConvs[index];
                                final contact = conv.contact;
                                if (contact == null) return const SizedBox.shrink();

                                return ListTile(
                                  splashColor: Colors.transparent,
                                  hoverColor: Colors.transparent,
                                  focusColor: Colors.transparent,
                                  contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                                  leading: UserAvatar(
                                    nameOrId: contact.nickname.isNotEmpty ? contact.nickname : contact.id,
                                    radius: 25,
                                    isOnline: connManager.getPeerState(contact.peerDeviceId) == PeerConnectionState.online,
                                  ),
                                  title: Text(
                                    contact.nickname,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                      fontSize: 16.5,
                                      color: MineTheme.textLight,
                                    ),
                                  ),
                                  subtitle: Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: Row(
                                      children: [
                                        if (conv.lastMessageIsMe && conv.lastMessageStatus != null) ...[
                                          _buildStatusIcon(conv.lastMessageStatus!),
                                          const SizedBox(width: 4),
                                        ],
                                        Expanded(
                                          child: _buildSnippet(
                                            conv.lastMessageSnippet != null && conv.lastMessageSnippet!.isNotEmpty
                                                ? conv.lastMessageSnippet!
                                                : 'No messages yet',
                                            conv.unreadCount > 0 ? MineTheme.textLight : MineTheme.textMuted,
                                            13.5,
                                            conv.unreadCount > 0 ? FontWeight.w600 : FontWeight.normal,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  trailing: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: [
                                      Text(
                                        DateFormatter.formatChatListTime(conv.lastMessageAt ?? conv.createdAt, context),
                                        style: TextStyle(
                                          color: conv.unreadCount > 0 ? MineTheme.accentGreen : MineTheme.textMuted,
                                          fontSize: 11,
                                          fontWeight: conv.unreadCount > 0 ? FontWeight.bold : FontWeight.normal,
                                        ),
                                      ),
                                      if (conv.unreadCount > 0) ...[
                                        const SizedBox(height: 5),
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                          constraints: const BoxConstraints(minWidth: 20),
                                          decoration: BoxDecoration(
                                            color: MineTheme.accentGreen,
                                            borderRadius: BorderRadius.circular(10),
                                          ),
                                          child: Text(
                                            conv.unreadCount > 99 ? '99+' : '${conv.unreadCount}',
                                            textAlign: TextAlign.center,
                                            style: const TextStyle(
                                              color: Color(0xFF00382B),
                                              fontSize: 11,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                  onTap: () => _openChat(conv),
                                  onLongPress: () => _showConversationOptions(conv),
                                );
                              },
                            ),
                          ),
                        ),
            ),
          ],
        ),
          ),
          _buildFindTab(),
        ],
      ),
      floatingActionButton: _tabController.index == 0
          ? FloatingActionButton(
              onPressed: _openAddContactScreen,
              tooltip: 'Add Contact',
              backgroundColor: MineTheme.accentGreen,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              child: const Icon(
                Icons.add_comment_rounded,
                color: Color(0xFF00382B),
                size: 24,
              ),
            )
          : null,
    );
  }

  Future<void> _messageFindUser(Map<String, String> user) async {
    final deviceId = (user['deviceId'] ?? '').trim().toUpperCase();
    final name = (user['name'] ?? 'User').trim();
    final dh = (user['dh'] ?? '').trim();
    final ik = (user['ik'] ?? '').trim();
    if (deviceId.isEmpty || dh.isEmpty || ik.isEmpty) return;

    final contactRepo = context.read<ContactRepository>();
    final chatRepo = context.read<ChatRepository>();

    var contact = await contactRepo.findByPeerDeviceId(deviceId);
    contact ??= await contactRepo.addContact(
      peerDeviceId: deviceId,
      peerIdentityPublicKey: ik,
      peerDhPublicKey: dh,
      nickname: name,
    );

    final conv = await chatRepo.getOrCreateConversation(contact.id);
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ChatConversationScreen(
          contact: contact!,
          conversation: conv,
        ),
      ),
    );
    if (mounted) {
      _loadConversations();
    }
  }

  Widget _buildFindTab() {
    if (_findUsers.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.public_rounded, size: 48, color: MineTheme.textMuted.withAlpha(110)),
            const SizedBox(height: 12),
            const Text(
              'No active users right now',
              style: TextStyle(color: MineTheme.textMuted, fontSize: 15),
            ),
          ],
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: _findUsers.length,
      itemBuilder: (context, index) {
        final user = _findUsers[index];
        final deviceId = user['deviceId'] ?? '';
        final name = (user['name'] ?? '').isNotEmpty ? user['name']! : 'User';

        return ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          leading: UserAvatar(
            nameOrId: name,
            colorKey: deviceId,
            radius: 24,
            isOnline: true,
          ),
          title: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: MineTheme.textLight,
              fontSize: 16,
              fontWeight: FontWeight.w600,
            ),
          ),
          trailing: FilledButton(
            onPressed: () => _messageFindUser(user),
            style: FilledButton.styleFrom(
              backgroundColor: MineTheme.accentGreen,
              foregroundColor: const Color(0xFF00382B),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
            ),
            child: const Text(
              'Message',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
            ),
          ),
        );
      },
    );
  }

  void _showConversationOptions(ConversationModel conv) {
    final contact = conv.contact;
    if (contact == null) return;

    showModalBottomSheet(
      context: context,
      backgroundColor: MineTheme.surfaceDark,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 36,
                height: 4,
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              ListTile(
                leading: UserAvatar(nameOrId: contact.nickname, radius: 18),
                title: Text(contact.nickname, style: const TextStyle(fontWeight: FontWeight.bold)),
                subtitle: Text(contact.peerDeviceId, style: const TextStyle(fontSize: 12, color: MineTheme.textMuted)),
              ),
              const Divider(color: Colors.white12),
              ListTile(
                leading: const Icon(Icons.cleaning_services_outlined, color: MineTheme.textLight),
                title: const Text('Clear Chat'),
                onTap: () {
                  Navigator.pop(ctx);
                  _confirmClearChat(conv);
                },
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline, color: Colors.redAccent),
                title: const Text('Delete Contact', style: TextStyle(color: Colors.redAccent)),
                onTap: () {
                  Navigator.pop(ctx);
                  _confirmDeleteContact(contact);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirmClearChat(ConversationModel conv) async {
    final confirmed = await showMineConfirmSheet(
      context: context,
      title: 'Clear this chat?',
      message: 'Are you sure you want to clear all messages in this chat? This cannot be undone.',
      confirmLabel: 'Clear Chat',
      icon: Icons.cleaning_services_outlined,
    );
    if (!confirmed || !mounted) return;
    final chatRepo = context.read<ChatRepository>();
    final connManager = context.read<ConnectionManager>();
    final msgs = await chatRepo.getMessages(conv.id);
    await connManager.ephemeralMediaService.deleteMessagesMedia(msgs);
    await chatRepo.deleteConversation(conv.id);
    _snippetCache.remove(conv.id);
    _statusCache.remove(conv.id);
    _isMeCache.remove(conv.id);
    _unreadCache.remove(conv.id);
    _cachedConversations.removeWhere((c) => c.id == conv.id);
    _loadConversations();
  }

  Future<void> _confirmDeleteContact(ContactModel contact) async {
    final confirmed = await showMineConfirmSheet(
      context: context,
      title: 'Delete ${contact.nickname}?',
      message: 'This will delete the contact and all associated chat messages from your device.',
      confirmLabel: 'Delete',
      icon: Icons.delete_outline_rounded,
    );
    if (!confirmed || !mounted) return;
    final chatRepo = context.read<ChatRepository>();
    final connManager = context.read<ConnectionManager>();
    final contactRepo = context.read<ContactRepository>();
    final conv = await chatRepo.getOrCreateConversation(contact.id);
    final msgs = await chatRepo.getMessages(conv.id);
    await connManager.ephemeralMediaService.deleteMessagesMedia(msgs);
    await contactRepo.deleteContact(contact.id);
    _snippetCache.remove(conv.id);
    _statusCache.remove(conv.id);
    _isMeCache.remove(conv.id);
    _unreadCache.remove(conv.id);
    _cachedConversations.removeWhere((c) => c.id == conv.id || c.contact?.id == contact.id);
    if (mounted) {
      _loadConversations();
    }
  }

  Widget _buildEmptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32.0),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: MineTheme.surfaceDark,
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.mark_chat_unread_outlined,
                size: 52,
                color: MineTheme.primaryTeal,
              ),
            ),
            const SizedBox(height: 20),
            const Text(
              'No Conversations Yet',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            const Text(
              'Messages are end-to-end encrypted. Add contacts to start messaging.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: MineTheme.textMuted, height: 1.4),
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: _openAddContactScreen,
              icon: const Icon(Icons.person_add_alt_1),
              label: const Text('Add Contact'),
              style: FilledButton.styleFrom(
                backgroundColor: MineTheme.primaryTeal,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusIcon(MessageStatus status) {
    switch (status) {
      case MessageStatus.pending:
        return const Icon(Icons.access_time, size: 14, color: MineTheme.textMuted);
      case MessageStatus.sent:
        return const Icon(Icons.check, size: 15, color: MineTheme.textMuted);
      case MessageStatus.delivered:
        return const Icon(Icons.done_all, size: 16, color: MineTheme.textMuted);
      case MessageStatus.read:
        return const Icon(Icons.done_all, size: 16, color: MineTheme.tickBlue);
      case MessageStatus.failed:
        return const Icon(Icons.error_outline, size: 14, color: Colors.redAccent);
    }
  }

  Widget _buildSnippet(String snippet, Color textColor, double fontSize, FontWeight fontWeight) {
    String cleanSnippet = snippet;
    if (cleanSnippet.startsWith('{"type":"ephemeral_media"') || cleanSnippet.startsWith('{"type": "ephemeral_media"')) {
      final ephemeral = EphemeralMediaPayload.tryParse(cleanSnippet);
      if (ephemeral != null) {
        cleanSnippet = ephemeral.mediaType == 'video' ? '🎥 Video' : '📷 Photo';
      } else {
        cleanSnippet = '📷 Photo';
      }
    }

    // Regex matching emoji sequences
    final emojiRegex = RegExp(
      r'(\u00a9|\u00ae|[\u2000-\u3300]|\ud83c[\ud000-\udfff]|\ud83d[\ud000-\udfff]|\ud83e[\ud000-\udfff])+'
    );

    final matches = emojiRegex.allMatches(cleanSnippet);
    if (matches.isEmpty) {
      return Text(
        cleanSnippet,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: textColor,
          fontSize: fontSize,
          fontWeight: fontWeight,
        ),
      );
    }

    final spans = <TextSpan>[];
    int lastIndex = 0;
    for (final match in matches) {
      if (match.start > lastIndex) {
        spans.add(TextSpan(
          text: snippet.substring(lastIndex, match.start),
          style: TextStyle(
            color: textColor,
            fontSize: fontSize,
            fontWeight: fontWeight,
          ),
        ));
      }
      spans.add(TextSpan(
        text: match.group(0),
        style: TextStyle(
          fontSize: fontSize + 2.0,
          // Color is omitted so the emoji glyph is rendered in 100% native vibrant color
        ),
      ));
      lastIndex = match.end;
    }
    if (lastIndex < snippet.length) {
      spans.add(TextSpan(
        text: snippet.substring(lastIndex),
        style: TextStyle(
          color: textColor,
          fontSize: fontSize,
          fontWeight: fontWeight,
        ),
      ));
    }

    return Text.rich(
      TextSpan(children: spans),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}
