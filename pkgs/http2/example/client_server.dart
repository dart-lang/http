// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http2/http2.dart';

Future<void> main() async {
  // Both peers know to speak HTTP/2 directly, without TLS on loopback.
  final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  try {
    await Future.wait([
      serveOnce(listener),
      fetchGreeting(listener.address, listener.port),
    ], eagerError: true);
  } finally {
    await listener.close();
  }
}

Future<void> serveOnce(ServerSocket listener) async {
  final server = ServerTransportConnection.viaSocket(await listener.first);
  try {
    final stream = await server.incomingStreams.first;
    await stream.incomingMessages.drain<void>();
    stream.sendHeaders([
      Header.ascii(':status', '200'),
      Header.ascii('content-type', 'text/plain; charset=utf-8'),
    ]);
    stream.sendData(utf8.encode('Hello, HTTP/2!'), endStream: true);
  } finally {
    await server.finish();
  }
}

Future<void> fetchGreeting(InternetAddress address, int port) async {
  final socket = await Socket.connect(address, port);
  final client = ClientTransportConnection.viaSocket(socket);
  try {
    final stream = client.makeRequest([
      Header.ascii(':method', 'GET'),
      Header.ascii(':scheme', 'http'),
      Header.ascii(':authority', '${address.address}:$port'),
      Header.ascii(':path', '/'),
    ], endStream: true);

    final body = BytesBuilder();
    await for (final message in stream.incomingMessages) {
      if (message is DataStreamMessage) {
        body.add(message.bytes);
      }
    }
    print(utf8.decode(body.takeBytes()));
  } finally {
    await client.finish();
  }
}
