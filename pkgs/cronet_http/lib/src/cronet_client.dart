// Copyright (c) 2022, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart';
import 'package:http_profile/http_profile.dart';
import 'package:jni/jni.dart';
import 'package:jni_flutter/jni_flutter.dart';

import 'jni/jni_bindings.dart' as jb;

final _digitRegex = RegExp(r'^\d+$');

/// The size of the Cronet read buffer.
///
/// A 10 MB download took (measured on an M4 Mac running the Android emulator):
///
/// 10 KiB:    190.0 ms
/// 64 KiB:     33.9 ms
/// 128 KiB:    20.4 ms
/// 256 KiB:    14.4 ms
/// 512 KiB:    10.1 ms
/// 1 MiB:       7.9 ms
const _bufferSize = 256 * 1024;

/// A [ClientException] generated from a Java [`CronetException`][1].
///
/// [1]: https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/CronetException.html
class CronetException extends ClientException {
  CronetException(super.message, Uri super.uri);

  @override
  String toString() => 'CronetClientException: $message, uri=$uri';
}

/// A [ClientException] generated from a Java [`CallbackException`][1].
///
/// [1]: https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/CallbackException.html
class CallbackException extends CronetException {
  CallbackException._(super.message, super.uri);

  @override
  String toString() => 'CallbackException: $message, uri=$uri';
}

/// A [ClientException] generated from a Java [`NetworkException`][1].
///
/// [1]: https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/NetworkException.html
class NetworkException extends CronetException {
  /// The Cronet internal error code.
  ///
  /// This may provide more specific error diagnosis than [errorCode].
  ///
  /// The list of possible value is contained in [net_error_list.h][1].
  ///
  /// [1]: https://chromium.googlesource.com/chromium/src/+/main/net/base/net_error_list.h
  final int cronetInternalErrorCode;

  /// The error code associated with the failure, which is one of the `ERROR_*`
  /// constants defined in [`NetworkException`][1].
  ///
  /// For example, a value of `6` corresponds to `ERROR_CONNECTION_TIMED_OUT`.
  ///
  /// [1]: https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/NetworkException.html#constants
  final int errorCode;

  /// Whether retrying this request right away might succeed.
  ///
  /// For example, this is `true` when [errorCode] is `ERROR_NETWORK_CHANGED`
  /// because trying the request might succeed using the new network
  /// configuration.
  final bool immediatelyRetryable;

  NetworkException._(
    super.message,
    super.uri, {
    required this.cronetInternalErrorCode,
    required this.errorCode,
    required this.immediatelyRetryable,
  });

  @override
  String toString() =>
      'NetworkClientException: $message, uri=$uri, '
      'errorCode=$errorCode, cronetInternalErrorCode=$cronetInternalErrorCode, '
      'immediatelyRetryable=$immediatelyRetryable';
}

/// A [ClientException] generated from a Java [`QuicException`][1].
///
/// [1]: https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/QuicException.html
class QuicException extends NetworkException {
  /// The QUIC error code, which is a value from [`QuicErrorCode`][1].
  ///
  /// [1]: https://source.chromium.org/chromium/chromium/src/+/main:net/third_party/quiche/src/quiche/quic/core/quic_error_codes.h
  final int quicDetailedErrorCode;

  QuicException._(
    super.message,
    super.uri, {
    required this.quicDetailedErrorCode,
    required super.errorCode,
    required super.cronetInternalErrorCode,
    required super.immediatelyRetryable,
  }) : super._();

  @override
  String toString() =>
      'QuicException: $message, uri=$uri, '
      'errorCode=$errorCode, cronetInternalErrorCode=$cronetInternalErrorCode, '
      'immediatelyRetryable=$immediatelyRetryable, '
      'quicDetailedErrorCode=$quicDetailedErrorCode';
}

ClientException _convertCronetException(jb.CronetException? e, Uri uri) {
  if (e == null) {
    return CronetException('unknown exception', uri);
  }
  final message =
      e.message?.toDartString(releaseOriginal: true) ?? 'unknown exception';

  if (e.isA(jb.QuicException.type)) {
    return e
        .as(jb.QuicException.type, releaseOriginal: true)
        .use(
          (quicException) => QuicException._(
            message,
            uri,
            quicDetailedErrorCode: quicException.quicDetailedErrorCode,
            errorCode: quicException.errorCode,
            cronetInternalErrorCode: quicException.cronetInternalErrorCode,
            immediatelyRetryable: quicException.immediatelyRetryable(),
          ),
        );
  }
  if (e.isA(jb.NetworkException.type)) {
    return e
        .as(jb.NetworkException.type, releaseOriginal: true)
        .use(
          (networkException) => NetworkException._(
            message,
            uri,
            cronetInternalErrorCode: networkException.cronetInternalErrorCode,
            errorCode: networkException.errorCode,
            immediatelyRetryable: networkException.immediatelyRetryable(),
          ),
        );
  }

  if (e.isA(jb.CallbackException.type)) {
    return CallbackException._(message, uri);
  }

  return CronetException(message, uri);
}

/// This class can be removed when `package:http` v2 is released.
class _StreamedResponseWithUrl extends StreamedResponse
    implements BaseResponseWithUrl {
  @override
  final Uri url;

  _StreamedResponseWithUrl(
    super.stream,
    super.statusCode, {
    required this.url,
    super.contentLength,
    super.request,
    super.headers,
    super.isRedirect,
    super.reasonPhrase,
  });
}

/// An HTTP response from the Cronet network stack.
///
/// The response body is received asynchronously after the headers have been
/// received.
class CronetStreamedResponse extends _StreamedResponseWithUrl {
  /// The protocol (for example `'quic/1+spdy/3'`) negotiated with the server.
  ///
  /// It will be the empty string or `'unknown'` if no protocol was negotiated,
  /// the protocol is not known, or when using plain HTTP or HTTPS.
  final String negotiatedProtocol;

  /// The minimum count of bytes received from the network to process this
  /// request.
  ///
  /// This count may ignore certain overheads (for example IP and TCP/UDP
  /// framing, SSL handshake and framing, proxy handling). This count is taken
  /// prior to decompression (for example GZIP) and includes headers and data
  /// from all redirects. This value may change as more response data is
  /// received from the network.
  final int receivedByteCount;

  /// Whether the response came from the cache.
  ///
  /// Is `true` for requests that were revalidated over the network before being
  /// retrieved from the cache
  final bool wasCached;

  CronetStreamedResponse._(
    super.stream,
    super.statusCode, {
    required this.negotiatedProtocol,
    required this.receivedByteCount,
    required this.wasCached,
    required super.url,
    super.contentLength,
    super.request,
    super.headers,
    super.isRedirect,
    super.reasonPhrase,
  });
}

/// The type of caching to use when making HTTP requests.
enum CacheMode { disabled, memory, diskNoHttp, disk }

/// A set of public key pins for a host, used by [CronetEngine.build].
///
/// A connection to [host] is only allowed if at least one certificate in its
/// verified chain has a Subject Public Key Info whose SHA-256 hash is in
/// [pinsSha256].
///
/// See [`CronetEngine.Builder.addPublicKeyPins`][1].
///
/// [1]: https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/CronetEngine.Builder#addPublicKeyPins(java.lang.String,java.util.Set%3Cbyte[]%3E,boolean,java.util.Date)
class PublicKeyPins {
  /// The host that the pins apply to, e.g. `'example.com'`.
  final String host;

  /// The SHA-256 hashes of the accepted Subject Public Key Infos.
  ///
  /// Each hash must be exactly 32 bytes long. Include at least one backup pin
  /// so that a key rotation does not lock the app out of [host].
  final List<Uint8List> pinsSha256;

  /// Whether the pins also apply to all subdomains of [host].
  final bool includeSubdomains;

  /// When the pins expire. After this time, the pins are no longer enforced.
  final DateTime expirationDate;

  const PublicKeyPins({
    required this.host,
    required this.pinsSha256,
    this.includeSubdomains = false,
    required this.expirationDate,
  });
}

/// The `java.util.Date` class, used for the pins' expiration date.
///
/// `java.util.Date` is only a stub in the generated bindings, so it is
/// constructed through its `Date(long)` constructor directly.
final _dateClass = JClass.forName('java/util/Date');
final _dateFromMillis = _dateClass.constructorId('(J)V');

/// Creates a `java.util.Date` for [dateTime].
///
/// The returned object must be released after use.
jb.Date _javaDate(DateTime dateTime) =>
    _dateFromMillis.call<JObject>(_dateClass, [dateTime.millisecondsSinceEpoch])
        as jb.Date;

/// An environment that can be used to make HTTP requests.
class CronetEngine {
  late final jb.CronetEngine _engine;
  bool _isClosed = false;

  CronetEngine._(this._engine);

  /// Construct a new [CronetEngine] with the given configuration.
  ///
  /// [cacheMode] controls the type of caching that should be used by the
  /// engine. If [cacheMode] is not [CacheMode.disabled] then [cacheMaxSize]
  /// must be set. If [cacheMode] is [CacheMode.disk] or [CacheMode.diskNoHttp]
  /// then [storagePath] must be set.
  ///
  /// [cacheMaxSize] is the maximum amount of data that should be cached, in
  /// bytes.
  ///
  /// [enableBrotli] controls whether
  /// [Brotli compression](https://www.rfc-editor.org/rfc/rfc7932) can be used.
  ///
  /// [enableHttp2] controls whether the HTTP/2 protocol can be used.
  ///
  /// [enablePublicKeyPinningBypassForLocalTrustAnchors] enables or disables
  /// public key pinning bypass for local trust anchors. Disabling the bypass
  /// for local trust anchors is highly discouraged since it may prohibit the
  /// app from communicating with the pinned hosts. E.g., a user may want to
  /// send all traffic through an SSL enabled proxy by changing the device
  /// proxy settings and adding the proxy certificate to the list of local
  /// trust anchor. Cronet enables the bypass by default, so [publicKeyPins]
  /// are not enforced for connections that chain to a user-installed CA.
  ///
  /// [publicKeyPins] restricts which public keys each listed host may present.
  /// A request to a pinned host fails with a [CronetException] unless a
  /// certificate in the verified chain has a public key whose SHA-256 hash is
  /// in that host's [PublicKeyPins.pinsSha256]. Each hash must be 32 bytes, or
  /// an [ArgumentError] is thrown. Pins are not checked for connections that
  /// chain to a user-installed CA while
  /// [enablePublicKeyPinningBypassForLocalTrustAnchors] is `true` (the
  /// default), so set it to `false` when the pins must hold on devices where
  /// the user can add CAs, e.g. to block an intercepting proxy.
  ///
  /// [enableQuic] controls whether the [QUIC](https://www.chromium.org/quic/)
  /// protocol can be used.
  ///
  /// [storagePath] sets the path of an existing directory where HTTP data can
  /// be cached and where cookies can be stored. NOTE: a unique [storagePath]
  /// should be used per [CronetEngine].
  ///
  /// [userAgent] controls the `User-Agent` header.
  ///
  /// [quicHints] adds a list of hosts that support QUIC. Each hint is a tuple
  /// of (host, port, alternativePort) that indicates that the host supports
  /// QUIC. Note that [CacheMode.disk] or [CacheMode.diskNoHttp] is needed to
  /// take advantage of 0-RTT connection establishment between sessions.
  ///
  /// [useBuiltInDnsResolver] controls whether the engine uses Cronet's
  /// built-in DNS resolver instead of the system resolver. The built-in
  /// resolver is only used when QUIC is enabled, which it is by default.
  /// Setting this to `false` forces the system resolver, which can work
  /// around host resolution failures (`ERROR_HOSTNAME_NOT_RESOLVED`).
  ///
  /// [enableStaleDns] controls whether the engine may use stale (expired)
  /// entries from its host cache while a new DNS resolution is performed in
  /// the background.
  ///
  /// [persistHostCache] controls whether the engine's host cache is
  /// persisted to disk so that a freshly created engine (for example in a
  /// newly spawned isolate) can resolve recently used hosts without a live
  /// DNS query. Requires [storagePath] to be set.
  ///
  /// [persistHostCachePeriod] sets how often the host cache is written to
  /// disk when [persistHostCache] is `true`.
  ///
  /// [useStaleOnNameNotResolved] lets a request fall back to an expired host
  /// cache entry when a fresh DNS lookup fails to resolve the host, instead
  /// of failing the request with `ERROR_HOSTNAME_NOT_RESOLVED`. Only takes
  /// effect when [enableStaleDns] is `true`.
  ///
  /// [allowCrossNetworkUsage] lets a stale host cache entry resolved on a
  /// different network (e.g. Wi-Fi) be used after the device switches
  /// networks (e.g. to cellular). Only takes effect when [enableStaleDns] is
  /// `true`.
  ///
  /// [maxStaleDnsExpiredDelay] sets the maximum time a host cache entry may
  /// have been expired for and still be eligible for stale-DNS use. Only
  /// takes effect when [enableStaleDns] is `true`.
  ///
  /// See [DnsOptions](https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/DnsOptions)
  /// for details on the DNS configuration options.
  static CronetEngine build({
    CacheMode? cacheMode,
    int? cacheMaxSize,
    bool? enableBrotli,
    bool? enableHttp2,
    bool? enablePublicKeyPinningBypassForLocalTrustAnchors,
    bool? enableQuic,
    String? storagePath,
    String? userAgent,
    List<(String, int, int)>? quicHints,
    bool? useBuiltInDnsResolver,
    bool? enableStaleDns,
    bool? persistHostCache,
    Duration? persistHostCachePeriod,
    bool? useStaleOnNameNotResolved,
    bool? allowCrossNetworkUsage,
    Duration? maxStaleDnsExpiredDelay,
    List<PublicKeyPins>? publicKeyPins,
  }) {
    if (publicKeyPins != null) {
      for (final pins in publicKeyPins) {
        for (final pin in pins.pinsSha256) {
          if (pin.length != 32) {
            throw ArgumentError.value(
              pin,
              'publicKeyPins',
              'each pin for ${pins.host} must be a 32 byte SHA-256 hash, '
                  'got ${pin.length} bytes',
            );
          }
        }
      }
    }
    try {
      return using((arena) {
        final builder = jb.CronetEngine$Builder(
          (androidApplicationContext as jb.Context)..releasedBy(arena),
        )..releasedBy(arena);

        if (storagePath != null) {
          builder
              .setStoragePath(storagePath.toJString()..releasedBy(arena))
              ?.release();
        }

        if (cacheMode == CacheMode.disabled) {
          builder
              .enableHttpCache(0, 0)
              ?.release(); // HTTP_CACHE_DISABLED, 0 bytes
        } else if (cacheMode != null && cacheMaxSize != null) {
          builder.enableHttpCache(cacheMode.index, cacheMaxSize)?.release();
        }

        if (enableBrotli != null) {
          builder.enableBrotli(enableBrotli)?.release();
        }

        if (enableHttp2 != null) {
          builder.enableHttp2(enableHttp2)?.release();
        }

        if (enablePublicKeyPinningBypassForLocalTrustAnchors != null) {
          builder
              .enablePublicKeyPinningBypassForLocalTrustAnchors(
                enablePublicKeyPinningBypassForLocalTrustAnchors,
              )
              ?.release();
        }

        if (enableQuic != null) {
          builder.enableQuic(enableQuic)?.release();
        }

        if (publicKeyPins != null) {
          for (final pins in publicKeyPins) {
            final pinsSha256 =
                pins.pinsSha256
                    .map((pin) => JByteArray.of(pin)..releasedBy(arena))
                    .toJSet()
                  ..releasedBy(arena);
            final expirationDate = _javaDate(pins.expirationDate)
              ..releasedBy(arena);
            builder
                .addPublicKeyPins(
                  pins.host.toJString()..releasedBy(arena),
                  pinsSha256,
                  pins.includeSubdomains,
                  expirationDate,
                )
                ?.release();
          }
        }

        if (userAgent != null) {
          builder
              .setUserAgent(userAgent.toJString()..releasedBy(arena))
              ?.release();
        }

        if (quicHints != null) {
          for (final (host, port, alternativePort) in quicHints) {
            builder
                .addQuicHint(
                  host.toJString()..releasedBy(arena),
                  port,
                  alternativePort,
                )
                ?.release();
          }
        }

        if (useBuiltInDnsResolver != null ||
            enableStaleDns != null ||
            persistHostCache != null ||
            persistHostCachePeriod != null ||
            useStaleOnNameNotResolved != null ||
            allowCrossNetworkUsage != null ||
            maxStaleDnsExpiredDelay != null) {
          if (jb.DnsOptions.builder() case final dnsOptionsBuilder?) {
            dnsOptionsBuilder.releasedBy(arena);
            if (useBuiltInDnsResolver != null) {
              dnsOptionsBuilder
                  .useBuiltInDnsResolver(useBuiltInDnsResolver)
                  ?.release();
            }
            if (enableStaleDns != null) {
              dnsOptionsBuilder.enableStaleDns(enableStaleDns)?.release();
            }
            if (persistHostCache != null) {
              dnsOptionsBuilder.persistHostCache(persistHostCache)?.release();
            }
            if (persistHostCachePeriod != null) {
              dnsOptionsBuilder
                  .setPersistHostCachePeriodMillis(
                    persistHostCachePeriod.inMilliseconds,
                  )
                  ?.release();
            }
            if (useStaleOnNameNotResolved != null ||
                allowCrossNetworkUsage != null ||
                maxStaleDnsExpiredDelay != null) {
              if (jb.DnsOptions$StaleDnsOptions.builder()
                  case final staleDnsOptionsBuilder?) {
                staleDnsOptionsBuilder.releasedBy(arena);
                if (useStaleOnNameNotResolved != null) {
                  staleDnsOptionsBuilder
                      .useStaleOnNameNotResolved(useStaleOnNameNotResolved)
                      ?.release();
                }
                if (allowCrossNetworkUsage != null) {
                  staleDnsOptionsBuilder
                      .allowCrossNetworkUsage(allowCrossNetworkUsage)
                      ?.release();
                }
                if (maxStaleDnsExpiredDelay != null) {
                  staleDnsOptionsBuilder
                      .setMaxExpiredDelayMillis(
                        maxStaleDnsExpiredDelay.inMilliseconds,
                      )
                      ?.release();
                }
                if (staleDnsOptionsBuilder.build()
                    case final staleDnsOptions?) {
                  staleDnsOptions.releasedBy(arena);
                  dnsOptionsBuilder
                      .setStaleDnsOptions(staleDnsOptions)
                      ?.release();
                }
              }
            }
            if (dnsOptionsBuilder.build() case final dnsOptions?) {
              dnsOptions.releasedBy(arena);
              builder.setDnsOptions(dnsOptions)?.release();
            }
          }
        }

        return CronetEngine._(builder.build()!);
      });
    } on JThrowable catch (e) {
      // TODO: Decode this exception in a better way when
      // https://github.com/dart-lang/jnigen/issues/239 is fixed.
      if (e.message.contains('java.lang.IllegalArgumentException:')) {
        final message = e.message
            .split('java.lang.IllegalArgumentException:')
            .last;
        e.release();
        throw ArgumentError(message);
      }
      rethrow;
    }
  }

  void close() {
    if (!_isClosed) {
      _engine
        ..shutdown()
        ..release();
    }
    _isClosed = true;
  }

  /// Starts NetLog logging to a file.
  ///
  /// The NetLog is meant for debugging and will contain events emitted by
  /// all live CronetEngines.
  ///
  /// NetLog can files can be viewed at https://netlog-viewer.appspot.com/
  ///
  /// If [logAll] is `false` then only basic event information will be logged.
  /// If it is `true`, then user cookies, credentials and all transferred bytes
  /// will appear in the log.
  ///
  /// > [!CAUTION]
  /// > Setting [logAll] to `true` presents a privacy risk, since it exposes the
  /// > user's credentials, and should only be used with the user's consent and
  /// > in situations where the log won't be public.
  void startNetLogToFile(String fileName, bool logAll) {
    using((arena) {
      _engine.startNetLogToFile(
        fileName.toJString()..releasedBy(arena),
        logAll,
      );
    });
  }

  /// Stops NetLog logging and flushes the data to disk.
  ///
  /// This method does nothing if NetLog was not started.
  void stopNetLog() {
    _engine.stopNetLog();
  }
}

/// Headers that should be removed on cross-origin redirect.
///
/// See [RFC 9110, 15.4](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.4-6.3)
const _sensitiveRedirectHeaders = {
  'authorization',
  'cookie',
  'cookie2',
  'host',
  'proxy-authorization',
};

/// Headers related to the request body that should be removed when a redirect
/// removes the request body.
///
/// See [RFC 9110, 15.4](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.4-6.5)
const _requestBodyHeaders = {
  'content-encoding',
  'content-language',
  'content-length',
  'content-location',
  'content-type',
};

/// Whether [toUrl] (resolved relative to [fromUrl]) has the same origin as
/// [fromUrl].
///
/// See [RFC 9110, 4.3.1](https://www.rfc-editor.org/rfc/rfc9110.html#section-4.3.1)
/// See [RFC 6454, 4–5](https://www.rfc-editor.org/rfc/rfc6454.html#section-4)
bool _isSameOrigin(String fromUrl, String toUrl) {
  final from = Uri.tryParse(fromUrl);
  final to = Uri.tryParse(toUrl);
  if (from == null || to == null) return false;
  final resolvedTo = to.hasScheme ? to : from.resolveUri(to);
  if (from.host.isEmpty || resolvedTo.host.isEmpty) return false;
  return from.scheme == resolvedTo.scheme &&
      from.host == resolvedTo.host &&
      from.port == resolvedTo.port;
}

/// Owns the [jb.UrlRequest] global reference created in [CronetClient.send] so
/// it can be cancelled or released from `abortTrigger`,
/// `StreamController.onCancel`, or Cronet callbacks without double-releasing
/// or capturing [CronetClient.send]'s local variables in a closure context.
final class _ActiveUrlRequest {
  jb.UrlRequest? _request;
  bool _isAborted = false;

  bool get isAborted => _isAborted;

  void attach(jb.UrlRequest request) {
    assert(_request == null);
    _request = request;
  }

  void replace(jb.UrlRequest nextRequest) {
    final previous = _request;
    _request = nextRequest;
    if (previous == null) return;
    try {
      previous.cancel();
    } finally {
      previous.release();
    }
  }

  void abort() {
    _isAborted = true;
    cancelAndRelease();
  }

  void release() {
    final request = _request;
    if (request == null) return;
    _request = null;
    request.release();
  }

  void cancelAndRelease() {
    final request = _request;
    if (request == null) return;
    _request = null;
    try {
      request.cancel();
    } finally {
      request.release();
    }
  }
}

/// State related to the current request.
///
/// Cronet does not strip sensitive headers when redirecting cross origins.
///
/// When a request is redirected, we cancel the original request and start a new
/// one (removing sensitive headers on cross-origin redirects) instead of
/// calling `followRedirect()`.
///
/// This class acts as a container for request data that must be preserved in
/// order to construct redirect requests (e.g. `redirectHeaders`) and the final
/// response (e.g. `numRedirects`).
final class _RequestState {
  final CronetEngine engine;
  final BaseRequest request;
  final Completer<CronetStreamedResponse> responseCompleter;
  final HttpClientRequestProfile? profile;
  final _ActiveUrlRequest activeRequest;

  int numRedirects = 0;
  int priorReceivedByteCount = 0;
  String method;

  bool _done = false;
  bool get done => _done;

  /// Headers for the next request, which will be filtered to remove sensitive
  /// headers after the first cross-origin redirect.
  Map<String, String> redirectHeaders;

  /// Direct buffer backing the request body. Retained until a redirect
  /// containing a body can no longer occur.
  JByteBuffer? _redirectBody;

  JByteBuffer? get redirectBody => _redirectBody;

  _RequestState({
    required this.engine,
    required this.request,
    required this.responseCompleter,
    required this.profile,
    required this.activeRequest,
    required this._redirectBody,
  }) : method = request.method,
       redirectHeaders = Map.of(request.headers);

  void releaseBody() {
    _redirectBody?.release();
    _redirectBody = null;
  }

  void markDone() {
    _done = true;
    releaseBody();
  }
}

JByteBuffer? _createBodyBuffer(Uint8List body, Uri requestUrl) {
  if (body.isEmpty) return null;
  try {
    return body.toJByteBuffer();
  } on JThrowable catch (e) {
    // There are no unit tests for this code. You can verify this behavior
    // manually by incrementally increasing the amount of body data in
    // `CronetClient.post` until you get this exception.
    if (e.message.contains('java.lang.OutOfMemoryError:')) {
      final message = e.message;
      e.release();
      throw ClientException(
        'Not enough memory for request body: $message',
        requestUrl,
      );
    }
    rethrow;
  }
}

jb.UrlRequest _buildUrlRequest(String url, _RequestState state) =>
    using((arena) {
      final jUrl = url.toJString()..releasedBy(arena);
      final jMethod = state.method.toJString()..releasedBy(arena);
      final callbacks = _urlRequestCallbacks(state, arena)..releasedBy(arena);
      final callbackProxy = jb.UrlRequestCallbackProxy(callbacks)
        ..releasedBy(arena);
      final builder = state.engine._engine.newUrlRequestBuilder(
        jUrl,
        callbackProxy,
        CronetClient._executor as jb.Executor,
      )!..releasedBy(arena);
      builder.setHttpMethod(jMethod)?.release();

      final body = state.redirectBody;
      var requestHeaders = state.redirectHeaders;
      if (body != null &&
          !requestHeaders.keys.any((h) => h.toLowerCase() == 'content-type')) {
        // Cronet requires that requests containing upload data set a
        // 'Content-Type' header.
        requestHeaders = {
          ...requestHeaders,
          'content-type': 'application/octet-stream',
        };
      }
      requestHeaders.forEach(
        (k, v) => builder
            .addHeader(
              k.toJString()..releasedBy(arena),
              v.toJString()..releasedBy(arena),
            )
            ?.release(),
      );

      if (body != null) {
        final uploadDataProvider = jb.UploadDataProviders.create$2(body)!
          ..releasedBy(arena);
        builder
            .setUploadDataProvider(
              uploadDataProvider,
              CronetClient._executor as jb.Executor,
            )
            ?.release();
      }

      return builder.build()!;
    });

Map<String, String> _cronetToClientHeaders(
  JMap<JString?, JList<JString?>?> cronetHeaders,
) => using((arena) {
  cronetHeaders.releasedBy(arena);
  final headers = <String, String>{};
  final keys = cronetHeaders.keySet()!..releasedBy(arena);
  final iterator = keys.iterator()!..releasedBy(arena);
  while (iterator.hasNext()) {
    final key = iterator.next()!..releasedBy(arena);
    final values = cronetHeaders.get(key)!..releasedBy(arena);
    final count = values.size();
    final dartValues = [
      for (var i = 0; i < count; i++)
        values.get(i)!.toDartString(releaseOriginal: true),
    ];
    headers[key.toDartString().toLowerCase()] = dartValues.join(',');
  }
  return headers;
});

jb.UrlRequestCallbackProxy$UrlRequestCallbackInterface _urlRequestCallbacks(
  _RequestState state,
  Arena requestArena,
) {
  StreamController<List<int>>? responseStream;
  // Each call to `JByteBuffer.asUint8List` creates a new JNI global reference
  // that is only deleted when the returned `Uint8List` is garbage collected.
  // So the view is created once per response, rather than once per chunk of
  // response data, to avoid overflowing the JNI global reference table.
  Uint8List? jByteBufferView;
  // Set to `true` when this `UrlRequest` is cancelled and replaced by a fresh
  // request on a redirect so its asynchronous `onCanceled` callback does not
  // release or fail the replacement request.
  var superseded = false;

  // The order of callbacks generated by Cronet is documented here:
  // https://developer.android.com/guide/topics/connectivity/cronet/lifecycle
  final implementer = JImplementer()..releasedBy(requestArena);
  jb.UrlRequestCallbackProxy$UrlRequestCallbackInterface.implementIn(
    implementer,
    // All of the variables in the interface are non-nullable with the
    // exception of onFailed's UrlResponseInfo as specified in:
    // https://source.chromium.org/chromium/chromium/src/+/main:components/cronet/android/api/src/org/chromium/net/UrlRequest.java;l=232
    jb.$UrlRequestCallbackProxy$UrlRequestCallbackInterface(
      onResponseStarted$async: true,
      onResponseStarted: (urlRequest, responseInfo) {
        using((arena) {
          urlRequest?.releasedBy(arena);
          responseInfo?.releasedBy(arena);
          if (superseded || state.done) return;
          state.releaseBody();

          final responseHeaders = _cronetToClientHeaders(
            responseInfo!.allHeaders!,
          );
          int? contentLength;
          if (responseHeaders['content-length']
              case final contentLengthHeader?) {
            contentLength = int.tryParse(contentLengthHeader);
            if (!_digitRegex.hasMatch(contentLengthHeader) ||
                contentLength == null) {
              final error = ClientException(
                'Invalid content-length header [$contentLengthHeader].',
                state.request.url,
              );
              state.markDone();
              state.activeRequest.cancelAndRelease();
              state.responseCompleter.completeError(error);
              state.profile?.requestData.closeWithError(error.toString());
              return;
            }
          }

          responseStream = StreamController(
            onCancel: () {
              // The user did `response.stream.cancel()`. We can just pretend
              // that the response completed normally.
              if (state.done) return;
              state.markDone();
              state.activeRequest.cancelAndRelease();
              responseStream!.sink.close();
              jByteBufferView = null;
              state.profile?.responseData.close();
            },
          );
          final reasonPhrase = responseInfo.httpStatusText!.toDartString(
            releaseOriginal: true,
          );
          state.responseCompleter.complete(
            CronetStreamedResponse._(
              responseStream!.stream,
              responseInfo.httpStatusCode,
              negotiatedProtocol: responseInfo.negotiatedProtocol!.toDartString(
                releaseOriginal: true,
              ),
              receivedByteCount:
                  state.priorReceivedByteCount + responseInfo.receivedByteCount,
              wasCached: responseInfo.wasCached(),
              url: Uri.parse(
                responseInfo.url!.toDartString(releaseOriginal: true),
              ),
              contentLength: contentLength,
              reasonPhrase: reasonPhrase,
              request: state.request,
              isRedirect: false,
              headers: responseHeaders,
            ),
          );

          state.profile?.requestData.close();
          state.profile?.responseData
            ?..contentLength = contentLength
            ..headersCommaValues = responseHeaders
            ..isRedirect = false
            ..reasonPhrase = reasonPhrase
            ..startTime = DateTime.now()
            ..statusCode = responseInfo.httpStatusCode;
          final jByteBuffer = JByteBuffer.allocateDirect(_bufferSize)
            ..releasedBy(arena);
          jByteBufferView = jByteBuffer.asUint8List();
          urlRequest?.read(jByteBuffer);
        });
      },
      onRedirectReceived$async: true,
      onRedirectReceived: (urlRequest, responseInfo, newLocationUrl) {
        using((arena) {
          urlRequest?.releasedBy(arena);
          responseInfo?.releasedBy(arena);
          newLocationUrl?.releasedBy(arena);
          if (superseded || state.done || state.activeRequest.isAborted) return;

          if (!state.request.followRedirects) {
            final responseHeaders = _cronetToClientHeaders(
              responseInfo!.allHeaders!,
            );
            final reasonPhrase = responseInfo.httpStatusText!.toDartString(
              releaseOriginal: true,
            );
            state.markDone();
            state.activeRequest.cancelAndRelease();
            state.responseCompleter.complete(
              CronetStreamedResponse._(
                const Stream.empty(), // Cronet provides no body for redirects.
                responseInfo.httpStatusCode,
                negotiatedProtocol: responseInfo.negotiatedProtocol!
                    .toDartString(releaseOriginal: true),
                receivedByteCount:
                    state.priorReceivedByteCount +
                    responseInfo.receivedByteCount,
                wasCached: responseInfo.wasCached(),
                url: Uri.parse(
                  responseInfo.url!.toDartString(releaseOriginal: true),
                ),
                contentLength: 0,
                reasonPhrase: reasonPhrase,
                request: state.request,
                isRedirect: true,
                headers: responseHeaders,
              ),
            );

            state.profile?.requestData.close();
            state.profile?.responseData
              ?..headersCommaValues = responseHeaders
              ..isRedirect = true
              ..reasonPhrase = reasonPhrase
              ..startTime = DateTime.now()
              ..statusCode = responseInfo.httpStatusCode
              ..close();

            return;
          }
          ++state.numRedirects;
          if (state.numRedirects > state.request.maxRedirects) {
            final error = ClientException(
              'Redirect limit exceeded',
              state.request.url,
            );
            state.markDone();
            state.activeRequest.cancelAndRelease();
            state.responseCompleter.completeError(error);
            state.profile?.requestData.closeWithError(error.toString());
            return;
          }

          final statusCode = responseInfo!.httpStatusCode;
          final changeToGet =
              (statusCode == 303 &&
                  state.method != 'GET' &&
                  state.method != 'HEAD') ||
              ((statusCode == 301 || statusCode == 302) &&
                  state.method == 'POST');
          if (changeToGet) {
            state
              ..method = 'GET'
              ..releaseBody()
              ..redirectHeaders.removeWhere(
                (key, _) => _requestBodyHeaders.contains(key.toLowerCase()),
              );
          }

          final newLocation = newLocationUrl!.toDartString();
          final currentUrl = responseInfo.url!.toDartString(
            releaseOriginal: true,
          );
          if (!_isSameOrigin(currentUrl, newLocation)) {
            state.redirectHeaders.removeWhere(
              (key, _) => _sensitiveRedirectHeaders.contains(key.toLowerCase()),
            );
          }

          state.priorReceivedByteCount += responseInfo.receivedByteCount;

          if (state.engine._isClosed) {
            final error = ClientException(
              'HTTP request failed. CronetEngine is already closed.',
              state.request.url,
            );
            state.markDone();
            state.activeRequest.cancelAndRelease();
            state.responseCompleter.completeError(error);
            state.profile?.requestData.closeWithError(error.toString());
            return;
          }

          // Cancel this request and start a new one instead of calling
          // `followRedirect()`, because Cronet copies caller-supplied headers
          // (including sensitive ones) across redirects.
          try {
            final nextRequest = _buildUrlRequest(newLocation, state);
            superseded = true;
            state.activeRequest.replace(nextRequest);
            nextRequest.start();
          } catch (e, st) {
            final ClientException error;
            if (e is JThrowable) {
              final message = e.message;
              e.release();
              error = ClientException(message, state.request.url);
            } else if (e is ClientException) {
              error = e;
            } else {
              error = ClientException(e.toString(), state.request.url);
            }
            state.markDone();
            if (superseded) {
              state.activeRequest.release();
            } else {
              state.activeRequest.cancelAndRelease();
            }
            state.responseCompleter.completeError(error, st);
            state.profile?.requestData.closeWithError(error.toString());
            return;
          }

          state.profile?.responseData.addRedirect(
            HttpProfileRedirectData(
              statusCode: statusCode,
              method: state.method,
              location: newLocation,
            ),
          );
        });
      },
      onReadCompleted$async: true,
      onReadCompleted: (urlRequest, responseInfo, byteBuffer) {
        using((arena) {
          urlRequest?.releasedBy(arena);
          responseInfo?.releasedBy(arena);
          byteBuffer?.releasedBy(arena);
          if (superseded || state.done) return;
          byteBuffer!.flip();
          final data = jByteBufferView!.sublist(0, byteBuffer.remaining);
          responseStream!.add(data);
          state.profile?.responseData.bodySink.add(data);

          byteBuffer.clear();
          urlRequest!.read(byteBuffer);
        });
      },
      onSucceeded$async: true,
      onSucceeded: (urlRequest, responseInfo) {
        using((arena) {
          urlRequest?.releasedBy(arena);
          responseInfo?.releasedBy(arena);
          if (superseded) return;
          state.activeRequest.release();
          if (state.done) return;
          state.markDone();
          responseStream!.sink.close();
          jByteBufferView = null;
          state.profile?.responseData.close();
        });
      },
      onFailed$async: true,
      onFailed: (urlRequest, responseInfo /* can be null */, cronetException) {
        using((arena) {
          urlRequest?.releasedBy(arena);
          responseInfo?.releasedBy(arena);
          cronetException?.releasedBy(arena);
          if (superseded) return;
          state.activeRequest.release();
          if (state.done) return;
          state.markDone();
          final error = _convertCronetException(
            cronetException,
            state.request.url,
          );

          if (responseStream == null) {
            state.responseCompleter.completeError(error);
          } else {
            responseStream!.addError(error);
            responseStream!.close();
          }

          if (state.profile case final profile?) {
            if (profile.requestData.endTime == null) {
              profile.requestData.closeWithError(error.toString());
            } else {
              profile.responseData.closeWithError(error.toString());
            }
          }
          jByteBufferView = null;
        });
      },
      onCanceled$async: true,
      // Will always be the last callback invoked.
      // See https://developer.android.com/develop/connectivity/cronet/reference/org/chromium/net/UrlRequest#cancel()
      onCanceled: (urlRequest, urlResponseInfo /* can be null */) {
        using((arena) {
          urlRequest?.releasedBy(arena);
          urlResponseInfo?.releasedBy(arena);
          if (superseded) return;
          state.activeRequest.release();
          if (state.done) return;
          state.markDone();
          final error = RequestAbortedException(state.request.url);
          if (responseStream == null) {
            state.responseCompleter.completeError(error);
          } else {
            if (!responseStream!.isClosed) {
              responseStream!.sink.addError(error);
              responseStream!.close();
            }
          }
          if (state.profile case final profile?) {
            if (profile.requestData.endTime == null) {
              profile.requestData.closeWithError(error.toString());
            } else {
              profile.responseData.closeWithError(error.toString());
            }
          }
          jByteBufferView = null;
        });
      },
    ),
  );
  return implementer
      .implement<jb.UrlRequestCallbackProxy$UrlRequestCallbackInterface>();
}

/// A HTTP [Client] based on the
/// [Cronet](https://developer.android.com/guide/topics/connectivity/cronet)
/// network stack.
class CronetClient extends BaseClient {
  static final _executor = jb.Executors.newCachedThreadPool();
  CronetEngine? _engine;
  bool _isClosed = false;

  /// Indicates that [CronetClient] is responsible for closing [_engine].
  final bool _closeEngine;

  CronetClient._(this._engine, this._closeEngine);

  /// A [CronetClient] that will be initialized with a new [CronetEngine].
  factory CronetClient.defaultCronetEngine() => CronetClient._(null, true);

  /// A [CronetClient] configured with a [CronetEngine].
  ///
  /// If [closeEngine] is `true`, then [engine] will be closed when [close] is
  /// called on this [CronetClient]. This can simplify lifetime management if
  /// [engine] is only used in one [CronetClient].
  factory CronetClient.fromCronetEngine(
    CronetEngine engine, {
    bool closeEngine = false,
  }) => CronetClient._(engine, closeEngine);

  /// A [CronetClient] configured with a [Future] containing a [CronetEngine].
  ///
  /// This can be useful in circumstances where a non-Future [CronetClient] is
  /// required but you want to configure the [CronetClient] with a custom
  /// [CronetEngine]. For example:
  /// ```
  /// void main() {
  ///   Client clientFactory() {
  ///     final engine = CronetEngine.build(
  ///         cacheMode: CacheMode.memory, userAgent: 'Package Client');
  ///     return CronetClient.fromCronetEngineFuture(engine);
  ///   }
  ///
  ///   runWithClient(() => runApp(const PackageDetailsApp()), clientFactory);
  /// }
  /// ```
  @override
  void close() {
    if (!_isClosed && _closeEngine) {
      _engine?.close();
    }
    _isClosed = true;
  }

  HttpClientRequestProfile? _createProfile(BaseRequest request) =>
      HttpClientRequestProfile.profile(
        requestStartTime: DateTime.now(),
        requestMethod: request.method,
        requestUri: request.url.toString(),
      );

  /// Sends an HTTP request and asynchronously returns the response.
  @override
  Future<CronetStreamedResponse> send(BaseRequest request) async {
    if (_isClosed) {
      throw ClientException(
        'HTTP request failed. Client is already closed.',
        request.url,
      );
    }

    final engine = _engine ?? CronetEngine.build();
    _engine = engine;

    if (engine._isClosed) {
      throw ClientException(
        'HTTP request failed. CronetEngine is already closed.',
        request.url,
      );
    }

    final profile = _createProfile(request);
    profile?.connectionInfo = {
      'package': 'package:cronet_http',
      'client': 'CronetHttp',
    };
    profile?.requestData
      ?..contentLength = request.contentLength
      ..followRedirects = request.followRedirects
      ..headersCommaValues = request.headers
      ..maxRedirects = request.maxRedirects;
    if (profile != null && request.contentLength != null) {
      profile.requestData.headersListValues = {
        'Content-Length': ['${request.contentLength}'],
        ...profile.requestData.headers!,
      };
    }

    final responseCompleter = Completer<CronetStreamedResponse>();
    await _startRequest(engine, request, responseCompleter, profile);
    return responseCompleter.future;
  }

  Future<void> _startRequest(
    CronetEngine engine,
    BaseRequest request,
    Completer<CronetStreamedResponse> responseCompleter,
    HttpClientRequestProfile? profile,
  ) async {
    final stream = request.finalize();
    final body = await stream.toBytes();
    if (_isClosed) {
      final error = ClientException(
        'HTTP request failed. Client is already closed.',
        request.url,
      );
      unawaited(profile?.requestData.closeWithError(error.toString()));
      throw error;
    }
    if (engine._isClosed) {
      final error = ClientException(
        'HTTP request failed. CronetEngine is already closed.',
        request.url,
      );
      unawaited(profile?.requestData.closeWithError(error.toString()));
      throw error;
    }
    profile?.requestData.bodySink.add(body);

    final activeRequest = _ActiveUrlRequest();
    final state = _RequestState(
      engine: engine,
      request: request,
      responseCompleter: responseCompleter,
      profile: profile,
      activeRequest: activeRequest,
      redirectBody: _createBodyBuffer(body, request.url),
    );
    try {
      final cronetRequest = _buildUrlRequest(request.url.toString(), state);
      if (!request.followRedirects || request.maxRedirects <= 0) {
        state.releaseBody();
      }
      activeRequest.attach(cronetRequest);
      cronetRequest.start();
    } catch (_) {
      state.markDone();
      activeRequest.release();
      rethrow;
    }
    if (request case Abortable(:final abortTrigger?)) {
      unawaited(abortTrigger.whenComplete(activeRequest.abort));
    }
  }
}

/// A test-only class that makes the [HttpClientRequestProfile] data available.
class CronetClientWithProfile extends CronetClient {
  HttpClientRequestProfile? profile;

  @override
  HttpClientRequestProfile? _createProfile(BaseRequest request) =>
      profile = super._createProfile(request);

  CronetClientWithProfile._(super._engine, super._closeEngine) : super._();

  factory CronetClientWithProfile.defaultCronetEngine() =>
      CronetClientWithProfile._(null, true);
}
