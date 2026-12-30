import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../transport.dart';
import '../ui/network_settings.dart';
import 'library.dart';

Future<void> showMobileNetworkSettings(BuildContext context, MobileLibrary library) =>
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => NetworkSettings(
          net: library.net,
          profile: library.profile,
          changes: library,
          desktop: false,
          save: (draft, bt) async {
            if (await draft.save(library, bt: bt) && (Platform.isAndroid || Platform.isIOS)) {
              RustRelay.networkChanged();
            }
          },
        ),
      ),
    );
