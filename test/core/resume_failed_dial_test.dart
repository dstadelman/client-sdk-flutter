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

// A resume whose dial reaches no server leaves the session as it was, still there to resume. This happens when a phone
// loses its network: the first dial fails at once, before the platform reports the loss. A full reconnect would replace
// the peer connection and publish every track again for nothing. When the dials keep failing it comes after all, since
// only a full reconnect asks for another region.

@Timeout(Duration(seconds: 20))
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/support/websocket.dart';
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late E2EContainer container;
  late MockWebSocketConnector ws;
  late List<WebSocketEventHandlers?> dials;
  late List<bool> resumes;

  setUp(() async {
    resetMockDataChannels();
    container = E2EContainer();
    ws = container.wsConnector;
    await container.connectRoom();
    dials = [];
    resumes = [];
  });

  tearDown(() async {
    await container.dispose();
  });

  // Notes each new dial, and whether it resumes, until [count] were made.
  Future<void> awaitDials(int count) async {
    for (var i = 0; i < 1500 && dials.length < count; i++) {
      final dial = ws.dialOptions;
      if (!identical(dial, dials.lastOrNull) && !identical(dial, ws.sockets.first.handlers)) {
        dials.add(dial);
        resumes.add(isResumeUri(ws.uri!));
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(dials.length, count, reason: 'the SDK stopped dialing');
  }

  test('a resume whose dial fails resumes again', () async {
    ws
      ..connectError = const WebSocketException('Network is unreachable')
      ..connectErrorOnce = true;
    ws.onDispose();
    await awaitDials(2);

    expect(resumes, [true, true]);
  });

  test('a third failed dial in a row makes it a full reconnect', () async {
    ws.connectError = const WebSocketException('Network is unreachable');
    ws.onDispose();
    await awaitDials(4);

    expect(resumes, [true, true, true, false]);
  });

  // It reached a server, and that one doesn't take the session.
  test('a refused resume makes the next attempt a full reconnect', () async {
    ws
      ..connectError = const WebSocketException('Failed to connect', null, 404)
      ..connectErrorOnce = true;
    ws.onDispose();
    await awaitDials(2);

    expect(resumes, [true, false]);
  });

  test('a peer connection that does not come back still makes the next attempt a full reconnect', () async {
    container.engine.setFullReconnectOnNext(false);
    ws
      ..connectError = MediaConnectException('ICE did not connect')
      ..connectErrorOnce = true;
    ws.onDispose();
    await awaitDials(2);

    expect(resumes, [true, false]);
  });
}
