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

// A room in a call resumes at once when a type of network it used goes away, or when the device
// has a network again after it had none. The signal connection and the candidate pairs of a network
// that went away can stay silent for up to 15 seconds before anything else reports them. A network
// that only joins the ones in use starts nothing: the connections over those still work. A retry
// that waits out its delay runs at once on any change. The same network reported again is no
// change: the platform sends the current value to each new listener, and the Android emulator
// repeats its Wi-Fi every few seconds.

@Timeout(Duration(seconds: 30))
library;

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show RTCPeerConnectionState;

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/signal_client.dart';
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/types/internal.dart';
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';
import 'signal_client_test.dart' show exampleUri, token;

const _wifi = [ConnectivityResult.wifi];
const _wifiVpn = [ConnectivityResult.wifi, ConnectivityResult.vpn];
const _mobile = [ConnectivityResult.mobile];
const _mobileWifi = [ConnectivityResult.mobile, ConnectivityResult.wifi];
const _wifiMobile = [ConnectivityResult.wifi, ConnectivityResult.mobile];
const _none = [ConnectivityResult.none];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SignalClient', () {
    late SignalClient client;
    late List<SignalConnectivityChangedEvent> changes;

    setUp(() {
      client = SignalClient(MockWebSocketConnector().connect);
      changes = [];
      client.events.on<SignalConnectivityChangedEvent>(changes.add);
    });

    tearDown(() async {
      await client.dispose();
    });

    test('reports a change of the set of network types, and nothing else', () async {
      client
        // the first value known is no change
        ..handleConnectivityChanged(List.of(_wifi))
        // the same value in another list
        ..handleConnectivityChanged(List.of(_wifi))
        ..handleConnectivityChanged(List.of(_wifiVpn))
        // the same types in another order
        ..handleConnectivityChanged(List.of(_wifiVpn.reversed))
        ..handleConnectivityChanged(List.of(_none))
        ..handleConnectivityChanged(List.of(_none))
        ..handleConnectivityChanged(List.of(_mobile));
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(changes.map((change) => change.state), [_wifiVpn, _none, _mobile]);
      expect(changes.map((change) => change.oldState), [_wifi, _wifiVpn.reversed.toList(), _none]);
    });
  });

  group('a room', () {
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

    void report(List<ConnectivityResult> types) => container.client.handleConnectivityChanged(List.of(types));

    /// Connects the room over [network].
    Future<void> connect({List<ConnectivityResult> network = _wifi}) async {
      await container.connectRoom();
      room.events.listen(roomEvents.add);
      report(network);
    }

    /// Waits until the SDK opens a signal socket other than [previous]. Returns its URI, or null if
    /// none opened in [maxWaitMs].
    Future<Uri?> newSocket(Object? previous, {int maxWaitMs = 5000}) async {
      for (var i = 0; i < maxWaitMs ~/ 10 && identical(ws.handlers, previous); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      return identical(ws.handlers, previous) ? null : ws.uri;
    }

    /// Longer than the longest delay before a first attempt (150 ms), so a reconnect that was
    /// requested would have opened its signal connection by then.
    Future<void> pastFirstAttempt() => Future<void>.delayed(const Duration(milliseconds: 600));

    Future<void> answerResume() async {
      final reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
      ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
      await reconnected;
    }

    // Nothing else in these tests starts a reconnect, so a new signal connection is the network
    // change's resume.
    Future<void> expectResume(Object? previous) async {
      final uri = await newSocket(previous);
      expect(uri, isNotNull, reason: 'the network change started no reconnect');
      expect(isResumeUri(uri!), isTrue, reason: 'a network change must resume, not re-join');
      // not a peer connection failure, which the server takes as an ICE failure
      expect(reconnectReasonOf(uri), lk_models.ReconnectReason.RR_SIGNAL_DISCONNECTED);

      await answerResume();
      expect(roomEvents.whereType<RoomReconnectingEvent>(), isEmpty, reason: 'the session was re-joined');
    }

    Future<void> expectNoReconnect(Object? previous) async {
      await pastFirstAttempt();
      expect(identical(ws.handlers, previous), isTrue, reason: 'the working signal connection was replaced');
      expect(roomEvents.whereType<RoomAttemptReconnectEvent>(), isEmpty, reason: 'a reconnect started');
    }

    test('a move to another type of network resumes at once', () async {
      await connect();
      final socket = ws.handlers;

      report(_mobile);

      await expectResume(socket);
    });

    test('a VPN that goes down resumes at once', () async {
      await connect(network: _wifiVpn);
      final socket = ws.handlers;

      report(_wifi);

      await expectResume(socket);
    });

    test('a VPN that comes up starts nothing', () async {
      await connect();
      final socket = ws.handlers;

      report(_wifiVpn);

      await expectNoReconnect(socket);
    });

    test('Wi-Fi that joins cellular, as on arriving home, starts nothing', () async {
      await connect(network: _mobile);
      final socket = ws.handlers;

      report(_mobileWifi);

      await expectNoReconnect(socket);
    });

    test('the same network reported again starts nothing', () async {
      await connect();
      final socket = ws.handlers;

      for (var i = 0; i < 4; i++) {
        report(_wifi);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }

      await expectNoReconnect(socket);
    });

    test('a lost network starts nothing, and its return resumes at once', () async {
      await connect();
      final socket = ws.handlers;

      report(_none);
      await expectNoReconnect(socket);

      // the same Wi-Fi comes back
      report(_wifi);

      await expectResume(socket);
    });

    test('a peer connection that fails before the resume of a network change starts keeps its reason', () async {
      await connect();
      final socket = ws.handlers;

      // The resume for the network change waits out its first delay, and the peer connection over
      // the network that went away fails meanwhile.
      unawaited(container.engine.handleReconnect(ClientDisconnectReason.networkChanged));
      (container.primaryTransport.pc as MockPeerConnection).connectionState =
          RTCPeerConnectionState.RTCPeerConnectionStateFailed;

      final uri = await newSocket(socket);
      expect(uri, isNotNull, reason: 'no reconnect started');
      expect(isResumeUri(uri!), isTrue);
      // not a peer connection failure, which the server takes as an ICE failure
      expect(reconnectReasonOf(uri), lk_models.ReconnectReason.RR_SIGNAL_DISCONNECTED);
    });

    test('a network change while a reconnect runs starts no second one', () async {
      await connect();
      final socket = ws.handlers;
      // the signal connection drops, and the resume dials
      ws.onDispose();
      expect(await newSocket(socket), isNotNull);
      final resumeSocket = ws.handlers;

      report(_mobile);
      await pastFirstAttempt();
      expect(identical(ws.handlers, resumeSocket), isTrue, reason: 'the network change replaced the running resume');

      await answerResume();
      expect(roomEvents.whereType<RoomAttemptReconnectEvent>().map((event) => event.attempt), [1]);
    });

    for (final (name, network) in [('a move to another network', _mobile), ('a network that joins', _wifiMobile)]) {
      test('$name while a retry waits out its delay runs the retry at once', () async {
        await connect();
        // every dial fails, so the retries back off
        ws.connectError = Exception('dial failed');
        final fourth = room.events.waitFor<RoomAttemptReconnectEvent>(
          filter: (event) => event.attempt == 4,
          duration: const Duration(seconds: 10),
        );
        ws.onDispose();

        // The fourth attempt waits 2700 ms, give or take half. Its timer started before the event
        // got here, so a retry that waited out the delay comes at least that long after it, less
        // the time the event took to arrive, which is far below the margin.
        final delay = Duration(milliseconds: (await fourth).nextRetryDelaysInMs);
        final sinceEvent = Stopwatch()..start();
        final dial = ws.dialOptions;

        report(network);

        for (var i = 0; i < 1000 && identical(ws.dialOptions, dial); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(identical(ws.dialOptions, dial), isFalse, reason: 'the retry never ran');
        expect(
          sinceEvent.elapsed,
          lessThan(delay - const Duration(milliseconds: 500)),
          reason: 'the retry waited out its delay of $delay',
        );
      });
    }

    test('a network change before the room is in a call starts nothing', () async {
      final connecting = room.connect(exampleUri, token, connectOptions: testConnectOptions());
      // the signal connection is up, the join is not answered yet
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final socket = ws.handlers;
      expect(socket, isNotNull);

      report(_wifi);
      report(_mobile);
      await pastFirstAttempt();
      expect(identical(ws.handlers, socket), isTrue, reason: 'the connect was replaced by a resume');

      await container.answerJoin();
      await connecting;
      expect(room.connectionState, ConnectionState.connected);
    });

    test('a network change after the room disconnected starts nothing', () async {
      await connect();
      await room.disconnect();
      final sockets = ws.sockets.length;

      report(_mobile);
      await pastFirstAttempt();

      expect(ws.sockets.length, sockets, reason: 'a closed room reconnected');
    });
  });
}
