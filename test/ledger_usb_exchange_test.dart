import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ledger_usb_plus/ledger_usb.dart';
import 'package:ledger_usb_plus/ledger_usb_platform_interface.dart';
import 'package:ledger_usb_plus/src/usb_packer.dart';
import 'package:ledger_usb_plus/usb_device.dart';

/// Replies to every APDU with the packets [onRequest] builds from the
/// request's channel id. Leftover packets queued before a request are read
/// first, like the WebHID input report queue or the USB endpoint buffer.
class _FakeLedgerPlatform extends LedgerUsbPlatform {
  _FakeLedgerPlatform(this.onRequest);

  final Future<List<Uint8List>> Function(int channel) onRequest;
  final Queue<Uint8List> pending = Queue();
  int reads = 0;

  @override
  Future<int> transferOut(Uint8List data, int timeout) async {
    // The first packet of a request starts at sequence 0.
    if (data[3] == 0 && data[4] == 0) {
      final channel = (data[0] << 8) | data[1];
      pending.addAll(await onRequest(channel));
    }
    return data.length;
  }

  @override
  Future<Uint8List?> transferIn(int packetSize, int timeout) async {
    reads++;
    if (pending.isEmpty) {
      return Uint8List(0); // Read timed out, like the Android backend.
    }
    return pending.removeFirst();
  }

  @override
  Future<List<UsbDevice>> getDevices() async => [];

  @override
  Future<bool> requestPermission(UsbDevice usbDevice) async => true;

  @override
  Future<bool> open(UsbDevice usbDevice) async => true;

  @override
  Future<bool> close() async => true;
}

/// A reply is framed like a request: length prefix, tag 0x05, sequence.
Future<List<Uint8List>> _reply(List<int> data, int channel) =>
    UsbPacker().pack(Uint8List.fromList(data), channel, 64);

/// Any channel other than [channel].
int _otherChannel(int channel) => channel ^ 0x5a5a;

void main() {
  final apdu = Uint8List.fromList([0xd7, 0x02, 0x00, 0x00, 0x00]);
  final reply = [0x01, 0x02, 0x03, 0x90, 0x00];

  test(
      'skips a leftover reply on another channel and returns the matching '
      'reply', () async {
    final platform = _FakeLedgerPlatform((channel) async => [
          ...await _reply([0x69, 0x85], _otherChannel(channel)),
          ...await _reply(reply, channel),
        ]);
    LedgerUsbPlatform.instance = platform;

    final result = await LedgerUsb().exchange([apdu]);

    expect(result, [reply]);
    expect(platform.reads, 2);
  });

  test('skips foreign packets between the packets of a multi-packet reply',
      () async {
    final longReply = List<int>.generate(200, (i) => i & 0xff);
    final platform = _FakeLedgerPlatform((channel) async {
      final own = await _reply(longReply, channel);
      final stale = await _reply([0x90, 0x00], _otherChannel(channel));
      return [stale.first, own[0], stale.first, ...own.sublist(1)];
    });
    LedgerUsbPlatform.instance = platform;

    final result = await LedgerUsb().exchange([apdu]);

    expect(result, [longReply]);
  });

  test('skips leftover packets for every APDU of one exchange', () async {
    final platform = _FakeLedgerPlatform((channel) async => [
          ...await _reply([0x6e, 0x09], _otherChannel(channel)),
          ...await _reply(reply, channel),
        ]);
    LedgerUsbPlatform.instance = platform;

    final result = await LedgerUsb().exchange([apdu, apdu]);

    expect(result, [reply, reply]);
  });

  test(
      'fails with InvalidChannel when packets keep arriving on another '
      'channel', () async {
    final platform = _FakeLedgerPlatform((channel) async => [
          for (var i = 0; i < 1000; i++)
            ...await _reply([0x90, 0x00], _otherChannel(channel)),
        ]);
    LedgerUsbPlatform.instance = platform;

    await expectLater(
      LedgerUsb().exchange([apdu]),
      throwsA(
          isA<ArgumentError>().having((e) => e.name, 'name', 'InvalidChannel')),
    );
    expect(platform.reads, lessThan(100));
  });
}
