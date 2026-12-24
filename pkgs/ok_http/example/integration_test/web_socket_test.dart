// Copyright (c) 2024, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:io' hide WebSocket;

import 'package:ok_http/ok_http.dart';
import 'package:test/test.dart';
import 'package:web_socket/web_socket.dart';
import 'package:web_socket_conformance_tests/web_socket_conformance_tests.dart';

void main() {
  testAll(OkHttpWebSocket.connect);
  testCompressionNotNegotiated();
}

void testCompressionNotNegotiated() {
  group('long message when the server does not negotiate compression', () {
    for (final (description, extensions) in [
      ('no extensions header', null),
      ('empty extensions header', ''),
      ('unknown extension', 'x-unknown'),
    ]) {
      test(description, () async {
        final server = await HttpServer.bind('localhost', 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          if (extensions != null) {
            request.response.headers
                .set('Sec-WebSocket-Extensions', extensions);
          }
          final webSocket = await WebSocketTransformer.upgrade(request,
              compression: CompressionOptions.compressionOff);
          webSocket.listen(webSocket.add);
        });

        final webSocket = await OkHttpWebSocket.connect(
            Uri.parse('ws://localhost:${server.port}'));
        // OkHttp only compresses messages of at least 1024 bytes.
        final data = 'a' * 4000;
        webSocket.sendText(data);

        expect(await webSocket.events.first, TextDataReceived(data));
        await webSocket.close();
      });
    }
  });
}
