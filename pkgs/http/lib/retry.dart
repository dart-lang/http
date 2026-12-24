// Copyright (c) 2017, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:math' as math;

import 'package:async/async.dart';

import 'http.dart';

/// An HTTP client wrapper that automatically retries failing requests.
///
/// NOTE: [RetryClient] makes a copy of the request data in order to support
/// resending it. This can cause a lot of memory usage when sending a large
/// [StreamedRequest].
final class RetryClient extends BaseClient {
  /// The wrapped client.
  final Client _inner;

  /// The number of times a request should be retried.
  final int _retries;

  /// The callback that determines whether a request should be retried.
  final FutureOr<bool> Function(BaseResponse) _when;

  /// The callback that determines whether a request when an error is thrown.
  final FutureOr<bool> Function(Object, StackTrace) _whenError;

  /// The callback that determines how long to wait before retrying a request.
  final Duration Function(int) _delay;

  /// The callback that determines how long to wait before retrying a request,
  /// given the response and the retry count. When non-null and returning
  /// non-null, overrides [_delay].
  final Duration? Function(BaseResponse, int)? _retryDelay;

  /// The callback to call to indicate that a request is being retried.
  final FutureOr<void> Function(BaseRequest, BaseResponse?, int)? _onRetry;

  /// Creates a client wrapping [_inner] that retries HTTP requests.
  ///
  /// This retries a failing request [retries] times (3 by default). Note that
  /// `n` retries means that the request will be sent at most `n + 1` times.
  ///
  /// By default, this retries requests whose responses have status code 503
  /// Temporary Failure. If [when] is passed, it retries any request for whose
  /// response [when] returns `true`. If [whenError] is passed, it also retries
  /// any request that throws an error for which [whenError] returns `true`.
  ///
  /// If [when] reads the response body (via
  /// `(response as StreamedResponse).stream`), it is responsible for draining
  /// or cancelling the stream. A body can only be read once, so if [when]
  /// returns `false`, reading the returned response's body (including through
  /// [RetryClient.get], [RetryClient.post], etc.) will throw a [StateError].
  ///
  /// By default, this waits 500ms between the original request and the first
  /// retry, then increases the delay by 1.5x for each subsequent retry. If
  /// [delay] is passed, it's used to determine the time to wait before the
  /// given (zero-based) retry.
  ///
  /// If [retryDelay] is provided, it is called with the response and the
  /// zero-based retry count immediately before the delay is applied. A
  /// non-null [Duration] returned by [retryDelay] is used as the wait time for
  /// that attempt. If [retryDelay] returns `null`, the [delay] callback is used
  /// instead. The [retryDelay] callback is not called when a request is retried
  /// after an error for which [whenError] returned `true`; the [delay] callback
  /// is used in that case.
  ///
  /// For example, pass a [retryDelay] callback to honor a `Retry-After` header:
  ///
  /// ```dart
  /// final client = RetryClient(
  ///   Client(),
  ///   retryDelay: (response, retryCount) {
  ///     final retryAfter = response.headers['retry-after'];
  ///     if (retryAfter != null) {
  ///       final seconds = int.tryParse(retryAfter);
  ///       if (seconds != null) return Duration(seconds: seconds);
  ///     }
  ///     return null; // Fall back to exponential backoff.
  ///   },
  /// );
  /// ```
  ///
  /// If [onRetry] is passed, it's called immediately before each retry so that
  /// the client has a chance to perform side effects like logging. The
  /// `response` parameter will be null if the request was retried due to an
  /// error for which [whenError] returned `true`.
  ///
  /// If the inner client supports aborting requests, then this client will
  /// forward any [RequestAbortedException]s thrown. A request will not be
  /// retried if it is aborted (even if the inner client does not support
  /// aborting requests).
  RetryClient(
    this._inner, {
    int retries = 3,
    FutureOr<bool> Function(BaseResponse) when = _defaultWhen,
    FutureOr<bool> Function(Object, StackTrace) whenError = _defaultWhenError,
    Duration Function(int retryCount) delay = _defaultDelay,
    Duration? Function(BaseResponse response, int retryCount)? retryDelay,
    FutureOr<void> Function(BaseRequest, BaseResponse?, int retryCount)?
        onRetry,
  })  : _retries = retries,
        _when = when,
        _whenError = whenError,
        _delay = delay,
        _retryDelay = retryDelay,
        _onRetry = onRetry {
    RangeError.checkNotNegative(_retries, 'retries');
  }

  /// Like [RetryClient.new], but with a pre-computed list of [delays]
  /// between each retry.
  ///
  /// This will retry a request at most `delays.length` times, using each delay
  /// in order. It will wait for `delays[0]` after the initial request,
  /// `delays[1]` after the first retry, and so on. If [retryDelay] is provided
  /// it is called with the response and the zero-based retry count. If it
  /// returns a non-null [Duration], that duration is used instead of the
  /// corresponding delay. If it returns `null`, the scheduled delay is used.
  /// It is not called when a request is retried after an error for which
  /// [whenError] returned `true`; the scheduled delay is used in that case.
  RetryClient.withDelays(
    Client inner,
    Iterable<Duration> delays, {
    FutureOr<bool> Function(BaseResponse) when = _defaultWhen,
    FutureOr<bool> Function(Object, StackTrace) whenError = _defaultWhenError,
    Duration? Function(BaseResponse response, int retryCount)? retryDelay,
    FutureOr<void> Function(BaseRequest, BaseResponse?, int retryCount)?
        onRetry,
  }) : this._withDelays(
          inner,
          delays.toList(),
          when: when,
          whenError: whenError,
          retryDelay: retryDelay,
          onRetry: onRetry,
        );

  RetryClient._withDelays(
    Client inner,
    List<Duration> delays, {
    required FutureOr<bool> Function(BaseResponse) when,
    required FutureOr<bool> Function(Object, StackTrace) whenError,
    Duration? Function(BaseResponse response, int retryCount)? retryDelay,
    required FutureOr<void> Function(BaseRequest, BaseResponse?, int)? onRetry,
  }) : this(
          inner,
          retries: delays.length,
          delay: (retryCount) => delays[retryCount],
          retryDelay: retryDelay,
          when: when,
          whenError: whenError,
          onRetry: onRetry,
        );

  @override
  Future<StreamedResponse> send(BaseRequest request) async {
    final splitter = StreamSplitter(request.finalize());

    var aborted = false;
    void Function()? endPause;
    if (request case Abortable(:final abortTrigger?)) {
      unawaited(abortTrigger.whenComplete(() {
        aborted = true;
        endPause?.call();
      }));
    }

    var i = 0;
    for (;;) {
      StreamedResponse? response;
      try {
        // If the inner client doesn't support abortable, we still try to avoid
        // re-requests when aborted
        if (aborted) throw RequestAbortedException(request.url);

        response = await _inner.send(_copyRequest(request, splitter.split()));
      } on RequestAbortedException {
        rethrow;
      } catch (error, stackTrace) {
        if (i == _retries || !await _whenError(error, stackTrace)) rethrow;
      }

      if (response != null) {
        if (i == _retries || !await _when(response)) return response;

        // Make sure the response stream is listened to so that we don't leave
        // dangling connections.
        try {
          unawaited(response.stream.listen((_) {}).cancel().catchError((_) {}));
          // ignore: avoid_catching_errors
        } on StateError {
          // `when` already listened to the response stream. A
          // single-subscription stream can't be asked whether it has a
          // listener, so the error from `listen` is the only signal.
        }
      }

      final retryDelay = switch ((response, _retryDelay)) {
        (final response?, final retryDelay?) => retryDelay.call(response, i),
        (_, _) => null,
      };
      final pauseDuration = retryDelay ?? _delay(i);
      if (!aborted) {
        final pause = Completer<void>();
        final timer = Timer(pauseDuration, pause.complete);
        endPause = () {
          timer.cancel();
          if (!pause.isCompleted) pause.complete();
        };
        await pause.future;
      }
      if (aborted) throw RequestAbortedException(request.url);

      await _onRetry?.call(request, response, i);
      i++;
    }
  }

  /// Returns a copy of [original] with the given [body].
  StreamedRequest _copyRequest(BaseRequest original, Stream<List<int>> body) {
    final StreamedRequest request;
    if (original case Abortable(:final abortTrigger?)) {
      request = AbortableStreamedRequest(
        original.method,
        original.url,
        abortTrigger: abortTrigger,
      );
    } else {
      request = StreamedRequest(original.method, original.url);
    }

    request
      ..contentLength = original.contentLength
      ..followRedirects = original.followRedirects
      ..headers.addAll(original.headers)
      ..maxRedirects = original.maxRedirects
      ..persistentConnection = original.persistentConnection;

    body.listen(request.sink.add,
        onError: request.sink.addError,
        onDone: request.sink.close,
        cancelOnError: true);

    return request;
  }

  @override
  void close() => _inner.close();
}

bool _defaultWhen(BaseResponse response) => response.statusCode == 503;

bool _defaultWhenError(Object error, StackTrace stackTrace) => false;

Duration _defaultDelay(int retryCount) =>
    const Duration(milliseconds: 500) * math.pow(1.5, retryCount);
