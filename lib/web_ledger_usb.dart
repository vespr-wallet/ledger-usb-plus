import 'package:flutter/foundation.dart';
import 'package:ledger_usb_plus/hid.web.dart';
import 'package:ledger_usb_plus/ledger_usb.dart';
import 'package:ledger_usb_plus/src/connection_lost.dart';
import 'package:ledger_usb_plus/usb.web.dart';
import 'package:ledger_usb_plus/usb_device.dart';
import 'ledger_usb_platform_interface.dart';
import 'web_hid_ledger_usb.dart';

/// Prefers WebHID (reliable on Windows, where WebUSB often cannot claim the
/// Ledger interface) and falls back to WebUSB when `navigator.hid` is missing.
LedgerUsbPlatform createPlatformInstance() {
  final webHid = hid;
  return webHid != null ? WebHidLedgerUsb(webHid) : WebLedgerUsb();
}

const _ledgerVendorId = 11415;

const _usbInterfaceDirectionIn = 'in';
const _usbInterfaceDirectionOut = 'out';

class WebLedgerUsb extends LedgerUsbPlatform {
  final List<USBDevice> _foundDevices = [];
  ({
    USBDevice device,
    int inEndpointNumber,
    int outEndpointNumber
  })? _activeDevice;

  @override
  Future<List<UsbDevice>> getDevices() async {
    try {
      // Devices the user already permitted (from any page of the same origin)
      // are returned without a chooser. The chooser needs a user gesture in a
      // top-level page, so only fall back to it when nothing is permitted yet
      // (and the chooser is enabled).
      var devices = await _permittedLedgerDevices();

      if (devices.isEmpty && LedgerUsb.webDeviceChooserEnabled) {
        final device = await usb.requestDevice(
          RequestUSBDeviceFilters.dart(
            [RequestUSBDeviceFilter(vendorId: _ledgerVendorId)],
          ),
        );

        if (device == null) {
          return [];
        }

        devices = await _permittedLedgerDevices();
      }

      _foundDevices
        ..clear()
        ..addAll(devices);

      return devices
          .map((e) => UsbDevice(
                manufacturerName: e.manufacturerName,
                deviceId: 0,
                vendorId: e.vendorId,
                productId: e.productId,
                productName: e.productName,
                configurationCount: 0,
                identifier: e.serialNumber,
                deviceName: e.productName,
              ))
          .toList();
    } catch (e) {
      debugPrint('Error in getDevices: $e');
      return [];
    }
  }

  Future<List<USBDevice>> _permittedLedgerDevices() async {
    final devices = await usb.getDevices();
    return devices
        .where((e) => e.vendorId == _ledgerVendorId)
        .toList(growable: false);
  }

  @override
  Future<bool> requestPermission(UsbDevice usbDevice) async {
    return true;
  }

  @override
  Future<bool> open(UsbDevice usbDevice) async {
    try {
      final activeDevice = _foundDevices.firstWhere(
        (e) => e.serialNumber == usbDevice.identifier,
        orElse: () => throw Exception('Device not found'),
      );

      await activeDevice.open();

      final configuration = await activeDevice.configuration;
      if (configuration == null) {
        throw Exception('No configuration found');
      }
      await activeDevice.selectConfiguration(configuration.configurationValue);

      final allInterfaces = await activeDevice.interfaces;
      if (allInterfaces.isEmpty) {
        throw Exception('No interfaces found');
      }

      List<USBInterface> eligibleInterfaces = allInterfaces
          .where(
            (e) =>
                !e.claimed &&
                e.alternate.endpoints.any(
                  (e) => e.direction == _usbInterfaceDirectionIn,
                ) &&
                e.alternate.endpoints.any(
                  (e) => e.direction == _usbInterfaceDirectionOut,
                ),
          )
          .toList(growable: false);

      if (eligibleInterfaces.isEmpty) {
        throw Exception('No eligible interfaces found');
      }

      USBInterface? claimedInterface;
      for (final interface in eligibleInterfaces) {
        if (interface.claimed) continue;

        try {
          await activeDevice.claimInterface(interface.interfaceNumber);
          claimedInterface = interface;
          break;
        } catch (e) {
          debugPrint('Error in claimInterface: $e');
          continue;
          // if (e.toString().contains('SecurityError')) {
          //   continue;
          // } else {
          //   rethrow;
          // }
        }
      }

      if (claimedInterface == null) {
        throw Exception('No eligible interface could be claimed.');
      }

      final endpoints = claimedInterface.alternate.endpoints;
      final inEndpoint = endpoints.firstWhere(
        (e) => e.direction == _usbInterfaceDirectionIn,
        orElse: () => throw Exception(
            'wtf: IN endpoint not found anymore on eligible interface'),
      );
      final outEndpoint = endpoints.firstWhere(
        (e) => e.direction == _usbInterfaceDirectionOut,
        orElse: () => throw Exception(
            'wtf: OUT endpoint not found anymore on eligible interface'),
      );

      _activeDevice = (
        device: activeDevice,
        inEndpointNumber: inEndpoint.endpointNumber,
        outEndpointNumber: outEndpoint.endpointNumber
      );
      return true;
    } catch (e) {
      debugPrint('Error in open: $e');
      return false;
    }
  }

  /// Throws instead of returning `null`: `LedgerUsb.exchange` retries a `null`
  /// read forever, so a closed or unplugged device must fail the exchange, as
  /// on WebHID and Android.
  @override
  Future<Uint8List?> transferIn(int packetSize, int timeout) =>
      _transferIn(packetSize, reopenOnInvalidState: true);

  Future<Uint8List?> _transferIn(
    int packetSize, {
    required bool reopenOnInvalidState,
  }) async {
    final activeDevice = _activeDevice;
    if (activeDevice == null) {
      throw connectionLost();
    }
    final device = activeDevice.device;
    try {
      if (!device.opened) {
        await device.open();
      }

      final result =
          await device.transferIn(activeDevice.inEndpointNumber, packetSize);
      return result.data;
    } catch (e) {
      debugPrint('Error in transferIn: $e');
      // close() aborts a waiting transfer; don't reopen the device after it.
      final stillActive = identical(_activeDevice?.device, device);
      if (stillActive &&
          reopenOnInvalidState &&
          e.toString().contains('InvalidStateError')) {
        await _reopenDevice();
        return _transferIn(packetSize, reopenOnInvalidState: false);
      }
      // Closed, unplugged, or the transfer failed again after a reopen.
      throw connectionLost();
    }
  }

  @override
  Future<int> transferOut(Uint8List data, int timeout) async {
    try {
      final activeDevice = _activeDevice;
      if (activeDevice == null) {
        throw Exception('No active device; use open() first');
      }
      final device = activeDevice.device;
      final endpointNumber = activeDevice.outEndpointNumber;

      if (!device.opened) {
        await device.open();
      }

      final result = await device.transferOut(endpointNumber, data);
      return result.bytesWritten;
    } catch (e) {
      debugPrint('Error in transferOut: $e');
      if (e.toString().contains('InvalidStateError')) {
        await _reopenDevice();
        return transferOut(data, timeout);
      }
      return -1;
    }
  }

  Future<void> _reopenDevice() async {
    final activeDevice = _activeDevice;
    if (activeDevice != null) {
      final device = activeDevice.device;
      await device.close();
      await device.open();
      await open(
        UsbDevice(
          manufacturerName: device.manufacturerName,
          deviceId: 0,
          vendorId: device.vendorId,
          productId: device.productId,
          productName: device.productName,
          configurationCount: 0,
          identifier: device.serialNumber,
          deviceName: device.productName,
        ),
      );
    }
  }

  @override
  Future<bool> close() async {
    try {
      final activeDevice = _activeDevice;
      if (activeDevice != null) {
        // Cleared before closing: closing aborts a waiting transferIn, which
        // must then see the device as closed and fail its exchange.
        _activeDevice = null;
        _foundDevices.clear();
        await activeDevice.device.close();
        return true;
      }
      return false;
    } catch (e) {
      debugPrint('Error in close: $e');
      return false;
    }
  }
}
