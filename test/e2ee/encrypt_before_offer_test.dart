// Copyright 2026 LiveKit, Inc.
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

// WebRTC sends for a sender as soon as an offer with it is answered. With encryption on, its encryptor has to be
// attached, enabled and told its key before that offer is made, or the first frames go out in the clear.

@Timeout(Duration(seconds: 10))
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:flutter_webrtc/src/native/rtc_dtmf_sender_impl.dart';
import 'package:flutter_webrtc/src/native/rtc_rtp_sender_impl.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/native.dart';
import '../mock/e2e_container.dart';
import '../mock/e2ee_fake_manager.dart';
import '../mock/mediastream_mock.dart';
import '../mock/peerconnection_mock.dart';

const _slot = 3;

/// The SDK makes an offer this long after it was asked for one, at most.
const _offerWithin = Duration(milliseconds: 150);

/// A frame cryptor on the native side.
class _Cryptor {
  bool enabled = false;
  int slot = 0;
  bool disposed = false;

  bool get encrypts => enabled && !disposed && slot == _slot;
}

/// The frame cryptors of the native side: by their ID, and by the ID of the sender they are attached to.
final _byId = <String, _Cryptor>{};
final _bySender = <String, List<_Cryptor>>{};

/// The senders that were on without an encryptor, when an offer included them or when they were turned on.
final _clear = <String>[];

/// The senders that were asked to take an encryptor while they had no track. Android's WebRTC ends the app then.
final _crashes = <String>[];

/// The senders that have a track on the native side, which knows it before Dart does.
final _withTrack = <String>{};

/// How many senders with a track the offers included.
int _offered = 0;

/// Its senders are native ones, which the frame cryptor factory asks for.
class _PeerConnection extends MockPeerConnection {
  static int _made = 0;
  static Future<rtc.RTCPeerConnection> create(
    Map<String, dynamic> configuration, [
    Map<String, dynamic>? constraints,
  ]) async => _PeerConnection();

  final _senders = <RTCRtpSenderNative>[];

  /// Each offer counts as answered: with two peer connections the mock server answers none, and the SDK then holds
  /// back the next one.
  @override
  rtc.RTCSignalingState? get signalingState =>
      closed ? rtc.RTCSignalingState.RTCSignalingStateClosed : rtc.RTCSignalingState.RTCSignalingStateStable;

  @override
  Future<rtc.RTCRtpTransceiver> addTransceiver({
    rtc.MediaStreamTrack? track,
    rtc.RTCRtpMediaType? kind,
    rtc.RTCRtpTransceiverInit? init,
  }) async {
    if (init?.direction != rtc.TransceiverDirection.SendOnly) {
      return super.addTransceiver(track: track, kind: kind, init: init);
    }
    // WebRTC gives a sender the ID of its track, if no other sender of the connection has it.
    final taken = track == null || _senders.any((sender) => sender.senderId == track.id);
    final id = taken ? 'sender-${_made++}' : track.id!;
    _bySender[id] = [];
    if (track != null) _withTrack.add(id);
    final sender = RTCRtpSenderNative(
      id,
      track,
      RTCDTMFSenderNative('pc', id),
      rtc.RTCRtpParameters(encodings: init?.sendEncodings),
      false,
      'pc',
    );
    _senders.add(sender);
    return MockRtpTransceiver(sender);
  }

  /// While set, [removeTrack] answers once it is done.
  static Future<void>? removing;

  /// Other objects than the ones [addTransceiver] made, as the plugin answers.
  @override
  Future<List<rtc.RTCRtpSender>> getSenders() async => [
    for (final sender in _senders)
      RTCRtpSenderNative(sender.senderId, sender.track, sender.dtmfSender, sender.parameters, false, 'pc'),
  ];

  @override
  Future<bool> removeTrack(rtc.RTCRtpSender sender) async {
    _senders.removeWhere((mine) => mine.senderId == sender.senderId);
    _withTrack.remove(sender.senderId);
    await removing;
    (sender as RTCRtpSenderNative).removeTrackReference();
    return true;
  }

  @override
  Future<rtc.RTCSessionDescription> createOffer([Map<String, dynamic>? constraints]) {
    for (final sender in _senders) {
      _offered++;
      final isOn = sender.parameters.encodings?.any((encoding) => encoding.active) ?? true;
      if (isOn && !_isEncrypted(sender.senderId)) _clear.add(sender.senderId);
    }
    return super.createOffer(constraints);
  }
}

bool _isEncrypted(String senderId) => (_bySender[senderId] ?? []).any((c) => c.encrypts);

class _AudioTrack extends LocalAudioTrack {
  _AudioTrack()
    : super(
        TrackSource.microphone,
        FakeMediaStream('audio-stream'),
        FakeMediaStreamTrack(id: 'mic', kind: 'audio'),
        const AudioCaptureOptions(),
      );

  @override
  Future<void> startCapture() async {}
}

LocalVideoTrack _videoTrack() => LocalVideoTrack(
  TrackSource.camera,
  FakeMediaStream('video-stream'),
  FakeMediaStreamTrack(id: 'camera', kind: 'video'),
  const CameraCaptureOptions(),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const webrtcChannel = MethodChannel('FlutterWebRTC.Method');

  late E2EContainer container;
  late LocalParticipant participant;
  late BaseKeyProvider keys;
  late bool canEncrypt;

  /// While set, a sender that was given a track says so once it is done.
  Future<void>? replacing;

  /// The senders that were turned on after they were made.
  final turnedOn = <String>[];

  setUp(() {
    canEncrypt = true;
    replacing = null;
    _PeerConnection.removing = null;
    _withTrack.clear();
    turnedOn.clear();
    _byId.clear();
    _bySender.clear();
    _clear.clear();
    _crashes.clear();
    _offered = 0;
    messenger.setMockMethodCallHandler(webrtcChannel, (call) async {
      final arguments = call.arguments as Map<dynamic, dynamic>? ?? const {};
      _Cryptor cryptor() => _byId[arguments['frameCryptorId']]!;
      switch (call.method) {
        case 'frameCryptorFactoryCreateFrameCryptor':
          final senderId = arguments['rtpSenderId'] as String;
          if (!_withTrack.contains(senderId)) _crashes.add(senderId);
          if (!canEncrypt) throw PlatformException(code: 'failed');
          final id = 'cryptor-${_byId.length}';
          final made = _byId[id] = _Cryptor();
          (_bySender[senderId] ??= []).add(made);
          messenger.setMockStreamHandler(
            EventChannel('FlutterWebRTC/frameCryptorEvent$id'),
            MockStreamHandler.inline(onListen: (_, _) {}),
          );
          return {'frameCryptorId': id};
        case 'frameCryptorSetEnabled':
          cryptor().enabled = arguments['enabled'] as bool;
          return {'result': true};
        case 'frameCryptorSetKeyIndex':
          cryptor().slot = arguments['keyIndex'] as int;
          return {'result': true};
        case 'frameCryptorDispose':
          cryptor().disposed = true;
          return {'result': 'success'};
        case 'rtpSenderReplaceTrack':
          _withTrack.add(arguments['rtpSenderId'] as String);
          await replacing;
          return null;
        case 'rtpSenderSetParameters':
          final senderId = arguments['rtpSenderId'] as String;
          final encodings = (arguments['parameters'] as Map)['encodings'] as List;
          if (encodings.any((encoding) => (encoding as Map)['active'] == true)) {
            turnedOn.add(senderId);
            if (!_isEncrypted(senderId)) _clear.add(senderId);
          }
          return {'result': true};
        case 'getUserMedia':
          return <String, dynamic>{
            'streamId': 'opened-again',
            'audioTracks': [
              <String, dynamic>{'id': 'mic-again', 'label': 'mic', 'kind': 'audio', 'enabled': true},
            ],
            'videoTracks': <dynamic>[],
          };
        case 'createDataPacketCryptor':
          return {'dataCryptorId': 'data'};
        case 'getRtpReceiverCapabilities':
          return <String, dynamic>{
            'codecs': <dynamic>[],
            'headerExtensions': <dynamic>[],
            'fecMechanisms': <dynamic>[],
          };
        default:
          return null;
      }
    });
    messenger.setMockMethodCallHandler(Native.channel, (call) async => true);
    resetMockDataChannels();
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    await container.dispose();
    messenger.setMockMethodCallHandler(webrtcChannel, null);
    messenger.setMockMethodCallHandler(Native.channel, null);
  });

  /// [codecs]: what the server lets this device publish. With them the SDK negotiates without waiting for the answer
  /// to its request, and without them after it.
  Future<void> connect({List<String> codecs = const ['video/VP8', 'audio/opus']}) async {
    keys = BaseKeyProvider(
      TestKeyProvider(),
      rtc.KeyProviderOptions(
        sharedKey: true,
        ratchetSalt: Uint8List(16),
        ratchetWindowSize: 0,
        discardFrameWhenCryptorNotReady: false,
      ),
    );
    await keys.setSharedKey('key', keyIndex: _slot);
    container = E2EContainer(
      // ignore: deprecated_member_use_from_same_package
      roomOptions: RoomOptions(e2eeOptions: E2EEOptions(keyProvider: keys)),
      peerConnectionCreate: _PeerConnection.create,
    )..enabledPublishCodecs = [for (final mime in codecs) lk_models.Codec(mime: mime)];
    await container.connectRoom();
    participant = container.room.localParticipant!;
  }

  List<lk_rtc.AddTrackRequest> requests() => [
    for (final data in container.wsConnector.sentData)
      if (lk_rtc.SignalRequest.fromBuffer(data) case final request when request.hasAddTrack()) request.addTrack,
  ];

  /// The server answers the request for a track, a moment after it came.
  Future<void> answerTrack(int index) async {
    for (var i = 0; i < 200 && requests().length <= index; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    // Longer than an offer takes that doesn't wait for this.
    await Future<void>.delayed(_offerWithin);
    final request = requests()[index];
    container.wsConnector.onData(
      lk_rtc.SignalResponse(
        trackPublished: lk_rtc.TrackPublishedResponse(
          cid: request.cid,
          track: lk_models.TrackInfo(
            sid: 'TR_${request.type.name}',
            type: request.type,
            source: request.source,
            muted: request.muted,
            encryption: request.encryption,
          ),
        ),
      ).writeToBuffer(),
    );
  }

  Future<LocalTrackPublication> publish(LocalTrack track) async {
    final answered = answerTrack(requests().length);
    final published = track is LocalVideoTrack
        ? participant.publishVideoTrack(track)
        : participant.publishAudioTrack(track as LocalAudioTrack);
    await answered;
    final publication = await published;
    // An offer that waited for the answer comes now, and the event that the track is published.
    await Future<void>.delayed(_offerWithin);
    return publication;
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 400 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(done(), isTrue);
  }

  /// What the encryptor [id] says about itself.
  Future<void> says(String id, String state) => messenger.handlePlatformMessage(
    'FlutterWebRTC/frameCryptorEvent$id',
    const StandardMethodCodec().encodeSuccessEnvelope({
      'event': 'frameCryptionStateChanged',
      'participantId': participant.identity,
      'state': state,
    }),
    (_) {},
  );

  Future<void> fullReconnect() async {
    final ws = container.wsConnector;
    final handlers = ws.handlers;
    container.engine.setFullReconnectOnNext(true);
    ws.onDispose();
    for (var i = 0; i < 200 && identical(ws.handlers, handlers); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    ws.sentData.clear();
    await container.answerJoin();
  }

  for (final (order, codecs) in [
    ('while the server is asked', ['video/VP8', 'audio/opus']),
    ('after the server answered', <String>[]),
  ]) {
    for (final (what, track) in [('sound', _AudioTrack.new), ('pictures', _videoTrack)]) {
      test('$what: encrypted from the first offer on, made $order', () async {
        await connect(codecs: codecs);
        final publication = await publish(track());
        expect(_offered, greaterThan(0));
        expect(_clear, isEmpty);
        expect(_byId, hasLength(1), reason: 'publishing it adds no second one');

        await participant.removePublishedTrack(publication.sid);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        expect(_byId.values.single.disposed, isTrue);
      });
    }
  }

  test('a full reconnect publishes both again, encrypted from the first offer on', () async {
    await connect();
    await publish(_AudioTrack());
    await publish(_videoTrack());
    _offered = 0;
    final reconnected = container.room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
    await fullReconnect();
    await answerTrack(0);
    await answerTrack(1);
    await reconnected;
    await Future<void>.delayed(_offerWithin);
    expect(_offered, greaterThan(1));
    expect(_clear, isEmpty);
    expect(_byId, hasLength(4));
    expect(_byId.values.where((c) => !c.disposed), hasLength(2), reason: 'those of the old connection are gone');
  });

  test('a publish that a newer full reconnect takes over leaves no encryptor behind', () async {
    await connect();
    await publish(_AudioTrack());
    final reconnected = container.room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 8));
    await fullReconnect();
    await until(() => _byId.length == 2);
    await fullReconnect();
    await answerTrack(0);
    await reconnected;
    await Future<void>.delayed(_offerWithin);
    expect(_byId, hasLength(3));
    expect(_byId.values.where((c) => !c.disposed).single, same(_byId.values.last));
    expect(_clear, isEmpty);

    final states = <TrackE2EEStateEvent>[];
    final listener = container.room.createListener()..on<TrackE2EEStateEvent>(states.add);
    addTearDown(listener.dispose);
    await says(_byId.keys.last, 'ok');
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(states.single.state, E2EEState.kOk);
  });

  group('a muted microphone that a full reconnect publishes without a track', () {
    /// How many encryptors there were before.
    late int before;
    late LocalAudioTrack mic;

    Future<void> reconnectMuted() async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await connect();
      mic = _AudioTrack();
      await publish(mic);
      await participant.setMicrophoneEnabled(false);
      _offered = 0;
      before = _byId.length;
      final reconnected = container.room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
      await fullReconnect();
      await answerTrack(0);
      await reconnected;
      await Future<void>.delayed(_offerWithin);
    }

    test('is off, and gets no encryptor yet', () async {
      await reconnectMuted();
      expect(_offered, greaterThan(0));
      expect(_clear, isEmpty);
      expect(_crashes, isEmpty);
      expect(_byId, hasLength(before));
    });

    test('is encrypted before unmuting turns it on', () async {
      await reconnectMuted();
      final states = <TrackE2EEStateEvent>[];
      final listener = container.room.createListener()..on<TrackE2EEStateEvent>(states.add);
      addTearDown(listener.dispose);

      await participant.setMicrophoneEnabled(true);

      expect(turnedOn, hasLength(1));
      expect(_clear, isEmpty);
      expect(_crashes, isEmpty);
      expect(_byId, hasLength(before + 1));
      expect(mic.muted, isFalse);

      // It belongs to the publication now: what it says is told, and it goes with it.
      await says(_byId.keys.last, 'ok');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final publication = participant.audioTrackPublications.single;
      expect(states.single.state, E2EEState.kOk);
      expect(states.single.publication, publication);
      await participant.removePublishedTrack(publication.sid);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(_byId.values.last.disposed, isTrue);
    });

    test('stays off when it can’t be encrypted, and the next unmute turns it on', () async {
      await reconnectMuted();
      canEncrypt = false;
      await expectLater(participant.setMicrophoneEnabled(true), throwsA(anything));
      expect(turnedOn, isEmpty);
      expect(mic.muted, isTrue);

      canEncrypt = true;
      await participant.setMicrophoneEnabled(true);
      expect(turnedOn, hasLength(1));
      expect(_clear, isEmpty);
      expect(_byId, hasLength(before + 1));
      expect(mic.muted, isFalse);
    });

    test('that loses its connection as it is unmuted is published again, encrypted', () async {
      await reconnectMuted();
      final closed = mic.sender!.senderId;
      final replaced = Completer<void>();
      replacing = replaced.future;
      final unmuted = participant.setMicrophoneEnabled(true);
      await until(() => _withTrack.contains(closed));
      final reconnected = container.room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 8));
      final reconnecting = fullReconnect();
      await until(() => !_withTrack.contains(closed));
      replaced.complete();
      await unmuted;
      await reconnecting;
      await answerTrack(0);
      await reconnected;
      await Future<void>.delayed(_offerWithin);
      expect(_crashes, isEmpty);
      expect(_clear, isEmpty);
      expect(mic.muted, isFalse);
      expect(_isEncrypted(mic.sender!.senderId), isTrue);
    });

    test('that is unpublished as it is unmuted gets no encryptor', () async {
      await reconnectMuted();
      final closed = mic.sender!.senderId;
      final replaced = Completer<void>();
      final removed = Completer<void>();
      replacing = replaced.future;
      _PeerConnection.removing = removed.future;
      final unmuted = expectLater(participant.setMicrophoneEnabled(true), throwsA(anything));
      await until(() => _withTrack.contains(closed));
      final unpublished = participant.removePublishedTrack(participant.audioTrackPublications.single.sid);
      await until(() => !_withTrack.contains(closed));
      replaced.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      removed.complete();
      await unmuted;
      await unpublished;
      expect(_crashes, isEmpty);
      expect(turnedOn, isEmpty);
    });

    test('muted and unmuted again keeps the encryptor it has', () async {
      await reconnectMuted();
      await participant.setMicrophoneEnabled(true);
      await participant.setMicrophoneEnabled(false);
      await participant.setMicrophoneEnabled(true);
      expect(_byId, hasLength(before + 1));
      expect(_byId.values.last.encrypts, isTrue);
      expect(_clear, isEmpty);
      expect(_crashes, isEmpty);
    });
  });

  test('what can’t be encrypted is not published, and not offered later either', () async {
    await connect();
    canEncrypt = false;
    await expectLater(publish(_AudioTrack()), throwsA(anything));
    canEncrypt = true;
    await publish(_videoTrack());
    expect(_offered, greaterThan(0));
    expect(_clear, isEmpty);
  });

  test('a key that is chosen while the track is being published is used', () async {
    await connect();
    await keys.setSharedKey('other key', keyIndex: _slot + 1);
    final publishing = publish(_AudioTrack());
    for (var i = 0; i < 200 && _byId.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(_byId.values.single.slot, _slot + 1);
    await container.room.e2eeManager!.setKeyIndex(_slot);
    expect(_byId.values.single.slot, _slot);
    await publishing;
    expect(_byId.values.single.slot, _slot);
  });

  test('what its encryptor says before the track is published is told once it is', () async {
    await connect();
    final states = <TrackE2EEStateEvent>[];
    final listener = container.room.createListener()..on<TrackE2EEStateEvent>(states.add);
    addTearDown(listener.dispose);
    final publishing = publish(_AudioTrack());
    for (var i = 0; i < 200 && _byId.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await says(_byId.keys.single, 'missingKey');
    expect(states, isEmpty);
    final publication = await publishing;
    expect(states.single.state, E2EEState.kMissingKey);
    expect(states.single.publication, publication);
  });
}
