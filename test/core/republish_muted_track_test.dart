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

// Muting a microphone stops its capture, and the native track ends with it. A full reconnect has
// to publish that microphone again, muted and still closed, and unmuting has to open it as usual.
// A mute or unmute that arrives while the tracks are published again must not be lost: the
// microphone would go out open after the user muted it.

@Timeout(Duration(seconds: 10))
library;

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/native.dart';
import '../mock/e2e_container.dart';
import '../mock/mediastream_mock.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';

// A publish the server never answers fails soon enough for a test.
const _timeouts = Timeouts(
  connection: Duration(seconds: 10),
  debounce: Duration(milliseconds: 20),
  publish: Duration(seconds: 1),
  subscribe: Duration(seconds: 10),
  peerConnection: Duration(seconds: 10),
  iceRestart: Duration(seconds: 10),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const webrtcChannel = MethodChannel('FlutterWebRTC.Method');

  late E2EContainer container;
  late Room room;
  late LocalParticipant participant;
  late MockWebSocketConnector ws;
  late List<MockPeerConnection> peerConnections;
  late int captures;

  setUp(() async {
    captures = 0;
    messenger.setMockMethodCallHandler(webrtcChannel, (call) async {
      if (call.method != 'getUserMedia') return null;
      captures++;
      return <String, dynamic>{
        'streamId': 'stream-$captures',
        'audioTracks': [
          <String, dynamic>{'id': 'capture-$captures', 'label': 'mic', 'kind': 'audio', 'enabled': true},
        ],
        'videoTracks': <dynamic>[],
      };
    });
    messenger.setMockMethodCallHandler(Native.channel, (call) async => true);
    resetMockDataChannels();
    mockStoppedTracksAreGone = true;
    peerConnections = [];
    container = E2EContainer(
      peerConnectionCreate: (configuration, [Map<String, dynamic>? constraints]) async {
        final pc = await MockPeerConnection.create(configuration, constraints) as MockPeerConnection;
        peerConnections.add(pc);
        return pc;
      },
    );
    room = container.room;
    ws = container.wsConnector;
    await container.connectRoom(connectOptions: const ConnectOptions(timeouts: _timeouts));
    participant = room.localParticipant!;
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    await container.dispose();
    messenger.setMockMethodCallHandler(webrtcChannel, null);
    messenger.setMockMethodCallHandler(Native.channel, null);
  });

  List<lk_rtc.SignalRequest> requests() => ws.sentData.map(lk_rtc.SignalRequest.fromBuffer).toList();

  List<lk_rtc.AddTrackRequest> addTrackRequests() => [
    for (final request in requests())
      if (request.hasAddTrack()) request.addTrack,
  ];

  Future<lk_rtc.AddTrackRequest> awaitAddTrackRequest(int index) async {
    for (var i = 0; i < 200 && addTrackRequests().length <= index; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final sent = addTrackRequests();
    expect(sent.length, greaterThan(index), reason: 'the SDK never sent AddTrackRequest #${index + 1}');
    return sent[index];
  }

  void answer(lk_rtc.AddTrackRequest request) => ws.onData(
    lk_rtc.SignalResponse(
      trackPublished: lk_rtc.TrackPublishedResponse(
        cid: request.cid,
        track: lk_models.TrackInfo(
          sid: 'TR_${request.cid}',
          type: request.type,
          source: request.source,
          muted: request.muted,
        ),
      ),
    ).writeToBuffer(),
  );

  void addPublished(_Track track) => participant.addTrackPublication(
    LocalTrackPublication<LocalAudioTrack>(
      participant: participant,
      info: lk_models.TrackInfo(
        sid: 'TR_old_${track.name}',
        type: lk_models.TrackType.AUDIO,
        source: track.source == TrackSource.microphone
            ? lk_models.TrackSource.MICROPHONE
            : lk_models.TrackSource.SCREEN_SHARE_AUDIO,
      ),
      track: track,
    ),
  );

  // Publishes [track] as an app does, so it has a sender and unmuting can open it again.
  Future<void> publish(_Track track) async {
    final sent = addTrackRequests().length;
    final publishing = participant.publishAudioTrack(track);
    answer(await awaitAddTrackRequest(sent));
    await publishing;
  }

  // Opens the socket of a full reconnect. The server has not answered its join.
  Future<void> dialFullReconnect() async {
    final handlers = ws.handlers;
    container.engine.setFullReconnectOnNext(true);
    ws.onDispose();
    for (var i = 0; i < 200 && identical(ws.handlers, handlers); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(identical(ws.handlers, handlers), isFalse, reason: 'the SDK never opened a new signal socket');
    ws.sentData.clear();
  }

  // Joins again with a full reconnect pending, as after a peer connection failure.
  Future<void> fullReconnect() async {
    await dialFullReconnect();
    await container.answerJoin();
  }

  Future<List<MockRtpSender>> senders() async => [
    for (final transceiver in await peerConnections.last.getTransceivers())
      if (transceiver.sender case final MockRtpSender sender) sender,
  ];

  // What the last mute request for the track [sid] says, null when there is none.
  bool? muteOf(String sid) => [
    for (final request in requests())
      if (request.hasMute() && request.mute.sid == sid) request.mute.muted,
  ].lastOrNull;

  test('a full reconnect publishes a muted microphone again, muted and closed', () async {
    final mic = _Track('mic');
    await publish(mic);
    await participant.setMicrophoneEnabled(false);
    expect(mic.isActive, isFalse, reason: 'muting stops the capture');
    final opensBefore = mic.opens;
    final unpublished = <LocalTrackUnpublishedEvent>[];
    final listener = room.createListener()..on<LocalTrackUnpublishedEvent>(unpublished.add);
    addTearDown(listener.dispose);

    final reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 3));
    await fullReconnect();
    final request = await awaitAddTrackRequest(0);
    answer(request);
    await reconnected;

    expect(request.muted, isTrue);
    final sender = (await senders()).single;
    expect(sender.track, isNull);
    expect(sender.isSending, isFalse, reason: 'an active sender opens the microphone, also without a track');
    expect(request.cid, sender.senderId, reason: 'the server matches the request to the media section by this id');
    expect(mic.opens, opensBefore, reason: 'the microphone stays closed');
    expect(captures, 0, reason: 'the microphone stays closed');
    expect(participant.audioTrackPublications.single.track, mic);
    expect(participant.audioTrackPublications.single.muted, isTrue);
    expect(unpublished, isEmpty);
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS, TargetPlatform.windows]) {
    test('on ${platform.name} a full reconnect leaves a muted microphone closed and unpublished', () async {
      debugDefaultTargetPlatformOverride = platform;
      final mic = _Track('mic');
      await publish(mic);
      final other = _Track('other', source: TrackSource.screenShareAudio);
      await publish(other);
      await participant.setMicrophoneEnabled(false);
      final opensBefore = mic.opens;
      final unpublished = <LocalTrackUnpublishedEvent>[];
      final listener = room.createListener()..on<LocalTrackUnpublishedEvent>(unpublished.add);
      addTearDown(listener.dispose);

      final reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 3));
      await fullReconnect();
      answer(await awaitAddTrackRequest(0));
      await reconnected;

      expect(addTrackRequests().single.source, lk_models.TrackSource.SCREEN_SHARE_AUDIO);
      expect((await senders()).single.track, other.mediaStreamTrack, reason: 'any audio sender opens the microphone');
      expect(mic.opens, opensBefore, reason: 'the microphone stays closed');
      expect(captures, 0, reason: 'the microphone stays closed');
      expect(participant.getTrackPublicationBySource(TrackSource.microphone), isNull);
      expect(unpublished.single.publication.track, mic);

      // Unmuting publishes a new one.
      final unmuting = participant.setMicrophoneEnabled(true);
      final request = await awaitAddTrackRequest(1);
      answer(request);
      await unmuting;
      expect(request.muted, isFalse);
      expect(captures, 1);
      expect(participant.isMicrophoneEnabled(), isTrue);
    });
  }

  test('unmuting after that full reconnect opens the microphone on the same publication', () async {
    final mic = _Track('mic');
    await publish(mic);
    await participant.setMicrophoneEnabled(false);
    final reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 3));
    await fullReconnect();
    answer(await awaitAddTrackRequest(0));
    await reconnected;
    ws.sentData.clear();

    await participant.setMicrophoneEnabled(true);

    expect(captures, 1);
    final sender = (await senders()).single;
    expect(sender.track?.id, 'capture-1');
    expect(sender.isSending, isTrue);
    expect(mic.isActive, isTrue);
    expect(participant.isMicrophoneEnabled(), isTrue);
    expect(addTrackRequests(), isEmpty, reason: 'it is published already');
    expect(muteOf(participant.audioTrackPublications.single.sid), isFalse);
  });

  test('an unmute that cannot give the sender its track closes the microphone again', () async {
    final mic = _Track('mic');
    await publish(mic);
    await participant.setMicrophoneEnabled(false);
    final reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 3));
    await fullReconnect();
    answer(await awaitAddTrackRequest(0));
    await reconnected;
    final sender = (await senders()).single..replaceTrackError = Exception('the sender is gone');

    // Without its track a sender that is turned on sends what the microphone hears, and muting the track no longer
    // stops it.
    await expectLater(participant.setMicrophoneEnabled(true), throwsA(isA<TrackCreateException>()));
    expect(sender.isSending, isFalse);
    expect(mic.isActive, isFalse, reason: 'the microphone stayed open');
    expect(mic.muted, isTrue);
  });

  // The sender it was published with after the first full reconnect went with that connection.
  test('an unmute while a second full reconnect joins opens the microphone, and it goes out open', () async {
    final mic = _Track('mic');
    await publish(mic);
    await participant.setMicrophoneEnabled(false);
    var reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 3));
    await fullReconnect();
    answer(await awaitAddTrackRequest(0));
    await reconnected;
    final gone = (await senders()).single;

    // The server hasn't answered the second join yet, and the connection of the first is closed.
    reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 3));
    await dialFullReconnect();
    gone.replaceTrackError = Exception('the peer connection is closed');
    await participant.setMicrophoneEnabled(true);
    expect(mic.isActive, isTrue);
    expect(mic.muted, isFalse);
    expect(gone.isSending, isFalse);

    await container.answerJoin();
    final request = await awaitAddTrackRequest(0);
    answer(request);
    await reconnected;

    expect(request.muted, isFalse);
    expect(captures, 1);
    final sender = (await senders()).single;
    expect(sender.track?.id, 'capture-1');
    expect(sender.isSending, isTrue);
    expect(participant.isMicrophoneEnabled(), isTrue);
  });

  test('a microphone muted without stopping its capture is published again with its track', () async {
    final mic = _Track('mic');
    await publish(mic);
    await participant.setMicrophoneEnabled(
      false,
      audioCaptureOptions: const AudioCaptureOptions(stopAudioCaptureOnMute: false),
    );
    final reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 3));
    await fullReconnect();
    final request = await awaitAddTrackRequest(0);
    answer(request);
    await reconnected;

    expect(request.muted, isTrue);
    expect(request.cid, mic.mediaStreamTrack.id);
    expect((await senders()).single.track, mic.mediaStreamTrack);
    expect(mic.mediaStreamTrack.enabled, isFalse, reason: 'a disabled track sends silence');
  });

  test('a mute while the microphone waits to be published again is kept', () async {
    addPublished(_Track('other', source: TrackSource.screenShareAudio));
    final mic = _Track('mic');
    addPublished(mic);
    await mic.start();

    // The first track waits for the server's answer, the microphone waits its turn.
    await fullReconnect();
    final first = await awaitAddTrackRequest(0);
    final muting = participant.setMicrophoneEnabled(false);
    answer(first);
    await muting;
    final request = await awaitAddTrackRequest(1);
    answer(request);

    expect(request.source, lk_models.TrackSource.MICROPHONE);
    expect(request.muted, isTrue, reason: 'the microphone went out open after it was muted');
    expect(mic.isActive, isFalse);
    expect(mic.muted, isTrue);
  });

  test('a mute while the microphone is being published again silences it at once', () async {
    final mic = _Track('mic');
    await publish(mic);
    await fullReconnect();
    final request = await awaitAddTrackRequest(0);
    expect(request.muted, isFalse);

    // The server has not answered yet.
    final muting = participant.setMicrophoneEnabled(false);
    expect(mic.mediaStreamTrack.enabled, isFalse, reason: 'the microphone kept sending sound after it was muted');
    answer(request);
    await muting;

    expect(mic.muted, isTrue);
    expect(mic.isActive, isFalse);
    // The publication sends the mute from an event of the track.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(muteOf(participant.audioTrackPublications.single.sid), isTrue, reason: 'the others see it muted');
  });

  test('an unmute while the microphone waits to be published again publishes no second one', () async {
    addPublished(_Track('other', source: TrackSource.screenShareAudio));
    final mic = _Track('mic');
    mic.transceiver = MockRtpTransceiver(MockRtpSender(mic.mediaStreamTrack));
    addPublished(mic);
    await mic.start();
    await mic.mute();

    await fullReconnect();
    final first = await awaitAddTrackRequest(0);
    final unmuting = participant.setMicrophoneEnabled(true);
    final reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 3));
    answer(first);
    final request = await awaitAddTrackRequest(1);
    answer(request);
    await unmuting;
    await reconnected;

    expect(request.muted, isFalse);
    expect(addTrackRequests(), hasLength(2), reason: 'the microphone is published once');
    expect(captures, 1);
    expect(participant.getTrackPublicationBySource(TrackSource.microphone)?.track, mic);
    expect(participant.isMicrophoneEnabled(), isTrue);
  });

  test('an unmute after the microphone could not be published again publishes a new one', () async {
    final mic = _Track('mic');
    await publish(mic);
    await participant.setMicrophoneEnabled(false);
    await fullReconnect();
    await awaitAddTrackRequest(0);

    // The server never answers the request, so the publish fails while the unmute waits for it.
    final unmuting = participant.setMicrophoneEnabled(true);
    answer(await awaitAddTrackRequest(1));
    await unmuting;

    expect(captures, 1, reason: 'only the new track opens the microphone');
    final publication = participant.getTrackPublicationBySource(TrackSource.microphone);
    expect(publication?.track, isNot(mic));
    expect(publication?.muted, isFalse);
  });
}

class _Track extends LocalAudioTrack {
  final String name;

  /// How often the capture started.
  int opens = 0;

  _Track(this.name, {TrackSource source = TrackSource.microphone})
    : super(
        source,
        FakeMediaStream('stream_$name'),
        FakeMediaStreamTrack(id: name, kind: 'audio'),
        const AudioCaptureOptions(),
      );

  @override
  Future<void> startCapture() async => opens++;
}
