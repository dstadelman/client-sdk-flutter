// Copyright 2024 LiveKit, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import 'dart:typed_data' show Uint8List;

import 'package:flutter/foundation.dart' show kDebugMode, kIsWeb;

import 'package:collection/collection.dart' show IterableExtension;
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:meta/meta.dart';

import '../core/room.dart';
import '../events.dart';
import '../extensions.dart';
import '../logger.dart';
import '../managers/event.dart';
import '../publication/local.dart';
import '../utils.dart';
import 'events.dart';
import 'key_provider.dart';
import 'options.dart';

class E2EEManager {
  Room? _room;

  /// By the identity of a participant and the sid of a track, or the ID of the sender while the track is not
  /// published yet.
  final Map<Map<String, String>, FrameCryptor> _frameCryptors = {};

  /// What the encryptor of a sender last reported before its track was published.
  final Map<FrameCryptor, FrameCryptorState> _statesBeforePublish = {};
  final BaseKeyProvider _keyProvider;
  final Algorithm _algorithm = Algorithm.kAesGcm;
  DataPacketCryptor? _dataPacketCryptor;
  bool _enabled = true;
  bool _encryptionEnabled = false;
  EventsListener<RoomEvent>? _listener;
  E2EEManager(this._keyProvider, {bool dcEncryptionEnabled = false}) {
    _encryptionEnabled = dcEncryptionEnabled;
  }

  @internal
  Future<void> setup(Room room) async {
    if (_room != room) {
      await _cleanUp();
      _room = room;
      _listener = _room!.createListener();
      _listener!
        ..on<LocalTrackPublishedEvent>((event) => encryptPublication(event.publication))
        ..on<LocalTrackUnpublishedEvent>((event) async {
          await _dispose(_take(event.participant.identity, event.publication.sid));
        })
        ..on<TrackSubscribedEvent>((event) async {
          final codec = event.publication.mimeType.split('/')[1];
          if (event.publication.encryptionType == EncryptionType.kNone || isAV1Codec(codec)) {
            // no need to setup frame cryptor
            return;
          }
          final frameCryptor = await _addRtpReceiver(
            receiver: event.track.receiver!,
            identity: event.participant.identity,
            sid: event.publication.sid,
          );
          if (kIsWeb) {
            await frameCryptor.updateCodec(codec.toLowerCase());
          }
          frameCryptor.onFrameCryptorStateChanged = (trackId, state) {
            if (kDebugMode) {
              print('Receiver::onFrameCryptorStateChanged: $state, trackId: $trackId');
            }
            final participant = event.participant;
            [event.participant.events, participant.room.events].emit(
              TrackE2EEStateEvent(
                participant: participant,
                publication: event.publication,
                state: _e2eeStateFromFrameCryptoState(state),
              ),
            );
          };
        })
        ..on<TrackUnsubscribedEvent>((event) async {
          await _dispose(_take(event.participant.identity, event.publication.sid));
        });
      _dataPacketCryptor ??= await dataPacketCryptorFactory.createDataPacketCryptor(
        algorithm: _algorithm,
        keyProvider: _keyProvider.keyProvider,
      );
    }
  }

  BaseKeyProvider get keyProvider => _keyProvider;

  Future<void> ratchetKey({String? participantId, int? keyIndex}) async {
    if (participantId != null) {
      await _keyProvider.ratchetKey(participantId, keyIndex);
    } else {
      await _keyProvider.ratchetSharedKey(keyIndex: keyIndex);
    }
  }

  Future<void> _cleanUp() async {
    await _listener?.cancelAll();
    await _listener?.dispose();
    _listener = null;
    for (var frameCryptor in _frameCryptors.values.toList()) {
      await frameCryptor.dispose();
    }
    _frameCryptors.clear();
    _statesBeforePublish.clear();

    await _dataPacketCryptor?.dispose();
    _dataPacketCryptor = null;
  }

  /// Encrypts what [sender] sends, from the first frame on: called before an offer includes it. Attached only once
  /// its track is published, the encryptor would miss what is sent from the answer to that offer until then.
  @internal
  Future<void> encryptSender(RTCRtpSender sender, {String? videoCodec}) async {
    // no frame cryptor for AV1, as when a track is published
    if (isAV1Codec(videoCodec ?? '')) return;
    final identity = _room!.localParticipant!.identity;
    // A publish that a newer full reconnect took over leaves its encryptor, and WebRTC gives the sender of the same
    // track the same ID again.
    final left = _take(identity, sender.senderId);
    try {
      final frameCryptor = await _addRtpSender(sender: sender, identity: identity, sid: sender.senderId);
      if (kIsWeb && videoCodec != null) {
        await frameCryptor.updateCodec(videoCodec);
      }
    } finally {
      await _dispose(left);
    }
  }

  /// Takes over the encryptor that [encryptSender] attached before the track of [publication] had a sid, or attaches
  /// one, and tells what it reports.
  @internal
  Future<void> encryptPublication(LocalTrackPublication publication) async {
    final participant = publication.participant;
    final track = publication.track!;
    if (publication.encryptionType == EncryptionType.kNone || isAV1Codec(track.codec ?? '')) {
      // no need to setup frame cryptor
      return;
    }
    final sender = track.sender!;
    final key = _frameCryptors.keys.firstWhereOrNull((key) => key[participant.identity] == sender.senderId);
    final FrameCryptor frameCryptor;
    if (key != null) {
      frameCryptor = _frameCryptors.remove(key)!;
      _frameCryptors[{participant.identity: publication.sid}] = frameCryptor;
    } else {
      // Turned off, and without the media track that an encryptor needs. Unmuting attaches it.
      if (track.closedSender != null) return;
      // Unmuting did, before the event that the track is published came.
      if (_frameCryptors.keys.any((key) => key[participant.identity] == publication.sid)) return;
      frameCryptor = await _addRtpSender(sender: sender, identity: participant.identity, sid: publication.sid);
      if (kIsWeb && track.codec != null) {
        await frameCryptor.updateCodec(track.codec!);
      }
    }
    void onState(String trackId, FrameCryptorState state) {
      if (kDebugMode) {
        print('Sender::onFrameCryptorStateChanged: $state, trackId:  $trackId');
      }
      [participant.events, participant.room.events].emit(
        TrackE2EEStateEvent(
          participant: participant,
          publication: publication,
          state: _e2eeStateFromFrameCryptoState(state),
        ),
      );
    }

    frameCryptor.onFrameCryptorStateChanged = onState;
    final state = _statesBeforePublish.remove(frameCryptor);
    if (state != null) onState(frameCryptor.participantId, state);
  }

  /// Lets go of the encryptor of [publication], whose connection a full reconnect replaced.
  @internal
  Future<void> releasePublication(LocalTrackPublication publication) =>
      _dispose(_take(publication.participant.identity, publication.sid));

  /// Takes the encryptors of a track or a sender off the list.
  List<FrameCryptor> _take(String identity, String id) => [
    for (final key in _frameCryptors.keys.toList())
      if (key[identity] == id) _frameCryptors.remove(key)!,
  ];

  Future<void> _dispose(List<FrameCryptor> frameCryptors) async {
    for (final frameCryptor in frameCryptors) {
      _statesBeforePublish.remove(frameCryptor);
      await frameCryptor.setEnabled(false);
      await frameCryptor.dispose();
    }
  }

  Future<FrameCryptor> _addRtpSender({
    required RTCRtpSender sender,
    required String identity,
    required String sid,
  }) async {
    final frameCryptor = await frameCryptorFactory.createFrameCryptorForRtpSender(
      participantId: identity,
      sender: sender,
      algorithm: _algorithm,
      keyProvider: _keyProvider.keyProvider,
    );
    _frameCryptors[{identity: sid}] = frameCryptor;
    // [encryptPublication] may take it over before this is done, and then it hears it.
    frameCryptor.onFrameCryptorStateChanged = (_, state) => _statesBeforePublish[frameCryptor] = state;
    await frameCryptor.setEnabled(_enabled);
    logger.info('_addRtpSender, setKeyIndex: ${_keyProvider.getLatestIndex(identity)}');
    await frameCryptor.setKeyIndex(_keyProvider.getLatestIndex(identity));
    return frameCryptor;
  }

  Future<FrameCryptor> _addRtpReceiver({
    required RTCRtpReceiver receiver,
    required String identity,
    required String sid,
  }) async {
    final frameCryptor = await frameCryptorFactory.createFrameCryptorForRtpReceiver(
      participantId: identity,
      receiver: receiver,
      algorithm: _algorithm,
      keyProvider: _keyProvider.keyProvider,
    );
    _frameCryptors[{identity: sid}] = frameCryptor;
    await frameCryptor.setEnabled(_enabled);
    logger.info('_addRtpReceiver, setKeyIndex: ${_keyProvider.getLatestIndex(identity)}');
    await frameCryptor.setKeyIndex(_keyProvider.getLatestIndex(identity));
    return frameCryptor;
  }

  /// Enable/Disable frame crypto for the sender and receiver.
  /// @param enabled true to enable, false to disable
  /// if false, the frame cryptor will pass through frames and
  /// without encryption/decryption
  Future<void> setEnabled(bool enabled) async {
    _enabled = enabled;
    for (var frameCryptor in _frameCryptors.entries.toList()) {
      await frameCryptor.value.setEnabled(enabled);
    }
  }

  /// Sets the key index for the encryptors of the participant.
  /// @param keyIndex the key index to set
  /// @param participantIdentity the identity of the participant,
  /// if null, use local participant.
  Future<void> setKeyIndex(int keyIndex, {String? participantIdentity}) async {
    participantIdentity ??= _room?.localParticipant?.identity;
    for (var item in _frameCryptors.entries.toList()) {
      if (item.key.keys.first == participantIdentity) {
        await item.value.setKeyIndex(keyIndex);
      }
    }
  }

  /// Get the key index for the encryptors of the participant.
  /// @param identity the identity of the participant,
  /// if null, use local participant.
  /// @return the key index and -1 if not found
  Future<int> getKeyIndex(String? participantIdentity) async {
    participantIdentity ??= _room?.localParticipant?.identity;
    for (var item in _frameCryptors.entries.toList()) {
      if (item.key.keys.first == participantIdentity) {
        return await item.value.keyIndex;
      }
    }
    return -1;
  }

  E2EEState _e2eeStateFromFrameCryptoState(FrameCryptorState state) {
    switch (state) {
      case FrameCryptorState.FrameCryptorStateNew:
        return E2EEState.kNew;
      case FrameCryptorState.FrameCryptorStateOk:
        return E2EEState.kOk;
      case FrameCryptorState.FrameCryptorStateMissingKey:
        return E2EEState.kMissingKey;
      case FrameCryptorState.FrameCryptorStateEncryptionFailed:
        return E2EEState.kEncryptionFailed;
      case FrameCryptorState.FrameCryptorStateDecryptionFailed:
        return E2EEState.kDecryptionFailed;
      case FrameCryptorState.FrameCryptorStateInternalError:
        return E2EEState.kInternalError;
      case FrameCryptorState.FrameCryptorStateKeyRatcheted:
        return E2EEState.kKeyRatcheted;
    }
  }

  bool get isDataChannelEncryptionEnabled => _enabled && _encryptionEnabled;

  @internal
  Future<Uint8List?> handleEncryptedData({
    required Uint8List data,
    required Uint8List iv,
    required String participantIdentity,
    required int keyIndex,
  }) async {
    if (_dataPacketCryptor == null) {
      throw Exception('DataPacketCryptor is not initialized');
    }
    try {
      final decryptedData = await _dataPacketCryptor!.decrypt(
        participantId: participantIdentity,
        encryptedPacket: EncryptedPacket(data: data, keyIndex: keyIndex, iv: iv),
      );
      return decryptedData;
    } catch (e) {
      logger.warning('handleEncryptedData error: $e');
      return null;
    }
  }

  @internal
  Future<EncryptedPacket> encryptData({required Uint8List data}) async {
    final participantId = _room?.localParticipant?.identity;
    if (participantId == null || _dataPacketCryptor == null) {
      throw Exception('DataPacketCryptor is not initialized');
    }
    return await _dataPacketCryptor!.encrypt(
      participantId: participantId,
      keyIndex: _keyProvider.getLatestIndex(participantId),
      data: data,
    );
  }
}
