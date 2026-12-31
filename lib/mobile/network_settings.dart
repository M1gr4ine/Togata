import 'package:material_ui/material_ui.dart';

import '../ui/network_settings.dart';
import 'library.dart';

Future<void> showMobileNetworkSettings(BuildContext context, MobileLibrary library) =>
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => NetworkSettings(
          net: library.net,
          profile: library.profile,
          changes: library,
          sourceUpdates: library.sourceUpdates,
          desktop: false,
          save: (draft, bt, policy) async {
            await draft.save(library, bt: bt, policy: policy);
          },
        ),
      ),
    );
