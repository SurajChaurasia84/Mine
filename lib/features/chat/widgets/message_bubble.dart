import 'dart:async';
import 'dart:ui' show ImageByteFormat;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';
import '../../../app/theme.dart';
import '../../../core/utils/confirm_bottom_sheet.dart';
import '../../../core/utils/date_formatter.dart';
import '../../../data/models/message_model.dart';
import '../../../services/connection_manager/connection_manager.dart';
import '../../../services/media/ephemeral_media_service.dart';
import '../../../services/media/video_thumbnail_manager.dart';

class MessageBubble extends StatelessWidget {
  final MessageModel message;
  final bool isMe;
  final String senderName;
  final bool showSenderHeader;
  final ValueListenable<bool>? showTimestampListenable;
  final Uint8List? replyThumbnailBytes;
  final bool isHighlighted;
  final VoidCallback? onToggleSave;
  final VoidCallback? onSaveToGallery;
  final VoidCallback? onReply;
  final VoidCallback? onDelete;
  final Function(MessageModel message, Uint8List rawBytes)? onOpenMedia;
  final Function(String messageId)? onReplyTap;

  const MessageBubble({
    super.key,
    required this.message,
    required this.isMe,
    this.senderName = '',
    this.showSenderHeader = true,
    this.showTimestampListenable,
    this.replyThumbnailBytes,
    this.isHighlighted = false,
    this.onToggleSave,
    this.onSaveToGallery,
    this.onReply,
    this.onDelete,
    this.onOpenMedia,
    this.onReplyTap,
  });

  Color get _snapAccent => isMe ? const Color(0xFFFF2D55) : const Color(0xFF00B2FF);
  String get _displaySender => senderName.isNotEmpty ? senderName.toUpperCase() : (isMe ? 'ME' : 'PARTNER');

  @override
  Widget build(BuildContext context) {
    final displayContent = message.decryptedContent ?? '[Encrypted Payload]';

    if (message.messageType == MessageType.system) {
      return Center(
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 6, horizontal: 20),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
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
            displayContent,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: MineTheme.textMuted,
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      );
    }

    final isMedia = message.messageType == MessageType.image || message.messageType == MessageType.video;

    if (isMedia) {
      return _buildInlineMediaBubble(context);
    }

    final isSaved = message.isSaved;
    final barColor = _snapAccent;

    return _HighlightBlinkWrapper(
      isHighlighted: isHighlighted,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
        if (showSenderHeader)
          Padding(
            padding: const EdgeInsets.only(left: 12, right: 12, top: 8, bottom: 2),
            child: Text(
              _displaySender,
              style: TextStyle(
                color: barColor,
                fontSize: 11,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.6,
              ),
            ),
          ),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onToggleSave,
          onLongPress: () {
            HapticFeedback.mediumImpact();
            _showMessageOptionsSheet(context, isMedia: false, displayContent: displayContent);
          },
          child: Container(
            width: double.infinity,
            margin: const EdgeInsets.symmetric(horizontal: 12),
            padding: const EdgeInsets.only(left: 10, right: 8, top: 2.5, bottom: 2.5),
            decoration: BoxDecoration(
              color: isSaved ? const Color(0xFF20252E) : Colors.transparent,
              border: Border(
                left: BorderSide(
                  color: barColor,
                  width: isSaved ? 4.0 : 2.5,
                ),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (message.replyText != null || message.replySenderName != null)
                  _buildQuotedReplyBox(context),
                Stack(
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: _buildMessageTextWithSpacer(context, displayContent, 0),
                        ),
                        if (isMe) ...[
                          const SizedBox(width: 4),
                          _buildStatusIcon(message.status),
                        ],
                      ],
                    ),
                    if (showTimestampListenable != null)
                      Positioned(
                        right: isMe ? 18 : 0,
                        top: 0,
                        child: IgnorePointer(
                          child: ValueListenableBuilder<bool>(
                            valueListenable: showTimestampListenable!,
                            builder: (ctx, show, _) {
                              if (!show) return const SizedBox.shrink();
                              final bg = isSaved ? const Color(0xFF20252E) : MineTheme.backgroundDark;
                              return Container(
                                padding: const EdgeInsets.only(left: 26, right: 4, top: 1, bottom: 1),
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.centerLeft,
                                    end: Alignment.centerRight,
                                    colors: [
                                      bg.withAlpha(0),
                                      bg.withAlpha(220),
                                      bg,
                                    ],
                                    stops: const [0.0, 0.35, 0.55],
                                  ),
                                ),
                                child: Text(
                                  DateFormatter.formatBubbleTime(message.timestamp, ctx),
                                  style: const TextStyle(
                                    color: MineTheme.textMuted,
                                    fontSize: 10.5,
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
      ),
    );
  }

  Widget _buildQuotedReplyBox(BuildContext context) {
    if (message.replyText == null && message.replySenderName == null) {
      return const SizedBox.shrink();
    }

    final isReplyPhoto = message.replyMediaType == 'photo' || message.replyMediaType == 'image';
    final isReplyVideo = message.replyMediaType == 'video';
    const barColor = MineTheme.accentGreen;

    return GestureDetector(
      onTap: () {
        if (message.replyToMessageId != null) {
          onReplyTap?.call(message.replyToMessageId!);
        }
      },
      child: Container(
        margin: const EdgeInsets.only(bottom: 5),
        decoration: BoxDecoration(
          color: Colors.black.withAlpha(55),
          borderRadius: BorderRadius.circular(7),
        ),
        clipBehavior: Clip.antiAlias,
        child: IntrinsicHeight(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // WhatsApp style vertical stripe
              Container(
                width: 4,
                color: isMe ? barColor : const Color(0xFF53BDEB),
              ),
              Flexible(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        message.replySenderName ?? 'Message',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: isMe ? barColor : const Color(0xFF53BDEB),
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 1),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (isReplyPhoto) ...[
                            const Icon(Icons.photo_rounded, size: 12, color: Colors.white70),
                            const SizedBox(width: 3),
                          ] else if (isReplyVideo) ...[
                            const Icon(Icons.videocam_rounded, size: 12, color: Colors.white70),
                            const SizedBox(width: 3),
                          ],
                          Flexible(
                            child: Text(
                              (message.replyText != null && message.replyText!.isNotEmpty)
                                  ? message.replyText!
                                  : (isReplyPhoto ? 'Photo' : (isReplyVideo ? 'Video' : 'Message')),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 11.5,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              if (replyThumbnailBytes != null && replyThumbnailBytes!.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(right: 4, top: 3, bottom: 3),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(5),
                    child: Image.memory(
                      replyThumbnailBytes!,
                      width: 36,
                      height: 36,
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInlineMediaBubble(BuildContext context) {
    final payload = EphemeralMediaPayload.tryParse(message.decryptedContent ?? '');
    final caption = payload?.caption;
    final hasCaption = caption != null && caption.trim().isNotEmpty;
    final isSaved = message.isSaved;
    final barColor = _snapAccent;

    final bubbleWidth = (MediaQuery.of(context).size.width * 0.68).clamp(220.0, 260.0);

    return _HighlightBlinkWrapper(
      isHighlighted: isHighlighted,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
        if (showSenderHeader)
          Padding(
            padding: const EdgeInsets.only(left: 12, right: 12, top: 8, bottom: 2),
            child: Text(
              _displaySender,
              style: TextStyle(
                color: barColor,
                fontSize: 11,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.6,
              ),
            ),
          ),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onToggleSave,
          onLongPress: () {
            HapticFeedback.mediumImpact();
            _showMessageOptionsSheet(context, isMedia: true, displayContent: caption);
          },
          child: Container(
            width: double.infinity,
            margin: const EdgeInsets.symmetric(horizontal: 12),
            padding: const EdgeInsets.only(left: 10, right: 8, top: 3, bottom: 3),
            decoration: BoxDecoration(
              color: isSaved ? const Color(0xFF20252E) : Colors.transparent,
              border: Border(
                left: BorderSide(
                  color: barColor,
                  width: isSaved ? 4.0 : 2.5,
                ),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (message.replyText != null || message.replySenderName != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: _buildQuotedReplyBox(context),
                  ),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Align(
                      alignment: Alignment.centerLeft,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: _InlineMediaContent(
                          message: message,
                          payload: payload,
                          isMe: isMe,
                          hasCaption: hasCaption,
                          maxBubbleWidth: bubbleWidth,
                          onOpenMedia: onOpenMedia,
                          onDelete: onDelete,
                        ),
                      ),
                    ),
                    const Spacer(),
                    if (showTimestampListenable != null)
                      ValueListenableBuilder<bool>(
                        valueListenable: showTimestampListenable!,
                        builder: (ctx, show, _) {
                          if (!show) return const SizedBox.shrink();
                          return Text(
                            DateFormatter.formatBubbleTime(message.timestamp, ctx),
                            style: const TextStyle(
                              color: MineTheme.textMuted,
                              fontSize: 10.5,
                            ),
                          );
                        },
                      ),
                    if (isMe) ...[
                      const SizedBox(width: 4),
                      _buildStatusIcon(message.status),
                    ],
                  ],
                ),
                if (hasCaption) ...[
                  const SizedBox(height: 5),
                  _buildMessageTextWithSpacer(context, caption, 0),
                ],
              ],
            ),
          ),
        ),
      ],
      ),
    );
  }

  Widget _buildStatusIcon(MessageStatus status, {bool isOverlay = false}) {
    final defaultColor = isOverlay ? Colors.white70 : MineTheme.textMuted;
    switch (status) {
      case MessageStatus.pending:
        return Icon(
          Icons.access_time_rounded,
          size: isOverlay ? 11 : 12,
          color: defaultColor,
        );
      case MessageStatus.sent:
        return Icon(Icons.check, size: 13, color: defaultColor);
      case MessageStatus.delivered:
        return Icon(Icons.done_all, size: 14, color: defaultColor);
      case MessageStatus.read:
        return const Icon(Icons.done_all, size: 14, color: MineTheme.tickBlue);
      case MessageStatus.failed:
        return const Icon(Icons.error_outline, size: 12, color: Colors.redAccent);
    }
  }

  String _statusLabel() {
    if (!isMe) return 'Received';
    switch (message.status) {
      case MessageStatus.pending:
        return 'Sending';
      case MessageStatus.sent:
        return 'Sent';
      case MessageStatus.delivered:
        return 'Delivered';
      case MessageStatus.read:
        return 'Seen';
      case MessageStatus.failed:
        return 'Failed';
    }
  }

  void _showMessageOptionsSheet(
    BuildContext context, {
    required bool isMedia,
    String? displayContent,
  }) {
    final timeStr = DateFormatter.formatBubbleTime(message.timestamp, context);
    final statusText = '${_statusLabel()} • $timeStr';

    showModalBottomSheet(
      context: context,
      backgroundColor: mineSheetSurfaceColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) {
        final bottomPadding = MediaQuery.viewPaddingOf(ctx).bottom;
        return Container(
          decoration: BoxDecoration(
            color: mineSheetSurfaceColor,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            border: Border(
              top: BorderSide(color: Colors.white.withAlpha(24), width: 0.8),
            ),
          ),
          padding: EdgeInsets.fromLTRB(12, 12, 12, 16 + bottomPadding),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 38,
                height: 4,
                decoration: BoxDecoration(
                  color: MineTheme.textMuted.withAlpha(85),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Row(
                  children: [
                    if (isMe) ...[
                      _buildStatusIcon(message.status),
                      const SizedBox(width: 8),
                    ] else ...[
                      Icon(Icons.schedule_rounded, size: 15, color: _snapAccent),
                      const SizedBox(width: 8),
                    ],
                    Text(
                      statusText,
                      style: const TextStyle(
                        color: MineTheme.textMuted,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              Divider(height: 12, color: Colors.white.withAlpha(18)),
              if (onToggleSave != null)
                ListTile(
                  leading: Icon(
                    message.isSaved ? Icons.bookmark_remove_rounded : Icons.bookmark_border_rounded,
                    color: _snapAccent,
                  ),
                  title: Text(
                    message.isSaved ? 'Unsave in Chat' : 'Save in Chat',
                    style: const TextStyle(color: MineTheme.textLight, fontWeight: FontWeight.w500),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    onToggleSave?.call();
                  },
                ),
              if (isMedia && onSaveToGallery != null)
                ListTile(
                  leading: const Icon(Icons.download_rounded, color: MineTheme.primaryTeal),
                  title: const Text(
                    'Save to Gallery',
                    style: TextStyle(color: MineTheme.textLight, fontWeight: FontWeight.w500),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    onSaveToGallery?.call();
                  },
                ),
              if (!isMedia && displayContent != null && displayContent.isNotEmpty)
                ListTile(
                  leading: const Icon(Icons.copy_rounded, color: MineTheme.textLight),
                  title: const Text(
                    'Copy',
                    style: TextStyle(color: MineTheme.textLight, fontWeight: FontWeight.w500),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    Clipboard.setData(ClipboardData(text: displayContent));
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Copied to clipboard'),
                        behavior: SnackBarBehavior.floating,
                        duration: Duration(seconds: 1),
                      ),
                    );
                  },
                ),
              if (onReply != null)
                ListTile(
                  leading: const Icon(Icons.reply_rounded, color: MineTheme.textLight),
                  title: const Text(
                    'Reply',
                    style: TextStyle(color: MineTheme.textLight, fontWeight: FontWeight.w500),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    onReply?.call();
                  },
                ),
              if (onDelete != null)
                ListTile(
                  leading: const Icon(Icons.delete_outline_rounded, color: Colors.redAccent),
                  title: const Text(
                    'Delete',
                    style: TextStyle(color: Colors.redAccent, fontWeight: FontWeight.w500),
                  ),
                  onTap: () async {
                    Navigator.pop(ctx);
                    final confirmed = await showMineConfirmSheet(
                      context: context,
                      title: 'Delete Message?',
                      message: 'This will delete the message from your device.',
                      confirmLabel: 'Delete',
                      icon: Icons.delete_outline_rounded,
                    );
                    if (confirmed) {
                      onDelete?.call();
                    }
                  },
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildMessageTextWithSpacer(BuildContext context, String content, double spacerWidth) {
    final emojiRegex = RegExp(
      r'(\u00a9|\u00ae|[\u2000-\u3300]|\ud83c[\ud000-\udfff]|\ud83d[\ud000-\udfff]|\ud83e[\ud000-\udfff])+',
    );
    final linkRegex = RegExp(
      r'((https?:\/\/|www\.|mine:\/\/)[^\s]+)',
      caseSensitive: false,
    );

    final spans = <InlineSpan>[];

    // Determine if message is purely emojis
    final nonEmoji = content.trim().replaceAll(emojiRegex, '').replaceAll(RegExp(r'\s+'), '');
    final isOnlyEmoji = nonEmoji.isEmpty && emojiRegex.hasMatch(content);
    final emojiCount = content.trim().characters.length;

    final double emojiFontSize;
    if (isOnlyEmoji) {
      if (emojiCount == 1) {
        emojiFontSize = 36.0;
      } else if (emojiCount <= 3) {
        emojiFontSize = 28.0;
      } else if (emojiCount <= 6) {
        emojiFontSize = 24.0;
      } else {
        emojiFontSize = 20.0;
      }
    } else {
      emojiFontSize = 19.0;
    }

    const textFontSize = 15.5;

    // Helper to add text/emoji spans for segments that aren't links
    void addTextAndEmojiSpans(String text) {
      final emojiMatches = emojiRegex.allMatches(text);
      if (emojiMatches.isEmpty) {
        spans.add(TextSpan(
          text: text,
          style: const TextStyle(
            color: MineTheme.textLight,
            fontSize: textFontSize,
            height: 1.3,
          ),
        ));
      } else {
        int lastIdx = 0;
        for (final em in emojiMatches) {
          if (em.start > lastIdx) {
            spans.add(TextSpan(
              text: text.substring(lastIdx, em.start),
              style: const TextStyle(
                color: MineTheme.textLight,
                fontSize: textFontSize,
                height: 1.3,
              ),
            ));
          }
          spans.add(TextSpan(
            text: em.group(0),
            style: TextStyle(
              fontSize: emojiFontSize,
              height: isOnlyEmoji ? 1.15 : 1.3,
            ),
          ));
          lastIdx = em.end;
        }
        if (lastIdx < text.length) {
          spans.add(TextSpan(
            text: text.substring(lastIdx),
            style: const TextStyle(
              color: MineTheme.textLight,
              fontSize: textFontSize,
              height: 1.3,
            ),
          ));
        }
      }
    }

    // Split content by link matches
    final linkMatches = linkRegex.allMatches(content);
    if (linkMatches.isEmpty) {
      addTextAndEmojiSpans(content);
    } else {
      int lastIndex = 0;
      for (final match in linkMatches) {
        if (match.start > lastIndex) {
          addTextAndEmojiSpans(content.substring(lastIndex, match.start));
        }

        final rawLink = match.group(0)!;
        spans.add(TextSpan(
          text: rawLink,
          style: const TextStyle(
            color: Color(0xFF53BDEB),
            decoration: TextDecoration.underline,
            decorationColor: Color(0xFF53BDEB),
            fontSize: textFontSize,
            height: 1.3,
          ),
          recognizer: TapGestureRecognizer()
            ..onTap = () async {
              final formattedUrl = rawLink.startsWith('www.') ? 'https://$rawLink' : rawLink;
              final uri = Uri.tryParse(formattedUrl);
              if (uri != null) {
                try {
                  await launchUrl(uri, mode: LaunchMode.externalApplication);
                } catch (_) {
                  try {
                    await launchUrl(uri);
                  } catch (_) {}
                }
              }
            },
        ));

        lastIndex = match.end;
      }
      if (lastIndex < content.length) {
        addTextAndEmojiSpans(content.substring(lastIndex));
      }
    }

    // Append spacer for the inline timestamp & status tick
    spans.add(
      WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: SizedBox(width: spacerWidth, height: isOnlyEmoji ? 16 : 13),
      ),
    );

    return Text.rich(
      TextSpan(children: spans),
    );
  }
}

class _InlineMediaContent extends StatefulWidget {
  final MessageModel message;
  final EphemeralMediaPayload? payload;
  final bool isMe;
  final bool hasCaption;
  final double maxBubbleWidth;
  final Function(MessageModel message, Uint8List rawBytes)? onOpenMedia;
  final VoidCallback? onDelete;

  const _InlineMediaContent({
    required this.message,
    required this.payload,
    required this.isMe,
    required this.hasCaption,
    required this.maxBubbleWidth,
    this.onOpenMedia,
    this.onDelete,
  });

  @override
  State<_InlineMediaContent> createState() => _InlineMediaContentState();
}

class _InlineMediaContentState extends State<_InlineMediaContent> {
  Uint8List? _mediaBytes;
  bool _isLoading = false;
  String? _error;
  bool _initialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialized) {
      _initialized = true;
      _trySynchronousRamCache();
      if (_mediaBytes == null) {
        _loadMedia();
      }
    }
  }

  void _trySynchronousRamCache() {
    try {
      final connManager = context.read<ConnectionManager>();
      final mediaService = connManager.ephemeralMediaService;
      final cacheKey = widget.payload?.mediaKeyBase64.isNotEmpty == true
          ? widget.payload!.mediaKeyBase64
          : widget.message.id;

      final cached = mediaService.getCachedMedia(cacheKey) ??
          mediaService.getCachedMedia(widget.message.id) ??
          (widget.payload?.url.isNotEmpty == true ? mediaService.getCachedMedia(widget.payload!.url) : null);

      if (cached != null && cached.isNotEmpty) {
        _mediaBytes = cached;
      }
    } catch (_) {}
  }

  @override
  void didUpdateWidget(covariant _InlineMediaContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message.id != widget.message.id ||
        oldWidget.payload?.mediaKeyBase64 != widget.payload?.mediaKeyBase64) {
      _trySynchronousRamCache();
      if (_mediaBytes == null) {
        _loadMedia();
      }
    }
  }

  Future<void> _loadMedia() async {
    final connManager = context.read<ConnectionManager>();
    final mediaService = connManager.ephemeralMediaService;

    final cacheKey = widget.payload?.mediaKeyBase64.isNotEmpty == true
        ? widget.payload!.mediaKeyBase64
        : widget.message.id;

    // 1. Instant RAM check
    final cached = mediaService.getCachedMedia(cacheKey) ??
        mediaService.getCachedMedia(widget.message.id) ??
        (widget.payload?.url.isNotEmpty == true ? mediaService.getCachedMedia(widget.payload!.url) : null);
    if (cached != null && cached.isNotEmpty) {
      if (mounted && _mediaBytes != cached) {
        setState(() {
          _mediaBytes = cached;
          _isLoading = false;
        });
      }
      return;
    }

    if (widget.payload == null) return;

    // 2. Fast local private app disk cache check (<2ms, 0 network data)
    final localBytes = await mediaService.getCachedMediaAsync(cacheKey);
    if (localBytes != null && localBytes.isNotEmpty) {
      if (mounted) {
        setState(() {
          _mediaBytes = localBytes;
          _isLoading = false;
        });
      }
      return;
    }

    // 3. If message ID was cached on disk
    final localMsgBytes = await mediaService.getCachedMediaAsync(widget.message.id);
    if (localMsgBytes != null && localMsgBytes.isNotEmpty) {
      if (mounted) {
        setState(() {
          _mediaBytes = localMsgBytes;
          _isLoading = false;
        });
      }
      return;
    }

    // 4. If not available on device yet, download and persist
    if (mounted) {
      setState(() {
        _isLoading = true;
        _error = null;
      });
    }

    try {
      final bytes = await mediaService.getOrDownloadMedia(
        widget.payload!,
        messageId: widget.message.id,
      );
      if (mounted) {
        setState(() {
          _mediaBytes = bytes;
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _error = e.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isVideo = widget.message.messageType == MessageType.video ||
        widget.payload?.mediaType == 'video';

    final persistentThumb = isVideo
        ? VideoThumbnailManager.getPersistentThumbnail(widget.message.id, _mediaBytes)
        : null;

    final hasContent = (_mediaBytes != null && _mediaBytes!.isNotEmpty) || persistentThumb != null;

    return GestureDetector(
      onTap: () {
        if (hasContent) {
          widget.onOpenMedia?.call(widget.message, _mediaBytes ?? persistentThumb!);
        } else {
          _loadMedia();
        }
      },
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (hasContent)
            isVideo
                ? _buildVideoCard(persistentThumb: persistentThumb)
                : _buildImageCard()
          else
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Container(
                height: 160,
                width: widget.maxBubbleWidth,
                color: const Color(0xFF1B272E),
                child: _buildPlaceholder(isVideo),
              ),
            ),

            // Center Status Overlay (Uploading progress / Video Play button)
            _buildCenterOverlay(isVideo: isVideo),
          ],
        ),
      );
    }

  Widget _buildCenterOverlay({required bool isVideo}) {
    // 1. Outgoing media upload in progress (WhatsApp-style circular progress bar)
    if (widget.isMe && widget.message.status == MessageStatus.pending) {
      return MediaUploadCircularProgressBar(
        messageId: widget.message.id,
        onCancel: widget.onDelete,
      );
    }

    // 2. Video Play Overlay (only when not loading/uploading)
    if (isVideo && widget.message.status != MessageStatus.pending) {
      return Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: Colors.black.withAlpha(150),
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white70, width: 1.5),
          boxShadow: const [
            BoxShadow(color: Colors.black54, blurRadius: 8),
          ],
        ),
        child: const Icon(
          Icons.play_arrow_rounded,
          color: Colors.white,
          size: 26,
        ),
      );
    }

    return const SizedBox.shrink();
  }

  Widget _buildVideoCard({Uint8List? persistentThumb}) {
    final hasReply = widget.message.replyText != null || widget.message.replySenderName != null;
    return _InlineVideoThumbnail(
      videoBytes: _mediaBytes ?? Uint8List(0),
      messageId: widget.message.id,
      initialThumbnailBytes: persistentThumb,
      maxBubbleWidth: widget.maxBubbleWidth,
      hasCaption: widget.hasCaption || hasReply,
    );
  }

  Widget _buildImageCard() {
    final hasReply = widget.message.replyText != null || widget.message.replySenderName != null;
    return _InlineImageThumbnail(
      imageBytes: _mediaBytes!,
      maxBubbleWidth: widget.maxBubbleWidth,
      hasCaption: widget.hasCaption || hasReply,
    );
  }

  Widget _buildPlaceholder(bool isVideo) {
    if (_isLoading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: Colors.black.withAlpha(130),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white24, width: 1),
              ),
              child: const Stack(
                alignment: Alignment.center,
                children: [
                  SizedBox(
                    width: 26,
                    height: 26,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.2,
                      color: MineTheme.accentGreen,
                    ),
                  ),
                  Icon(
                    Icons.arrow_downward_rounded,
                    color: Colors.white,
                    size: 14,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 7),
            Text(
              isVideo ? 'Downloading video...' : 'Downloading photo...',
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 11,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      );
    }

    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: Colors.black.withAlpha(140),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white30, width: 1),
              ),
              child: const Icon(
                Icons.refresh_rounded,
                color: Colors.white,
                size: 22,
              ),
            ),
            const SizedBox(height: 6),
            const Text(
              'Tap to download',
              style: TextStyle(
                color: Colors.white70,
                fontSize: 11,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      );
    }

    return Center(
      child: Icon(
        isVideo ? Icons.videocam_rounded : Icons.photo_rounded,
        color: Colors.white30,
        size: 38,
      ),
    );
  }
}

class _InlineVideoThumbnail extends StatefulWidget {
  final Uint8List videoBytes;
  final String? messageId;
  final Uint8List? initialThumbnailBytes;
  final double maxBubbleWidth;
  final bool hasCaption;

  const _InlineVideoThumbnail({
    required this.videoBytes,
    this.messageId,
    this.initialThumbnailBytes,
    required this.maxBubbleWidth,
    this.hasCaption = false,
  });

  @override
  State<_InlineVideoThumbnail> createState() => _InlineVideoThumbnailState();
}

class _InlineVideoThumbnailState extends State<_InlineVideoThumbnail> {
  final GlobalKey _repaintKey = GlobalKey();
  VideoThumbnailInfo? _info;
  bool _hasCapturedThumb = false;

  @override
  void initState() {
    super.initState();
    _loadThumbnail();
  }

  @override
  void didUpdateWidget(covariant _InlineVideoThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.videoBytes != widget.videoBytes || oldWidget.messageId != widget.messageId) {
      _loadThumbnail();
    }
  }

  void _loadThumbnail() {
    // 1. Instant RAM/ROM Cache hit (0ms - zero delay)
    final cached = VideoThumbnailManager.getCachedInfo(widget.videoBytes, messageId: widget.messageId);
    if (cached != null) {
      _info = cached;
      if (cached.thumbnailBytes != null && cached.thumbnailBytes!.isNotEmpty) {
        return;
      }
      if (cached.isReady && cached.controller != null && cached.controller!.value.isInitialized) {
        return;
      }
    }

    if (widget.videoBytes.isEmpty) return;

    // 2. Fast background load & pool registration
    VideoThumbnailManager.loadThumbnail(
      widget.videoBytes,
      messageId: widget.messageId,
      onUpdate: () {
        if (mounted) {
          final updated = VideoThumbnailManager.getCachedInfo(widget.videoBytes, messageId: widget.messageId);
          setState(() {
            _info = updated;
          });
          _captureThumbnailIfNeeded();
        }
      },
    ).then((info) {
      if (mounted) {
        setState(() {
          _info = info;
        });
        _captureThumbnailIfNeeded();
      }
    });
  }

  void _captureThumbnailIfNeeded() {
    if (_hasCapturedThumb) return;
    final info = _info ?? VideoThumbnailManager.getCachedInfo(widget.videoBytes, messageId: widget.messageId);
    if (info?.thumbnailBytes != null && info!.thumbnailBytes!.isNotEmpty) return;
    if (info == null || info.controller == null || !info.controller!.value.isInitialized) return;

    _hasCapturedThumb = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      try {
        final boundary = _repaintKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
        if (boundary != null) {
          final image = await boundary.toImage(pixelRatio: 0.6);
          final byteData = await image.toByteData(format: ImageByteFormat.png);
          if (byteData != null) {
            final pngBytes = byteData.buffer.asUint8List();
            await VideoThumbnailManager.saveThumbnailToDisk(
              widget.videoBytes,
              pngBytes,
              messageId: widget.messageId,
            );
            if (mounted) {
              setState(() {
                _info = _info?.copyWith(thumbnailBytes: pngBytes, isReady: true);
              });
            }
          }
        }
      } catch (_) {}
    });
  }

  @override
  Widget build(BuildContext context) {
    final info = _info ?? VideoThumbnailManager.getCachedInfo(widget.videoBytes, messageId: widget.messageId);
    final thumbBytes = info?.thumbnailBytes ?? widget.initialThumbnailBytes;
    final hasThumbnail = thumbBytes != null && thumbBytes.isNotEmpty;
    final isReady = info != null && info.controller != null && info.controller!.value.isInitialized;
    final rawAspect = info?.aspectRatio ??
        (thumbBytes != null ? ImageDimensionResolver.getCachedAspect(thumbBytes) : null) ??
        (16.0 / 9.0);
    final aspect = rawAspect > 0 ? rawAspect.clamp(9.0 / 16.0, 16.0 / 9.0) : (16.0 / 9.0);
    final durationStr = info?.durationString ?? '';

    final double cardWidth;
    final double cardHeight;
    if (widget.hasCaption) {
      cardWidth = widget.maxBubbleWidth;
      if (aspect < 1.0) {
        cardHeight = 315.0;
      } else {
        cardHeight = (widget.maxBubbleWidth / aspect).clamp(130.0, 315.0);
      }
    } else {
      if (aspect < 1.0) {
        cardHeight = 315.0;
        cardWidth = (315.0 * aspect).clamp(165.0, widget.maxBubbleWidth);
      } else {
        cardWidth = widget.maxBubbleWidth;
        cardHeight = (widget.maxBubbleWidth / aspect).clamp(130.0, 315.0);
      }
    }

    // If static thumbnail is already saved on ROM -> Instant 0ms display with zero flicker!
    if (hasThumbnail) {
      return SizedBox(
        width: cardWidth,
        height: cardHeight,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: Stack(
            alignment: Alignment.center,
            fit: StackFit.expand,
            children: [
              Image.memory(
                thumbBytes,
                fit: BoxFit.cover,
                gaplessPlayback: true,
              ),
              // Dark dim overlay matching original styling
              Container(color: Colors.black.withAlpha(45)),
              // Top Video Duration badge
              if (durationStr.isNotEmpty)
                _buildDurationBadge(durationStr),
            ],
          ),
        ),
      );
    }

    if (isReady) {
      final controller = info.controller!;
      final size = controller.value.size;
      final videoWidth = size.width > 0 ? size.width : 160.0;
      final videoHeight = size.height > 0 ? size.height : 90.0;

      return SizedBox(
        width: cardWidth,
        height: cardHeight,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: Stack(
            alignment: Alignment.center,
            fit: StackFit.expand,
            children: [
              RepaintBoundary(
                key: _repaintKey,
                child: FittedBox(
                  fit: BoxFit.cover,
                  clipBehavior: Clip.hardEdge,
                  child: SizedBox(
                    width: videoWidth,
                    height: videoHeight,
                    child: VideoPlayer(controller),
                  ),
                ),
              ),

              // Dark dim overlay for high contrast
              Container(color: Colors.black.withAlpha(45)),

              // Top Video Duration badge
              if (durationStr.isNotEmpty)
                _buildDurationBadge(durationStr),
            ],
          ),
        ),
      );
    }

    // Modern WhatsApp-style smooth placeholder matching the exact aspect ratio
    return SizedBox(
      width: cardWidth,
      height: cardHeight,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Container(
          decoration: const BoxDecoration(
            color: Color(0xFF1B272E),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Color(0xFF1E2B34),
                Color(0xFF141D22),
              ],
            ),
          ),
          child: Stack(
            alignment: Alignment.center,
            fit: StackFit.expand,
            children: [
              const Center(
                child: Icon(Icons.videocam_rounded, color: Colors.white24, size: 36),
              ),
              if (durationStr.isNotEmpty)
                _buildDurationBadge(durationStr),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDurationBadge(String durationStr) {
    return Positioned(
      top: 6,
      left: 6,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: Colors.black.withAlpha(150),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.videocam_rounded, color: Colors.white, size: 12),
            const SizedBox(width: 4),
            Text(
              durationStr,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class ImageDimensionResolver {
  static final Map<int, double> _aspectCache = {};

  static double? getCachedAspect(Uint8List bytes) {
    final key = bytes.hashCode;
    if (_aspectCache.containsKey(key)) {
      return _aspectCache[key];
    }
    final aspect = _parseDimensions(bytes);
    if (aspect != null) {
      final clamped = aspect.clamp(9.0 / 16.0, 16.0 / 9.0);
      _aspectCache[key] = clamped;
      return clamped;
    }
    return null;
  }

  static double? _parseDimensions(Uint8List bytes) {
    if (bytes.length < 24) return null;

    // PNG format
    if (bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) {
      final w = (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19];
      final h = (bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23];
      if (w > 0 && h > 0) return w / h;
    }

    // JPEG format
    if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
      int offset = 2;
      while (offset + 9 < bytes.length) {
        if (bytes[offset] != 0xFF) {
          offset++;
          continue;
        }
        final marker = bytes[offset + 1];
        // SOF0 (0xC0), SOF1 (0xC1), SOF2 (0xC2)
        if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2) {
          final h = (bytes[offset + 5] << 8) | bytes[offset + 6];
          final w = (bytes[offset + 7] << 8) | bytes[offset + 8];
          if (w > 0 && h > 0) return w / h;
        }
        if (marker == 0xD9 || marker == 0xDA) break;
        final length = (bytes[offset + 2] << 8) | bytes[offset + 3];
        offset += 2 + length;
      }
    }

    // GIF format
    if (bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46) {
      final w = bytes[6] | (bytes[7] << 8);
      final h = bytes[8] | (bytes[9] << 8);
      if (w > 0 && h > 0) return w / h;
    }

    // WebP format
    if (bytes.length > 30 && bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46) {
      // VP8
      if (bytes[12] == 0x56 && bytes[13] == 0x50 && bytes[14] == 0x38 && bytes[15] == 0x20) {
        final w = (bytes[26] | (bytes[27] << 8)) & 0x3FFF;
        final h = (bytes[28] | (bytes[29] << 8)) & 0x3FFF;
        if (w > 0 && h > 0) return w / h;
      }
      // VP8X
      if (bytes[12] == 0x56 && bytes[13] == 0x50 && bytes[14] == 0x38 && bytes[15] == 0x58) {
        final w = 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16));
        final h = 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16));
        if (w > 0 && h > 0) return w / h;
      }
    }

    return null;
  }
}

class _InlineImageThumbnail extends StatefulWidget {
  final Uint8List imageBytes;
  final double maxBubbleWidth;
  final bool hasCaption;

  const _InlineImageThumbnail({
    required this.imageBytes,
    required this.maxBubbleWidth,
    this.hasCaption = false,
  });

  @override
  State<_InlineImageThumbnail> createState() => _InlineImageThumbnailState();
}

class _InlineImageThumbnailState extends State<_InlineImageThumbnail> {
  double? _aspectRatio;

  @override
  void initState() {
    super.initState();
    _aspectRatio = ImageDimensionResolver.getCachedAspect(widget.imageBytes);
    if (_aspectRatio == null) {
      _resolveAspect();
    }
  }

  @override
  void didUpdateWidget(covariant _InlineImageThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageBytes != widget.imageBytes) {
      _aspectRatio = ImageDimensionResolver.getCachedAspect(widget.imageBytes);
      if (_aspectRatio == null) {
        _resolveAspect();
      }
    }
  }

  void _resolveAspect() {
    final image = Image.memory(widget.imageBytes);
    image.image.resolve(const ImageConfiguration()).addListener(
      ImageStreamListener(
        (info, _) {
          if (mounted) {
            final w = info.image.width.toDouble();
            final h = info.image.height.toDouble();
            if (w > 0 && h > 0) {
              final rawAspect = w / h;
              final clamped = rawAspect.clamp(9.0 / 16.0, 16.0 / 9.0);
              ImageDimensionResolver._aspectCache[widget.imageBytes.hashCode] = clamped;
              setState(() {
                _aspectRatio = clamped;
              });
            }
          }
        },
        onError: (e, s) {},
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final rawAspect = _aspectRatio ?? (1.0);
    final aspect = rawAspect > 0 ? rawAspect.clamp(9.0 / 16.0, 16.0 / 9.0) : 1.0;

    final double cardWidth;
    final double cardHeight;
    if (widget.hasCaption) {
      cardWidth = widget.maxBubbleWidth;
      if (aspect < 1.0) {
        cardHeight = 315.0;
      } else {
        cardHeight = (widget.maxBubbleWidth / aspect).clamp(130.0, 315.0);
      }
    } else {
      if (aspect < 1.0) {
        cardHeight = 315.0;
        cardWidth = (315.0 * aspect).clamp(165.0, widget.maxBubbleWidth);
      } else {
        cardWidth = widget.maxBubbleWidth;
        cardHeight = (widget.maxBubbleWidth / aspect).clamp(130.0, 315.0);
      }
    }

    return SizedBox(
      width: cardWidth,
      height: cardHeight,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Image.memory(
          widget.imageBytes,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (context, error, stackTrace) {
            return const Center(
              child: Icon(Icons.broken_image_rounded, color: Colors.white54, size: 36),
            );
          },
        ),
      ),
    );
  }
}

/// circular progress bar showing real-time upload progress with cancel 'X'
class MediaUploadCircularProgressBar extends StatelessWidget {
  final String messageId;
  final VoidCallback? onCancel;
  final double size;

  const MediaUploadCircularProgressBar({
    super.key,
    required this.messageId,
    this.onCancel,
    this.size = 48,
  });

  @override
  Widget build(BuildContext context) {
    final notifier = EphemeralMediaService.getTransferProgressNotifier(messageId);
    final innerSize = size * 0.79;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        if (onCancel != null) {
          EphemeralMediaService.cancelUpload(messageId);
          onCancel?.call();
        }
      },
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: Colors.black.withAlpha(145),
          shape: BoxShape.circle,
          boxShadow: const [
            BoxShadow(color: Colors.black45, blurRadius: 6),
          ],
        ),
        child: ValueListenableBuilder<double>(
          valueListenable: notifier,
          builder: (context, progressValue, _) {
            final isDeterminate = progressValue > 0.01;
            return Stack(
              alignment: Alignment.center,
              children: [
                // Background track ring
                SizedBox(
                  width: innerSize,
                  height: innerSize,
                  child: CircularProgressIndicator(
                    value: 1.0,
                    strokeWidth: 3.2,
                    color: Colors.white.withAlpha(45),
                  ),
                ),
                // Real determinate progress fill (or subtle indeterminate if 0)
                SizedBox(
                  width: innerSize,
                  height: innerSize,
                  child: TweenAnimationBuilder<double>(
                    tween: Tween<double>(begin: 0.0, end: progressValue.clamp(0.0, 1.0)),
                    duration: const Duration(milliseconds: 160),
                    curve: Curves.easeOut,
                    builder: (context, animatedVal, _) {
                      return CircularProgressIndicator(
                        value: isDeterminate ? animatedVal : null,
                        strokeWidth: 3.2,
                        color: Colors.white,
                      );
                    },
                  ),
                ),
                // WhatsApp center icon: Close 'X' if cancelable, else downward arrow if downloading
                Icon(
                  onCancel != null ? Icons.close_rounded : Icons.arrow_downward_rounded,
                  color: Colors.white,
                  size: size * 0.40,
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _HighlightBlinkWrapper extends StatefulWidget {
  final bool isHighlighted;
  final Widget child;

  const _HighlightBlinkWrapper({
    required this.isHighlighted,
    required this.child,
  });

  @override
  State<_HighlightBlinkWrapper> createState() => _HighlightBlinkWrapperState();
}

class _HighlightBlinkWrapperState extends State<_HighlightBlinkWrapper> with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    );
    if (widget.isHighlighted) {
      _controller.forward(from: 0);
    }
  }

  @override
  void didUpdateWidget(covariant _HighlightBlinkWrapper oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isHighlighted && !oldWidget.isHighlighted) {
      _controller.forward(from: 0);
    } else if (!widget.isHighlighted && oldWidget.isHighlighted) {
      _controller.reset();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        if (!widget.isHighlighted && _controller.value == 0) {
          return child!;
        }
        // Two smooth WhatsApp-style highlight pulses over 1.4s
        final t = _controller.value;
        double opacity = 0.0;
        if (t < 0.25) {
          opacity = t / 0.25;
        } else if (t < 0.5) {
          opacity = 1.0 - (t - 0.25) / 0.25;
        } else if (t < 0.75) {
          opacity = (t - 0.5) / 0.25;
        } else {
          opacity = 1.0 - (t - 0.75) / 0.25;
        }
        return Container(
          color: MineTheme.primaryTeal.withAlpha((opacity.clamp(0.0, 1.0) * 65).round()),
          child: child,
        );
      },
      child: widget.child,
    );
  }
}
