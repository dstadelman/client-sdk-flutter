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

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/src/audio/audio_manager.dart';
import 'package:livekit_client/src/support/native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => AudioManager.instance.resetForTest());

  // Delivers a call from the native side, as the platform channel does.
  Future<void> fromNative(String method, Object? arguments) async {
    // Touch the channel so its handler is registered.
    Native.channel;
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      'livekit_client',
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, arguments)),
      (_) {},
    );
  }

  group('AudioOutputDevice.fromMap', () {
    test('reads each known type', () {
      for (final type in ['speaker', 'earpiece', 'wiredHeadset', 'bluetooth']) {
        final device = AudioOutputDevice.fromMap({'type': type, 'name': 'Some device', 'selected': true});
        expect(device?.type.name, type);
        expect(device?.name, 'Some device');
        expect(device?.isSelected, isTrue);
      }
    });

    test('an unknown type is unknown, and selected defaults to false', () {
      final device = AudioOutputDevice.fromMap({'type': 'hearingAid', 'name': 'Aid'});
      expect(device, const AudioOutputDevice(type: AudioOutputDeviceType.unknown, name: 'Aid'));
    });

    test('an entry without a type or a name is not a device', () {
      expect(AudioOutputDevice.fromMap({'name': 'Speakerphone'}), isNull);
      expect(AudioOutputDevice.fromMap({'type': 'speaker'}), isNull);
      expect(AudioOutputDevice.fromMap('speaker'), isNull);
      expect(AudioOutputDevice.fromMap(null), isNull);
    });
  });

  group('onAndroidAudioOutputDevices', () {
    test('updates the list and the stream, skipping entries that are not devices', () async {
      final seen = <List<AudioOutputDevice>>[];
      final subscription = AudioManager.instance.audioOutputDevicesStream.listen(seen.add);
      addTearDown(subscription.cancel);

      await fromNative('onAndroidAudioOutputDevices', [
        {'type': 'bluetooth', 'name': 'Headset', 'selected': true},
        {'type': 'speaker', 'name': 'Speakerphone', 'selected': false},
        'not a device',
      ]);
      await pumpEventQueue();

      const expected = [
        AudioOutputDevice(type: AudioOutputDeviceType.bluetooth, name: 'Headset', isSelected: true),
        AudioOutputDevice(type: AudioOutputDeviceType.speaker, name: 'Speakerphone'),
      ];
      expect(AudioManager.instance.audioOutputDevices, expected);
      expect(seen, [expected]);
      expect(() => AudioManager.instance.audioOutputDevices.add(expected.first), throwsUnsupportedError);
    });

    test('an empty list (the session stopped) clears the devices', () async {
      await fromNative('onAndroidAudioOutputDevices', [
        {'type': 'speaker', 'name': 'Speakerphone', 'selected': true},
      ]);
      await fromNative('onAndroidAudioOutputDevices', <Object?>[]);
      expect(AudioManager.instance.audioOutputDevices, isEmpty);
    });
  });

  test('selectAndroidAudioOutputDevice sends the type and the name', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      Native.channel,
      (call) async {
        calls.add(call);
        return null;
      },
    );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        Native.channel,
        null,
      ),
    );

    await Native.selectAndroidAudioOutputDevice(type: 'bluetooth', name: 'Headset');

    expect(calls.single.method, 'selectAndroidAudioOutputDevice');
    expect(calls.single.arguments, {'type': 'bluetooth', 'name': 'Headset'});
  });

  test('selectAudioOutputDevice does nothing off Android', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      Native.channel,
      (call) async {
        calls.add(call);
        return null;
      },
    );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        Native.channel,
        null,
      ),
    );

    await AudioManager.instance.selectAudioOutputDevice(
      const AudioOutputDevice(type: AudioOutputDeviceType.speaker, name: 'Speakerphone'),
    );

    expect(calls, isEmpty);
  });
}
