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

import 'package:meta/meta.dart';

/// The kind of an Android audio output device.
///
/// Experimental: this API may change in a future release.
@experimental
enum AudioOutputDeviceType {
  /// The built-in loudspeaker.
  speaker,

  /// The phone's earpiece (receiver). Not on tablets.
  earpiece,

  /// A headset or headphones on the jack or USB.
  wiredHeadset,

  /// A Bluetooth headset, earbuds or car kit.
  bluetooth,

  /// A device this version of the SDK does not know.
  unknown,
}

/// An audio output device LiveKit can route a call's audio to, on Android.
///
/// Listed by `AudioManager.audioOutputDevices` while LiveKit's Android audio
/// session is active, and selected with `AudioManager.selectAudioOutputDevice`.
///
/// Experimental: this API may change in a future release.
@experimental
class AudioOutputDevice {
  const AudioOutputDevice({
    required this.type,
    required this.name,
    this.isSelected = false,
  });

  /// Reads one device as the native side sends it. Null when the entry is
  /// not a device.
  @internal
  static AudioOutputDevice? fromMap(Object? map) {
    if (map is! Map) return null;
    final type = map['type'];
    final name = map['name'];
    if (type is! String || name is! String) return null;
    return AudioOutputDevice(
      type: AudioOutputDeviceType.values.firstWhere(
        (value) => value.name == type,
        orElse: () => AudioOutputDeviceType.unknown,
      ),
      name: name,
      isSelected: map['selected'] == true,
    );
  }

  final AudioOutputDeviceType type;

  /// The device's name as Android gives it, such as a Bluetooth headset's
  /// own name.
  final String name;

  /// Whether the call's audio plays on this device now.
  final bool isSelected;

  @override
  bool operator ==(Object other) =>
      other is AudioOutputDevice && other.type == type && other.name == name && other.isSelected == isSelected;

  @override
  int get hashCode => Object.hash(type, name, isSelected);

  @override
  String toString() => 'AudioOutputDevice(type: ${type.name}, name: $name, isSelected: $isSelected)';
}
