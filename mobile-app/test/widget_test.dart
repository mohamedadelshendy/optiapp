import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:optiapp_mobile/services/chime_generator.dart';
import 'package:optiapp_mobile/services/hotspot_transport.dart';

void main() {
  group('ChimeGenerator', () {
    test('builds valid RIFF WAV header', () {
      final bytes = ChimeGenerator.buildActivationChime();
      expect(bytes.length, greaterThan(44));
      expect(ascii.decode(bytes.sublist(0, 4)), 'RIFF');
      expect(ascii.decode(bytes.sublist(8, 12)), 'WAVE');
      expect(ascii.decode(bytes.sublist(36, 40)), 'data');
    });
  });

  group('HotspotTransport', () {
    test('parses raw port and prefixed discovery replies', () {
      expect(HotspotTransport.parseDiscoveryPort('8080'), 8080);
      expect(HotspotTransport.parseDiscoveryPort('CAPTURE_SERVER:9090\n'), 9090);
      expect(HotspotTransport.parseDiscoveryPort('invalid'), isNull);
      expect(HotspotTransport.parseDiscoveryPort('70000'), isNull);
    });

    test('builds binary OPTI transfer header with optional target folder', () {
      final header = HotspotTransport.buildTransferHeader(
        fileSize: 123456,
        targetFolder: r'C:\Photos',
      );
      expect(ascii.decode(header.sublist(0, 4)), 'OPTI');
      expect(header[4], 1);

      final bd = ByteData.sublistView(header);
      final dirLen = bd.getUint16(5, Endian.big);
      expect(dirLen, r'C:\Photos'.length);
      expect(utf8.decode(header.sublist(7, 7 + dirLen)), r'C:\Photos');
      expect(bd.getUint64(7 + dirLen, Endian.big), 123456);
    });
  });
}
