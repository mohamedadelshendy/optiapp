import 'dart:math' as math;
import 'dart:typed_data';

/// Synthesizes short PCM WAV audio cues in memory so audio feedback works
/// completely offline without external asset files.
class ChimeGenerator {
  static const int _sampleRate = 44100;

  /// Generates a pleasant 180ms dual-tone activation chime (A5 -> E6).
  static Uint8List buildActivationChime() {
    return _buildTwoToneWav(
      freq1: 880.0,
      freq2: 1318.5,
      totalMs: 180,
      amplitude: 0.45,
    );
  }

  /// Generates a crisp 220ms confirmation chime (C6 -> G6).
  static Uint8List buildSuccessChime() {
    return _buildTwoToneWav(
      freq1: 1046.5,
      freq2: 1568.0,
      totalMs: 220,
      amplitude: 0.45,
    );
  }

  static Uint8List _buildTwoToneWav({
    required double freq1,
    required double freq2,
    required int totalMs,
    required double amplitude,
  }) {
    final sampleCount = (_sampleRate * totalMs) ~/ 1000;
    final halfSamples = sampleCount ~/ 2;
    final dataSize = sampleCount * 2; // 16-bit mono
    final buffer = ByteData(44 + dataSize);

    // RIFF header
    buffer.setUint8(0, 0x52); // R
    buffer.setUint8(1, 0x49); // I
    buffer.setUint8(2, 0x46); // F
    buffer.setUint8(3, 0x46); // F
    buffer.setUint32(4, 36 + dataSize, Endian.little);
    buffer.setUint8(8, 0x57); // W
    buffer.setUint8(9, 0x41); // A
    buffer.setUint8(10, 0x56); // V
    buffer.setUint8(11, 0x45); // E

    // fmt chunk
    buffer.setUint8(12, 0x66); // f
    buffer.setUint8(13, 0x6D); // m
    buffer.setUint8(14, 0x74); // t
    buffer.setUint8(15, 0x20); // space
    buffer.setUint32(16, 16, Endian.little); // PCM chunk size
    buffer.setUint16(20, 1, Endian.little); // AudioFormat = PCM
    buffer.setUint16(22, 1, Endian.little); // NumChannels = 1
    buffer.setUint32(24, _sampleRate, Endian.little);
    buffer.setUint32(28, _sampleRate * 2, Endian.little); // ByteRate
    buffer.setUint16(32, 2, Endian.little); // BlockAlign
    buffer.setUint16(34, 16, Endian.little); // BitsPerSample

    // data chunk
    buffer.setUint8(36, 0x64); // d
    buffer.setUint8(37, 0x61); // a
    buffer.setUint8(38, 0x74); // t
    buffer.setUint8(39, 0x61); // a
    buffer.setUint32(40, dataSize, Endian.little);

    for (var i = 0; i < sampleCount; i++) {
      final isSecondHalf = i >= halfSamples;
      final freq = isSecondHalf ? freq2 : freq1;
      final localIdx = isSecondHalf ? (i - halfSamples) : i;
      final segmentLen = isSecondHalf ? (sampleCount - halfSamples) : halfSamples;

      // Smooth fade-in and fade-out envelope to prevent clicks
      final envIn = math.min(1.0, localIdx / (_sampleRate * 0.01));
      final envOut = math.min(1.0, (segmentLen - localIdx) / (_sampleRate * 0.025));
      final envelope = envIn * envOut;

      final t = i / _sampleRate;
      final rawSample = math.sin(2.0 * math.pi * freq * t) * amplitude * envelope;
      final pcm = (rawSample * 32767.0).round().clamp(-32768, 32767);
      buffer.setInt16(44 + i * 2, pcm, Endian.little);
    }

    return buffer.buffer.asUint8List();
  }
}
