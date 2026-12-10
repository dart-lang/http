## 1.11.0-wip

* Add `publicKeyPins` to `CronetEngine.build`, backed by Cronet's
  `CronetEngine.Builder.addPublicKeyPins`, and the `PublicKeyPins` class that
  describes the pins for one host.
* Improve download performance by increasing the read buffer size.
* Strip sensitive request headers (`Authorization`, `Cookie`, `Cookie2`,
  `Proxy-Authorization`) and `Host` on cross-origin redirects (when the scheme,
  host, or port changes, including `http` to `https` and subdomain redirects).
* Record the redirected HTTP method in `HttpProfileRedirectData` instead of
  always recording `'GET'`.

## 1.10.2

* Migrate to Built-in Kotlin to support AGP 9.
* Require Dart 3.12 and Flutter 3.44.
* Release temporary JNI global references immediately instead of waiting for
  garbage collection.
* Upgrade `package:jni` to 1.2.1, `package:jni_flutter` to 1.1.0, and
  `package:jnigen` to 1.1.0.
* Fix memory and JNI global reference leaks across request lifecycles and
  abortable uploads (https://github.com/dart-lang/http/issues/1919,
  https://github.com/dart-lang/http/issues/2124).
* Throw `ClientException` when a response `Content-Length` header overflows a
  64-bit integer.

## 1.10.1

* Fix a build failure when using Google Play Services with Android Gradle
  Plugin 9 (the default for new Flutter projects since Flutter 3.44):
  "Namespace 'org.chromium.net' is used in multiple modules and/or libraries"
  (https://github.com/dart-lang/http/issues/1932).
* Upgrade `package:jni` to 1.1.0 and `package:jnigen` to 1.0.1.

## 1.10.0

* Update example to fetch and display scores of `package:cronet_http` from
  pub.dev.
* Upgrade `package:jnigen` to 1.0.0.
* Add DNS configuration options to `CronetEngine.build`:
  `useBuiltInDnsResolver`, `enableStaleDns`, `persistHostCache` and
  `persistHostCachePeriod`. Setting `useBuiltInDnsResolver: false` forces the
  system DNS resolver, which works around `ERROR_HOSTNAME_NOT_RESOLVED`
  failures seen with QUIC enabled on some cellular networks and in background
  isolates (https://github.com/dart-lang/http/issues/1217).
* Add fine-grained stale-DNS options to `CronetEngine.build`:
  `useStaleOnNameNotResolved`, `allowCrossNetworkUsage` and
  `maxStaleDnsExpiredDelay`. Setting `useStaleOnNameNotResolved: true` lets a
  request fall back to an expired host cache entry instead of failing with
  `ERROR_HOSTNAME_NOT_RESOLVED` when a fresh lookup fails
  (https://github.com/dart-lang/http/issues/1217).
* Fix a bug where each chunk of response data would create a new JNI global
  reference that is only deleted when garbage collected, which could cause a
  `JNI ERROR (app bug): global reference table overflow` crash.

## 1.9.0

* Add `CronetEngine.startNetLogToFile` and `CronetEngine.stopNetLog`.
* Decode Java `CronetException` into Dart equivalents.
* Upgrade to Cronet 18.1.1.
* Upgrade Kotlin Gradle Plugin version to 2.1.0 for compatibility with the
  upgraded Cronet dependency.
* Upgrade `package:jni` to 1.0 and `package:jnigen` to 0.16.0.

## 1.8.0

* Made callbacks asynchronous to prevent background errors caused by the
  unavailability of the Dart callback.
* Change the compile SDK version to 35 for compatibility with `package:jni`.
* Add support for QUIC hints.

## 1.7.0

* Fix a bug where cronet would throw `ClassNotFoundException` in debug mode.
* Upgrade `package:jni` to 0.15.2 and `package:jnigen` to 0.15.0.

## 1.6.0

* Upgrade the `cronet-embedded` dependency to `141.7340` version to
  support 16 KB page sizes. `cronet-embedded` has target SDK version of 24.
* Change the minimum SDK version to 24.
* Change the compile SDK version to 34 for compatibility with AGP 8.13.

## 1.5.0

* Add the ability to abort requests.
* Upgrade Cronet dependencies version.

## 1.4.0

* Add a new `CronetStreamedResponse` class that provides additional information
  about the HTTP response.
* Fix a Flutter warning by upgrading to Kotlin 1.18.10.
* Upgrade `package:jni` and `package:jnigen` to 0.14.2.

## 1.3.4

* Cancel requests when the response stream is cancelled.

## 1.3.3

* Throw `ClientException` if `CronetClient.send` runs out of Java heap while
  allocating memory for the request body.
* Upgrade `package:jni` and `package:jnigen` to 0.12.0.
* Use declarative style in Gradle plugins.

## 1.3.2

* Upgrade `package:jni` to 0.10.1 and `package:jnigen` to 0.10.0 to fix method
  calling bugs and a
  [debug mode issue](https://github.com/dart-lang/http/issues/1260).

## 1.3.1

* Add relevant rules with the ProGuard to avoid runtime exceptions.
* Upgrade `package:jnigen` to 0.9.2 to fix a bug for 32-bit architectures.

## 1.3.0

* Add integration to the
  [DevTools Network View](https://docs.flutter.dev/tools/devtools/network).

## 1.2.1

* Upgrade `package:jni` to 0.9.2 to fix the build error in the latest versions
  of Flutter.
* Upgrade `package:jnigen` to 0.9.1 and regenerate the bindings to improve the
  efficiency of function calls.

## 1.2.0

* Support the Cronet embedding dependency with `--dart-define=cronetHttpNoPlay=true`.
* Fix a bug in the documentation where `isOwned` is used rather than
  `closeEngine`.
* Upgrade `package:jni` to 0.7.3 to fix a SIGSEGV caused by a null
  pointer dereference.

## 1.1.1

* Make it possible to construct `CronetClient` with custom a `CronetEngine`
  while still allowing `CronetClient` to close the `CronetEngine`.

## 1.1.0

* Use `package:http_image_provider` in the example application.
* Support Android API 21+.
* Support `BaseResponseWithUrl`.

## 1.0.0

* No functional changes.

## 0.4.2

* Require `package:jni >= 0.7.2` to remove a potential buffer overflow.
* Fix a bug where incorrect HTTP request methods were sent.

## 0.4.1

* Require `package:jni >= 0.7.1` so that depending on `package:cronet_http`
  does not break macOS builds.

* Fix obsolete `CronetClient()` constructor usage.

## 0.4.0

* Use more efficient operations when copying bytes between Java and Dart.

## 0.3.0-jni

* Switch to using `package:jnigen` for bindings to Cronet
* Support for running in background isolates.
* **Breaking Change:** `CronetEngine.build()` returns a `CronetEngine` rather
  than a `Future<CronetEngine>` and `CronetClient.fromCronetEngineFuture()`
  has been removed because it is no longer necessary.

## 0.2.2

* Require Dart 3.0
* Throw `ClientException` when the `'Content-Length'` header is invalid.

## 0.2.1

* Require Dart 2.19
* Support `package:http` 1.0.0

## 0.2.0

* Restructure `package:cronet_http` to offer a
  `package:cronet_http/cronet_http.dart` import.

## 0.1.2

* Fix a NPE that occurs when an error occurs before a response is received.

## 0.1.1

* `CronetClient` throws an exception if `send` is called after `close`.

## 0.1.0

* Add a CronetClient that accepts a `Future<CronetEngine>`.
* Modify the example application to create a `CronetClient` using a
  `Future<CronetEngine>`.

## 0.0.4

* Fix a bug where the example would not use the configured `package:http`
  `Client` for Books API calls in some circumstances.
* Fix a bug where the images in the example would be loaded using `dart:io`
  `HttpClient`.

## 0.0.3

* Fix
  [contentLength property is not sent for streamed responses](https://github.com/dart-lang/http/issues/801)

## 0.0.2

* Set `StreamedResponse.reasonPhrase` and `StreamedResponse.request`.

## 0.0.1

* Initial development release.
