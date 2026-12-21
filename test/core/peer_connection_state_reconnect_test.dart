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

// Which peer connection states start a reconnect, and which kind.
//
// A peer connection that is only `disconnected` is not a reason to reconnect. WebRTC reports
// `disconnected` when ICE consent checks go unanswered for a few seconds, as on a lossy link, and
// goes back to `connected` by itself when answers come again. A reconnect on `disconnected` replaces
// a signal connection that still works with a new one that must be set up over the same lossy link.
//
// A `failed` one is resumed: the resume restarts ICE and keeps the session, as in client-sdk-js
// and client-sdk-android. Only a resume that does not bring it back leads to a full reconnect.

@Timeout(Duration(seconds: 30))
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show RTCPeerConnectionState, RTCSignalingState;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';

const _connected = RTCPeerConnectionState.RTCPeerConnectionStateConnected;
const _connecting = RTCPeerConnectionState.RTCPeerConnectionStateConnecting;
const _disconnected = RTCPeerConnectionState.RTCPeerConnectionStateDisconnected;
const _failed = RTCPeerConnectionState.RTCPeerConnectionStateFailed;
const _closed = RTCPeerConnectionState.RTCPeerConnectionStateClosed;

/// Timeouts short enough for a resume that cannot finish to fail within a test.
const _shortTimeouts = Timeouts(
  connection: Duration(seconds: 10),
  debounce: Duration(milliseconds: 20),
  publish: Duration(seconds: 10),
  subscribe: Duration(seconds: 10),
  peerConnection: Duration(milliseconds: 500),
  iceRestart: Duration(seconds: 10),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late E2EContainer container;
  late Room room;
  late MockWebSocketConnector ws;
  late List<RoomEvent> roomEvents;

  setUp(() {
    resetMockDataChannels();
    container = E2EContainer();
    room = container.room;
    ws = container.wsConnector;
    roomEvents = [];
  });

  tearDown(() async {
    await container.dispose();
  });

  Future<void> connect({required bool singlePeerConnection, ConnectOptions? connectOptions}) async {
    await container.connectRoom(singlePeerConnection: singlePeerConnection, connectOptions: connectOptions);
    room.events.listen(roomEvents.add);
  }

  /// Waits until the SDK opens a signal socket other than [previous]. Returns its URI, or null if
  /// none opened in [maxWaitMs].
  Future<Uri?> newSocket(Object? previous, {int maxWaitMs = 5000}) async {
    for (var i = 0; i < maxWaitMs ~/ 10 && identical(ws.handlers, previous); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return identical(ws.handlers, previous) ? null : ws.uri;
  }

  MockPeerConnection subscriberPc() => container.engine.subscriber!.pc as MockPeerConnection;
  MockPeerConnection publisherPc() => container.engine.publisher!.pc as MockPeerConnection;

  void answerResume() => ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());

  Future<void> reconnected() => room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));

  Future<void> waitUntil(bool Function() condition, String reason) async {
    for (var i = 0; i < 500 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(condition(), isTrue, reason: reason);
  }

  /// Longer than the longest delay before a second attempt (450 ms), so an attempt that failed
  /// would have been followed by another by then.
  Future<void> pastSecondRetry() => Future<void>.delayed(const Duration(milliseconds: 700));

  Future<void> expectNoReconnectFor(MockPeerConnection Function() pc) async {
    final socket = ws.handlers;

    pc().connectionState = _disconnected;
    // Longer than the delay before a first reconnect attempt (at most 150 ms), so one would have
    // started.
    await Future<void>.delayed(const Duration(milliseconds: 600));
    pc().connectionState = _connected;
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(roomEvents.whereType<RoomAttemptReconnectEvent>(), isEmpty, reason: 'a reconnect started');
    expect(identical(ws.handlers, socket), isTrue, reason: 'the working signal connection was replaced');
    expect(room.connectionState, ConnectionState.connected);
  }

  Future<void> expectReconnectOn(MockPeerConnection Function() pc, RTCPeerConnectionState state) async {
    final socket = ws.handlers;

    pc().connectionState = state;

    expect(await newSocket(socket), isNotNull, reason: 'the signal connection was not opened again');
    expect(roomEvents.whereType<RoomAttemptReconnectEvent>(), isNotEmpty, reason: 'no reconnect started');
  }

  group('two peer connections', () {
    // Offers sent on the publisher, and the answers to them, as the server gives them.
    List<int> sentOfferIds() => ws.sentData
        .map(lk_rtc.SignalRequest.fromBuffer)
        .where((request) => request.hasOffer())
        .map((request) => request.offer.id)
        .toList();

    Future<int> waitForOffer({required int after}) async {
      for (var i = 0; i < 500; i++) {
        final ids = sentOfferIds().where((id) => id > after);
        if (ids.isNotEmpty) return ids.last;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      fail('the SDK sent no publisher offer after offer $after');
    }

    void answerOffer(int offerId, {required String ufrag}) => ws.onData(
      lk_rtc.SignalResponse(
        answer: lk_rtc.SessionDescription(type: 'answer', sdp: 'v=0\r\na=ice-ufrag:$ufrag\r\n', id: offerId),
      ).writeToBuffer(),
    );

    /// Negotiates the publisher and brings it to connected, as a publish does. Returns the offer id.
    Future<int> negotiatePublisher() async {
      await container.engine.negotiate();
      final offerId = await waitForOffer(after: 0);
      answerOffer(offerId, ufrag: 'remote0');
      await waitUntil(() => publisherPc().connectionState == _connected, 'the publisher never connected');
      return offerId;
    }

    for (final which in ['subscriber', 'publisher']) {
      MockPeerConnection pc() => which == 'subscriber' ? subscriberPc() : publisherPc();

      test('a $which that is only disconnected for a while starts no reconnect', () async {
        await connect(singlePeerConnection: false);
        await expectNoReconnectFor(pc);
      });

      test('a $which that closed starts a reconnect', () async {
        await connect(singlePeerConnection: false);
        await expectReconnectOn(pc, _closed);
      });
    }

    test('a failed subscriber is resumed', () async {
      await connect(singlePeerConnection: false);
      final socket = ws.handlers;

      subscriberPc().connectionState = _failed;
      final uri = await newSocket(socket);
      expect(uri, isNotNull, reason: 'no reconnect started');
      expect(isResumeUri(uri!), isTrue, reason: 'a failed peer connection is resumed first');
      expect(reconnectReasonOf(uri), lk_models.ReconnectReason.RR_SUBSCRIBER_FAILED);

      answerResume();
      // what the ICE restart the server starts on a resume does
      subscriberPc().connectionState = _connected;
      await reconnected();

      expect(roomEvents.whereType<RoomResumingEvent>(), isNotEmpty);
      expect(roomEvents.whereType<RoomReconnectingEvent>(), isEmpty, reason: 'the session was re-joined');
    });

    test('a failed publisher is resumed, and the resume waits for its ICE restart', () async {
      await connect(singlePeerConnection: false);
      final firstOffer = await negotiatePublisher();
      final publisher = container.engine.publisher!;
      final socket = ws.handlers;
      publisherPc().connectOnDescription = false;

      publisherPc().connectionState = _failed;
      final uri = await newSocket(socket);
      expect(uri, isNotNull, reason: 'no reconnect started');
      expect(isResumeUri(uri!), isTrue, reason: 'a failed peer connection is resumed first');
      expect(reconnectReasonOf(uri), lk_models.ReconnectReason.RR_PUBLISHER_FAILED);
      final resumeSocket = ws.handlers;

      answerResume();
      final restartOffer = await waitForOffer(after: firstOffer);
      // The publisher is still `failed` until the answer gives it new candidate pairs: that is the
      // failure the restart repairs, not one of the restart.
      await pastSecondRetry();
      expect(identical(ws.handlers, resumeSocket), isTrue, reason: 'the resume gave up before the restart answer');

      final restartUfrag = publisherPc().localUfrag;
      answerOffer(restartOffer, ufrag: 'remote1');
      await waitUntil(() => publisher.iceRestartAnswered, 'the restart answer was not applied');
      // the checks of the restart succeed
      publisherPc().connectionState = _connected;
      publisherPc().selectPair(restartUfrag, 'remote1');
      await reconnected();

      expect(roomEvents.whereType<RoomReconnectingEvent>(), isEmpty, reason: 'the session was re-joined');
    });

    test('a publisher whose restart fails after its answer leads to a full reconnect', () async {
      await connect(singlePeerConnection: false);
      final firstOffer = await negotiatePublisher();
      final publisher = container.engine.publisher!;
      final socket = ws.handlers;
      publisherPc().connectOnDescription = false;

      publisherPc().connectionState = _failed;
      expect(isResumeUri((await newSocket(socket))!), isTrue);
      final resumeSocket = ws.handlers;
      answerResume();
      final restartOffer = await waitForOffer(after: firstOffer);
      answerOffer(restartOffer, ufrag: 'remote1');
      await waitUntil(() => publisher.iceRestartAnswered, 'the restart answer was not applied');

      // the checks of the restart start and fail
      publisherPc().connectionState = _connecting;
      publisherPc().connectionState = _failed;

      final uri = await newSocket(resumeSocket);
      expect(uri, isNotNull, reason: 'the failed restart was not followed by another attempt');
      expect(isResumeUri(uri!), isFalse, reason: 'a resume that did not bring the publisher back must re-join');
      expect(roomEvents.whereType<RoomReconnectedEvent>(), isEmpty, reason: 'the failed resume was reported done');
    });

    test('a restart that failed after its answer stays failed when a later answer comes', () async {
      await connect(singlePeerConnection: false);
      final firstOffer = await negotiatePublisher();
      final publisher = container.engine.publisher!;
      final socket = ws.handlers;
      publisherPc().connectOnDescription = false;

      // The subscriber fails, so the resume waits for it before it looks at the publisher.
      subscriberPc().connectionState = _failed;
      expect(isResumeUri((await newSocket(socket))!), isTrue);
      final resumeSocket = ws.handlers;
      answerResume();
      final restartOffer = await waitForOffer(after: firstOffer);
      answerOffer(restartOffer, ufrag: 'remote1');
      await waitUntil(() => publisher.iceRestartAnswered, 'the restart answer was not applied');

      // The restart fails, and a renegotiation is answered after it.
      publisherPc().connectionState = _failed;
      await container.engine.negotiate();
      final laterOffer = await waitForOffer(after: restartOffer);
      answerOffer(laterOffer, ufrag: 'remote1');
      await waitUntil(
        () => publisherPc().signalingState == RTCSignalingState.RTCSignalingStateStable,
        'the later answer was not applied',
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // The subscriber comes back, and the resume looks at the publisher: its restart failed, so the
      // next attempt re-joins at once rather than after the 10 s restart timeout.
      subscriberPc().connectionState = _connected;
      final uri = await newSocket(resumeSocket);
      expect(uri, isNotNull, reason: 'the resume kept waiting for a publisher whose restart had failed');
      expect(isResumeUri(uri!), isFalse, reason: 'a resume that did not bring the publisher back must re-join');
    });

    test('a failed subscriber the resume does not bring back leads to a full reconnect', () async {
      await connect(
        singlePeerConnection: false,
        connectOptions: const ConnectOptions(timeouts: _shortTimeouts),
      );
      final socket = ws.handlers;

      subscriberPc().connectionState = _failed;
      expect(isResumeUri((await newSocket(socket))!), isTrue);
      final resumeSocket = ws.handlers;
      // the subscriber stays failed
      answerResume();

      final uri = await newSocket(resumeSocket);
      expect(uri, isNotNull, reason: 'the failed resume was not followed by another attempt');
      expect(isResumeUri(uri!), isFalse, reason: 'a resume that did not bring the subscriber back must re-join');
      expect(roomEvents.whereType<RoomReconnectedEvent>(), isEmpty, reason: 'the failed resume was reported done');
    });
  });

  group('one peer connection', () {
    setUp(() async {
      await connect(singlePeerConnection: true);
      // The tests answer the offers themselves and set the state the checks reach.
      container.autoAnswerOffers = false;
      publisherPc().connectOnDescription = false;
    });

    test('a peer connection that is only disconnected for a while starts no reconnect', () async {
      await expectNoReconnectFor(publisherPc);
    });

    test('a peer connection that closed starts a reconnect', () async {
      await expectReconnectOn(publisherPc, _closed);
    });

    test('a failed peer connection is resumed, and the resume waits for its ICE restart', () async {
      final publisher = container.engine.publisher!;
      final socket = ws.handlers;

      publisherPc().connectionState = _failed;
      final uri = await newSocket(socket);
      expect(uri, isNotNull, reason: 'no reconnect started');
      expect(isResumeUri(uri!), isTrue, reason: 'a failed peer connection is resumed first');
      expect(reconnectReasonOf(uri), lk_models.ReconnectReason.RR_PUBLISHER_FAILED);

      answerResume();
      // answered as the server does, and the connection moves to the pair of the restart
      await container.answerHeldOffer();
      await waitUntil(() => publisher.iceRestartAnswered, 'the restart answer was not applied');
      publisherPc().connectionState = _connected;
      await reconnected();

      expect(roomEvents.whereType<RoomReconnectingEvent>(), isEmpty, reason: 'the session was re-joined');
    });

    test('a peer connection that fails during its ICE restart, before the answer, is still resumed', () async {
      // What a network change does: the signal connection drops while ICE still reports connected,
      // and the candidate pairs of the old network time out while the restart waits for its answer.
      final publisher = container.engine.publisher!;
      final restartsBefore = publisher.iceRestartOfferId;
      final socket = ws.handlers;

      ws.onDispose();
      expect(isResumeUri((await newSocket(socket))!), isTrue);
      final resumeSocket = ws.handlers;
      answerResume();
      await waitUntil(() => publisher.iceRestartOfferId > restartsBefore, 'the resume sent no restart offer');

      publisherPc().connectionState = _failed;
      await pastSecondRetry();
      expect(identical(ws.handlers, resumeSocket), isTrue, reason: 'a failure from before the restart answer ended it');

      await container.answerHeldOffer();
      await waitUntil(() => publisher.iceRestartAnswered, 'the restart answer was not applied');
      publisherPc().connectionState = _connected;
      await reconnected();

      expect(roomEvents.whereType<RoomReconnectingEvent>(), isEmpty, reason: 'the session was re-joined');
    });
  });
}
