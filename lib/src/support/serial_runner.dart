// Copyright 2025 LiveKit, Inc.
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

import 'dart:async';

/// Serializes async operations so concurrent calls execute sequentially.
///
/// When [run] is called while a previous operation is still in progress,
/// the new call waits for the previous one to complete before executing.
/// This prevents race conditions from concurrent calls to the same
/// async operation. Calls execute in the order they were made.
///
/// Equivalent to the Swift SDK's `SerialRunnerActor`.
class SerialRunner<T> {
  Future<void>? _pending;

  /// Whether an operation is currently in progress.
  bool get isRunning => _pending != null;

  /// Runs [block] after any pending operation completes.
  ///
  /// If no operation is pending, [block] executes immediately.
  /// If an operation is pending, waits for it to finish first.
  /// Errors from [block] propagate to the caller only, not to
  /// subsequent waiters.
  Future<T> run(Future<T> Function() block) async {
    // Each call waits for the one before it. Were they all to wait for the running one, a call made as that one
    // ends could go ahead of them.
    final previous = _pending;
    final completer = Completer<void>();
    final own = _pending = completer.future;
    try {
      if (previous != null) await previous;
      return await block();
    } finally {
      completer.complete();
      if (identical(_pending, own)) _pending = null;
    }
  }
}
