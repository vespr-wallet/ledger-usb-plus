@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ledger_usb_plus/ledger_usb.dart';
import 'package:ledger_usb_plus/ledger_usb_platform_interface.dart';
import 'package:ledger_usb_plus/src/usb_packer.dart';
import 'package:ledger_usb_plus/web_ledger_usb.dart';

const _endpoint = 3;

/// A fake WebUSB Ledger. A `transferIn` waits until [reply] or [fail] settles
/// it, or until `close()` aborts it, like a real WebUSB transfer.
class _FakeUsbLedger {
  _FakeUsbLedger() {
    device['opened'] = false.toJS;
    device['serialNumber'] = 'fake-ledger'.toJS;
    device['manufacturerName'] = 'Ledger'.toJS;
    device['productName'] = 'Nano X'.toJS;
    device['vendorId'] = 11415.toJS;
    device['productId'] = 0x4011.toJS;
    device['configuration'] = _object({
      'configurationValue': 1.toJS,
      'interfaces': [
        _object({
          'interfaceNumber': 0.toJS,
          'claimed': false.toJS,
          'alternate': _object({
            'endpoints': [
              _object(
                  {'endpointNumber': _endpoint.toJS, 'direction': 'in'.toJS}),
              _object(
                  {'endpointNumber': _endpoint.toJS, 'direction': 'out'.toJS}),
            ].toJS,
          }),
        }),
      ].toJS,
    });
    device['open'] = (() {
      if (unplugged) {
        return _rejected(_domException('NotFoundError', 'unplugged'));
      }
      device['opened'] = true.toJS;
      return Future<void>.value().toJS;
    }).toJS;
    device['selectConfiguration'] =
        ((JSNumber _) => Future<void>.value().toJS).toJS;
    device['claimInterface'] = ((JSNumber _) => Future<void>.value().toJS).toJS;
    device['transferOut'] = ((JSNumber _, JSUint8Array data) {
      final bytes = data.toDart;
      channel = (bytes[0] << 8) | bytes[1];
      return Future.value(_object({'bytesWritten': bytes.length.toJS})).toJS;
    }).toJS;
    device['transferIn'] = ((JSNumber _, JSNumber __) {
      transferInCalls++;
      return JSPromise<JSObject>(
        ((JSFunction resolve, JSFunction reject) {
          _pendingIn = (resolve: resolve, reject: reject);
        }).toJS,
      );
    }).toJS;
    device['close'] = (() {
      device['opened'] = false.toJS;
      fail('AbortError', 'the transfer was cancelled');
      return Future<void>.value().toJS;
    }).toJS;
  }

  final device = JSObject();
  bool unplugged = false;
  int transferInCalls = 0;

  /// The channel of the last request.
  int channel = -1;
  ({JSFunction resolve, JSFunction reject})? _pendingIn;

  bool get waitingForTransferIn => _pendingIn != null;

  void reply(Uint8List packet) {
    final pending = _pendingIn;
    _pendingIn = null;
    pending?.resolve.callAsFunction(
      null,
      _object({'data': ByteData.sublistView(packet).toJS, 'status': 'ok'.toJS}),
    );
  }

  /// Rejects the waiting `transferIn` with a `DOMException` named [name], as
  /// the browser does.
  void fail(String name, String message) {
    final pending = _pendingIn;
    _pendingIn = null;
    pending?.reject.callAsFunction(null, _domException(name, message));
  }

  void unplug() {
    unplugged = true;
    device['opened'] = false.toJS;
    fail('NotFoundError', 'the device was disconnected');
  }

  /// Installs this device as the only permitted one in `navigator.usb`.
  void install() {
    final webUsb = _object({
      'getDevices': (() => Future.value([device].toJS).toJS).toJS,
    });
    final object = globalContext.getProperty<JSObject>('Object'.toJS);
    object.callMethod(
      'defineProperty'.toJS,
      globalContext['navigator'],
      'usb'.toJS,
      _object({'value': webUsb, 'configurable': true.toJS}),
    );
  }
}

JSObject _domException(String name, String message) => globalContext
    .getProperty<JSFunction>('DOMException'.toJS)
    .callAsConstructor<JSObject>(message.toJS, name.toJS);

JSPromise<JSAny?> _rejected(JSAny error) => globalContext
    .getProperty<JSObject>('Promise'.toJS)
    .callMethod<JSPromise<JSAny?>>('reject'.toJS, error);

JSObject _object(Map<String, JSAny?> properties) {
  final object = JSObject();
  properties.forEach((key, value) => object[key] = value);
  return object;
}

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 100 && !condition(); i++) {
    await Future<void>.delayed(Duration.zero);
  }
  expect(condition(), isTrue);
}

final _isConnectionLost =
    isA<PlatformException>().having((e) => e.code, 'code', 'connectionLost');

void main() {
  final apdu = Uint8List.fromList([0xd7, 0x02, 0x00, 0x00, 0x00]);
  late _FakeUsbLedger ledger;
  late LedgerUsb ledgerUsb;

  setUp(() async {
    ledger = _FakeUsbLedger()..install();
    LedgerUsbPlatform.instance = WebLedgerUsb();
    ledgerUsb = LedgerUsb();
    final devices = await ledgerUsb.listDevices();
    expect(await ledgerUsb.open(devices.single), isTrue);
  });

  test('returns the reply', () async {
    final exchange = ledgerUsb.exchange([apdu]);
    await _until(() => ledger.waitingForTransferIn);
    final packets = await UsbPacker()
        .pack(Uint8List.fromList([0x90, 0x00]), ledger.channel, 64);
    ledger.reply(packets.single);

    expect(await exchange, [
      [0x90, 0x00],
    ]);
  });

  test('close() ends a waiting exchange with connectionLost', () async {
    final exchange = ledgerUsb.exchange([apdu]);
    await _until(() => ledger.waitingForTransferIn);

    final failed = expectLater(exchange, throwsA(_isConnectionLost));
    await ledgerUsb.close();

    await failed;
    expect(ledger.transferInCalls, 1);
    expect(ledger.device.getProperty<JSBoolean>('opened'.toJS).toDart, isFalse);
  });

  test('unplugging ends a waiting exchange with connectionLost', () async {
    final exchange = ledgerUsb.exchange([apdu]);
    await _until(() => ledger.waitingForTransferIn);

    final failed = expectLater(exchange, throwsA(_isConnectionLost));
    ledger.unplug();

    await failed;
    expect(ledger.transferInCalls, 1);
  });

  test('an exchange after close() fails with connectionLost', () async {
    await ledgerUsb.close();

    await expectLater(ledgerUsb.exchange([apdu]), throwsA(_isConnectionLost));
    expect(ledger.transferInCalls, 0);
  });

  test('reopens once after InvalidStateError, then fails with connectionLost',
      () async {
    final exchange = ledgerUsb.exchange([apdu]);
    final failed = expectLater(exchange, throwsA(_isConnectionLost));
    await _until(() => ledger.waitingForTransferIn);
    ledger.fail('InvalidStateError', 'first');
    await _until(() => ledger.waitingForTransferIn);
    ledger.fail('InvalidStateError', 'second');

    await failed;
    expect(ledger.transferInCalls, 2);
  });
}
