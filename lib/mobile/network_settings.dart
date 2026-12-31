import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../transport.dart';
import '../ui/network_settings.dart';
import 'library.dart';
import 'quality.dart';

Future<void> showMobileNetworkSettings(BuildContext context, MobileLibrary library) =>
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => NetworkSettings(
          net: library.net,
          profile: library.profile,
          changes: library,
          desktop: false,
          save: (draft, bt, basic) async {
            final enablingProtection = basic && !library.profile.basicProtection;
            final routesChanged = await draft.save(library, bt: bt, basicProtection: basic);
            if (enablingProtection) mobileQuality(library).cancelAllWarmup();
            if (routesChanged && (Platform.isAndroid || Platform.isIOS)) {
              RustRelay.networkChanged(routesOnly: true);
            }
          },
        ),
      ),
    );
