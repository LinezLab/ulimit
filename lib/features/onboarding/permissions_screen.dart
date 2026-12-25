import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/icons/app_icons.dart';
import '../../core/theme/tokens.dart';
import '../../core/native/permissions_channel.dart';
import '../../data/permissions_providers.dart';

class PermissionsScreen extends ConsumerStatefulWidget {
  const PermissionsScreen({super.key, required this.onContinue});

  /// Called when the user chooses to continue, whether or not they
  /// granted every permission. Permissions are optional and can be
  /// changed later from Settings → App permissions.
  final VoidCallback onContinue;

  @override
  ConsumerState<PermissionsScreen> createState() => _PermissionsScreenState();
}

class _PermissionsScreenState extends ConsumerState<PermissionsScreen>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Android gives no callback for "user returned from Settings" — the
    // correct, standard pattern is to re-check every relevant permission
    // when the app resumes, since that's the only reliable signal.
    if (state == AppLifecycleState.resumed) {
      ref.read(permissionsRefreshTickProvider.notifier).state++;
    }
  }

  @override
  Widget build(BuildContext context) {
    final permissions = ref.watch(allPermissionsProvider);

    // Onboarding shows only these — Biometrics + VPN & Network are
    // managed from Settings (user request).
    const hiddenInOnboarding = {PermissionKind.biometric, PermissionKind.vpn};
    final shownPermissions =
        permissions.where((p) => !hiddenInOnboarding.contains(p.kind)).toList();
    // Purely informational — no permission is compulsory here.
    final grantedCount = shownPermissions.where((p) => p.granted).length;
    final total = shownPermissions.length;

    return Scaffold(
      backgroundColor: AppColors.bg,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: Column(
            children: [
              const SizedBox(height: 6),
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  color: AppColors.surface2,
                  borderRadius: BorderRadius.circular(AppRadius.md),
                ),
                child: AppIcon(AppIconName.lock, color: AppColors.inkDim, size: 22),
              ),
              const SizedBox(height: 12),
              Text(
                'Ulimit works best with a few permissions',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: 6),
              Text(
                'Everything stays on your device — nothing is ever uploaded. '
                'Grant what you want now, or skip and change them later from '
                'Settings → App permissions.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 20),
              Expanded(
                child: ListView.separated(
                  // Biometrics and VPN & Network are not shown during
                  // onboarding (user request): their cards belong in
                  // Settings instead. Onboarding shows Accessibility,
                  // Device Admin, Notification access, Usage access.
                  itemCount: shownPermissions.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 10),
                  itemBuilder: (context, i) => _PermissionCard(status: shownPermissions[i]),
                ),
              ),
              const SizedBox(height: 12),
              ClipRRect(
                borderRadius: BorderRadius.circular(3),
                child: LinearProgressIndicator(
                  value: total == 0 ? 0 : grantedCount / total,
                  minHeight: 5,
                  backgroundColor: AppColors.stroke,
                  valueColor: AlwaysStoppedAnimation(AppColors.ink),
                ),
              ),
              const SizedBox(height: 8),
              Text('$grantedCount of $total granted',
                  style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: widget.onContinue,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.ink,
                    padding: const EdgeInsets.all(15),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadius.md)),
                  ),
                  child: Text(
                    'Continue',
                    style: TextStyle(
                      color: AppColors.bg,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PermissionMeta {
  const _PermissionMeta(this.title, this.description, this.icon);
  final String title;
  final String description;
  final AppIconName icon;
}

const _meta = {
  PermissionKind.accessibility: _PermissionMeta(
    'Accessibility',
    'The core engine — detects app usage, enforces limits, and shows the block screen instantly.',
    AppIconName.visibility,
  ),
  PermissionKind.vpn: _PermissionMeta(
    'VPN & Network',
    'Creates a local, on-device filter for internet and website blocking.',
    AppIconName.internet,
  ),
  PermissionKind.deviceAdmin: _PermissionMeta(
    'Device Admin',
    "Stops Ulimit from being uninstalled or force-stopped to bypass a limit. "
    "You can turn this on later in Parental & Lock.",
    AppIconName.shieldLock,
  ),
  PermissionKind.notificationListener: _PermissionMeta(
    'Notification Access',
    'Lets Ulimit batch or mute notifications during focus sessions.',
    AppIconName.notifications,
  ),
  PermissionKind.biometric: _PermissionMeta(
    'Biometrics',
    'Protects your limits from being changed by others.',
    AppIconName.biometric,
  ),
  PermissionKind.usageAccess: _PermissionMeta(
    'Usage Access',
    'Reads the exact per-app screen time from the system '
    '(the same source Digital Wellbeing uses) for accurate dashboard charts.',
    AppIconName.chart,
  ),
  PermissionKind.overlayPermission: _PermissionMeta(
    'Display Over Apps',
    'Lets the standalone blocking service show the '
    'block screen itself when accessibility is off.',
    AppIconName.block,
  ),
};

class _PermissionCard extends ConsumerWidget {
  const _PermissionCard({required this.status});
  final PermissionStatus status;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final meta = _meta[status.kind]!;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        border: Border.all(color: AppColors.stroke),
        borderRadius: BorderRadius.circular(AppRadius.lg),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: AppColors.surface2,
              borderRadius: BorderRadius.circular(9),
            ),
            child: Center(child: AppIcon(meta.icon, size: 15, color: AppColors.inkDim)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(meta.title, style: Theme.of(context).textTheme.titleMedium?.copyWith(fontSize: 13)),
                const SizedBox(height: 2),
                Text(meta.description, style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 11)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          _ActionButton(status: status),
        ],
      ),
    );
  }
}

class _ActionButton extends ConsumerWidget {
  const _ActionButton({required this.status});
  final PermissionStatus status;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (status.granted) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(color: AppColors.accent, borderRadius: BorderRadius.circular(AppRadius.pill)),
        child: Text('✓ Done', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: AppColors.bg)),
      );
    }

    return GestureDetector(
      onTap: status.loading ? null : () => _handleTap(ref),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: AppColors.accent,
          borderRadius: BorderRadius.circular(AppRadius.pill),
        ),
        child: Text(
          'Allow',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: AppColors.bg,
          ),
        ),
      ),
    );
  }

  Future<void> _handleTap(WidgetRef ref) async {
    // Accessibility and Notification Listener can only be toggled from
    // system Settings — Android has no in-app grant dialog for either.
    // The rest support a direct system dialog.
    switch (status.kind) {
      case PermissionKind.accessibility:
        await NativePermissions.openAccessibilitySettings();
      case PermissionKind.notificationListener:
        await NativePermissions.openNotificationListenerSettings();
      case PermissionKind.vpn:
        await NativePermissions.requestVpnPermission();
      case PermissionKind.deviceAdmin:
        // Fire the system dialog, but don't wait on or gate anything
        // to its result — whatever the user picks there, onboarding
        // moves on. See deviceAdminAcknowledgedProvider's doc comment.
        await NativePermissions.requestDeviceAdmin();
        ref.read(deviceAdminAcknowledgedProvider.notifier).state = true;
      case PermissionKind.biometric:
        // Device capability, not a togglable permission — nothing to request.
        return;
      case PermissionKind.usageAccess:
        await NativePermissions.openUsageAccessSettings();
        // Optional card — opening Settings is enough; the tick picks it
        // up on return (see permissionsRefreshTickProvider).
        return;
      case PermissionKind.overlayPermission:
        await NativePermissions.openOverlaySettings();
        // Optional card — opening Settings is enough; the tick picks it
        // up on return (see permissionsRefreshTickProvider).
        return;
    }
    // VPN/Device Admin dialogs resolve synchronously enough that an
    // immediate re-check is worthwhile; Accessibility/Notification
    // Listener rely on the lifecycle-resume re-check instead since the
    // user is leaving the app to a Settings screen.
    ref.read(permissionsRefreshTickProvider.notifier).state++;
  }
}
