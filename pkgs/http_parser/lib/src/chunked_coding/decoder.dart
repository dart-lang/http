// Copyright (c) 2016, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:typed_data/typed_data.dart';

import 'charcodes.dart';

/// The canonical instance of [ChunkedCodingDecoder].
const chunkedCodingDecoder = ChunkedCodingDecoder._();

/// The maximum supported chunk size (128 TiB).
///
/// This is chosen to be too large to be a practical problem while small enough
/// that `(_size * 16) + digit` is exactly representable on both the browser (JS
/// 53-bit safe integers) and the VM (64-bit signed integers).
const _maxChunkSize = 0x800000000000;

/// A converter that decodes byte arrays into chunks with size tags.
class ChunkedCodingDecoder extends Converter<List<int>, List<int>> {
  const ChunkedCodingDecoder._();

  @override
  List<int> convert(List<int> input) {
    final sink = _Sink(StreamController());
    final output = sink._decode(input, 0, input.length);
    if (sink._state == _State.end) return output;

    throw FormatException('Input ended unexpectedly.', input, input.length);
  }

  @override
  ByteConversionSink startChunkedConversion(Sink<List<int>> sink) =>
      _Sink(sink);
}

/// A conversion sink for the chunked transfer encoding.
class _Sink extends ByteConversionSinkBase {
  /// The underlying sink to which decoded byte arrays will be passed.
  final Sink<List<int>> _sink;

  /// The current state of the sink's parsing.
  var _state = _State.boundary;

  /// The size of the chunk being parsed.
  ///
  /// Only assigned and used within [_decode].
  late int _size;

  _Sink(this._sink);

  @override
  void add(List<int> chunk) => addSlice(chunk, 0, chunk.length, false);

  @override
  void addSlice(List<int> chunk, int start, int end, bool isLast) {
    RangeError.checkValidRange(start, end, chunk.length);
    final output = _decode(chunk, start, end);
    if (output.isNotEmpty) _sink.add(output);
    if (isLast) _close(chunk, end);
  }

  @override
  void close() => _close();

  /// Like [close], but includes [chunk] and [index] in the [FormatException] if
  /// one is thrown.
  void _close([List<int>? chunk, int? index]) {
    if (_state != _State.end) {
      throw FormatException('Input ended unexpectedly.', chunk, index);
    }

    _sink.close();
  }

  /// Decodes the data in [bytes] from [start] to [end].
  Uint8List _decode(List<int> bytes, int start, int end) {
    /// Throws a [FormatException] if `bytes[start] != $char`. Uses [name] to
    /// describe the character in the exception text.
    void assertCurrentChar(int char, String name) {
      if (bytes[start] != char) {
        throw FormatException('Expected $name.', bytes, start);
      }
    }

    final buffer = Uint8Buffer();
    while (start != end) {
      switch (_state) {
        case _State.boundary:
          _size = _digitForByte(bytes, start);
          _state = _State.size;
          start++;

        case _State.size:
          if (bytes[start] == $cr) {
            _state = _State.sizeBeforeLF;
          } else if (bytes[start] == $semicolon ||
              bytes[start] == $space ||
              bytes[start] == $tab) {
            // Chunk extensions (and the whitespace before them) carry no
            // body data, so skip everything up to the CR.
            _state = _State.extension;
          } else {
            // Shift four bits left since a single hex digit contains four bits
            // of information.
            final digit = _digitForByte(bytes, start);
            _size = (_size * 16) + digit;
            if (_size > _maxChunkSize) {
              throw FormatException('Chunk size is too large.', bytes, start);
            }
          }
          start++;

        case _State.extension:
          if (bytes[start] == $cr) {
            _state = _State.sizeBeforeLF;
          } else if (bytes[start] == $lf) {
            throw FormatException('Expected CR.', bytes, start);
          }
          start++;

        case _State.sizeBeforeLF:
          assertCurrentChar($lf, 'LF');
          _state = _size == 0 ? _State.trailerStart : _State.body;
          start++;

        case _State.body:
          final bytesToRead = math.min(end - start, _size);
          final chunkEnd = start + bytesToRead;
          buffer.addAll(bytes, start, chunkEnd);
          _size -= bytesToRead;
          start = chunkEnd;
          if (_size == 0) _state = _State.bodyBeforeCR;

        case _State.bodyBeforeCR:
          assertCurrentChar($cr, 'CR');
          _state = _State.bodyBeforeLF;
          start++;

        case _State.bodyBeforeLF:
          assertCurrentChar($lf, 'LF');
          _state = _State.boundary;
          start++;

        case _State.trailerStart:
          // An empty line ends the trailer section. Any other line is a
          // trailer field, which is skipped.
          _state =
              bytes[start] == $cr ? _State.endBeforeLF : _State.trailerLine;
          start++;

        case _State.trailerLine:
          if (bytes[start] == $cr) {
            _state = _State.trailerLineBeforeLF;
          } else if (bytes[start] == $lf) {
            throw FormatException('Expected CR.', bytes, start);
          }
          start++;

        case _State.trailerLineBeforeLF:
          assertCurrentChar($lf, 'LF');
          _state = _State.trailerStart;
          start++;

        case _State.endBeforeLF:
          assertCurrentChar($lf, 'LF');
          _state = _State.end;
          start++;

        case _State.end:
          throw FormatException('Expected no more data.', bytes, start);
      }
    }
    return buffer.buffer.asUint8List(0, buffer.length);
  }

  /// Returns the hex digit (0 through 15) corresponding to the byte at index
  /// [index] in [bytes].
  ///
  /// If the given byte isn't a hexadecimal ASCII character, throws a
  /// [FormatException].
  int _digitForByte(List<int> bytes, int index) {
    // If the byte is a numeral, get its value. XOR works because 0 in ASCII is
    // `0b110000` and the other numerals come after it in ascending order and
    // take up at most four bits.
    //
    // We check for digits first because it ensures there's only a single branch
    // for 10 out of 16 of the expected cases. We don't count the `digit >= 0`
    // check because branch prediction will always work on it for valid data.
    final byte = bytes[index];
    final digit = $0 ^ byte;
    if (digit <= 9) {
      if (digit >= 0) return digit;
    } else {
      // If the byte is an uppercase letter, convert it to lowercase. This works
      // because uppercase letters in ASCII are exactly `0b100000 = 0x20` less
      // than lowercase letters, so if we ensure that that bit is 1 we ensure
      // that the letter is lowercase.
      final letter = 0x20 | byte;
      if ($a <= letter && letter <= $f) return letter - $a + 10;
    }

    throw FormatException(
        'Invalid hexadecimal byte 0x${byte.toRadixString(16).toUpperCase()}.',
        bytes,
        index);
  }
}

/// An enumeration of states that [_Sink] can exist in when decoded a chunked
/// message.
enum _State {
  /// The parser has fully parsed one chunk and is expecting the header for the
  /// next chunk.
  ///
  /// Transitions to [size].
  boundary,

  /// The parser has parsed at least one digit of the chunk size header, but has
  /// not yet parsed the `CR LF` sequence that indicates the end of that header.
  ///
  /// Transitions to [extension] or [sizeBeforeLF].
  size,

  /// The parser is skipping a chunk extension after the chunk size.
  ///
  /// Transitions to [sizeBeforeLF].
  extension,

  /// The parser has parsed the chunk size header and the CR character after it,
  /// but not the LF.
  ///
  /// Transitions to [body] or [bodyBeforeCR].
  sizeBeforeLF,

  /// The parser has parsed a chunk header and possibly some of the body, but
  /// still needs to consume more bytes.
  ///
  /// Transitions to [bodyBeforeCR].
  body,

  // The parser has parsed all the bytes in a chunk body but not the CR LF
  // sequence that follows it.
  //
  // Transitions to [bodyBeforeLF].
  bodyBeforeCR,

  // The parser has parsed all the bytes in a chunk body and the CR that follows
  // it, but not the LF after that.
  //
  // Transitions to [boundary].
  bodyBeforeLF,

  /// The parser has parsed the final empty chunk and is at the start of a
  /// trailer line, or of the empty line that ends the message.
  ///
  /// Transitions to [trailerLine] or [endBeforeLF].
  trailerStart,

  /// The parser is skipping a trailer field line.
  ///
  /// Transitions to [trailerLineBeforeLF].
  trailerLine,

  /// The parser has parsed a trailer field line and the CR that follows it,
  /// but not the LF after that.
  ///
  /// Transitions to [trailerStart].
  trailerLineBeforeLF,

  /// The parser has parsed the final empty chunk, any trailers, and the CR
  /// of the closing empty line, but not the LF after that.
  ///
  /// Transitions to [end].
  endBeforeLF,

  /// The parser has parsed the final empty chunk as well as the CR LF that
  /// follows, and expects no more data.
  end,
}
