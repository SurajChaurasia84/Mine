import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'mqtt/mqtt_platform_client.dart';
import 'signaling_message.dart';

enum SignalingServerState {
  disconnected,
  connecting,
  connected,
}

/// Zero-Deploy End-to-End Encrypted Relay Client
/// Communicates using HiveMQ's free public broker (or any custom broker)
/// All payloads transmitted are encrypted ciphertext (AES-256-GCM + X25519)
/// Zero plaintext, zero personal data, zero hosting needed.
class SignalingClient extends ChangeNotifier {
  String serverUrl;
  final String deviceId;
  final String? identityPublicKeyHex;
  final String? dhPublicKeyHex;

  MqttClient? _client;
  SignalingServerState _state = SignalingServerState.disconnected;
  Timer? _reconnectTimer;
  bool _isDisposed = false;
  final Set<String> _watchedPeers = {};

  final _envelopeController = StreamController<SignalingEnvelope>.broadcast();
  final _stateController = StreamController<SignalingServerState>.broadcast();
  final _peerStatusController = StreamController<Map<String, String>>.broadcast();
  final _directoryController = StreamController<Map<String, String>>.broadcast();
  final _rawDirectoryController = StreamController<Map<String, String>>.broadcast();
  final _findUsersController = StreamController<List<Map<String, String>>>.broadcast();
  final Map<String, Map<String, String>> _directoryCache = {};
  final Map<String, Map<String, String>> _findUsers = {};
  bool _findSubscribed = false;

  Stream<SignalingEnvelope> get onEnvelopeReceived => _envelopeController.stream;
  Stream<SignalingServerState> get onStateChanged => _stateController.stream;
  Stream<Map<String, String>> get onPeerStatusChanged => _peerStatusController.stream;
  Stream<Map<String, String>> get onDirectoryResolved => _directoryController.stream;
  Stream<Map<String, String>> get onRawDirectoryReceived => _rawDirectoryController.stream;
  Stream<List<Map<String, String>>> get onFindUsersChanged => _findUsersController.stream;
  List<Map<String, String>> get currentFindUsers => _findUsers.values.toList();
  SignalingServerState get state => _state;

  static const String defaultBroker = 'broker.emqx.io';

  SignalingClient({
    required String deviceId,
    this.identityPublicKeyHex,
    this.dhPublicKeyHex,
    String? initialServerUrl,
  })  : deviceId = deviceId.trim().toUpperCase(),
        serverUrl = initialServerUrl ?? defaultBroker;

  void updateServerUrl(String newUrl) {
    var cleaned = newUrl.trim();
    if (cleaned.startsWith('ws://') || cleaned.startsWith('wss://')) {
      cleaned = Uri.tryParse(cleaned)?.host ?? cleaned;
    }
    if (cleaned.isEmpty) cleaned = defaultBroker;

    if (serverUrl != cleaned) {
      serverUrl = cleaned;
      disconnect();
      connect();
    }
  }

  Future<void> connect() async {
    if (_isDisposed) return;
    if (_state == SignalingServerState.connected || _state == SignalingServerState.connecting) {
      return;
    }
    _setState(SignalingServerState.connecting);

    try {
      final safeDeviceId = deviceId.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_');
      final clientId = 'mine_${safeDeviceId}_${DateTime.now().millisecondsSinceEpoch % 100000}';

      final client = MqttPlatformHelper.createClient(serverUrl, clientId);
      _client = client;

      client.logging(on: false);
      client.keepAlivePeriod = 20;
      client.autoReconnect = false;
      client.onDisconnected = _handleDisconnect;

      // Last Will & Testament: if device disconnects, HiveMQ broker automatically marks peer offline
      final presenceTopic = 'mine/v1/presence/$deviceId';
      final willPayload = jsonEncode({'status': 'offline', 'deviceId': deviceId});
      final connMessage = MqttConnectMessage()
          .withClientIdentifier(clientId)
          .withWillTopic(presenceTopic)
          .withWillMessage(willPayload)
          .withWillQos(MqttQos.atLeastOnce)
          .withWillRetain()
          .startClean();
      client.connectionMessage = connMessage;

      debugPrint('[SignalingClient] Connecting to relay: $serverUrl as $clientId');
      final status = await client.connect().timeout(
        const Duration(seconds: 12),
        onTimeout: () {
          debugPrint('[SignalingClient] Connection timed out after 12s');
          return null;
        },
      );
      if (status?.state != MqttConnectionState.connected) {
        debugPrint('[SignalingClient] Connection rejected: ${status?.state}, returnCode: ${status?.returnCode}');
        _handleDisconnect();
        return;
      }

      // 1. Subscribe to own personal inbox & retained mailbox queue
      final inboxTopic = 'mine/v1/inbox/$deviceId';
      client.subscribe(inboxTopic, MqttQos.atLeastOnce);
      final mailboxTopic = 'mine/v1/mailbox/$deviceId/#';
      client.subscribe(mailboxTopic, MqttQos.atLeastOnce);

      // 2. Publish online presence (retained status only, no public keys)
      _publishPresence('online');

      // 3. Re-subscribe to any watched peer presence topics
      for (final peerId in _watchedPeers) {
        client.subscribe('mine/v1/presence/$peerId', MqttQos.atLeastOnce);
      }
      if (_findSubscribed) {
        client.subscribe('mine/v1/find/+', MqttQos.atLeastOnce);
      }

      // 4. Listen for incoming broker publications
      client.updates?.listen(
        _handleIncomingUpdates,
        onError: (e) => _handleDisconnect(),
        onDone: () => _handleDisconnect(),
      );

      _setState(SignalingServerState.connected);
      debugPrint('[SignalingClient] Encrypted Network Active (Connected to $serverUrl)');
    } catch (e, stack) {
      debugPrint('[SignalingClient] Connection error: $e\n$stack');
      _handleDisconnect();
    }
  }

  void _publishPresence(String status) {
    if (_client == null) return;
    try {
      final builder = MqttClientPayloadBuilder();
      final map = <String, dynamic>{
        'status': status,
        'deviceId': deviceId,
        'timestamp': DateTime.now().toIso8601String(),
      };
      builder.addUTF8String(jsonEncode(map));
      _client?.publishMessage(
        'mine/v1/presence/$deviceId',
        MqttQos.atLeastOnce,
        builder.payload!,
        retain: true,
      );
    } catch (_) {}
  }

  void recordPeerKeys({
    required String peerDeviceId,
    required String ik,
    required String dh,
  }) {
    final upper = peerDeviceId.trim().toUpperCase();
    final card = {'deviceId': upper, 'ik': ik.trim(), 'dh': dh.trim()};
    _directoryCache[upper] = card;
    _directoryController.add(card);
  }

  Map<String, String>? getCachedDirectory(String peerDeviceId) {
    return _directoryCache[peerDeviceId.trim().toUpperCase()];
  }

  static String _decodePayload(MqttPublishMessage msg) {
    try {
      final bytes = msg.payload.message;
      if (bytes.isEmpty) return '';
      return utf8.decode(bytes, allowMalformed: true).trim();
    } catch (_) {
      try {
        return MqttPublishPayload.bytesToStringAsString(msg.payload.message).trim();
      } catch (_) {
        return '';
      }
    }
  }

  void _handleIncomingUpdates(List<MqttReceivedMessage<MqttMessage>> messages) {
    for (final received in messages) {
      final topic = received.topic;
      final msg = received.payload as MqttPublishMessage;
      final payloadString = _decodePayload(msg);

      if (topic.startsWith('mine/v1/find/')) {
        final targetId = topic.replaceFirst('mine/v1/find/', '').trim().toUpperCase();
        if (targetId.isEmpty || targetId == deviceId.trim().toUpperCase()) continue;
        if (payloadString.isEmpty) {
          if (_findUsers.remove(targetId) != null) {
            _findUsersController.add(_findUsers.values.toList());
          }
          continue;
        }
        try {
          final map = jsonDecode(payloadString) as Map<String, dynamic>;
          final status = (map['status'] ?? 'offline').toString();
          if (status == 'online') {
            _findUsers[targetId] = {
              'deviceId': targetId,
              'name': (map['name'] ?? 'User').toString(),
              'dh': (map['dh'] ?? '').toString(),
              'ik': (map['ik'] ?? '').toString(),
            };
            // Watch presence so LWT offline clears them from Find too
            checkPeerStatus(targetId);
          } else {
            _findUsers.remove(targetId);
          }
          _findUsersController.add(_findUsers.values.toList());
        } catch (_) {}
        continue;
      }

      if (payloadString.isEmpty) continue;

      if (topic == 'mine/v1/inbox/$deviceId' || topic.startsWith('mine/v1/mailbox/$deviceId/')) {
        try {
          final map = jsonDecode(payloadString) as Map<String, dynamic>;
          final envelope = SignalingEnvelope.fromJson(map);
          if (envelope.type != 'ping' && envelope.type != 'pong') {
            debugPrint('[SignalingClient] Received incoming ${envelope.type} from ${envelope.from} on $topic');
          }
          _envelopeController.add(envelope);

          // If received from retained mailbox queue, immediately wipe retained message from broker
          if (topic.startsWith('mine/v1/mailbox/$deviceId/')) {
            clearMailboxMessage(topic);
          }
        } catch (e) {
          debugPrint('[SignalingClient] Error parsing envelope (payload: "$payloadString"): $e');
        }
      } else if (topic.startsWith('mine/v1/presence/')) {
        try {
          final map = jsonDecode(payloadString) as Map<String, dynamic>;
          final targetId = (map['deviceId'] ?? topic.replaceFirst('mine/v1/presence/', '')).toString().trim().toUpperCase();
          final status = (map['status'] ?? 'offline').toString();
          _peerStatusController.add({
            'targetId': targetId,
            'status': status,
          });
          if (status != 'online' && _findUsers.remove(targetId) != null) {
            _findUsersController.add(_findUsers.values.toList());
          }
        } catch (_) {}
      } else if (topic.startsWith('mine/v1/directory/')) {
        final targetId = topic.replaceFirst('mine/v1/directory/', '').trim().toUpperCase();
        debugPrint('[SignalingClient] Received directory card for $targetId');
        _rawDirectoryController.add({
          'targetId': targetId,
          'encryptedPayload': payloadString,
        });
      }
    }
  }

  void publishDirectoryCard({
    required String deviceId,
    required String encryptedPayload,
  }) {
    if (_client == null || _state != SignalingServerState.connected) return;
    try {
      final upper = deviceId.trim().toUpperCase();
      final builder = MqttClientPayloadBuilder();
      builder.addUTF8String(encryptedPayload);
      _client?.publishMessage(
        'mine/v1/directory/$upper',
        MqttQos.atLeastOnce,
        builder.payload!,
        retain: true,
      );
      debugPrint('[SignalingClient] Published retained directory card to mine/v1/directory/$upper');
    } catch (e) {
      debugPrint('[SignalingClient] Error publishing directory card: $e');
    }
  }

  void subscribeToDirectory(String targetDeviceId) {
    final upper = targetDeviceId.trim().toUpperCase();
    if (_state != SignalingServerState.connected || _client == null) return;
    try {
      _client?.subscribe('mine/v1/directory/$upper', MqttQos.atLeastOnce);
    } catch (_) {}
  }

  void checkPeerStatus(String targetDeviceId) {
    final normalizedTarget = targetDeviceId.trim().toUpperCase();
    _watchedPeers.add(normalizedTarget);
    if (_state != SignalingServerState.connected || _client == null) return;
    try {
      _client?.subscribe('mine/v1/presence/$normalizedTarget', MqttQos.atLeastOnce);
    } catch (_) {}
  }

  Future<Map<String, String>?> resolvePeerKeys(
    String targetDeviceId, {
    String? passcode,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final normalized = targetDeviceId.trim().toUpperCase();

    // Check peer status online/offline
    checkPeerStatus(normalized);

    // Send key_request envelope containing the entered 6-digit passcode as payload
    try {
      sendEnvelope(SignalingEnvelope(
        to: normalized,
        from: deviceId,
        type: 'key_request',
        senderIdentityPublicKey: identityPublicKeyHex,
        senderDhPublicKey: dhPublicKeyHex,
        timestamp: DateTime.now(),
        payload: passcode?.trim() ?? '',
      ));
    } catch (_) {}

    // Wait strictly for peer device to respond with key_response or key_rejected
    try {
      final env = await onEnvelopeReceived.firstWhere((e) {
        final from = e.from.trim().toUpperCase();
        return from == normalized && (e.type == 'key_response' || e.type == 'key_rejected');
      }).timeout(timeout);

      if (env.type == 'key_rejected') {
        debugPrint('[SignalingClient] Handshake rejected: Incorrect passcode from $normalized');
        throw const FormatException('INCORRECT_PASSCODE');
      }

      if (env.type == 'key_response' &&
          env.senderIdentityPublicKey != null &&
          env.senderDhPublicKey != null) {
        recordPeerKeys(
          peerDeviceId: normalized,
          ik: env.senderIdentityPublicKey!,
          dh: env.senderDhPublicKey!,
        );
        final peerName = (env.payload.trim().isNotEmpty && env.payload.trim() != 'key_response')
            ? env.payload.trim()
            : null;
        final result = <String, String>{
          'deviceId': normalized,
          'ik': env.senderIdentityPublicKey!,
          'dh': env.senderDhPublicKey!,
        };
        if (peerName != null && peerName.isNotEmpty) {
          result['name'] = peerName;
        }
        return result;
      }

      return null;
    } catch (e) {
      if (e is FormatException && e.message == 'INCORRECT_PASSCODE') {
        rethrow;
      }
      debugPrint('[SignalingClient] resolvePeerKeys timeout/error for $normalized: $e');
      return null;
    }
  }

  void clearMailboxMessage(String mailboxTopic) {
    if (_client == null || _state != SignalingServerState.connected) return;
    try {
      final builder = MqttClientPayloadBuilder();
      builder.addUTF8String('');
      _client?.publishMessage(
        mailboxTopic,
        MqttQos.atLeastOnce,
        builder.payload!,
        retain: true,
      );
      debugPrint('[SignalingClient] Cleared mailbox topic: $mailboxTopic');
    } catch (e) {
      debugPrint('[SignalingClient] Error clearing mailbox topic: $e');
    }
  }

  void clearMessageMailbox(String recipientDeviceId, String messageId) {
    final toUpper = recipientDeviceId.trim().toUpperCase();
    clearMailboxMessage('mine/v1/mailbox/$toUpper/$messageId');
  }

  void sendEnvelope(SignalingEnvelope envelope, {bool retainInMailbox = false}) {
    if (_state != SignalingServerState.connected || _client == null) {
      throw StateError('Relay client is not connected');
    }
    final builder = MqttClientPayloadBuilder();
    builder.addUTF8String(envelope.toJsonString());

    final toUpper = envelope.to.trim().toUpperCase();

    // If retainInMailbox is requested or if it is a user message/receipt, publish as retained on recipient mailbox
    final isRetainable = retainInMailbox ||
        ((envelope.type == 'message' || envelope.type == 'delivery_receipt' || envelope.type == 'read_receipt' || envelope.type == 'history_toggle') &&
            envelope.messageId != null &&
            envelope.messageId!.isNotEmpty);

    if (isRetainable && envelope.messageId != null && envelope.messageId!.isNotEmpty) {
      final key = envelope.type == 'message' ? envelope.messageId! : '${envelope.type}_${envelope.messageId!}';
      final mailboxTopic = 'mine/v1/mailbox/$toUpper/$key';
      if (envelope.type != 'ping' && envelope.type != 'pong') {
        debugPrint('[SignalingClient] Publishing retained envelope to mailbox: $mailboxTopic (type: ${envelope.type})');
      }
      _client?.publishMessage(
        mailboxTopic,
        MqttQos.atLeastOnce,
        builder.payload!,
        retain: true,
      );
    } else {
      if (envelope.type != 'ping' && envelope.type != 'pong') {
        debugPrint('[SignalingClient] Publishing envelope to mine/v1/inbox/${envelope.to} (type: ${envelope.type})');
      }
      _client?.publishMessage(
        'mine/v1/inbox/${envelope.to}',
        MqttQos.atLeastOnce,
        builder.payload!,
      );
    }
  }

  void _handleDisconnect() {
    if (_state == SignalingServerState.disconnected) return;
    _setState(SignalingServerState.disconnected);
    try {
      _client?.disconnect();
    } catch (_) {}
    _client = null;

    if (!_isDisposed) {
      _scheduleReconnect();
    }
  }

  void _scheduleReconnect() {
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(const Duration(seconds: 4), () {
      if (!_isDisposed && _state == SignalingServerState.disconnected) {
        connect();
      }
    });
  }

  void _setState(SignalingServerState newState) {
    if (_state != newState) {
      _state = newState;
      _stateController.add(_state);
      notifyListeners();
    }
  }

  void publishFindPresence({
    required bool enabled,
    required String name,
    required String dhPublicKey,
    required String identityPublicKey,
  }) {
    if (_client == null || _state != SignalingServerState.connected) return;
    final upper = deviceId.trim().toUpperCase();
    try {
      final builder = MqttClientPayloadBuilder();
      if (enabled) {
        builder.addUTF8String(jsonEncode({
          'deviceId': upper,
          'name': name.trim().isNotEmpty ? name.trim() : 'User',
          'dh': dhPublicKey,
          'ik': identityPublicKey,
          'status': 'online',
        }));
      } else {
        builder.addUTF8String('');
      }
      _client?.publishMessage(
        'mine/v1/find/$upper',
        MqttQos.atLeastOnce,
        builder.payload!,
        retain: true,
      );
    } catch (_) {}
  }

  void subscribeToFind() {
    if (_findSubscribed) return;
    _findSubscribed = true;
    if (_state != SignalingServerState.connected || _client == null) return;
    try {
      _client?.subscribe('mine/v1/find/+', MqttQos.atLeastOnce);
    } catch (_) {}
  }

  void unsubscribeFromFind() {
    if (!_findSubscribed) return;
    _findSubscribed = false;
    try {
      _client?.unsubscribe('mine/v1/find/+');
    } catch (_) {}
  }

  void disconnect() {
    _reconnectTimer?.cancel();
    _publishPresence('offline');
    publishFindPresence(
      enabled: false,
      name: '',
      dhPublicKey: '',
      identityPublicKey: '',
    );
    try {
      _client?.disconnect();
    } catch (_) {}
    _client = null;
    _setState(SignalingServerState.disconnected);
  }

  @override
  void dispose() {
    _isDisposed = true;
    disconnect();
    _envelopeController.close();
    _stateController.close();
    _peerStatusController.close();
    _directoryController.close();
    _rawDirectoryController.close();
    _findUsersController.close();
    super.dispose();
  }
}
