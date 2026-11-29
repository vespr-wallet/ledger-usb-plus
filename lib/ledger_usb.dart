import 'dart:math';
import 'dart:typed_data';

import 'package:ledger_usb_plus/src/usb_packer.dart';
import 'package:ledger_usb_plus/usb_device.dart';

import 'ledger_usb_platform_interface.dart';

///
/// DOCS: https://developers.ledger.com/docs/transport/web-hid-usb/
/// WEB USB: https://github.com/LedgerHQ/ledger-live/blob/develop/libs/ledgerjs/packages/hw-transport-webusb/src/TransportWebUSB.ts
/// HID Framing: https://github.com/LedgerHQ/ledger-live/blob/develop/libs/ledgerjs/packages/devices/src/hid-framing.ts
class LedgerUsb {
  /// Web only (no-op elsewhere). Whether [listDevices] may show the browser
  /// device chooser (`requestDevice()`) when no Ledger is permitted yet.
  ///
  /// When `false`, [listDevices] only returns devices the user already
  /// permitted for this origin, and an empty list otherwise. Set it before
  /// listing devices from pages that cannot show a chooser (no user gesture,
  /// extension side panel or popup). Defaults to `true`.
  static bool webDeviceChooserEnabled = true;

  /// How many reply packets on another channel one [exchange] drops before it
  /// fails with an `InvalidChannel` [ArgumentError]. Leftover replies to
  /// abandoned exchanges are a few packets each (a reply is at most 5), so the
  /// cap only stops a device that keeps answering on a foreign channel.
  static const _maxSkippedPackets = 64;

  Future<List<UsbDevice>> listDevices() {
    return LedgerUsbPlatform.instance.getDevices();
  }

  Future<bool> requestPermission(UsbDevice usbDevice) {
    return LedgerUsbPlatform.instance.requestPermission(usbDevice);
  }

  Future<bool> open(UsbDevice usbDevice) {
    return LedgerUsbPlatform.instance.open(usbDevice);
  }

  Future<List<Uint8List>> exchange(
    List<Uint8List> apdus, {
    int timeout = 2000,
  }) async {
    final packer = UsbPacker();
    final output = <Uint8List>[];

    // Frame the packets
    final channel = (Random().nextDouble() * 0xffff).floor();
    const packetSize = 64;
    var skippedPackets = 0;

    for (var apdu in apdus) {
      final blocks = await packer.pack(apdu, channel, packetSize);

      for (var block in blocks) {
        await LedgerUsbPlatform.instance.transferOut(block, timeout);
      }

      ResponseAcc? acc;
      while (packer.getReducedResult(acc) == null) {
        final response =
            await LedgerUsbPlatform.instance.transferIn(packetSize, timeout);
        if (response == null || response.isEmpty) {
          continue;
        }
        if (!packer.isOnChannel(response, channel)) {
          // The channel id is random per exchange, so a packet on another
          // channel is a leftover reply to an earlier, abandoned exchange
          // (e.g. the user answered a review screen the app no longer waits
          // for). Drop it and keep waiting for this exchange's reply.
          skippedPackets++;
          if (skippedPackets > _maxSkippedPackets) {
            throw ArgumentError("Invalid channel", "InvalidChannel");
          }
          continue;
        }
        acc = packer.reduceResponse(acc, channel, response);
      }

      final result = packer.getReducedResult(acc) ?? Uint8List.fromList([]);
      output.add(result);
    }

    return output;
  }

  Future<bool> close() {
    return LedgerUsbPlatform.instance.close();
  }
}

class ResponseAcc {
  final Uint8List data;
  final int length;
  final int sequence;

  ResponseAcc({
    required this.data,
    required this.length,
    required this.sequence,
  });
}
