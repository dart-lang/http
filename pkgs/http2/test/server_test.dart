// Copyright (c) 2015, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:http2/src/connection.dart' show Connection;
import 'package:http2/src/connection_preface.dart';
import 'package:http2/src/frames/frames.dart';
import 'package:http2/src/hpack/hpack.dart';
import 'package:http2/src/settings/settings.dart';
import 'package:http2/src/streams/stream_handler.dart' show StreamHandler;
import 'package:http2/src/sync_errors.dart';
import 'package:http2/transport.dart';
import 'package:test/scaffolding.dart';

void main() {
  group('server-tests', () {
    group('normal', () {
      serverTest('gracefull-shutdown-for-unused-connection', (
        ServerTransportConnection server,
        FrameWriter clientWriter,
        StreamIterator<Frame> clientReader,
        Future<Frame> Function() nextFrame,
      ) async {
        Future serverFun() async {
          check(await server.incomingStreams.toList()).isEmpty;
          await server.finish();
        }

        Future clientFun() async {
          check(await nextFrame()).isA<SettingsFrame>();
          clientWriter.writeSettingsAckFrame();
          clientWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();

          // Tell the server to finish.
          clientWriter.writeGoawayFrame(3, ErrorCode.NO_ERROR, []);

          // Make sure the server ended the connection.
          check(await clientReader.moveNext()).isFalse;
        }

        await Future.wait([serverFun(), clientFun()]);
      });
    });

    group('resource limits', () {
      serverTest('advertises secure defaults', (
        ServerTransportConnection server,
        FrameWriter clientWriter,
        StreamIterator<Frame> clientReader,
        Future<Frame> Function() nextFrame,
      ) async {
        final settingsFrame = await nextFrame() as SettingsFrame;
        final settings = {
          for (final setting in settingsFrame.settings)
            setting.identifier: setting.value,
        };

        check(
          settings[Setting.SETTINGS_MAX_CONCURRENT_STREAMS],
        ).equals(defaultMaxConcurrentStreams);
        check(
          settings[Setting.SETTINGS_MAX_HEADER_LIST_SIZE],
        ).equals(defaultMaxInboundHeaderListSize);

        clientWriter.writeSettingsAckFrame();
        clientWriter.writeSettingsFrame([]);
        check(await nextFrame()).isA<SettingsFrame>();
        final termination = server.terminate();
        check(await nextFrame())
            .isA<GoawayFrame>()
            .has('errorCode', (f) => f.errorCode)
            .equals(ErrorCode.NO_ERROR);
        check(await clientReader.moveNext()).isFalse;
        await termination;
      });

      serverTest(
        'enforces peer stream limit and recovers after close',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          final acceptedTwo = Completer<void>();
          final refusalObserved = Completer<void>();

          Future serverFun() async {
            final streams = StreamIterator(server.incomingStreams);
            check(await streams.moveNext()).isTrue;
            final first = streams.current;
            check(first.id).equals(1);
            check(await streams.moveNext()).isTrue;
            check(streams.current.id).equals(3);
            acceptedTwo.complete();

            await refusalObserved.future;
            first.terminate();

            check(await streams.moveNext()).isTrue;
            check(streams.current.id).equals(7);
            await server.terminate();
          }

          Future clientFun() async {
            check(await nextFrame()).isA<SettingsFrame>();
            // Deliberately withhold the ACK for the server's advertised
            // limits. Local admission must not depend on peer compliance.
            clientWriter.writeSettingsFrame([]);
            check(await nextFrame()).isA<SettingsFrame>();

            clientWriter.writeHeadersFrame(1, [Header.ascii('a', 'b')]);
            clientWriter.writeHeadersFrame(3, [Header.ascii('a', 'b')]);
            await acceptedTwo.future;

            clientWriter.writeHeadersFrame(5, [Header.ascii('a', 'b')]);
            check(await nextFrame()).isA<RstStreamFrame>()
              ..has('header.streamId', (f) => f.header.streamId).equals(5)
              ..has(
                'errorCode',
                (f) => f.errorCode,
              ).equals(ErrorCode.REFUSED_STREAM);
            refusalObserved.complete();

            check(await nextFrame())
                .isA<RstStreamFrame>()
                .has('header.streamId', (f) => f.header.streamId)
                .equals(1);
            clientWriter.writeHeadersFrame(7, [Header.ascii('a', 'b')]);
            check(await nextFrame())
                .isA<GoawayFrame>()
                .has('errorCode', (f) => f.errorCode)
                .equals(ErrorCode.NO_ERROR);
            check(await clientReader.moveNext()).isFalse;
          }

          await Future.wait([serverFun(), clientFun()]);
        },
        serverSettings: const ServerSettings(
          concurrentStreamLimit: 2,
          maxPeerStreamLimitViolations: 8,
        ),
      );

      serverTest(
        'terminates repeated peer stream-limit violations',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          Future serverFun() async {
            final streams = StreamIterator(server.incomingStreams);
            check(await streams.moveNext()).isTrue;
            check(streams.current.id).equals(1);
            check(await streams.moveNext()).isFalse;
          }

          Future clientFun() async {
            check(await nextFrame()).isA<SettingsFrame>();
            clientWriter.writeSettingsAckFrame();
            clientWriter.writeSettingsFrame([]);
            check(await nextFrame()).isA<SettingsFrame>();

            clientWriter.writeHeadersFrame(1, [Header.ascii('a', 'b')]);
            for (final streamId in [3, 5, 7]) {
              clientWriter.writeHeadersFrame(streamId, [
                Header.ascii('a', 'b'),
              ]);
              check(await nextFrame()).isA<RstStreamFrame>()
                ..has(
                  'header.streamId',
                  (f) => f.header.streamId,
                ).equals(streamId)
                ..has(
                  'errorCode',
                  (f) => f.errorCode,
                ).equals(ErrorCode.REFUSED_STREAM);
            }
            check(await nextFrame())
                .isA<GoawayFrame>()
                .has('errorCode', (f) => f.errorCode)
                .equals(ErrorCode.ENHANCE_YOUR_CALM);
            check(await clientReader.moveNext()).isFalse;
          }

          await Future.wait([serverFun(), clientFun()]);
        },
        serverSettings: const ServerSettings(
          concurrentStreamLimit: 1,
          maxPeerStreamLimitViolations: 3,
        ),
      );

      serverTest(
        'counts stream-limit violations only after settings ACK',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          Future serverFun() async {
            final streams = StreamIterator(server.incomingStreams);
            check(await streams.moveNext()).isTrue;
            check(streams.current.id).equals(1);
            check(await streams.moveNext()).isFalse;
          }

          Future expectRefused(int streamId) async {
            clientWriter.writeHeadersFrame(streamId, [Header.ascii('a', 'b')]);
            check(await nextFrame()).isA<RstStreamFrame>()
              ..has(
                'header.streamId',
                (f) => f.header.streamId,
              ).equals(streamId)
              ..has(
                'errorCode',
                (f) => f.errorCode,
              ).equals(ErrorCode.REFUSED_STREAM);
          }

          Future clientFun() async {
            check(await nextFrame()).isA<SettingsFrame>();
            clientWriter.writeSettingsFrame([]);
            check(await nextFrame()).isA<SettingsFrame>();

            clientWriter.writeHeadersFrame(1, [Header.ascii('a', 'b')]);
            for (final streamId in [3, 5, 7]) {
              await expectRefused(streamId);
            }

            clientWriter.writeSettingsAckFrame();
            for (final streamId in [9, 11, 13]) {
              await expectRefused(streamId);
            }
            check(await nextFrame())
                .isA<GoawayFrame>()
                .has('errorCode', (f) => f.errorCode)
                .equals(ErrorCode.ENHANCE_YOUR_CALM);
            check(await clientReader.moveNext()).isFalse;
          }

          await Future.wait([serverFun(), clientFun()]);
        },
        serverSettings: const ServerSettings(
          concurrentStreamLimit: 1,
          maxPeerStreamLimitViolations: 3,
        ),
      );

      serverTest(
        'rejects an oversized decoded field section before publication',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          Future serverFun() async {
            final streams = StreamIterator(server.incomingStreams);
            check(await streams.moveNext()).isTrue;
            check(streams.current.id).equals(3);
            await server.terminate();
          }

          Future clientFun() async {
            check(await nextFrame()).isA<SettingsFrame>();
            clientWriter.writeSettingsAckFrame();
            clientWriter.writeSettingsFrame([]);
            check(await nextFrame()).isA<SettingsFrame>();

            clientWriter.writeHeadersFrame(1, [Header.ascii('a', 'x' * 40)]);
            check(await nextFrame()).isA<RstStreamFrame>()
              ..has('header.streamId', (f) => f.header.streamId).equals(1)
              ..has(
                'errorCode',
                (f) => f.errorCode,
              ).equals(ErrorCode.ENHANCE_YOUR_CALM);

            clientWriter.writeHeadersFrame(3, [Header.ascii('a', 'b')]);
            check(await nextFrame()).isA<GoawayFrame>();
            check(await clientReader.moveNext()).isFalse;
          }

          await Future.wait([serverFun(), clientFun()]);
        },
        serverSettings: const ServerSettings(maxInboundHeaderListSize: 64),
      );

      serverTest('rejects oversized trailers without publishing them', (
        ServerTransportConnection server,
        FrameWriter clientWriter,
        StreamIterator<Frame> clientReader,
        Future<Frame> Function() nextFrame,
      ) async {
        Future serverFun() async {
          final streams = StreamIterator(server.incomingStreams);
          check(await streams.moveNext()).isTrue;
          final messages = StreamIterator(streams.current.incomingMessages);
          check(await messages.moveNext()).isTrue;
          final initial = messages.current as HeadersStreamMessage;
          check(initial.headers).length.equals(1);
          check(initial.headers.single.value).deepEquals(ascii.encode('b'));
          await check(messages.moveNext()).throws<StreamException>();
          await server.terminate();
        }

        Future clientFun() async {
          check(await nextFrame()).isA<SettingsFrame>();
          clientWriter.writeSettingsAckFrame();
          clientWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();

          clientWriter.writeHeadersFrame(1, [
            Header.ascii('a', 'b'),
          ], endStream: false);
          clientWriter.writeHeadersFrame(1, [
            Header.ascii('trailer', 'x' * 40),
          ]);
          check(await nextFrame()).isA<RstStreamFrame>()
            ..has('header.streamId', (f) => f.header.streamId).equals(1)
            ..has(
              'errorCode',
              (f) => f.errorCode,
            ).equals(ErrorCode.ENHANCE_YOUR_CALM);
          check(await nextFrame()).isA<GoawayFrame>();
          check(await clientReader.moveNext()).isFalse;
        }

        await Future.wait([serverFun(), clientFun()]);
      }, serverSettings: const ServerSettings(maxInboundHeaderListSize: 64));

      test('terminates an oversized compressed field block', () async {
        final streams = ClientErrorStreams(
          const ServerSettings(maxInboundHeaderBlockSize: 2),
        );
        final server = streams.serverConnection;
        final incoming = server.incomingStreams.toList();
        final clientReader = streams.clientConnectionFrameReader;

        streams.writeConnectionPreface();

        check(await clientReader.moveNext()).isTrue;
        check(clientReader.current).isA<SettingsFrame>();
        streams.writeRawFrame(
          type: FrameType.SETTINGS,
          flags: SettingsFrame.FLAG_ACK,
          streamId: 0,
          payload: const [],
        );
        streams.writeRawFrame(
          type: FrameType.SETTINGS,
          flags: 0,
          streamId: 0,
          payload: const [],
        );
        check(await clientReader.moveNext()).isTrue;
        check(clientReader.current).isA<SettingsFrame>();

        streams.writeRawFrame(
          type: FrameType.HEADERS,
          flags: HeadersFrame.FLAG_END_HEADERS,
          streamId: 1,
          payload: [0x84, 0x84, 0x84],
        );

        check(await clientReader.moveNext()).isTrue;
        check(clientReader.current)
            .isA<GoawayFrame>()
            .has('errorCode', (f) => f.errorCode)
            .equals(ErrorCode.ENHANCE_YOUR_CALM);
        check(await clientReader.moveNext()).isFalse;
        check(await incoming).isEmpty;
      });

      test('terminates an incomplete field block after the timeout', () async {
        final streams = ClientErrorStreams(
          const ServerSettings(
            inboundHeaderBlockTimeout: Duration(milliseconds: 50),
          ),
        );
        final server = streams.serverConnection;
        final incoming = server.incomingStreams.toList();
        final clientReader = streams.clientConnectionFrameReader;

        streams.writeConnectionPreface();

        check(await clientReader.moveNext()).isTrue;
        check(clientReader.current).isA<SettingsFrame>();
        streams.writeRawFrame(
          type: FrameType.SETTINGS,
          flags: SettingsFrame.FLAG_ACK,
          streamId: 0,
          payload: const [],
        );
        streams.writeRawFrame(
          type: FrameType.SETTINGS,
          flags: 0,
          streamId: 0,
          payload: const [],
        );
        check(await clientReader.moveNext()).isTrue;
        check(clientReader.current).isA<SettingsFrame>();

        streams.writeRawFrame(
          type: FrameType.HEADERS,
          flags: 0,
          streamId: 1,
          payload: [0x84],
        );

        check(await clientReader.moveNext()).isTrue;
        check(clientReader.current)
            .isA<GoawayFrame>()
            .has('errorCode', (f) => f.errorCode)
            .equals(ErrorCode.ENHANCE_YOUR_CALM);
        check(await clientReader.moveNext()).isFalse;
        check(await incoming).isEmpty;
      });

      test(
        'starts the field-block timeout before payload completion',
        () async {
          final streams = ClientErrorStreams(
            const ServerSettings(
              inboundHeaderBlockTimeout: Duration(milliseconds: 50),
            ),
          );
          final server = streams.serverConnection;
          final incoming = server.incomingStreams.toList();
          final clientReader = streams.clientConnectionFrameReader;

          streams.writeConnectionPreface();

          check(await clientReader.moveNext()).isTrue;
          check(clientReader.current).isA<SettingsFrame>();
          streams.writeRawFrame(
            type: FrameType.SETTINGS,
            flags: SettingsFrame.FLAG_ACK,
            streamId: 0,
            payload: const [],
          );
          streams.writeRawFrame(
            type: FrameType.SETTINGS,
            flags: 0,
            streamId: 0,
            payload: const [],
          );
          check(await clientReader.moveNext()).isTrue;
          check(clientReader.current).isA<SettingsFrame>();

          streams.writeRawFrameHeader(
            length: 16,
            type: FrameType.HEADERS,
            flags: HeadersFrame.FLAG_END_HEADERS,
            streamId: 1,
          );

          check(await clientReader.moveNext()).isTrue;
          check(clientReader.current)
              .isA<GoawayFrame>()
              .has('errorCode', (f) => f.errorCode)
              .equals(ErrorCode.ENHANCE_YOUR_CALM);
          check(await clientReader.moveNext()).isFalse;
          check(await incoming).isEmpty;
        },
      );

      serverTest(
        'terminates a peer that does not read the acknowledgements of its '
        'pings',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          final queued = await expectTerminatedWhileNotReading(
            server,
            clientWriter,
            clientReader,
            nextFrame,
            () {
              for (var i = 0; i <= FrameWriter.maxQueuedReplyFrames; i++) {
                clientWriter.writePingFrame(i);
              }
            },
          );
          check(queued).length.equals(FrameWriter.maxQueuedReplyFrames);
          check(queued).every(
            .it()
              ..isA<PingFrame>().has('hasAckFlag', (f) => f.hasAckFlag).isTrue,
          );
        },
      );

      serverTest(
        'terminates a peer that does not read the acknowledgements of its '
        'settings',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          final queued = await expectTerminatedWhileNotReading(
            server,
            clientWriter,
            clientReader,
            nextFrame,
            () {
              for (var i = 0; i <= FrameWriter.maxQueuedReplyFrames; i++) {
                clientWriter.writeSettingsFrame([]);
              }
            },
          );
          check(queued).length.equals(FrameWriter.maxQueuedReplyFrames);
          check(queued).every(
            .it()
              ..isA<SettingsFrame>()
                  .has('hasAckFlag', (f) => f.hasAckFlag)
                  .isTrue,
          );
        },
      );

      serverTest(
        'terminates a peer that does not read the RST_STREAM frames sent in '
        'reply to its frames',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          final queued = await expectTerminatedWhileNotReading(
            server,
            clientWriter,
            clientReader,
            nextFrame,
            () {
              // Every DATA frame on the closed stream 3 is a stream error of
              // type STREAM_CLOSED (RFC 9113 section 6.1), even an empty one,
              // which uses no flow-control window.
              clientWriter
                ..writeHeadersFrame(3, [
                  Header.ascii('a', 'b'),
                ], endStream: false)
                ..writeRstStreamFrame(3, ErrorCode.CANCEL);
              for (var i = 0; i <= FrameWriter.maxQueuedReplyFrames; i++) {
                clientWriter.writeDataFrame(3, const []);
              }
            },
          );
          check(queued).length.equals(FrameWriter.maxQueuedReplyFrames);
          check(queued).every(
            .it()..isA<RstStreamFrame>(
              .it()
                ..has('header.streamId', (f) => f.header.streamId).equals(3)
                ..has(
                  'errorCode',
                  (f) => f.errorCode,
                ).equals(ErrorCode.STREAM_CLOSED),
            ),
          );
        },
      );

      serverTest(
        'terminates a peer that resets the streams it opens too fast',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          // Twice the burst: the bucket refills by just 33 per second while the
          // server handles them.
          const resets = 2 * StreamHandler.maxPeerStreamResetBurst;

          Future serverFun() async {
            var streams = 0;
            await for (final _ in server.incomingStreams) {
              // Only reached if the server let the peer reset all its streams.
              if (++streams == resets) unawaited(server.terminate());
            }
          }

          Future clientFun() async {
            check(await nextFrame()).isA<SettingsFrame>();
            clientWriter.writeSettingsAckFrame();
            clientWriter.writeSettingsFrame([]);
            check(await nextFrame()).isA<SettingsFrame>();

            for (var i = 0; i < resets; i++) {
              final streamId = 2 * i + 1;
              clientWriter
                ..writeHeadersFrame(streamId, [
                  Header.ascii('a', 'b'),
                ], endStream: false)
                ..writeRstStreamFrame(streamId, ErrorCode.CANCEL);
            }
            check(await nextFrame())
                .isA<GoawayFrame>()
                .has('errorCode', (f) => f.errorCode)
                .equals(ErrorCode.ENHANCE_YOUR_CALM);
            check(await clientReader.moveNext()).isFalse;
          }

          await Future.wait([serverFun(), clientFun()]);
        },
      );

      serverTest(
        'terminates a peer that makes this endpoint reset the streams it opens '
        'too fast',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          const resets = 2 * StreamHandler.maxPeerStreamResetBurst;
          final terminatedErrorCodes = <int?>[];

          Future serverFun() async {
            var streams = 0;
            await for (final stream in server.incomingStreams) {
              stream.onTerminated = terminatedErrorCodes.add;
              // Only reached if the server let the peer reset all its streams.
              if (++streams == resets) unawaited(server.terminate());
            }
          }

          Future clientFun() async {
            check(await nextFrame()).isA<SettingsFrame>();
            clientWriter.writeSettingsAckFrame();
            clientWriter.writeSettingsFrame([]);
            check(await nextFrame()).isA<SettingsFrame>();

            // Open each stream half-closed (END_STREAM) and then send a DATA
            // frame on it: a stream error of type STREAM_CLOSED (RFC 9113
            // section 5.1) that makes the server reset the stream with
            // RST_STREAM ("MadeYouReset", CVE-2025-8671). Read the replies so
            // maxQueuedReplyFrames is never reached.
            Frame? terminal;
            for (var i = 0; i < resets && terminal == null; i++) {
              final streamId = 2 * i + 1;
              clientWriter
                ..writeHeadersFrame(streamId, [
                  Header.ascii('a', 'b'),
                ], endStream: true)
                ..writeDataFrame(streamId, const []);
              final reply = await nextFrame();
              if (reply is GoawayFrame) {
                terminal = reply;
              } else {
                check(reply)
                    .isA<RstStreamFrame>()
                    .has('errorCode', (f) => f.errorCode)
                    .equals(ErrorCode.STREAM_CLOSED);
              }
            }
            terminal ??= await nextFrame();
            check(terminal)
                .isA<GoawayFrame>()
                .has('errorCode', (f) => f.errorCode)
                .equals(ErrorCode.ENHANCE_YOUR_CALM);
            check(await clientReader.moveNext()).isFalse;
            check(terminatedErrorCodes).isNotEmpty;
            check(
              terminatedErrorCodes,
            ).every(.it()..equals(ErrorCode.STREAM_CLOSED));
          }

          await Future.wait([serverFun(), clientFun()]);
        },
      );

      serverTest(
        'counts peer streams whose response is blocked on a zero window',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          Future serverFun() async {
            await for (final stream in server.incomingStreams) {
              await stream.incomingMessages.drain<void>();
              stream
                ..sendHeaders([Header.ascii(':status', '200')])
                ..sendData([1, 2, 3, 4, 5], endStream: true);
            }
          }

          Future clientFun() async {
            try {
              check(await nextFrame()).isA<SettingsFrame>();
              clientWriter.writeSettingsAckFrame();
              // Zero initial window: the server can send HEADERS, but its
              // END_STREAM DATA stays queued, so the streams remain half-closed
              // (remote) on the wire (RFC 9113 section 5.1, CVE-2023-26964 /
              // CVE-2023-45802).
              clientWriter.writeSettingsFrame([
                Setting(Setting.SETTINGS_INITIAL_WINDOW_SIZE, 0),
              ]);
              check(await nextFrame()).isA<SettingsFrame>();

              for (final streamId in [1, 3]) {
                clientWriter.writeHeadersFrame(streamId, [
                  Header.ascii('a', 'b'),
                ], endStream: true);
                check(await nextFrame())
                    .isA<HeadersFrame>()
                    .has('header.streamId', (f) => f.header.streamId)
                    .equals(streamId);
              }

              // Stream 5 exceeds concurrentStreamLimit (2) because streams 1
              // and 3 have not sent END_STREAM yet.
              clientWriter.writeHeadersFrame(5, [
                Header.ascii('a', 'b'),
              ], endStream: true);
              check(await nextFrame()).isA<RstStreamFrame>()
                ..has('header.streamId', (f) => f.header.streamId).equals(5)
                ..has(
                  'errorCode',
                  (f) => f.errorCode,
                ).equals(ErrorCode.REFUSED_STREAM);

              // Granting window credit to stream 1 lets its END_STREAM DATA go
              // out, freeing a slot for stream 7.
              clientWriter.writeWindowUpdate(5, streamId: 1);
              check(await nextFrame()).isA<DataFrame>()
                ..has('header.streamId', (f) => f.header.streamId).equals(1)
                ..has('hasEndStreamFlag', (f) => f.hasEndStreamFlag).isTrue;

              clientWriter.writeHeadersFrame(7, [
                Header.ascii('a', 'b'),
              ], endStream: true);
              check(await nextFrame())
                  .isA<HeadersFrame>()
                  .has('header.streamId', (f) => f.header.streamId)
                  .equals(7);
            } finally {
              unawaited(server.terminate());
            }
            while (await clientReader.moveNext()) {}
          }

          await Future.wait([serverFun(), clientFun()]);
        },
        serverSettings: const ServerSettings(concurrentStreamLimit: 2),
      );

      serverTest(
        'sends empty end-stream DATA when the peer stream window is negative',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          final shrunkWindow = Completer<void>();

          Future serverFun() async {
            try {
              final streams = StreamIterator(server.incomingStreams);
              check(await streams.moveNext()).isTrue;
              final stream = streams.current;
              await stream.incomingMessages.drain<void>();
              stream
                ..sendHeaders([Header.ascii(':status', '200')])
                ..sendData([1, 2, 3, 4, 5]);
              await shrunkWindow.future;
              // Closing outgoingMessages sends a 0-byte DATA frame with
              // END_STREAM, which RFC 9113 section 6.9.1 permits even when the
              // send window is zero or negative.
              await stream.outgoingMessages.close();
              await server.finish();
            } catch (_) {
              unawaited(server.terminate());
              rethrow;
            }
          }

          Future clientFun() async {
            check(await nextFrame()).isA<SettingsFrame>();
            clientWriter.writeSettingsAckFrame();
            clientWriter.writeSettingsFrame([
              Setting(Setting.SETTINGS_INITIAL_WINDOW_SIZE, 5),
            ]);
            check(await nextFrame()).isA<SettingsFrame>();

            clientWriter.writeHeadersFrame(1, [
              Header.ascii('a', 'b'),
            ], endStream: true);
            check(await nextFrame()).isA<HeadersFrame>();
            check(await nextFrame()).isA<DataFrame>();

            // Lowering SETTINGS_INITIAL_WINDOW_SIZE to 0 makes stream 1's send
            // window -5 (RFC 9113 section 6.9.2).
            clientWriter.writeSettingsFrame([
              Setting(Setting.SETTINGS_INITIAL_WINDOW_SIZE, 0),
            ]);
            check(await nextFrame()).isA<SettingsFrame>();
            shrunkWindow.complete();

            check(await nextFrame()).isA<DataFrame>()
              ..has('bytes', (f) => f.bytes).isEmpty
              ..has('hasEndStreamFlag', (f) => f.hasEndStreamFlag).isTrue;
            check(await nextFrame())
                .isA<GoawayFrame>()
                .has('errorCode', (f) => f.errorCode)
                .equals(ErrorCode.NO_ERROR);
            check(await clientReader.moveNext()).isFalse;
          }

          await Future.wait([serverFun(), clientFun()]);
        },
      );

      serverTest(
        'enforces connection flow control on ignored DATA and does not inflate '
        'the receive window',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          final sub = server.incomingStreams.listen((_) {});
          check(await nextFrame()).isA<SettingsFrame>();
          clientWriter.writeSettingsAckFrame();
          clientWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();

          // Ignored DATA on non-existent stream 3 is replenished, so the
          // connection window stays 65535 - it must not grow to 65535 + 10000.
          clientWriter.writeDataFrame(3, List<int>.filled(10000, 0));
          check(await nextFrame()).isA<WindowUpdateFrame>();
          check(await nextFrame()).isA<RstStreamFrame>();

          // Open stream 1 without reading its incomingMessages, then send
          // 65536 bytes (> 65535 connection window) across frames.
          clientWriter
            ..writeHeadersFrame(1, [Header.ascii('a', 'b')], endStream: false)
            ..writeDataFrame(1, List<int>.filled(16384, 0))
            ..writeDataFrame(1, List<int>.filled(16384, 0))
            ..writeDataFrame(1, List<int>.filled(16384, 0))
            ..writeDataFrame(1, List<int>.filled(16384, 0));
          final frameFuture = nextFrame();
          await pumpEventQueue();
          // Only reached if the server inflated its receive window above 65535.
          unawaited(server.terminate());

          check(await frameFuture)
              .isA<GoawayFrame>()
              .has('errorCode', (f) => f.errorCode)
              .equals(ErrorCode.FLOW_CONTROL_ERROR);
          await sub.cancel();
        },
      );

      test('counts DATA padding toward flow control and checks stream window '
          'while paused', () async {
        final streams = ClientErrorStreams(
          const ServerSettings(streamWindowSize: 100),
        );
        final server = streams.serverConnection;
        final sub = server.incomingStreams.listen((_) {});
        final clientReader = streams.clientConnectionFrameReader;

        Future<Frame> nextFrame() async {
          check(await clientReader.moveNext()).isTrue;
          return clientReader.current;
        }

        streams.writeConnectionPreface();
        check(await nextFrame()).isA<SettingsFrame>();
        streams.writeRawFrame(
          type: FrameType.SETTINGS,
          flags: SettingsFrame.FLAG_ACK,
          streamId: 0,
          payload: const [],
        );
        streams.writeRawFrame(
          type: FrameType.SETTINGS,
          flags: 0,
          streamId: 0,
          payload: const [],
        );
        check(await nextFrame()).isA<SettingsFrame>();

        // Open stream 1 without reading its incomingMessages, then send a
        // padded 0-data DATA frame whose 1-byte Pad Length + 100 pad bytes
        // (101 bytes total) exceed the 100-byte stream window (RFC 9113
        // section 6.1).
        final frameFuture = nextFrame();
        streams.writeRawFrame(
          type: FrameType.HEADERS,
          flags: HeadersFrame.FLAG_END_HEADERS,
          streamId: 1,
          payload: HPackEncoder().encode([Header.ascii('a', 'b')]),
        );
        streams.writeRawFrame(
          type: FrameType.DATA,
          flags: DataFrame.FLAG_PADDED,
          streamId: 1,
          payload: [100, ...List<int>.filled(100, 0)],
        );
        await pumpEventQueue();
        unawaited(server.terminate());

        check(await frameFuture)
            .isA<GoawayFrame>()
            .has('errorCode', (f) => f.errorCode)
            .equals(ErrorCode.FLOW_CONTROL_ERROR);
        await sub.cancel();
      });

      serverTest('rejects a SETTINGS frame with too many entries', (
        ServerTransportConnection server,
        FrameWriter clientWriter,
        StreamIterator<Frame> clientReader,
        Future<Frame> Function() nextFrame,
      ) async {
        final sub = server.incomingStreams.listen((_) {});
        check(await nextFrame()).isA<SettingsFrame>();
        clientWriter.writeSettingsAckFrame();
        clientWriter.writeSettingsFrame([]);
        check(await nextFrame()).isA<SettingsFrame>();

        // CVE-2020-11080: a single SETTINGS frame carrying more than
        // maxSettingsPerFrame entries is rejected with ENHANCE_YOUR_CALM.
        clientWriter.writeSettingsFrame(
          List<Setting>.filled(
            SettingsHandler.maxSettingsPerFrame + 1,
            Setting(Setting.SETTINGS_INITIAL_WINDOW_SIZE, 65535),
          ),
        );
        check(await nextFrame())
            .isA<GoawayFrame>()
            .has('errorCode', (f) => f.errorCode)
            .equals(ErrorCode.ENHANCE_YOUR_CALM);
        await sub.cancel();
      });

      serverTest(
        'terminates a peer that floods control frames while reading replies',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          const floodFrames = 2 * Connection.maxControlFrameBurst;
          final sub = server.incomingStreams.listen((_) {});
          check(await nextFrame()).isA<SettingsFrame>();
          clientWriter.writeSettingsAckFrame();
          clientWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();

          // CVE-2019-9512: send non-ACK PING frames while draining every PING
          // ACK so maxQueuedReplyFrames is never reached.
          Frame? terminal;
          for (var i = 0; i < floodFrames && terminal == null; i++) {
            clientWriter.writePingFrame(i);
            final reply = await nextFrame();
            if (reply is GoawayFrame) {
              terminal = reply;
            } else {
              check(
                reply,
              ).isA<PingFrame>().has('hasAckFlag', (f) => f.hasAckFlag).isTrue;
            }
          }
          if (terminal == null) {
            unawaited(server.terminate());
            terminal = await nextFrame();
          }
          check(terminal)
              .isA<GoawayFrame>()
              .has('errorCode', (f) => f.errorCode)
              .equals(ErrorCode.ENHANCE_YOUR_CALM);
          await sub.cancel();
        },
      );

      serverTest(
        'rejects zero WINDOW_UPDATE increments and scopes stream overflow to '
        'the stream',
        (
          ServerTransportConnection server,
          FrameWriter clientWriter,
          StreamIterator<Frame> clientReader,
          Future<Frame> Function() nextFrame,
        ) async {
          final sub = server.incomingStreams.listen((_) {});
          check(await nextFrame()).isA<SettingsFrame>();
          clientWriter.writeSettingsAckFrame();
          clientWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();

          clientWriter
            ..writeHeadersFrame(1, [Header.ascii('a', 'b')], endStream: false)
            ..writeHeadersFrame(3, [Header.ascii('a', 'b')], endStream: false)
            ..writeHeadersFrame(5, [Header.ascii('a', 'b')], endStream: false);

          // RFC 9113 section 6.9: zero increment on a stream is a stream error
          // of type PROTOCOL_ERROR.
          clientWriter
            ..writeWindowUpdate(0, streamId: 1)
            ..writePingFrame(1);
          check(await nextFrame()).isA<RstStreamFrame>()
            ..has('header.streamId', (f) => f.header.streamId).equals(1)
            ..has(
              'errorCode',
              (f) => f.errorCode,
            ).equals(ErrorCode.PROTOCOL_ERROR);
          check(await nextFrame()).isA<PingFrame>();

          // RFC 9113 section 6.9.1: overflowing a stream window (> 2^31 - 1)
          // resets only that stream with FLOW_CONTROL_ERROR, leaving stream 5
          // open.
          clientWriter.writeWindowUpdate(0x7fffffff, streamId: 3);
          check(await nextFrame()).isA<RstStreamFrame>()
            ..has('header.streamId', (f) => f.header.streamId).equals(3)
            ..has(
              'errorCode',
              (f) => f.errorCode,
            ).equals(ErrorCode.FLOW_CONTROL_ERROR);

          // RFC 9113 section 6.9: zero increment on stream 0 is a connection
          // error of type PROTOCOL_ERROR.
          final frameFuture = nextFrame();
          clientWriter.writeWindowUpdate(0, streamId: 0);
          await pumpEventQueue();
          unawaited(server.terminate());
          check(await frameFuture)
              .isA<GoawayFrame>()
              .has('errorCode', (f) => f.errorCode)
              .equals(ErrorCode.PROTOCOL_ERROR);
          await sub.cancel();
        },
      );
    });

    group('client-errors', () {
      serverTest('no-settings-frame-at-beginning', (
        ServerTransportConnection server,
        FrameWriter clientWriter,
        StreamIterator<Frame> clientReader,
        Future<Frame> Function() nextFrame,
      ) async {
        Future serverFun() async {
          // TODO: Do we want to get an error in this case?
          check(await server.incomingStreams.toList()).isEmpty;
          await server.finish();
        }

        Future clientFun() async {
          check(await nextFrame()).isA<SettingsFrame>();

          // Write headers frame to open a new stream
          clientWriter.writeHeadersFrame(1, [], endStream: true);

          // Make sure the client gets a [GoawayFrame] frame.
          check(await nextFrame())
              .isA<GoawayFrame>()
              .has('errorCode', (f) => f.errorCode)
              .equals(ErrorCode.PROTOCOL_ERROR);

          // Make sure the server ended the connection.
          check(await clientReader.moveNext()).isFalse;
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      serverTest('data-frame-for-invalid-stream', (
        ServerTransportConnection server,
        FrameWriter clientWriter,
        StreamIterator<Frame> clientReader,
        Future<Frame> Function() nextFrame,
      ) async {
        Future serverFun() async {
          await server.incomingStreams.toList();
          await server.finish();
        }

        Future clientFun() async {
          check(await nextFrame()).isA<SettingsFrame>();
          clientWriter.writeSettingsAckFrame();
          clientWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();

          // Write data frame to non-existent stream.
          clientWriter.writeDataFrame(3, [1, 2, 3]);

          // Make sure the client gets a [RstStreamFrame] frame.
          var frame = await nextFrame();
          check(frame).isA<WindowUpdateFrame>();
          check(await nextFrame()).isA<RstStreamFrame>()
            ..has(
              'errorCode',
              (f) => f.errorCode,
            ).equals(ErrorCode.STREAM_CLOSED)
            ..has('header.streamId', (f) => f.header.streamId).equals(3);

          // Tell the server to finish.
          clientWriter.writeGoawayFrame(3, ErrorCode.NO_ERROR, []);

          // Make sure the server ended the connection.
          check(await clientReader.moveNext()).isFalse;
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      serverTest('data-frame-after-stream-closed', (
        ServerTransportConnection server,
        FrameWriter clientWriter,
        StreamIterator<Frame> clientReader,
        Future<Frame> Function() nextFrame,
      ) async {
        Future serverFun() async {
          await server.incomingStreams.toList();
          await server.finish();
        }

        Future clientFun() async {
          check(await nextFrame()).isA<SettingsFrame>();
          clientWriter.writeSettingsAckFrame();
          clientWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();

          clientWriter.writeHeadersFrame(3, [
            Header.ascii('a', 'b'),
          ], endStream: true);

          // Write data frame to non-existent stream (stream 3 was closed
          // above).
          clientWriter.writeDataFrame(3, [1, 2, 3]);

          // Make sure the client gets a [RstStreamFrame] frame.
          check(await nextFrame()).isA<RstStreamFrame>()
            ..has(
              'errorCode',
              (f) => f.errorCode,
            ).equals(ErrorCode.STREAM_CLOSED)
            ..has('header.streamId', (f) => f.header.streamId).equals(3);

          // Tell the server to finish.
          clientWriter.writeGoawayFrame(3, ErrorCode.NO_ERROR, []);

          // Make sure the server ended the connection.
          check(await clientReader.moveNext()).isFalse;
        }

        await Future.wait([serverFun(), clientFun()]);
      });

      test(
        'ignores-priority-and-unknown-frames-on-open-and-idle-streams',
        () async {
          final streams = ClientErrorStreams();
          final server = streams.serverConnection;
          final clientReader = streams.clientConnectionFrameReader;
          final encoder = HPackEncoder();

          Future<Frame> nextFrame() async {
            check(await clientReader.moveNext()).isTrue;
            return clientReader.current;
          }

          Future<void> serverFun() async {
            final it = StreamIterator(server.incomingStreams);
            check(await it.moveNext()).isTrue;
            final stream = it.current;
            final messages = await stream.incomingMessages.toList();
            check(messages).length.equals(2);
            check(messages[0]).isA<HeadersStreamMessage>();
            check(messages[1]).isA<DataStreamMessage>();
            stream.sendHeaders([
              Header.ascii(':status', '200'),
            ], endStream: true);
            check(await it.moveNext()).isFalse;
            await server.finish();
          }

          Future<void> clientFun() async {
            streams.writeConnectionPreface();
            check(await nextFrame()).isA<SettingsFrame>();
            streams.writeRawFrame(
              type: FrameType.SETTINGS,
              flags: SettingsFrame.FLAG_ACK,
              streamId: 0,
              payload: const [],
            );
            streams.writeRawFrame(
              type: FrameType.SETTINGS,
              flags: 0,
              streamId: 0,
              payload: const [],
            );
            check(await nextFrame()).isA<SettingsFrame>();

            streams.writeRawFrame(
              type: FrameType.HEADERS,
              flags: HeadersFrame.FLAG_END_HEADERS,
              streamId: 1,
              payload: encoder.encode([Header.ascii('a', 'b')]),
            );
            // Send PRIORITY on open stream 1 and unknown frame (0xfa) on open
            // stream 1 and idle stream 5.
            streams.writeRawFrame(
              type: FrameType.PRIORITY,
              flags: 0,
              streamId: 1,
              payload: const [0, 0, 0, 0, 16],
            );
            streams.writeRawFrame(
              type: 0xfa,
              flags: 0,
              streamId: 1,
              payload: const [1, 2],
            );
            streams.writeRawFrame(
              type: 0xfa,
              flags: 0,
              streamId: 5,
              payload: const [],
            );
            streams.writeRawFrame(
              type: FrameType.DATA,
              flags: DataFrame.FLAG_END_STREAM,
              streamId: 1,
              payload: const [42],
            );

            check(await nextFrame()).isA<WindowUpdateFrame>();
            check(await nextFrame()).isA<WindowUpdateFrame>();
            check(await nextFrame()).isA<HeadersFrame>();

            streams.writeRawFrame(
              type: FrameType.GOAWAY,
              flags: 0,
              streamId: 0,
              payload: const [0, 0, 0, 1, 0, 0, 0, 0],
            );
            check(await clientReader.moveNext()).isFalse;
          }

          await Future.wait([serverFun(), clientFun()]);
        },
      );

      test('rejects-control-frames-with-nonzero-stream-id', () async {
        for (final frameType in [
          FrameType.SETTINGS,
          FrameType.PING,
          FrameType.GOAWAY,
        ]) {
          final streams = ClientErrorStreams();
          final server = streams.serverConnection;
          final incoming = server.incomingStreams.toList();
          final clientReader = streams.clientConnectionFrameReader;

          Future<Frame> nextFrame() async {
            check(await clientReader.moveNext()).isTrue;
            return clientReader.current;
          }

          streams.writeConnectionPreface();
          check(await nextFrame()).isA<SettingsFrame>();
          streams.writeRawFrame(
            type: FrameType.SETTINGS,
            flags: SettingsFrame.FLAG_ACK,
            streamId: 0,
            payload: const [],
          );
          streams.writeRawFrame(
            type: FrameType.SETTINGS,
            flags: 0,
            streamId: 0,
            payload: const [],
          );
          check(await nextFrame()).isA<SettingsFrame>();

          final payload = switch (frameType) {
            FrameType.SETTINGS => const <int>[],
            FrameType.PING => const <int>[0, 0, 0, 0, 0, 0, 0, 1],
            FrameType.GOAWAY => const <int>[0, 0, 0, 0, 0, 0, 0, 0],
            _ => const <int>[],
          };
          streams.writeRawFrame(
            type: frameType,
            flags: 0,
            streamId: 1,
            payload: payload,
          );

          check(await nextFrame())
              .isA<GoawayFrame>()
              .has('errorCode', (f) => f.errorCode)
              .equals(ErrorCode.PROTOCOL_ERROR);
          check(await clientReader.moveNext()).isFalse;
          check(await incoming).isEmpty;
        }
      });
    });

    group('server-errors', () {
      serverTest('server-resets-stream', (
        ServerTransportConnection server,
        FrameWriter clientWriter,
        StreamIterator<Frame> clientReader,
        Future<Frame> Function() nextFrame,
      ) async {
        Future serverFun() async {
          var it = StreamIterator(server.incomingStreams);
          check(await it.moveNext()).isTrue;

          TransportStream stream = it.current;
          stream.terminate();

          check(await it.moveNext()).isFalse;

          await server.finish();
        }

        Future clientFun() async {
          check(await nextFrame()).isA<SettingsFrame>();
          clientWriter.writeSettingsAckFrame();
          clientWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();

          clientWriter.writeHeadersFrame(1, [
            Header.ascii('a', 'b'),
          ], endStream: false);

          // Make sure the client gets a [RstStreamFrame] frame.
          check(await nextFrame()).isA<RstStreamFrame>()
            ..has('errorCode', (f) => f.errorCode).equals(ErrorCode.CANCEL)
            ..has('header.streamId', (f) => f.header.streamId).equals(1);

          // Tell the server to finish.
          clientWriter.writeGoawayFrame(3, ErrorCode.NO_ERROR, []);

          // Make sure the server ended the connection.
          check(await clientReader.moveNext()).isFalse;
        }

        await Future.wait([serverFun(), clientFun()]);
      });
    });

    group('max-concurrent-streams', () {
      test('exceeding-max-concurrent-streams', () async {
        var writeA = StreamController<List<int>>();
        var writeB = StreamController<List<int>>();

        var server = ServerTransportConnection.viaStreams(
          writeB.stream,
          writeA,
          settings: const ServerSettings(concurrentStreamLimit: 2),
        );

        var localSettings = ActiveSettings();
        var clientReader = StreamIterator(
          FrameReader(writeA.stream, localSettings).startDecoding(),
        );

        Future<Frame> nextFrame() async {
          check(await clientReader.moveNext()).isTrue;
          return clientReader.current;
        }

        var encoder = HPackEncoder();
        var peerSettings = ActiveSettings();
        writeB.add(CONNECTION_PREFACE);
        var clientWriter = FrameWriter(encoder, writeB, peerSettings);

        var clientDone = Completer<void>();

        Future serverFun() async {
          var incoming = <ServerTransportStream>[];
          var subscription = server.incomingStreams.listen(incoming.add);

          await clientDone.future;

          check(incoming).length.equals(2);
          await subscription.cancel();
          await server.terminate();
        }

        Future clientFun() async {
          check(await nextFrame()).isA<SettingsFrame>();
          clientWriter.writeSettingsAckFrame();
          clientWriter.writeSettingsFrame([]);
          check(await nextFrame()).isA<SettingsFrame>();

          clientWriter.writeHeadersFrame(1, [
            Header.ascii('a', 'b'),
          ], endStream: false);
          clientWriter.writeHeadersFrame(3, [
            Header.ascii('a', 'b'),
          ], endStream: false);
          clientWriter.writeHeadersFrame(5, [
            Header.ascii('a', 'b'),
          ], endStream: false);

          var frame = await nextFrame();
          check(frame).isA<RstStreamFrame>()
            ..has(
              'errorCode',
              (f) => f.errorCode,
            ).equals(ErrorCode.REFUSED_STREAM)
            ..has('header.streamId', (f) => f.header.streamId).equals(5);

          clientDone.complete();

          var hasGoaway = await clientReader.moveNext();
          check(hasGoaway).isTrue;
          check(clientReader.current).isA<GoawayFrame>();

          var closed = await clientReader.moveNext();
          check(closed).isFalse;
        }

        await [serverFun(), clientFun()].wait;
      });
    });
  });
}

/// Lets [flood] write frames to the server while the client reads nothing,
/// and expects the server to terminate the connection with
/// `ENHANCE_YOUR_CALM` rather than queue its replies without limit.
///
/// Returns the frames the server had queued, which are still delivered.
Future<List<Frame>> expectTerminatedWhileNotReading(
  ServerTransportConnection server,
  FrameWriter clientWriter,
  StreamIterator<Frame> clientReader,
  Future<Frame> Function() nextFrame,
  void Function() flood,
) async {
  check(await nextFrame()).isA<SettingsFrame>();
  clientWriter.writeSettingsAckFrame();
  clientWriter.writeSettingsFrame([]);
  check(await nextFrame()).isA<SettingsFrame>();

  // An open stream reports the error the connection is terminated with.
  final streams = StreamIterator(server.incomingStreams);
  clientWriter.writeHeadersFrame(1, [Header.ascii('a', 'b')], endStream: false);
  check(await streams.moveNext()).isTrue;
  Object? error;
  streams.current.incomingMessages.listen(
    null,
    onError: (Object e) => error = e,
  );

  // The client does not call `nextFrame()` until the server is done, so the
  // server's frames cannot be written.
  flood();
  await pumpEventQueue();
  check(error)
      .isA<TransportConnectionException>()
      .has('errorCode', (e) => e.errorCode)
      .equals(ErrorCode.ENHANCE_YOUR_CALM);

  final queued = <Frame>[];
  while (await clientReader.moveNext()) {
    queued.add(clientReader.current);
  }
  return queued;
}

void serverTest(
  String name,
  void Function(
    ServerTransportConnection,
    FrameWriter,
    StreamIterator<Frame> frameReader,
    Future<Frame> Function() readNext,
  )
  func, {
  ServerSettings? serverSettings,
}) {
  return test(name, () {
    var streams = ClientErrorStreams(serverSettings);
    var clientReader = streams.clientConnectionFrameReader;

    Future<Frame> readNext() async {
      check(await clientReader.moveNext()).isTrue;
      return clientReader.current;
    }

    return func(
      streams.serverConnection,
      streams.clientConnectionFrameWriter,
      clientReader,
      readNext,
    );
  });
}

class ClientErrorStreams {
  final ServerSettings? serverSettings;
  final StreamController<List<int>> writeA = StreamController();
  final StreamController<List<int>> writeB = StreamController();
  Stream<List<int>> get readA => writeA.stream;
  Stream<List<int>> get readB => writeB.stream;

  ClientErrorStreams([this.serverSettings]);

  void writeConnectionPreface() {
    writeB.add(CONNECTION_PREFACE);
  }

  void writeRawFrame({
    required int type,
    required int flags,
    required int streamId,
    required List<int> payload,
  }) {
    final length = payload.length;
    writeB.add([
      (length >> 16) & 0xff,
      (length >> 8) & 0xff,
      length & 0xff,
      type,
      flags,
      (streamId >> 24) & 0x7f,
      (streamId >> 16) & 0xff,
      (streamId >> 8) & 0xff,
      streamId & 0xff,
      ...payload,
    ]);
  }

  void writeRawFrameHeader({
    required int length,
    required int type,
    required int flags,
    required int streamId,
  }) {
    writeB.add([
      (length >> 16) & 0xff,
      (length >> 8) & 0xff,
      length & 0xff,
      type,
      flags,
      (streamId >> 24) & 0x7f,
      (streamId >> 16) & 0xff,
      (streamId >> 8) & 0xff,
      streamId & 0xff,
    ]);
  }

  StreamIterator<Frame> get clientConnectionFrameReader {
    var localSettings = ActiveSettings();
    return StreamIterator(FrameReader(readA, localSettings).startDecoding());
  }

  FrameWriter get clientConnectionFrameWriter {
    var encoder = HPackEncoder();
    var peerSettings = ActiveSettings();
    writeB.add(CONNECTION_PREFACE);
    return FrameWriter(encoder, writeB, peerSettings);
  }

  ServerTransportConnection get serverConnection =>
      ServerTransportConnection.viaStreams(
        readB,
        writeA,
        settings: serverSettings,
      );
}
