// Copyright (c) 2015, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:convert' show ascii;
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:http2/src/connection_preface.dart';
import 'package:http2/src/flowcontrol/window.dart';
import 'package:http2/src/frames/frames.dart';
import 'package:http2/src/hpack/hpack.dart';
import 'package:http2/src/settings/settings.dart';
import 'package:http2/transport.dart';
import 'package:test/expect.dart' show expectAsync1;
import 'package:test/scaffolding.dart';

import 'src/async_utils/async_utils_test.dart' show FailingSink;
import 'src/hpack/hpack_test.dart' show HeaderChecks;

void main() {
  group('client-tests', () {
    group('normal', () {
      clientTest('gracefull-shutdown-for-unused-connection', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        var settingsDone = Completer<void>();

        Future serverFun() async {
          serverWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();

          settingsDone.complete();

          // Make sure we get the graceful shutdown message.
          check(await nextFrame())
              .isA<GoawayFrame>()
              .has('errorCode', (f) => f.errorCode)
              .equals(ErrorCode.NO_ERROR);

          // Make sure the client ended the connection.
          check(await serverReader.moveNext()).isFalse;
        }

        Future clientFun() async {
          await settingsDone.future;

          check(client.isOpen).isTrue;

          // Try to gracefully finish the connection.
          var future = client.finish();

          check(client.isOpen).isFalse;

          await future;
        }

        await Future.wait([serverFun(), clientFun()]);
      });
    });

    group('resource limits', () {
      clientTest('rejects PUSH_PROMISE when server push is disabled', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        final handshakeDone = Completer<void>();

        Future serverFun() async {
          serverWriter.writeSettingsFrame([]);
          final clientSettings = await nextFrame() as SettingsFrame;
          check(clientSettings.settings).any(
            .it()
              ..has(
                'identifier',
                (s) => s.identifier,
              ).equals(Setting.SETTINGS_ENABLE_PUSH)
              ..has('value', (s) => s.value).equals(0),
          );
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();
          handshakeDone.complete();

          final request = await nextFrame() as HeadersFrame;
          serverWriter.writePushPromiseFrame(request.header.streamId, 2, [
            Header.ascii('a', 'b'),
          ]);

          check(await nextFrame()).isA<GoawayFrame>()
            ..has(
              'errorCode',
              (f) => f.errorCode,
            ).equals(ErrorCode.PROTOCOL_ERROR)
            ..has(
              'debugData',
              (f) => ascii.decode(f.debugData),
            ).contains('SETTINGS_ENABLE_PUSH is 0');
          check(await serverReader.moveNext()).isFalse;
          await serverWriter.close();
        }

        Future clientFun() async {
          await handshakeDone.future;
          final stream = client.makeRequest([
            Header.ascii('a', 'b'),
          ], endStream: true);
          final incoming = stream.incomingMessages.drain<void>().then(
            (_) {},
            onError: (_) {},
          );
          check(await stream.peerPushes.toList()).isEmpty;
          await incoming;
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      clientTest(
        'bounds reserved peer streams and recovers after reset',
        (
          ClientTransportConnection client,
          FrameWriter serverWriter,
          StreamIterator<Frame> serverReader,
          Future<Frame> Function() nextFrame,
        ) async {
          final handshakeDone = Completer<void>();
          final receivedTwoPushes = Completer<void>();
          final receivedThreePushes = Completer<void>();
          final pushedStreamIds = <int>[];
          final pushedStreamDone = <Future<void>>[];

          Future serverFun() async {
            serverWriter.writeSettingsFrame([]);
            check(await nextFrame()).isA<SettingsFrame>();
            serverWriter.writeSettingsAckFrame();
            check(await nextFrame()).isA<SettingsFrame>();
            handshakeDone.complete();

            final request = await nextFrame() as HeadersFrame;
            final parentStreamId = request.header.streamId;
            serverWriter.writePushPromiseFrame(parentStreamId, 2, [
              Header.ascii('a', 'b'),
            ]);
            serverWriter.writePushPromiseFrame(parentStreamId, 4, [
              Header.ascii('a', 'b'),
            ]);
            await receivedTwoPushes.future;

            serverWriter.writePushPromiseFrame(parentStreamId, 6, [
              Header.ascii('a', 'b'),
            ]);
            check(await nextFrame()).isA<RstStreamFrame>()
              ..has('header.streamId', (f) => f.header.streamId).equals(6)
              ..has(
                'errorCode',
                (f) => f.errorCode,
              ).equals(ErrorCode.REFUSED_STREAM);

            serverWriter.writeRstStreamFrame(2, ErrorCode.CANCEL);
            serverWriter.writePushPromiseFrame(parentStreamId, 8, [
              Header.ascii('a', 'b'),
            ]);
            await receivedThreePushes.future;

            serverWriter.writeRstStreamFrame(4, ErrorCode.CANCEL);
            serverWriter.writeRstStreamFrame(8, ErrorCode.CANCEL);
            serverWriter.writeHeadersFrame(parentStreamId, [
              Header.ascii('status', 'ok'),
            ], endStream: true);

            check(await nextFrame())
                .isA<GoawayFrame>()
                .has('errorCode', (f) => f.errorCode)
                .equals(ErrorCode.NO_ERROR);
            check(await serverReader.moveNext()).isFalse;
            await serverWriter.close();
          }

          Future clientFun() async {
            await handshakeDone.future;
            final stream = client.makeRequest([
              Header.ascii('request', 'ok'),
            ], endStream: true);
            stream.peerPushes.listen((push) {
              pushedStreamIds.add(push.stream.id);
              pushedStreamDone.add(
                push.stream.incomingMessages.drain<void>().then(
                  (_) {},
                  onError: (_) {},
                ),
              );
              if (pushedStreamIds.length == 2) receivedTwoPushes.complete();
              if (pushedStreamIds.length == 3) receivedThreePushes.complete();
            });

            check(await stream.incomingMessages.toList()).length.equals(1);
            await Future.wait(pushedStreamDone);
            check(pushedStreamIds).deepEquals([2, 4, 8]);
            await client.finish();
          }

          await Future.wait([serverFun(), clientFun()]);
        },
        settings: const ClientSettings(
          allowServerPushes: true,
          concurrentStreamLimit: 2,
        ),
      );
    });

    group('connection-operational', () {
      clientTest('on-connection-operational-fires', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        final settingsDone = Completer<void>();

        Future serverFun() async {
          serverWriter.writeSettingsFrame([]);
          settingsDone.complete();
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();

          // Make sure we get the graceful shutdown message.
          check(await nextFrame())
              .isA<GoawayFrame>()
              .has('errorCode', (f) => f.errorCode)
              .equals(ErrorCode.NO_ERROR);

          // Make sure the client ended the connection.
          check(await serverReader.moveNext()).isFalse;
        }

        Future clientFun() async {
          await settingsDone.future;
          await client.onInitialPeerSettingsReceived.timeout(
            const Duration(milliseconds: 20),
          ); // Should complete

          check(client.isOpen).isTrue;

          // Try to gracefully finish the connection.
          var future = client.finish();

          check(client.isOpen).isFalse;

          await future;
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      clientTest('on-connection-operational-does-not-fire', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        final goawayReceived = Completer<void>();
        Future serverFun() async {
          serverWriter.writePingFrame(42);
          check(await nextFrame()).isA<SettingsFrame>();
          check(await nextFrame()).isA<GoawayFrame>();
          goawayReceived.complete();
          check(await serverReader.moveNext()).isFalse;
        }

        Future clientFun() async {
          check(client.isOpen).isTrue;

          final timeoutCheck = check(
            client.onInitialPeerSettingsReceived.timeout(
              const Duration(seconds: 1),
            ),
          ).throws<TimeoutException>();

          // We wait until the server received the error (it's actually later
          // than necessary, but we can't make a deterministic test otherwise).
          await goawayReceived.future;

          check(client.isOpen).isFalse;

          String? error;
          try {
            client.makeRequest([Header.ascii('a', 'b')]);
          } catch (e) {
            error = '$e';
          }
          check(error).isNotNull().contains('no longer active');

          await client.finish();
          await timeoutCheck;
        }

        await Future.wait([serverFun(), clientFun()]);
      });
    });

    group('server-errors', () {
      clientTest('no-settings-frame-at-beginning-immediate-error', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        var goawayReceived = Completer<void>();
        Future serverFun() async {
          serverWriter.writePingFrame(42);
          check(await nextFrame()).isA<SettingsFrame>();
          check(await nextFrame()).isA<GoawayFrame>();
          goawayReceived.complete();
          check(await serverReader.moveNext()).isFalse;
        }

        Future clientFun() async {
          check(client.isOpen).isTrue;

          // We wait until the server received the error (it's actually later
          // than necessary, but we can't make a deterministic test otherwise).
          await goawayReceived.future;

          check(client.isOpen).isFalse;

          String? error;
          try {
            client.makeRequest([Header.ascii('a', 'b')]);
          } catch (e) {
            error = '$e';
          }
          check(error).isNotNull().contains('no longer active');

          await client.finish();
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      clientTest('no-settings-frame-at-beginning-delayed-error', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        Future serverFun() async {
          check(await nextFrame()).isA<SettingsFrame>();
          check(await nextFrame()).isA<HeadersFrame>();
          serverWriter.writePingFrame(42);
          check(await nextFrame()).isA<GoawayFrame>();
          check(await serverReader.moveNext()).isFalse;
        }

        Future clientFun() async {
          check(client.isOpen).isTrue;
          var stream = client.makeRequest([Header.ascii('a', 'b')]);

          String? error;
          try {
            await stream.incomingMessages.toList();
          } catch (e) {
            error = '$e';
          }
          check(error).isNotNull().contains('forcefully terminated');
          await client.finish();
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      clientTest('data-frame-for-invalid-stream', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        var handshakeCompleter = Completer<void>();

        Future serverFun() async {
          serverWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();

          handshakeCompleter.complete();

          var headers = await nextFrame() as HeadersFrame;
          check(await nextFrame())
              .isA<DataFrame>()
              .has('Last data frame', (p0) => p0.hasEndStreamFlag)
              .isTrue;

          // Write a data frame for a non-existent stream.
          var invalidStreamId = headers.header.streamId + 2;
          serverWriter.writeDataFrame(invalidStreamId, [42]);

          // Make sure the client sends a [RstStreamFrame] frame.
          check(await nextFrame())
              .isA<WindowUpdateFrame>()
              .has('Connection update', (p0) => p0.header.streamId)
              .equals(0);
          check(await nextFrame()).isA<RstStreamFrame>()
            ..has(
              'errorCode',
              (f) => f.errorCode,
            ).equals(ErrorCode.STREAM_CLOSED)
            ..has(
              'header.streamId',
              (f) => f.header.streamId,
            ).equals(invalidStreamId);

          // Close the original stream.
          serverWriter.writeDataFrame(
            headers.header.streamId,
            [],
            endStream: true,
          );

          // Wait for the client finish.
          check(await nextFrame()).isA<GoawayFrame>();
          check(await serverReader.moveNext()).isFalse;
          await serverWriter.close();
        }

        Future clientFun() async {
          await handshakeCompleter.future;

          var stream = client.makeRequest([Header.ascii('a', 'b')]);
          await stream.outgoingMessages.close();
          check(await stream.incomingMessages.toList()).isEmpty;

          await client.finish();
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      clientTest('data-frame-after-stream-closed', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        var handshakeCompleter = Completer<void>();

        Future serverFun() async {
          serverWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();

          handshakeCompleter.complete();

          var headers = await nextFrame() as HeadersFrame;
          check(await nextFrame())
              .isA<DataFrame>()
              .has('Last data frame', (p0) => p0.hasEndStreamFlag)
              .isTrue;

          var streamId = headers.header.streamId;

          // Write a data frame for a non-existent stream.
          var data1 = [42, 42];
          serverWriter.writeDataFrame(streamId, data1, endStream: true);

          // Write more data on the closed stream.
          var data2 = [42];
          serverWriter.writeDataFrame(streamId, data2);

          // NOTE: The order of the window update frame / rst frame just
          // happens to be like that ATM.

          // The two WindowUpdateFrames for the data1 DataFrame.
          check(await nextFrame()).isA<WindowUpdateFrame>()
            ..has('Stream update', (p0) => p0.header.streamId).equals(1)
            ..has(
              'Windowsize',
              (p0) => p0.windowSizeIncrement,
            ).equals(data1.length);

          check(await nextFrame()).isA<WindowUpdateFrame>()
            ..has('Connection update', (p0) => p0.header.streamId).equals(0)
            ..has(
              'Windowsize',
              (p0) => p0.windowSizeIncrement,
            ).equals(data1.length);

          // The [WindowUpdateFrame] for the frame on the closed stream, which
          // should still update the connection.
          check(await nextFrame()).isA<WindowUpdateFrame>()
            ..has('Connection update', (p0) => p0.header.streamId).equals(0)
            ..has(
              'Windowsize',
              (p0) => p0.windowSizeIncrement,
            ).equals(data2.length);

          // Make sure we get a [RstStreamFrame] frame.
          check(await nextFrame()).isA<RstStreamFrame>()
            ..has(
              'errorCode',
              (f) => f.errorCode,
            ).equals(ErrorCode.STREAM_CLOSED)
            ..has('header.streamId', (f) => f.header.streamId).equals(streamId);

          // Wait for the client finish.
          check(await nextFrame()).isA<GoawayFrame>();
          check(await serverReader.moveNext()).isFalse;
          await serverWriter.close();
        }

        Future clientFun() async {
          await handshakeCompleter.future;

          var stream = client.makeRequest([Header.ascii('a', 'b')]);
          await stream.outgoingMessages.close();
          var messages = await stream.incomingMessages.toList();
          check(messages).length.equals(1);
          check(messages[0])
              .isA<DataStreamMessage>()
              .has('Same as `data1` above', (p0) => p0.bytes)
              .deepEquals([42, 42]);

          await client.finish();
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      clientTest('header-frame-received-after-stream-cancel', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        var handshakeCompleter = Completer<void>();
        var serverReceivedHeaders = Completer<void>();
        var cancelDone = Completer<void>();

        Future serverFun() async {
          serverWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();

          handshakeCompleter.complete();

          var headers1 = await nextFrame() as HeadersFrame;
          var streamId1 = headers1.header.streamId;
          check(await nextFrame())
              .isA<DataFrame>()
              .has('Last data frame', (p0) => p0.hasEndStreamFlag)
              .isTrue;

          var headers2 = await nextFrame() as HeadersFrame;
          var streamId2 = headers2.header.streamId;
          check(await nextFrame())
              .isA<DataFrame>()
              .has('Last data frame', (p0) => p0.hasEndStreamFlag)
              .isTrue;

          serverReceivedHeaders.complete();
          await cancelDone.future;
          check(await nextFrame())
              .isA<RstStreamFrame>()
              .has('header.streamId', (f) => f.header.streamId)
              .equals(streamId1);

          // Client has canceled, but we already had a response going out over
          // the wire...
          serverWriter.writeHeadersFrame(streamId1, [Header.ascii('e', 'f')]);
          // Client will send an extra [RstStreamFrame] in response to this
          // unexpected header. That's not required, but it is current
          // behavior, so advance past it.
          check(await nextFrame())
              .isA<RstStreamFrame>()
              .has('header.streamId', (f) => f.header.streamId)
              .equals(streamId1);

          // Respond on the second stream.
          var data2 = [43];
          serverWriter.writeDataFrame(streamId2, data2, endStream: true);
          serverWriter.writeRstStreamFrame(streamId2, ErrorCode.STREAM_CLOSED);

          // The two WindowUpdateFrames for the data2 DataFrame.
          check(await nextFrame())
              .isA<WindowUpdateFrame>()
              .has('Stream update', (p0) => p0.header.streamId)
              .equals(streamId2);
          check(await nextFrame())
              .isA<WindowUpdateFrame>()
              .has('Connection update', (p0) => p0.header.streamId)
              .equals(0);

          check(await nextFrame()).isA<GoawayFrame>();
          check(await serverReader.moveNext()).isFalse;

          await serverWriter.close();
        }

        Future clientFun() async {
          await handshakeCompleter.future;

          // First stream: we'll send data and then cancel quickly, but the
          // server will already have a response in flight.
          var stream1 = client.makeRequest([Header.ascii('a', 'b')]);
          await stream1.outgoingMessages.close();

          // Second stream: server will respond only after we've canceled the
          // first stream.
          var stream2 = client.makeRequest([Header.ascii('c', 'd')]);
          await stream2.outgoingMessages.close();

          await serverReceivedHeaders.future;
          stream1.terminate();
          cancelDone.complete();

          var messages2 = await stream2.incomingMessages.toList();
          check(messages2).length.equals(1);
          var message2 = messages2[0];
          check(message2)
              .isA<DataStreamMessage>()
              .has('Same as `data2` above', (p0) => p0.bytes)
              .deepEquals([43]);

          check(client.isOpen).isTrue;
          var future = client.finish();
          check(client.isOpen).isFalse;
          await future;
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      clientTest('data-frame-received-after-stream-cancel', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        var handshakeCompleter = Completer<void>();
        var cancelDone = Completer<void>();
        var endDone = Completer<void>();

        Future serverFun() async {
          serverWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();

          handshakeCompleter.complete();

          var headers = await nextFrame() as HeadersFrame;
          check(await nextFrame())
              .isA<DataFrame>()
              .has('Last data frame', (p0) => p0.hasEndStreamFlag)
              .isTrue;
          var streamId = headers.header.streamId;

          // Write a data frame.
          serverWriter.writeDataFrame(streamId, [42]);
          await cancelDone.future;
          serverWriter.writeDataFrame(streamId, [43]);

          // NOTE: The order of the window update frame / rst frame just
          // happens to be like that ATM.

          // Await stream/connection window update frame.
          check(await nextFrame()).isA<WindowUpdateFrame>()
            ..has('Stream update', (p0) => p0.header.streamId).equals(1)
            ..has('Windowsize', (p0) => p0.windowSizeIncrement).equals(1);
          check(await nextFrame()).isA<WindowUpdateFrame>()
            ..has('Connection update', (p0) => p0.header.streamId).equals(0)
            ..has('Windowsize', (p0) => p0.windowSizeIncrement).equals(1);
          check(await nextFrame()).isA<WindowUpdateFrame>()
            ..has('Connection update', (p0) => p0.header.streamId).equals(0)
            ..has('Windowsize', (p0) => p0.windowSizeIncrement).equals(1);

          // Make sure we get a [RstStreamFrame] frame.
          check(await nextFrame()).isA<RstStreamFrame>()
            ..has('errorCode', (f) => f.errorCode).equals(ErrorCode.CANCEL)
            ..has('header.streamId', (f) => f.header.streamId).equals(streamId);

          serverWriter.writeRstStreamFrame(streamId, ErrorCode.STREAM_CLOSED);

          endDone.complete();

          // Wait for the client finish.
          check(await nextFrame()).isA<GoawayFrame>();
          check(await serverReader.moveNext()).isFalse;
          await serverWriter.close();
        }

        Future clientFun() async {
          await handshakeCompleter.future;

          var stream = client.makeRequest([Header.ascii('a', 'b')]);
          await stream.outgoingMessages.close();

          // first will cancel the stream
          var message = await stream.incomingMessages.first;
          check(message)
              .isA<DataStreamMessage>()
              .has('Same sent data above', (p0) => p0.bytes)
              .deepEquals([42]);

          cancelDone.complete();

          await endDone.future;
          await client.finish();
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      clientTest('data-frame-received-after-stream-cancel-and-out-not-closed', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        var handshakeCompleter = Completer<void>();
        var cancelDone = Completer<void>();
        var endDone = Completer<void>();
        var clientDone = Completer<void>();

        Future serverFun() async {
          serverWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();

          handshakeCompleter.complete();

          var headers = await nextFrame() as HeadersFrame;

          var streamId = headers.header.streamId;

          // Write a data frame.
          serverWriter.writeDataFrame(streamId, [42]);
          await cancelDone.future;
          serverWriter.writeDataFrame(streamId, [43]);
          serverWriter.writeRstStreamFrame(streamId, ErrorCode.STREAM_CLOSED);
          endDone.complete();

          // NOTE: The order of the window update frame / rst frame just
          // happens to be like that ATM.

          // Await stream/connection window update frame.

          check(await nextFrame()).isA<WindowUpdateFrame>()
            ..has('Stream update', (p0) => p0.header.streamId).equals(1)
            ..has('Windowsize', (p0) => p0.windowSizeIncrement).equals(1);
          check(await nextFrame()).isA<WindowUpdateFrame>()
            ..has('Connection update', (p0) => p0.header.streamId).equals(0)
            ..has('Windowsize', (p0) => p0.windowSizeIncrement).equals(1);
          check(await nextFrame()).isA<WindowUpdateFrame>()
            ..has('Connection update', (p0) => p0.header.streamId).equals(0)
            ..has('Windowsize', (p0) => p0.windowSizeIncrement).equals(1);

          await clientDone.future;
          check(await nextFrame())
              .isA<DataFrame>()
              .has('Last data frame', (p0) => p0.hasEndStreamFlag)
              .isTrue;

          // Wait for the client finish.
          check(await serverReader.moveNext()).isFalse;
          await serverWriter.close();
        }

        Future clientFun() async {
          await handshakeCompleter.future;

          var stream = client.makeRequest([Header.ascii('a', 'b')]);

          // first will cancel the stream
          var message = await stream.incomingMessages.first;
          check(message)
              .isA<DataStreamMessage>()
              .has('Same sent data above', (p0) => p0.bytes)
              .deepEquals([42]);

          cancelDone.complete();

          await endDone.future;

          await stream.outgoingMessages.close();
          clientDone.complete();

          await client.finish();
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      clientTest('client-reports-connection-error-on-push-to-nonexistent', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        var handshakeCompleter = Completer<void>();

        Future serverFun() async {
          serverWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();

          handshakeCompleter.complete();

          var headers = await nextFrame() as HeadersFrame;
          check(await nextFrame())
              .isA<DataFrame>()
              .has('Last data frame', (p0) => p0.hasEndStreamFlag)
              .isTrue;

          var streamId = headers.header.streamId;

          // Write response.
          serverWriter.writeHeadersFrame(streamId, [
            Header.ascii('a', 'b'),
          ], endStream: true);

          // Push stream to the (non existing) one.
          var pushStreamId = 2;
          serverWriter.writePushPromiseFrame(streamId, pushStreamId, [
            Header.ascii('a', 'b'),
          ]);

          // Make sure we get a connection error.
          var frame = await nextFrame() as GoawayFrame;
          check(
            ascii.decode(frame.debugData),
          ).contains('Cannot push on a non-existent stream');
          check(await serverReader.moveNext()).isFalse;
          await serverWriter.close();
        }

        Future clientFun() async {
          await handshakeCompleter.future;

          var stream = client.makeRequest([Header.ascii('a', 'b')]);
          await stream.outgoingMessages.close();
          var messages = await stream.incomingMessages.toList();
          check(messages).length.equals(1);

          check(messages[0])
              .isA<HeadersStreamMessage>()
              .has('Same sent headers above', (p0) => p0.headers.first)
              .isHeader('a', 'b');

          await client.finish();
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      clientTest('client-reports-connection-error-on-push-to-non-open', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        var handshakeCompleter = Completer<void>();

        Future serverFun() async {
          serverWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();

          handshakeCompleter.complete();

          var headers = await nextFrame() as HeadersFrame;
          var streamId = headers.header.streamId;

          // Write response.
          serverWriter.writeDataFrame(streamId, [], endStream: true);

          // Push stream onto the existing (but half-closed) one.
          var pushStreamId = 2;
          serverWriter.writePushPromiseFrame(streamId, pushStreamId, [
            Header.ascii('a', 'b'),
          ]);

          // Make sure we get a connection error.
          var frame = await nextFrame() as GoawayFrame;
          check(
            ascii.decode(frame.debugData),
          ).contains('Expected open state (was: StreamState.HalfClosedRemote)');
          check(await serverReader.moveNext()).isFalse;
          await serverWriter.close();
        }

        Future clientFun() async {
          await handshakeCompleter.future;

          var stream = client.makeRequest([Header.ascii('a', 'b')]);

          // NOTE: We are not closing the outgoing part on purpose.
          check(await stream.incomingMessages.toList()).isEmpty;
          check(await stream.peerPushes.toList()).isEmpty;

          await client.finish();
        }

        await Future.wait([serverFun(), clientFun()]);
      }, settings: const ClientSettings(allowServerPushes: true));

      clientTest('client-reports-connection-error-on-push-when-push-disabled', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        var handshakeCompleter = Completer<void>();
        var gotPushPromise = Completer<void>();

        Future serverFun() async {
          // Server accepts the settings with SETTINGS_ENABLE_PUSH = 0.
          serverWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();

          handshakeCompleter.complete();

          var headers = await nextFrame() as HeadersFrame;
          var streamId = headers.header.streamId;

          // Push stream on the open stream.
          var pushStreamId = 2;
          serverWriter.writePushPromiseFrame(streamId, pushStreamId, [
            Header.ascii('a', 'b'),
          ]);

          // Since the client sent SETTINGS_ENABLE_PUSH=0, receiving a
          // PUSH_PROMISE **must** result in a connection error of type
          // PROTOCOL_ERROR.
          try {
            var frame = await nextFrame().timeout(
              const Duration(milliseconds: 500),
            );
            check(frame).isA<GoawayFrame>()
              ..has(
                'errorCode',
                (f) => f.errorCode,
              ).equals(ErrorCode.PROTOCOL_ERROR)
              ..has('debugData', (f) => ascii.decode(f.debugData)).contains(
                'Received PUSH_PROMISE although SETTINGS_ENABLE_PUSH is 0',
              );
          } finally {
            check(await serverReader.moveNext()).isFalse;
            await serverWriter.close();
          }
        }

        Future clientFun() async {
          await handshakeCompleter.future;

          var stream = client.makeRequest([Header.ascii('a', 'b')]);

          // Listen for push stream, which should not happen if pushes are
          // disabled.
          stream.peerPushes.listen((push) {
            gotPushPromise.complete();
          });

          // Wait for the stream to throw an error.
          var done = Completer<void>();
          stream.incomingMessages.listen(
            (_) {},
            onError: (Object e) {
              check(e)
                  .isA<TransportConnectionException>()
                  .has('Forcefully terminated message', (p0) => p0.message)
                  .contains('Connection is being forcefully terminated');
              if (!done.isCompleted) done.complete();
            },
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );

          await Future.any([gotPushPromise.future, done.future]);

          await client.terminate();
        }

        await Future.wait([serverFun(), clientFun()]);
      }, settings: const ClientSettings(allowServerPushes: false));

      clientTest('client-reports-flowcontrol-error-on-negative-window', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        var handshakeCompleter = Completer<void>();

        Future serverFun() async {
          serverWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();

          handshakeCompleter.complete();

          var headers = await nextFrame() as HeadersFrame;
          var streamId = headers.header.streamId;

          // Write more than [kFlowControlWindowSize] bytes.
          final kFlowControlWindowSize = Window().size;
          var sentBytes = 0;
          final bytes = Uint8List(1024);
          while (sentBytes <= kFlowControlWindowSize) {
            serverWriter.writeDataFrame(streamId, bytes);
            sentBytes += bytes.length;
          }

          // Read the resulting [GoawayFrame] and assert the error message
          // describes that the flow control window became negative.
          var frame = await nextFrame() as GoawayFrame;
          check(ascii.decode(frame.debugData)).contains(
            'Connection level flow control window became '
            'negative.',
          );
          check(await serverReader.moveNext()).isFalse;
          await serverWriter.close();
        }

        Future clientFun() async {
          await handshakeCompleter.future;

          var stream = client.makeRequest([Header.ascii('a', 'b')]);
          var sub = stream.incomingMessages.listen(
            expectAsync1((StreamMessage msg) {}, count: 0),
            onError: expectAsync1((Object error) {}),
          );
          sub.pause();
          await Future<void>.delayed(const Duration(milliseconds: 40));
          sub.resume();

          await client.finish();
        }

        await Future.wait([serverFun(), clientFun()]);
      });
    });

    group('client-errors', () {
      clientTest('client-resets-stream', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        var settingsDone = Completer<void>();
        var headersDone = Completer<void>();

        Future serverFun() async {
          var decoder = HPackDecoder();

          serverWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();

          settingsDone.complete();

          // Make sure we got the new stream.
          var frame = await nextFrame() as HeadersFrame;
          check(frame.hasEndStreamFlag).isFalse;
          var decodedHeaders = decoder.decode(frame.headerBlockFragment);
          check(decodedHeaders).length.equals(1);
          check(decodedHeaders[0]).isHeader('a', 'b');

          headersDone.complete();

          // Make sure we got the stream reset.
          check(await nextFrame())
              .isA<RstStreamFrame>()
              .has('Stream reset', (p0) => p0.errorCode)
              .equals(ErrorCode.CANCEL);

          // Make sure we get the graceful shutdown message.
          check(await nextFrame())
              .isA<GoawayFrame>()
              .has('Stream reset', (p0) => p0.errorCode)
              .equals(ErrorCode.NO_ERROR);

          // Make sure the client ended the connection.
          check(await serverReader.moveNext()).isFalse;
        }

        Future clientFun() async {
          await settingsDone.future;

          // Make a new stream and terminate it.
          var stream = client.makeRequest([
            Header.ascii('a', 'b'),
          ], endStream: false);

          await headersDone.future;
          stream.terminate();

          // Make sure we don't get messages/pushes on the terminated stream.
          check(await stream.incomingMessages.toList()).isEmpty;
          check(await stream.peerPushes.toList()).isEmpty;

          // Try to gracefully finish the connection.
          await client.finish();
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      clientTest('goaway-terminates-nonprocessed-streams', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        var settingsDone = Completer<void>();

        Future serverFun() async {
          var decoder = HPackDecoder();

          serverWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();

          settingsDone.complete();

          // Make sure we got the new stream.
          var frame = await nextFrame() as HeadersFrame;
          check(frame.hasEndStreamFlag).isFalse;
          var decodedHeaders = decoder.decode(frame.headerBlockFragment);
          check(decodedHeaders).length.equals(1);
          check(decodedHeaders[0]).isHeader('a', 'b');

          // Send the GoawayFrame.
          serverWriter.writeGoawayFrame(0, ErrorCode.NO_ERROR, []);

          // Since there are no open streams left, the other end should just
          // close the connection.
          check(await serverReader.moveNext()).isFalse;
        }

        Future clientFun() async {
          await settingsDone.future;

          // Make a new stream and terminate it.
          var stream = client.makeRequest([
            Header.ascii('a', 'b'),
          ], endStream: false);

          // Make sure we don't get messages/pushes on the terminated stream.
          unawaited(
            stream.incomingMessages.toList().catchError(
              expectAsync1((Object e) {
                check(e).isA<StreamTransportException>();
                check('$e').contains(
                  'This stream was not processed and can '
                  'therefore be retried',
                );
                return <StreamMessage>[];
              }),
            ),
          );
          check(await stream.peerPushes.toList()).isEmpty;

          // Try to gracefully finish the connection.
          await client.finish();
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      clientTest('rst-stream-no-error-after-end-stream-preserves-messages', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        final handshakeDone = Completer<void>();
        final framesProcessed = Completer<void>();

        Future<void> serverFun() async {
          serverWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();
          handshakeDone.complete();

          final req = await nextFrame() as HeadersFrame;
          check(req.hasEndStreamFlag).isFalse;

          // RFC 9113 section 8.1: send a complete response (headers, data,
          // trailers with END_STREAM) and then RST_STREAM(NO_ERROR) while the
          // client request stream is still open.
          serverWriter.writeHeadersFrame(req.header.streamId, [
            Header.ascii(':status', '200'),
          ], endStream: false);
          serverWriter.writeDataFrame(req.header.streamId, [1, 2, 3, 4, 5]);
          serverWriter.writeHeadersFrame(req.header.streamId, [
            Header.ascii('grpc-status', '0'),
          ], endStream: true);
          serverWriter.writeRstStreamFrame(
            req.header.streamId,
            ErrorCode.NO_ERROR,
          );
          // Barrier: once the PING is acknowledged, the client has processed
          // every frame above while its listener was still paused.
          serverWriter.writePingFrame(1);

          // Connection window update for the 5-byte DATA frame, sent while
          // the RST_STREAM(NO_ERROR) hands the buffered DATA to the stream.
          check(await nextFrame())
              .isA<WindowUpdateFrame>()
              .has('streamId', (f) => f.header.streamId)
              .equals(0);
          check(
            await nextFrame(),
          ).isA<PingFrame>().has('hasAckFlag', (f) => f.hasAckFlag).isTrue;
          framesProcessed.complete();

          // Stream window update once the client resumes and consumes DATA.
          check(await nextFrame())
              .isA<WindowUpdateFrame>()
              .has('streamId', (f) => f.header.streamId)
              .equals(req.header.streamId);
          check(await nextFrame()).isA<GoawayFrame>();
          check(await serverReader.moveNext()).isFalse;
        }

        Future<void> clientFun() async {
          await handshakeDone.future;
          final stream = client.makeRequest([
            Header.ascii(':path', '/test'),
          ], endStream: false);

          int? terminatedCode;
          stream.onTerminated = (code) => terminatedCode = code;

          final received = <StreamMessage>[];
          final errors = <Object>[];
          final done = Completer<void>();
          final sub = stream.incomingMessages.listen(
            received.add,
            onError: errors.add,
            onDone: done.complete,
          );
          sub.pause();

          await framesProcessed.future;
          sub.resume();
          await done.future;

          check(errors).isEmpty;
          check(terminatedCode).equals(ErrorCode.NO_ERROR);
          check(received).length.equals(3);
          check(received[0]).isA<HeadersStreamMessage>();
          check(
            (received[1] as DataStreamMessage).bytes,
          ).deepEquals([1, 2, 3, 4, 5]);
          check(received[2]).isA<HeadersStreamMessage>();

          await client.finish();
        }

        await Future.wait([serverFun(), clientFun()], eagerError: true);
      });

      clientTest('rst-stream-is-sent-after-queued-headers-of-the-stream', (
        ClientTransportConnection client,
        FrameWriter serverWriter,
        StreamIterator<Frame> serverReader,
        Future<Frame> Function() nextFrame,
      ) async {
        final handshakeDone = Completer<void>();
        final writerBuffers = Completer<void>();
        final streamCancelled = Completer<void>();

        Future<void> serverFun() async {
          check(await nextFrame()).isA<SettingsFrame>();
          serverWriter.writeSettingsFrame([]);
          serverWriter.writeSettingsAckFrame();
          check(await nextFrame()).isA<SettingsFrame>();
          handshakeDone.complete();

          final req1 = await nextFrame() as HeadersFrame;
          check(req1.header.streamId).equals(1);
          // [serverReader] pauses the frame stream right after delivering this
          // frame; the pause propagates synchronously back into the client's
          // FrameWriter, which now reports that it would buffer. Messages the
          // client enqueues from here on stay in its connection queue.
          writerBuffers.complete();
          await streamCancelled.future;

          // Stream 3 was cancelled while its HEADERS were still queued: the
          // HEADERS must still reach the wire before the RST_STREAM (RFC 9113
          // section 6.4, RST_STREAM on an idle stream is a PROTOCOL_ERROR).
          check(await nextFrame())
              .isA<HeadersFrame>()
              .has('streamId', (f) => f.header.streamId)
              .equals(3);
          check(await nextFrame()).isA<RstStreamFrame>()
            ..has('streamId', (f) => f.header.streamId).equals(3)
            ..has('errorCode', (f) => f.errorCode).equals(ErrorCode.CANCEL);

          serverWriter.writeHeadersFrame(1, [
            Header.ascii(':status', '200'),
          ], endStream: true);
          check(await nextFrame()).isA<GoawayFrame>();
          check(await serverReader.moveNext()).isFalse;
        }

        Future<void> clientFun() async {
          await handshakeDone.future;
          final s1 = client.makeRequest([
            Header.ascii(':path', '/s1'),
          ], endStream: true);
          await writerBuffers.future;

          final s2 = client.makeRequest([Header.ascii(':path', '/s2')]);
          s2.terminate();
          streamCancelled.complete();

          await s1.incomingMessages.drain<void>();
          await client.finish();
        }

        await Future.wait([serverFun(), clientFun()], eagerError: true);
      });

      clientTest(
        'headers-and-rst-not-blocked-or-reordered-on-exhausted-window',
        (
          ClientTransportConnection client,
          FrameWriter serverWriter,
          StreamIterator<Frame> serverReader,
          Future<Frame> Function() nextFrame,
        ) async {
          final handshakeDone = Completer<void>();
          final windowExhausted = Completer<void>();

          Future<void> serverFun() async {
            serverWriter.writeSettingsFrame([
              Setting(Setting.SETTINGS_INITIAL_WINDOW_SIZE, 200000),
            ]);
            check(await nextFrame()).isA<SettingsFrame>();
            serverWriter.writeSettingsAckFrame();
            check(await nextFrame()).isA<SettingsFrame>();
            handshakeDone.complete();

            final req1 = await nextFrame() as HeadersFrame;
            check(req1.header.streamId).equals(1);

            var s1Bytes = 0;
            while (s1Bytes < 65535) {
              final data = await nextFrame() as DataFrame;
              check(data.header.streamId).equals(1);
              check(data.hasEndStreamFlag).isFalse;
              s1Bytes += data.bytes.length;
            }
            check(s1Bytes).equals(65535);
            windowExhausted.complete();

            // Even though the connection send window is exhausted by stream 1,
            // stream 3's HEADERS and stream 5's HEADERS + RST_STREAM must not
            // be head-of-line blocked, and stream 5's HEADERS must precede its
            // RST_STREAM.
            check(await nextFrame()).isA<HeadersFrame>()
              ..has('streamId', (f) => f.header.streamId).equals(3)
              ..has('endStream', (f) => f.hasEndStreamFlag).isTrue;
            check(await nextFrame())
                .isA<HeadersFrame>()
                .has('streamId', (f) => f.header.streamId)
                .equals(5);
            check(await nextFrame()).isA<RstStreamFrame>()
              ..has('streamId', (f) => f.header.streamId).equals(5)
              ..has('errorCode', (f) => f.errorCode).equals(ErrorCode.CANCEL);

            serverWriter.writeHeadersFrame(3, [
              Header.ascii(':status', '200'),
            ], endStream: true);

            // Grant connection window credit so stream 1's tail DATA flushes.
            serverWriter.writeWindowUpdate(10000, streamId: 0);
            final tail = await nextFrame() as DataFrame;
            check(tail.header.streamId).equals(1);
            check(tail.bytes.length).equals(70000 - 65535);
            check(tail.hasEndStreamFlag).isTrue;

            serverWriter.writeHeadersFrame(1, [
              Header.ascii(':status', '200'),
            ], endStream: true);

            check(await nextFrame()).isA<GoawayFrame>();
            check(await serverReader.moveNext()).isFalse;
          }

          Future<void> clientFun() async {
            await handshakeDone.future;
            final s1 = client.makeRequest([Header.ascii(':path', '/s1')]);
            s1.sendData(List<int>.filled(70000, 1), endStream: true);

            await windowExhausted.future;

            final s2 = client.makeRequest([
              Header.ascii(':path', '/s2'),
            ], endStream: true);
            final s3 = client.makeRequest([Header.ascii(':path', '/s3')]);
            s3.terminate();

            await s2.incomingMessages.drain<void>();
            await s1.incomingMessages.drain<void>();
            await client.finish();
          }

          await Future.wait([serverFun(), clientFun()], eagerError: true);
        },
      );

      clientTest(
        'trailers-stay-behind-blocked-data-while-other-headers-bypass',
        (
          ClientTransportConnection client,
          FrameWriter serverWriter,
          StreamIterator<Frame> serverReader,
          Future<Frame> Function() nextFrame,
        ) async {
          final handshakeDone = Completer<void>();
          final windowExhausted = Completer<void>();

          Future<void> serverFun() async {
            serverWriter.writeSettingsFrame([
              Setting(Setting.SETTINGS_INITIAL_WINDOW_SIZE, 200000),
            ]);
            check(await nextFrame()).isA<SettingsFrame>();
            serverWriter.writeSettingsAckFrame();
            check(await nextFrame()).isA<SettingsFrame>();
            handshakeDone.complete();

            final req1 = await nextFrame() as HeadersFrame;
            check(req1.header.streamId).equals(1);
            var s1Bytes = 0;
            while (s1Bytes < 65535) {
              final data = await nextFrame() as DataFrame;
              check(data.header.streamId).equals(1);
              s1Bytes += data.bytes.length;
            }
            check(s1Bytes).equals(65535);
            windowExhausted.complete();

            // Stream 1 still has DATA and its trailers queued. Stream 3's
            // HEADERS may pass them, stream 1's trailers may not.
            check(await nextFrame())
                .isA<HeadersFrame>()
                .has('streamId', (f) => f.header.streamId)
                .equals(3);
            serverWriter.writeWindowUpdate(10000, streamId: 0);
            final tail = await nextFrame() as DataFrame;
            check(tail.header.streamId).equals(1);
            check(tail.bytes.length).equals(70000 - 65535);
            check(tail.hasEndStreamFlag).isFalse;
            check(await nextFrame()).isA<HeadersFrame>()
              ..has('streamId', (f) => f.header.streamId).equals(1)
              ..has('endStream', (f) => f.hasEndStreamFlag).isTrue;

            for (final streamId in [1, 3]) {
              serverWriter.writeHeadersFrame(streamId, [
                Header.ascii(':status', '200'),
              ], endStream: true);
            }
            check(await nextFrame()).isA<GoawayFrame>();
            check(await serverReader.moveNext()).isFalse;
          }

          Future<void> clientFun() async {
            await handshakeDone.future;
            final s1 = client.makeRequest([Header.ascii(':path', '/s1')]);
            s1.sendData(List<int>.filled(70000, 1));
            s1.sendHeaders([Header.ascii('x-trailer', '1')], endStream: true);

            await windowExhausted.future;
            final s2 = client.makeRequest([
              Header.ascii(':path', '/s2'),
            ], endStream: true);

            await s2.incomingMessages.drain<void>();
            await s1.incomingMessages.drain<void>();
            await client.finish();
          }

          await Future.wait([serverFun(), clientFun()], eagerError: true);
        },
      );

      test(
        'finish-and-terminate-complete-when-the-socket-write-fails',
        () async {
          // Before any of the client's bytes reach the wire, the peer has gone
          // away: every write fails and the sink's `done` never completes (as
          // with a `dart:io` Socket whose `addStream` failed).
          for (final close in [
            (ClientTransportConnection c) => c.finish(),
            (ClientTransportConnection c) => c.terminate(),
          ]) {
            final incoming = StreamController<List<int>>();
            final connection = ClientTransportConnection.viaStreams(
              incoming.stream,
              FailingSink(),
            );
            await close(connection).timeout(const Duration(seconds: 2));
            await incoming.close();
          }
        },
      );
    });
  });
}

void clientTest(
  String name,
  Future Function(
    ClientTransportConnection,
    FrameWriter,
    StreamIterator<Frame> frameReader,
    Future<Frame> Function() readNext,
  )
  func, {
  ClientSettings? settings,
}) {
  return test(name, () {
    var streams = ClientStreams(settings: settings);
    var serverReader = streams.serverConnectionFrameReader;

    Future<Frame> readNext() async {
      check(await serverReader.moveNext()).isTrue;
      return serverReader.current;
    }

    return func(
      streams.clientConnection,
      streams.serverConnectionFrameWriter,
      serverReader,
      readNext,
    );
  });
}

class ClientStreams {
  final ClientSettings? settings;
  final StreamController<List<int>> writeA = StreamController();
  final StreamController<List<int>> writeB = StreamController();

  ClientStreams({this.settings});

  Stream<List<int>> get readA => writeA.stream;
  Stream<List<int>> get readB => writeB.stream;

  StreamIterator<Frame> get serverConnectionFrameReader {
    var localSettings = ActiveSettings();
    var streamAfterConnectionPreface = readConnectionPreface(readA);
    return StreamIterator(
      FrameReader(streamAfterConnectionPreface, localSettings).startDecoding(),
    );
  }

  FrameWriter get serverConnectionFrameWriter {
    var encoder = HPackEncoder();
    var peerSettings = ActiveSettings();
    return FrameWriter(encoder, writeB, peerSettings);
  }

  ClientTransportConnection get clientConnection =>
      ClientTransportConnection.viaStreams(readB, writeA, settings: settings);
}
