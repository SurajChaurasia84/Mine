import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import '../../app/theme.dart';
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
import '../contacts/nickname_edit_dialog.dart';
import 'widgets/chat_input_bar.dart';
import 'widgets/ephemeral_media_viewer_screen.dart';
import 'widgets/media_send_preview_screen.dart';
import 'widgets/message_bubble.dart';
import 'widgets/swipe_to_reply.dart';
import 'widgets/whatsapp_camera_screen.dart';

class ChatConversationScreen extends StatefulWidget {
  final ContactModel contact;
  final ConversationModel conversation;
  final List<MessageModel>? initialMessages;
  final List<MediaPreviewItem>? pendingSharedMedia;
  final String? pendingSharedCaption;

  const ChatConversationScreen({
    super.key,
    required this.contact,
    required this.conversation,
    this.initialMessages,
    this.pendingSharedMedia,
    this.pendingSharedCaption,
  });

  @override
  State<ChatConversationScreen> createState() => _ChatConversationScreenState();
}

class _ChatConversationScreenState extends State<ChatConversationScreen> with WidgetsBindingObserver {
  late ContactModel _currentContact;
  final List<MessageModel> _messages = [];
  late final ScrollController _scrollController = ScrollController(initialScrollOffset: 999999.0);
  final GlobalKey<ChatInputBarState> _inputKey = GlobalKey<ChatInputBarState>();
  MessageModel? _replyingTo;
  StreamSubscription? _messageSub;
  StreamSubscription? _receiptSub;
  StreamSubscription? _readReceiptSub;
  Timer? _presenceTimer;
  Timer? _timestampHideTimer;
  Timer? _highlightTimer;
  String? _highlightedMessageId;
  final ValueNotifier<bool> _showTimestampsNotifier = ValueNotifier<bool>(false);
  double _lastBottomInset = 0.0;

  void _revealTimestampsTemporarily({bool autoHide = false}) {
    _timestampHideTimer?.cancel();
    if (!_showTimestampsNotifier.value) {
      _showTimestampsNotifier.value = true;
    }
    if (autoHide) {
      _timestampHideTimer = Timer(const Duration(milliseconds: 1400), () {
        if (mounted && _showTimestampsNotifier.value) {
          _showTimestampsNotifier.value = false;
        }
      });
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _lastBottomInset = WidgetsBinding.instance.platformDispatcher.views.firstOrNull?.viewInsets.bottom ?? 0.0;
    _currentContact = widget.contact;
    if (widget.initialMessages != null && widget.initialMessages!.isNotEmpty) {
      _messages.addAll(widget.initialMessages!);
    }
    _loadMessages();

    if (widget.pendingSharedMedia != null && widget.pendingSharedMedia!.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _sendMediaItemsList(
          itemsToSend: widget.pendingSharedMedia!,
          overallCaption: widget.pendingSharedCaption,
        );
      });
    }

    // Active presence probe: immediately and periodically while viewing chat
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final connManager = context.read<ConnectionManager>();
      connManager.checkPeer(_currentContact.peerDeviceId, force: true);

      _presenceTimer = Timer.periodic(const Duration(seconds: 15), (_) {
        if (!mounted) return;
        connManager.checkPeer(_currentContact.peerDeviceId);
      });

      _messageSub = connManager.onMessageReceived.listen((msg) {
        if (msg.conversationId == widget.conversation.id ||
            msg.senderId.trim().toUpperCase() == _currentContact.peerDeviceId.trim().toUpperCase()) {
          final exists = _messages.any((m) => m.id == msg.id);
          if (!exists) {
            setState(() {
              _messages.add(msg);
            });
            _scrollToBottom(animate: true);
            // Since user is actively viewing this screen, mark incoming message as read
            connManager.sendReadReceipt(_currentContact, [msg.id]);
          }
        }
      });

      _receiptSub = connManager.onDeliveryReceipt.listen((msgId) {
        final index = _messages.indexWhere((m) => m.id == msgId);
        if (index != -1) {
          // Do not overwrite read status
          if (_messages[index].status != MessageStatus.read) {
            setState(() {
              _messages[index] = _messages[index].copyWith(status: MessageStatus.delivered);
            });
          }
        }
      });

      _readReceiptSub = connManager.onReadReceipt.listen((msgId) {
        if (!mounted) return;
        final cleanId = msgId.trim();
        setState(() {
          final targetIndex = _messages.indexWhere((m) => m.id.trim() == cleanId);
          if (targetIndex != -1) {
            for (int i = 0; i <= targetIndex; i++) {
              if (_messages[i].senderId.trim().toUpperCase() == connManager.myIdentity.deviceId.trim().toUpperCase()) {
                _messages[i] = _messages[i].copyWith(status: MessageStatus.read);
              }
            }
          } else {
            for (int i = 0; i < _messages.length; i++) {
              if (_messages[i].id.trim() == cleanId) {
                _messages[i] = _messages[i].copyWith(status: MessageStatus.read);
              }
            }
          }
        });
      });
    });
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    final bottomInset = WidgetsBinding.instance.platformDispatcher.views.firstOrNull?.viewInsets.bottom ?? 0.0;
    final keyboardOpened = bottomInset > _lastBottomInset && bottomInset > 0;
    _lastBottomInset = bottomInset;
    if (keyboardOpened) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _scrollToBottom(animate: false);
        }
      });
    }
  }

  ChatRepository? _chatRepo;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _chatRepo ??= context.read<ChatRepository>();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _presenceTimer?.cancel();
    _timestampHideTimer?.cancel();
    _highlightTimer?.cancel();
    _showTimestampsNotifier.dispose();
    _messageSub?.cancel();
    _receiptSub?.cancel();
    _readReceiptSub?.cancel();
    _scrollController.dispose();
    _chatRepo?.clearTransientMessages(widget.conversation.id);
    try {
      final connManager = context.read<ConnectionManager>();
      connManager.ephemeralMediaService.clearTransientCache();
    } catch (_) {}
    super.dispose();
  }

  Future<void> _loadMessages() async {
    final chatRepo = context.read<ChatRepository>();
    final connManager = context.read<ConnectionManager>();

    final msgs = await chatRepo.getMessages(widget.conversation.id);

    // Decrypt all messages for display & pre-warm media bytes in RAM cache in parallel
    await Future.wait(msgs.map((m) async {
      m.isSaved = true;
      await connManager.decryptMessageContent(m, _currentContact);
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

    if (mounted) {
      setState(() {
        final pending = _messages.where((m) => m.status == MessageStatus.pending).toList();
        _messages.clear();
        _messages.addAll(msgs);
        for (final p in pending) {
          if (!_messages.any((m) => m.id == p.id)) {
            _messages.add(p);
          }
        }
      });
      _scrollToBottom(animate: false);
    }

    // Send read receipt for all incoming messages in this chat
    final incomingIds = msgs
        .where((m) =>
            m.senderId.trim().toUpperCase() != connManager.myIdentity.deviceId.trim().toUpperCase())
        .map((m) => m.id)
        .toList();
    if (incomingIds.isNotEmpty) {
      connManager.sendReadReceipt(_currentContact, incomingIds);
    }
  }

  void _scrollToBottom({bool animate = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        final maxScroll = _scrollController.position.maxScrollExtent;
        if (animate) {
          _scrollController.animateTo(
            maxScroll,
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOut,
          );
        } else {
          _scrollController.jumpTo(maxScroll);
        }
      }
    });
  }

  void _handleReply(MessageModel msg) {
    setState(() {
      _replyingTo = msg;
    });
    _inputKey.currentState?.requestInputFocus();
  }

  void _scrollToMessage(String messageId) {
    final idx = _messages.indexWhere((m) => m.id == messageId);
    if (idx != -1 && _scrollController.hasClients) {
      final total = _messages.length + 1;
      final targetFraction = (idx + 1) / total;
      final targetOffset = targetFraction * _scrollController.position.maxScrollExtent;
      _scrollController.animateTo(
        targetOffset.clamp(0.0, _scrollController.position.maxScrollExtent),
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOutCubic,
      );
      _highlightTimer?.cancel();
      setState(() => _highlightedMessageId = messageId);
      _highlightTimer = Timer(const Duration(milliseconds: 1600), () {
        if (mounted && _highlightedMessageId == messageId) {
          setState(() => _highlightedMessageId = null);
        }
      });
    }
  }

  Uint8List? _resolveReplyThumbnailBytes(MessageModel msg, ConnectionManager connManager) {
    final replyId = msg.replyToMessageId;
    if (replyId == null || replyId.isEmpty) return null;
    if (msg.replyMediaType != 'photo' && msg.replyMediaType != 'image' && msg.replyMediaType != 'video') {
      return null;
    }

    final targetIndex = _messages.indexWhere((m) => m.id == replyId);
    if (targetIndex == -1) return null;
    final target = _messages[targetIndex];
    final payload = EphemeralMediaPayload.tryParse(target.decryptedContent ?? '');
    final cacheKey = (payload?.mediaKeyBase64.isNotEmpty == true) ? payload!.mediaKeyBase64 : target.id;
    final cached = connManager.ephemeralMediaService.getCachedMedia(cacheKey) ??
        connManager.ephemeralMediaService.getCachedMedia(target.id) ??
        (payload?.url.isNotEmpty == true ? connManager.ephemeralMediaService.getCachedMedia(payload!.url) : null);

    if (msg.replyMediaType == 'video') {
      return VideoThumbnailManager.getPersistentThumbnail(target.id, cached);
    }
    return cached;
  }

  Future<void> _handleSendMessage(String text) async {
    final connManager = context.read<ConnectionManager>();

    final replyTo = _replyingTo;
    final replySenderName = replyTo != null
        ? (replyTo.senderId.trim().toUpperCase() ==
                connManager.myIdentity.deviceId.trim().toUpperCase()
            ? 'You'
            : _currentContact.nickname)
        : null;

    if (_replyingTo != null) {
      setState(() {
        _replyingTo = null;
      });
    }

    final sentMsg = await connManager.sendMessage(
      contact: _currentContact,
      conversation: widget.conversation,
      text: text,
      saveHistory: false,
      replyTo: replyTo,
      replySenderName: replySenderName,
    );

    setState(() {
      _messages.add(sentMsg);
    });
    _scrollToBottom(animate: true);
  }

  Future<void> _sendMediaItemsList({
    required List<MediaPreviewItem> itemsToSend,
    String? overallCaption,
    MessageModel? replyTo,
    String? replySenderName,
    String? rText,
    String? rMediaType,
  }) async {
    final connManager = context.read<ConnectionManager>();

    for (int i = 0; i < itemsToSend.length; i++) {
      final item = itemsToSend[i];
      final actualIsVideo = item.isVideo;
      final finalBytes = item.displayBytes;
      final itemCaption = item.caption.trim().isNotEmpty
          ? item.caption.trim()
          : (i == 0 && (overallCaption != null && overallCaption.isNotEmpty) ? overallCaption : null);

      final tempMessageId = 'msg_${DateTime.now().millisecondsSinceEpoch}_${i}_${connManager.myIdentity.deviceId.hashCode.abs()}';

      final pendingMsg = MessageModel(
        id: tempMessageId,
        conversationId: widget.conversation.id,
        senderId: connManager.myIdentity.deviceId,
        ciphertext: '',
        timestamp: DateTime.now(),
        status: MessageStatus.pending,
        messageType: actualIsVideo ? MessageType.video : MessageType.image,
        viewCount: 0,
        isExpired: false,
        decryptedContent: jsonEncode({
          'type': 'ephemeral_media',
          'media_type': actualIsVideo ? 'video' : 'photo',
          'mediaType': actualIsVideo ? 'video' : 'photo',
          'caption': itemCaption,
        }),
        replyToMessageId: (i == 0) ? replyTo?.id : null,
        replySenderName: (i == 0) ? replySenderName : null,
        replyText: (i == 0) ? rText : null,
        replyMediaType: (i == 0) ? rMediaType : null,
      );

      connManager.ephemeralMediaService.cacheMedia(tempMessageId, finalBytes);

      if (mounted) {
        setState(() {
          _messages.add(pendingMsg);
        });
        _scrollToBottom(animate: true);
      }

      try {
        final sentMsg = await connManager.sendEphemeralMedia(
          contact: _currentContact,
          conversation: widget.conversation,
          rawBytes: finalBytes,
          mediaType: actualIsVideo ? 'video' : 'photo',
          caption: itemCaption,
          saveHistory: false,
          replyTo: (i == 0) ? replyTo : null,
          replySenderName: (i == 0) ? replySenderName : null,
          customMessageId: tempMessageId,
        );

        connManager.ephemeralMediaService.cacheMedia(sentMsg.id, finalBytes);

        if (mounted) {
          setState(() {
            final idx = _messages.indexWhere((m) => m.id == tempMessageId || m.id == sentMsg.id);
            if (idx != -1) {
              _messages[idx] = sentMsg;
            } else {
              _messages.add(sentMsg);
            }
          });
          _scrollToBottom(animate: true);
        }
      } catch (_) {
        if (mounted) {
          setState(() {
            _messages.removeWhere((m) => m.id == tempMessageId);
          });
        }
      }
    }
  }

  Future<void> _handleGalleryTap() async {
    await _pickAndSendMedia(ImageSource.gallery, isVideo: false);
  }

  Future<void> _handleCameraTap() async {
    final result = await Navigator.push<CapturedMedia>(
      context,
      MaterialPageRoute(
        builder: (_) => const WhatsAppCameraScreen(),
      ),
    );

    if (result == null) return;
    if (!mounted) return;

    final initialCameraItems = <MediaPreviewItem>[
      MediaPreviewItem(
        id: 'item_0',
        rawBytes: result.rawBytes,
        mediaType: result.mediaType,
      ),
    ];
    if (result.additionalMedia != null) {
      for (int i = 0; i < result.additionalMedia!.length; i++) {
        final add = result.additionalMedia![i];
        initialCameraItems.add(MediaPreviewItem(
          id: 'item_${DateTime.now().millisecondsSinceEpoch}_${i + 1}',
          rawBytes: add.rawBytes,
          mediaType: add.mediaType,
        ));
      }
    }

    // WhatsApp-style Media Preview with caption before sending
    final previewResult = await Navigator.push<MediaSendResult>(
      context,
      MaterialPageRoute(
        builder: (_) => MediaSendPreviewScreen(
          rawBytes: result.rawBytes,
          mediaType: result.mediaType,
          recipientName: _currentContact.nickname,
          initialItems: initialCameraItems,
        ),
      ),
    );

    if (previewResult == null || !previewResult.shouldSend) return;
    if (!mounted) return;

    final itemsToSend = (previewResult.items != null && previewResult.items!.isNotEmpty)
        ? previewResult.items!
        : [
            MediaPreviewItem(
              id: 'item_0',
              rawBytes: result.rawBytes,
              editedBytes: previewResult.editedBytes,
              mediaType: result.mediaType,
              caption: previewResult.caption,
            ),
          ];

    final connManager = context.read<ConnectionManager>();
    final replyTo = _replyingTo;
    final replySenderName = replyTo != null
        ? (replyTo.senderId.trim().toUpperCase() ==
                connManager.myIdentity.deviceId.trim().toUpperCase()
            ? 'You'
            : _currentContact.nickname)
        : null;

    if (_replyingTo != null) {
      setState(() {
        _replyingTo = null;
      });
    }

    String? rText;
    String? rMediaType;
    if (replyTo != null) {
      final ep = EphemeralMediaPayload.tryParse(replyTo.decryptedContent ?? '');
      if (ep != null) {
        rMediaType = ep.mediaType;
        rText = (ep.caption != null && ep.caption!.trim().isNotEmpty)
            ? ep.caption!
            : (ep.mediaType == 'video' ? 'Video' : 'Photo');
      } else {
        rMediaType = replyTo.messageType == MessageType.video
            ? 'video'
            : (replyTo.messageType == MessageType.image ? 'photo' : 'text');
        rText = replyTo.decryptedContent ?? '';
      }
    }

    await _sendMediaItemsList(
      itemsToSend: itemsToSend,
      overallCaption: previewResult.caption,
      replyTo: replyTo,
      replySenderName: replySenderName,
      rText: rText,
      rMediaType: rMediaType,
    );
  }

  Future<void> _pickAndSendMedia(ImageSource source, {required bool isVideo}) async {
    try {
      final List<MediaPreviewItem> initialItems = [];

      if (source == ImageSource.gallery) {
        initialItems.addAll(await MediaPickerHelper.pickMultipleMedia());
        if (initialItems.isEmpty) return;
      } else {
        final item = await MediaPickerHelper.pickSingle(source: source, isVideo: isVideo);
        if (item == null) return;
        initialItems.add(item);
      }

      if (initialItems.isEmpty) return;
      if (!mounted) return;

      // WhatsApp-style Media Preview (supports single or multiple media)
      final previewResult = await Navigator.push<MediaSendResult>(
        context,
        MaterialPageRoute(
          builder: (_) => MediaSendPreviewScreen(
            rawBytes: initialItems.first.rawBytes,
            mediaType: initialItems.first.mediaType,
            recipientName: _currentContact.nickname,
            initialItems: initialItems,
          ),
        ),
      );

      if (previewResult == null || !previewResult.shouldSend) return;
      if (!mounted) return;

      final itemsToSend = (previewResult.items != null && previewResult.items!.isNotEmpty)
          ? previewResult.items!
          : initialItems;

      final connManager = context.read<ConnectionManager>();
      final replyTo = _replyingTo;
      final replySenderName = replyTo != null
          ? (replyTo.senderId.trim().toUpperCase() ==
                  connManager.myIdentity.deviceId.trim().toUpperCase()
              ? 'You'
              : _currentContact.nickname)
          : null;

      if (_replyingTo != null) {
        setState(() {
          _replyingTo = null;
        });
      }

      String? rText;
      String? rMediaType;
      if (replyTo != null) {
        final ep = EphemeralMediaPayload.tryParse(replyTo.decryptedContent ?? '');
        if (ep != null) {
          rMediaType = ep.mediaType;
          rText = (ep.caption != null && ep.caption!.trim().isNotEmpty)
              ? ep.caption!
              : (ep.mediaType == 'video' ? 'Video' : 'Photo');
        } else {
          rMediaType = replyTo.messageType == MessageType.video
              ? 'video'
              : (replyTo.messageType == MessageType.image ? 'photo' : 'text');
          rText = replyTo.decryptedContent ?? '';
        }
      }

      await _sendMediaItemsList(
        itemsToSend: itemsToSend,
        overallCaption: previewResult.caption,
        replyTo: replyTo,
        replySenderName: replySenderName,
        rText: rText,
        rMediaType: rMediaType,
      );
    } catch (e) {
      debugPrint('Error picking and sending media: $e');
    }
  }

  Future<void> _handleOpenMedia(MessageModel msg, Uint8List rawBytes) async {
    final connManager = context.read<ConnectionManager>();

    // 1. Gather all media messages from this conversation
    final mediaMessages = _messages.where((m) {
      if (m.messageType == MessageType.image || m.messageType == MessageType.video) {
        return true;
      }
      final p = EphemeralMediaPayload.tryParse(m.decryptedContent ?? '');
      return p != null;
    }).toList();

    // 2. Map messages to EphemeralMediaItem list
    final items = mediaMessages.map((m) {
      final payload = EphemeralMediaPayload.tryParse(m.decryptedContent ?? '');
      final isItemMe = m.senderId.trim().toUpperCase() == connManager.myIdentity.deviceId.trim().toUpperCase();
      final senderName = isItemMe ? 'You' : _currentContact.nickname;
      final isVideo = m.messageType == MessageType.video ||
          payload?.mediaType == 'video' ||
          (m.decryptedContent?.contains('"video"') == true);
      final mediaType = isVideo ? 'video' : 'photo';

      Uint8List? initialBytes;
      if (m.id == msg.id) {
        initialBytes = rawBytes;
      } else {
        final cacheKey = payload?.mediaKeyBase64.isNotEmpty == true
            ? payload!.mediaKeyBase64
            : m.id;
        initialBytes = connManager.ephemeralMediaService.getCachedMedia(cacheKey) ??
            connManager.ephemeralMediaService.getCachedMedia(m.id) ??
            (payload?.url.isNotEmpty == true ? connManager.ephemeralMediaService.getCachedMedia(payload!.url) : null);
      }

      return EphemeralMediaItem(
        message: m,
        payload: payload,
        rawBytes: initialBytes,
        mediaType: mediaType,
        senderName: senderName,
        caption: payload?.caption,
      );
    }).toList();

    int initialIndex = mediaMessages.indexWhere((m) => m.id == msg.id);
    if (initialIndex == -1) {
      final payload = EphemeralMediaPayload.tryParse(msg.decryptedContent ?? '');
      final isMe = msg.senderId.trim().toUpperCase() == connManager.myIdentity.deviceId.trim().toUpperCase();
      final isVideo = msg.messageType == MessageType.video ||
          payload?.mediaType == 'video' ||
          (msg.decryptedContent?.contains('"video"') == true);
      items.add(
        EphemeralMediaItem(
          message: msg,
          payload: payload,
          rawBytes: rawBytes,
          mediaType: isVideo ? 'video' : 'photo',
          senderName: isMe ? 'You' : _currentContact.nickname,
          caption: payload?.caption,
        ),
      );
      initialIndex = items.length - 1;
    }

    final savedOffset = _scrollController.hasClients ? _scrollController.offset : null;

    await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => EphemeralMediaViewerScreen(
          items: items,
          initialIndex: initialIndex,
        ),
      ),
    );

    if (savedOffset != null && _scrollController.hasClients) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scrollController.hasClients && mounted) {
          _scrollController.jumpTo(savedOffset);
        }
      });
    }
  }

  Future<void> _saveMediaToGallery(MessageModel msg) async {
    final connManager = context.read<ConnectionManager>();
    final mediaService = connManager.ephemeralMediaService;
    final payload = EphemeralMediaPayload.tryParse(msg.decryptedContent ?? '');
    final cacheKey = (payload?.mediaKeyBase64.isNotEmpty == true) ? payload!.mediaKeyBase64 : msg.id;

    Uint8List? bytes = mediaService.getCachedMedia(cacheKey) ??
        mediaService.getCachedMedia(msg.id) ??
        (payload?.url.isNotEmpty == true ? mediaService.getCachedMedia(payload!.url) : null);

    bytes ??= await mediaService.getCachedMediaAsync(cacheKey);
    if (bytes == null && payload != null) {
      bytes = await mediaService.getOrDownloadMedia(payload, messageId: msg.id);
    }

    if (bytes == null || bytes.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Media not available yet'), behavior: SnackBarBehavior.floating),
        );
      }
      return;
    }

    final isVideo = msg.messageType == MessageType.video || payload?.mediaType == 'video';
    final ext = isVideo ? 'mp4' : 'jpg';
    final fileName = 'Mine_${DateTime.now().millisecondsSinceEpoch}.$ext';

    if (!kIsWeb && Platform.isAndroid) {
      try {
        final folder = isVideo ? 'Movies/Mine' : 'Pictures/Mine';
        final targetDir = Directory('/storage/emulated/0/$folder');
        if (!targetDir.existsSync()) {
          targetDir.createSync(recursive: true);
        }
        final outFile = File('${targetDir.path}/$fileName');
        await outFile.writeAsBytes(bytes, flush: true);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Saved to $folder'), behavior: SnackBarBehavior.floating),
          );
        }
        return;
      } catch (_) {}
    }

    // Fallback: write to temp and open system share/save sheet
    try {
      final tempDir = await getTemporaryDirectory();
      final tempFile = File('${tempDir.path}/$fileName');
      await tempFile.writeAsBytes(bytes, flush: true);
      await SharePlus.instance.share(ShareParams(files: [XFile(tempFile.path)]));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not save media'), behavior: SnackBarBehavior.floating),
        );
      }
    }
  }

  Future<void> _toggleSaveMessage(MessageModel msg) async {
    HapticFeedback.selectionClick();
    final chatRepo = context.read<ChatRepository>();
    final nextSaved = !msg.isSaved;
    setState(() {
      msg.isSaved = nextSaved;
    });
    if (nextSaved) {
      await chatRepo.saveMessage(msg);
    } else {
      await chatRepo.deleteMessage(msg.id);
    }
  }

  Future<void> _deleteMessage(MessageModel msg) async {
    final chatRepo = context.read<ChatRepository>();
    final connManager = context.read<ConnectionManager>();
    await chatRepo.deleteMessage(msg.id);
    await connManager.ephemeralMediaService.deleteMessageMedia(msg.id, decryptedContent: msg.decryptedContent);
    setState(() {
      _messages.removeWhere((m) => m.id == msg.id);
    });
  }

  Future<void> _clearChat() async {
    final chatRepo = context.read<ChatRepository>();
    final connManager = context.read<ConnectionManager>();
    await connManager.ephemeralMediaService.deleteMessagesMedia(_messages);
    await chatRepo.deleteConversation(widget.conversation.id);
    setState(() {
      _messages.clear();
    });
  }

  Future<void> _confirmClearChat() async {
    final confirmed = await showMineConfirmSheet(
      context: context,
      title: 'Clear chat?',
      message: 'Are you sure you want to clear all messages in this chat? This cannot be undone.',
      confirmLabel: 'Clear Chat',
      icon: Icons.cleaning_services_outlined,
    );
    if (confirmed && mounted) {
      await _clearChat();
    }
  }

  Future<void> _confirmDeleteContact() async {
    final confirmed = await showMineConfirmSheet(
      context: context,
      title: 'Delete ${_currentContact.nickname}?',
      message: 'This will delete the contact and all chat messages from your device.',
      confirmLabel: 'Delete',
      icon: Icons.delete_outline_rounded,
    );
    if (!confirmed || !mounted) return;
    final connManager = context.read<ConnectionManager>();
    final contactRepo = context.read<ContactRepository>();
    await connManager.ephemeralMediaService.deleteMessagesMedia(_messages);
    await contactRepo.deleteContact(_currentContact.id);
    if (mounted) {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final connManager = context.watch<ConnectionManager>();
    final peerState = connManager.getPeerState(_currentContact.peerDeviceId);

    // Refresh messages on incoming message from connection manager
    return Scaffold(
      appBar: AppBar(
        backgroundColor: MineTheme.backgroundDark,
        elevation: 0,
        scrolledUnderElevation: 0,
        titleSpacing: 0,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1.0),
          child: Container(
            height: 1.0,
            color: Colors.white.withAlpha(28),
          ),
        ),
        title: Row(
          children: [
            UserAvatar(
              nameOrId: _currentContact.nickname.isNotEmpty ? _currentContact.nickname : _currentContact.id,
              radius: 19,
              isOnline: peerState == PeerConnectionState.online,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                _currentContact.nickname,
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: MineTheme.textLight),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        actions: [
          PopupMenuButton<String>(
            color: MineTheme.surfaceDark,
            icon: const Icon(Icons.more_vert, color: MineTheme.textLight),
            onSelected: (value) async {
              if (value == 'edit_nickname') {
                NicknameEditDialog.show(
                  context: context,
                  contact: _currentContact,
                  contactRepository: context.read<ContactRepository>(),
                  onNicknameUpdated: (newName) {
                    setState(() {
                      _currentContact = _currentContact.copyWith(nickname: newName);
                    });
                  },
                );
              } else if (value == 'clear_chat') {
                _confirmClearChat();
              } else if (value == 'delete_contact') {
                _confirmDeleteContact();
              }
            },
            itemBuilder: (ctx) => [
              const PopupMenuItem(
                value: 'edit_nickname',
                child: Row(
                  children: [
                    Icon(Icons.edit_outlined, size: 18, color: MineTheme.textLight),
                    SizedBox(width: 10),
                    Text('Edit Name'),
                  ],
                ),
              ),
              const PopupMenuItem(
                value: 'clear_chat',
                child: Row(
                  children: [
                    Icon(Icons.cleaning_services_outlined, size: 18, color: MineTheme.textLight),
                    SizedBox(width: 10),
                    Text('Clear Chat'),
                  ],
                ),
              ),
              const PopupMenuItem(
                value: 'delete_contact',
                child: Row(
                  children: [
                    Icon(Icons.delete_outline, size: 18, color: Colors.redAccent),
                    SizedBox(width: 10),
                    Text('Delete Contact', style: TextStyle(color: Colors.redAccent)),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Clean, simple flat dark surface (Snapchat style)
          Container(
            color: MineTheme.backgroundDark,
          ),
          // Chat Content
          Column(
            children: [
              // Messages list with scrollable encryption note at the top
              Expanded(
                child: Listener(
                  onPointerDown: (_) => _revealTimestampsTemporarily(),
                  onPointerMove: (_) => _revealTimestampsTemporarily(),
                  onPointerUp: (_) => _revealTimestampsTemporarily(autoHide: true),
                  onPointerCancel: (_) => _revealTimestampsTemporarily(autoHide: true),
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: () {
                      FocusScope.of(context).unfocus();
                      _inputKey.currentState?.hideEmoji();
                    },
                    child: _messages.isEmpty
                        ? ListView(
                              controller: _scrollController,
                              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              children: const [
                                SizedBox(height: 60),
                                Center(
                                  child: Text(
                                    'No messages yet.\nStart the conversation!',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(color: MineTheme.textMuted, fontSize: 14),
                                  ),
                                ),
                              ],
                            )
                          : ListView.builder(
                              controller: _scrollController,
                              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                              itemCount: _messages.length,
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              itemBuilder: (context, msgIndex) {
                                final msg = _messages[msgIndex];
                                final isMe = msg.senderId != _currentContact.peerDeviceId;
                                final bool showDateBadge = msgIndex == 0 ||
                                    _isDifferentDay(_messages[msgIndex - 1].timestamp, msg.timestamp);
                                final prevMsg = msgIndex > 0 ? _messages[msgIndex - 1] : null;
                                final bool showSenderHeader = prevMsg == null ||
                                    prevMsg.messageType == MessageType.system ||
                                    showDateBadge ||
                                    (prevMsg.senderId != _currentContact.peerDeviceId) != isMe;

                                final bubble = MessageBubble(
                                  message: msg,
                                  isMe: isMe,
                                  senderName: isMe ? 'ME' : _currentContact.nickname,
                                  showSenderHeader: showSenderHeader,
                                  showTimestampListenable: _showTimestampsNotifier,
                                  replyThumbnailBytes: _resolveReplyThumbnailBytes(msg, connManager),
                                  isHighlighted: _highlightedMessageId == msg.id,
                                  onToggleSave: () => _toggleSaveMessage(msg),
                                  onSaveToGallery: (msg.messageType == MessageType.image ||
                                          msg.messageType == MessageType.video)
                                      ? () => _saveMediaToGallery(msg)
                                      : null,
                                  onReply: () => _handleReply(msg),
                                  onDelete: () => _deleteMessage(msg),
                                  onOpenMedia: _handleOpenMedia,
                                  onReplyTap: _scrollToMessage,
                                );

                                final wrappedBubble = msg.messageType == MessageType.system
                                    ? bubble
                                    : SwipeToReply(
                                        onReply: () => _handleReply(msg),
                                        child: bubble,
                                      );

                                if (showDateBadge) {
                                  return Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      _buildDateBadge(msg.timestamp),
                                      wrappedBubble,
                                    ],
                                  );
                                }

                                return wrappedBubble;
                              },
                            ),
                    ),
                  ),
                ),

              // Bottom input bar
              ChatInputBar(
                key: _inputKey,
                onSend: _handleSendMessage,
                onGallery: _handleGalleryTap,
                onCamera: _handleCameraTap,
                onTap: () => _scrollToBottom(animate: true),
                replyMessage: _replyingTo,
                replySenderName: _replyingTo != null
                    ? (_replyingTo!.senderId.trim().toUpperCase() ==
                            connManager.myIdentity.deviceId.trim().toUpperCase()
                        ? 'You'
                        : _currentContact.nickname)
                    : null,
                onCancelReply: () => setState(() => _replyingTo = null),
              ),
            ],
          ),
        ],
      ),
    );
  }

  bool _isDifferentDay(DateTime d1, DateTime d2) {
    return d1.year != d2.year || d1.month != d2.month || d1.day != d2.day;
  }

  Widget _buildDateBadge(DateTime dateTime) {
    return Center(
      child: Container(
        margin: const EdgeInsets.only(top: 8, bottom: 6),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: const Color(0xFF182229),
          borderRadius: BorderRadius.circular(8),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withAlpha(25),
              blurRadius: 2,
              offset: const Offset(0, 1),
            ),
          ],
        ),
        child: Text(
          DateFormatter.formatConversationDate(dateTime),
          style: const TextStyle(
            color: MineTheme.textMuted,
            fontSize: 11.5,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );
  }
}
