// Copyright (c) 2015, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:http2/src/frames/frames.dart';
import 'package:http2/src/hpack/hpack.dart';
import 'package:http2/src/settings/settings.dart';
import 'package:test/scaffolding.dart';

import '../hpack/hpack_test.dart' show HeaderChecks;

void main() {
  group('frames', () {
    group('writer-reader', () {
      writerReaderTest('data-frame', (
        FrameWriter writer,
        FrameReader reader,
        HPackDecoder decoder,
      ) async {
        writer.writeDataFrame(99, [1, 2, 3], endStream: true);

        var frames = await finishWriting(writer, reader);
        check(frames).length.equals(1);
        check(frames[0]).isA<DataFrame>();

        var dataFrame = frames[0] as DataFrame;
        check(dataFrame.header.streamId).equals(99);
        check(dataFrame.hasPaddedFlag).isFalse;
        check(dataFrame.padLength).equals(0);
        check(dataFrame.hasEndStreamFlag).isTrue;
        check(dataFrame.bytes).deepEquals([1, 2, 3]);
      });

      writerReaderTest('headers-frame', (
        FrameWriter writer,
        FrameReader reader,
        HPackDecoder decoder,
      ) async {
        writer.writeHeadersFrame(99, [Header.ascii('a', 'b')], endStream: true);

        var frames = await finishWriting(writer, reader);
        check(frames).length.equals(1);
        check(frames[0]).isA<HeadersFrame>();

        var headersFrame = frames[0] as HeadersFrame;
        check(headersFrame.header.streamId).equals(99);
        check(headersFrame.hasPaddedFlag).isFalse;
        check(headersFrame.padLength).equals(0);
        check(headersFrame.hasEndStreamFlag).isTrue;
        check(headersFrame.hasEndHeadersFlag).isTrue;
        check(headersFrame.exclusiveDependency).isFalse;
        check(headersFrame.hasPriorityFlag).isFalse;
        check(headersFrame.streamDependency).isNull;
        check(headersFrame.weight).isNull;

        var headers = decoder.decode(headersFrame.headerBlockFragment);
        check(headers).length.equals(1);
        check(headers[0]).isHeader('a', 'b');
      });

      writerReaderTest('priority-frame', (
        FrameWriter writer,
        FrameReader reader,
        HPackDecoder decoder,
      ) async {
        writer.writePriorityFrame(99, 44, 33, exclusive: true);

        var frames = await finishWriting(writer, reader);
        check(frames).length.equals(1);
        check(frames[0]).isA<PriorityFrame>();

        var priorityFrame = frames[0] as PriorityFrame;
        check(priorityFrame.header.streamId).equals(99);
        check(priorityFrame.exclusiveDependency).isTrue;
        check(priorityFrame.streamDependency).equals(44);
        check(priorityFrame.weight).equals(33);
      });

      writerReaderTest('rst-frame', (
        FrameWriter writer,
        FrameReader reader,
        HPackDecoder decoder,
      ) async {
        writer.writeRstStreamFrame(99, 42);

        var frames = await finishWriting(writer, reader);
        check(frames).length.equals(1);
        check(frames[0]).isA<RstStreamFrame>();

        var rstFrame = frames[0] as RstStreamFrame;
        check(rstFrame.header.streamId).equals(99);
        check(rstFrame.errorCode).equals(42);
      });

      writerReaderTest('settings-frame', (
        FrameWriter writer,
        FrameReader reader,
        HPackDecoder decoder,
      ) async {
        writer.writeSettingsFrame([Setting(Setting.SETTINGS_ENABLE_PUSH, 1)]);

        var frames = await finishWriting(writer, reader);
        check(frames).length.equals(1);
        check(frames[0]).isA<SettingsFrame>();

        var settingsFrame = frames[0] as SettingsFrame;
        check(settingsFrame.hasAckFlag).isFalse;
        check(settingsFrame.header.streamId).equals(0);
        check(settingsFrame.settings).length.equals(1);
        check(
          settingsFrame.settings[0].identifier,
        ).equals(Setting.SETTINGS_ENABLE_PUSH);
        check(settingsFrame.settings[0].value).equals(1);
      });

      writerReaderTest('settings-frame-ack', (
        FrameWriter writer,
        FrameReader reader,
        HPackDecoder decoder,
      ) async {
        writer.writeSettingsAckFrame();

        var frames = await finishWriting(writer, reader);
        check(frames).length.equals(1);
        check(frames[0]).isA<SettingsFrame>();

        var settingsFrame = frames[0] as SettingsFrame;
        check(settingsFrame.hasAckFlag).isTrue;
        check(settingsFrame.header.streamId).equals(0);
        check(settingsFrame.settings).isEmpty;
      });

      writerReaderTest('push-promise-frame', (
        FrameWriter writer,
        FrameReader reader,
        HPackDecoder decoder,
      ) async {
        writer.writePushPromiseFrame(99, 44, [Header.ascii('a', 'b')]);

        var frames = await finishWriting(writer, reader);
        check(frames).length.equals(1);
        check(frames[0]).isA<PushPromiseFrame>();

        var pushPromiseFrame = frames[0] as PushPromiseFrame;
        check(pushPromiseFrame.header.streamId).equals(99);
        check(pushPromiseFrame.hasEndHeadersFlag).isTrue;
        check(pushPromiseFrame.hasPaddedFlag).isFalse;
        check(pushPromiseFrame.padLength).equals(0);
        check(pushPromiseFrame.promisedStreamId).equals(44);

        var headers = decoder.decode(pushPromiseFrame.headerBlockFragment);
        check(headers).length.equals(1);
        check(headers[0]).isHeader('a', 'b');
      });

      writerReaderTest('ping-frame', (
        FrameWriter writer,
        FrameReader reader,
        HPackDecoder decoder,
      ) async {
        writer.writePingFrame(44, ack: true);

        var frames = await finishWriting(writer, reader);
        check(frames).length.equals(1);
        check(frames[0]).isA<PingFrame>();

        var pingFrame = frames[0] as PingFrame;
        check(pingFrame.header.streamId).equals(0);
        check(pingFrame.opaqueData).equals(44);
        check(pingFrame.hasAckFlag).isTrue;
      });

      writerReaderTest('goaway-frame', (
        FrameWriter writer,
        FrameReader reader,
        HPackDecoder decoder,
      ) async {
        writer.writeGoawayFrame(44, 33, [1, 2, 3]);

        var frames = await finishWriting(writer, reader);
        check(frames).length.equals(1);
        check(frames[0]).isA<GoawayFrame>();

        var goawayFrame = frames[0] as GoawayFrame;
        check(goawayFrame.header.streamId).equals(0);
        check(goawayFrame.lastStreamId).equals(44);
        check(goawayFrame.errorCode).equals(33);
        check(goawayFrame.debugData).deepEquals([1, 2, 3]);
      });

      writerReaderTest('window-update-frame', (
        FrameWriter writer,
        FrameReader reader,
        HPackDecoder decoder,
      ) async {
        writer.writeWindowUpdate(55, streamId: 99);

        var frames = await finishWriting(writer, reader);
        check(frames).length.equals(1);
        check(frames[0]).isA<WindowUpdateFrame>();

        var windowUpdateFrame = frames[0] as WindowUpdateFrame;
        check(windowUpdateFrame.header.streamId).equals(99);
        check(windowUpdateFrame.windowSizeIncrement).equals(55);
      });

      writerReaderTest('frag-headers-frame', (
        FrameWriter writer,
        FrameReader reader,
        HPackDecoder decoder,
      ) async {
        var headerName = [1];
        var headerValue = List.filled(1 << 14, 0x42);
        var header = Header(headerName, headerValue);

        writer.writeHeadersFrame(99, [header], endStream: true);

        var frames = await finishWriting(writer, reader);
        check(frames).length.equals(2);
        check(frames[0]).isA<HeadersFrame>();
        check(frames[1]).isA<ContinuationFrame>();

        var headersFrame = frames[0] as HeadersFrame;
        check(headersFrame.header.streamId).equals(99);
        check(headersFrame.hasPaddedFlag).isFalse;
        check(headersFrame.padLength).equals(0);
        check(headersFrame.hasEndHeadersFlag).isFalse;
        check(headersFrame.hasEndStreamFlag).isTrue;
        check(headersFrame.hasPriorityFlag).isFalse;

        var contFrame = frames[1] as ContinuationFrame;
        check(contFrame.header.streamId).equals(99);
        check(contFrame.hasEndHeadersFlag).isTrue;

        var headerBlock = <int>[
          ...headersFrame.headerBlockFragment,
          ...contFrame.headerBlockFragment,
        ];

        var headers = decoder.decode(headerBlock);
        check(headers).length.equals(1);
        check(headers[0].name).deepEquals(headerName);
        check(headers[0].value).deepEquals(headerValue);
      });
    });
  });
}

void writerReaderTest(
  String name,
  Future<void> Function(FrameWriter, FrameReader, HPackDecoder) func,
) {
  test(name, () {
    var settings = ActiveSettings();
    var context = HPackContext();
    var controller = StreamController<List<int>>();
    var writer = FrameWriter(context.encoder, controller, settings);
    var reader = FrameReader(controller.stream, settings);
    return func(writer, reader, context.decoder);
  });
}

Future<List<Frame>> finishWriting(FrameWriter writer, FrameReader reader) {
  return Future.wait([
    writer.close(),
    reader.startDecoding().toList(),
  ]).then((results) => results.last as List<Frame>);
}
