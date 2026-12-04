// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'test_certificates.dart';

/// Converts a PEM-encoded certificate to DER.
Uint8List pemToDer(String pem) => base64.decode(
  pem
      .split('\n')
      .where((line) => line.isNotEmpty && !line.startsWith('-----'))
      .join(),
);

/// Starts a HTTPS server on `localhost` that uses [serverCertificatePem],
/// which is issued by [testCaCertificatePem].
///
/// If [onRequest] is provided, it handles each incoming request. Otherwise, the
/// server responds to every request with "Hello World".
Future<HttpServer> startSecureServer({
  FutureOr<void> Function(HttpRequest)? onRequest,
}) async {
  final context = SecurityContext(withTrustedRoots: false)
    ..useCertificateChainBytes(utf8.encode(serverCertificatePem))
    ..usePrivateKeyBytes(utf8.encode(serverKeyPem));
  final server = await HttpServer.bindSecure('localhost', 0, context);
  server.listen((request) async {
    if (onRequest != null) {
      await onRequest(request);
      return;
    }
    await request.drain<void>();
    request.response.headers.set('Content-Type', 'text/plain');
    request.response.write('Hello World');
    await request.response.close();
  });
  return server;
}
