import 'package:flutter/services.dart';

/// The error the web backends fail an exchange with once the Ledger is closed
/// or unplugged. `ledger_flutter_plus` maps it to its `ConnectionLostException`.
PlatformException connectionLost() => PlatformException(
      code: 'connectionLost',
      message: 'connectionLost',
      details: 'Ledger closed or disconnected',
    );
