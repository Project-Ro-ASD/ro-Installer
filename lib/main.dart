import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';
import 'l10n/system_locale.dart';
import 'l10n/installer_translation_catalog.dart';
import 'models/install_profile.dart';
import 'services/command_runner.dart';
import 'services/install_log_export_service.dart';
import 'services/install_service.dart';
import 'services/window_title.dart';
import 'theme/app_theme.dart';
import 'state/installer_state.dart';
import 'widgets/installer_layout.dart';
import 'ui/motion_policy.dart';
import 'ui/shell/stage_progress.dart';
import 'package:flutter/scheduler.dart';
import 'ui/steps/language_step.dart';
import 'ui/steps/disk_step.dart';
import 'ui/steps/install_step.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final commandRunner = CommandRunner.instance;
  final translationCatalog = await InstallerTranslationCatalog.loadBundled();
  final autoProfilePath =
      Platform.environment['RO_INSTALLER_AUTO_PROFILE']?.trim() ?? '';
  final isAutoInstallMode = autoProfilePath.isNotEmpty;
  // Only explicit automatic/profile execution uses the root engine directly.
  // Interactive GUI always stays in its current graphical user session.
  if (isAutoInstallMode) {
    final id = await commandRunner.run('/usr/bin/id', ['-u']);
    if (!id.started || id.exitCode != 0 || id.stdout.trim() != '0') {
      stderr.writeln('Automatic profile mode requires direct root execution.');
      exit(1);
    }
  }

  if (isAutoInstallMode &&
      !Platform.environment.containsKey('RO_INSTALLER_SESSION_SOCKET')) {
    // Keep malformed/unsupported profile exit semantics before privileged setup.
    var invalid = false;
    try {
      invalid = InstallProfile.fromJsonFile(
        autoProfilePath,
      ).validate().isNotEmpty;
    } catch (_) {
      invalid = true;
    }
    if (invalid) {
      exit(
        await runAutoInstall(
          autoProfilePath,
          commandRunner,
          translationCatalog,
        ),
      );
    }
    // Re-enter through the fixed root supervisor before the engine starts.
    // Profile/test environment remains root-only and is explicitly preserved.
    try {
      final process = await Process.start(
        '/usr/libexec/ro-installer-session',
        ['--auto'],
        environment: {
          ...Platform.environment,
          'RO_INSTALLER_AUTO_EXECUTABLE': Platform.resolvedExecutable,
        },
      );
      await process.stdin.close();
      final streams = Future.wait([
        stdout.addStream(process.stdout),
        stderr.addStream(process.stderr),
      ]);
      final status = await process.exitCode;
      await streams;
      exit(status);
    } catch (_) {
      stderr.writeln(
        'Isolated automatic installation session could not start.',
      );
      exit(9);
    }
  }

  if (isAutoInstallMode) {
    final exitCode = await runAutoInstall(
      autoProfilePath,
      commandRunner,
      translationCatalog,
    );
    exit(exitCode);
  }

  final motion = MotionPolicy(environment: Platform.environment);
  SchedulerBinding.instance.addTimingsCallback(motion.observeFrameTimings);
  final stageWithin = StageWithin();
  runApp(
    MotionScope(
      policy: motion,
      child: StageWithinScope(
        within: stageWithin,
        child: ChangeNotifierProvider(
          create: (_) => InstallerState(
            translations: translationCatalog,
            initialLanguage: detectSessionLanguage(Platform.environment, [
              for (final l in translationCatalog.selectableLocales) l.code,
            ]),
          ),
          child: const RoInstallerApp(),
        ),
      ),
    ),
  );
}

class RoInstallerApp extends StatelessWidget {
  const RoInstallerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<InstallerState>(
      builder: (context, state, child) {
        // User-visible application name in the session language (naming v1).
        final title = state.t('app_title');
        WindowTitle.instance.update(title);
        return MaterialApp(
          title: title,
          locale: _flutterLocaleFromInstaller(state.selectedLocale),
          supportedLocales: state.availableLocales
              .map(_flutterLocaleFromInstaller)
              .toList(growable: false),
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: AppTheme.lightTheme,
          darkTheme: AppTheme.darkTheme,
          themeMode: ThemeMode.dark,
          debugShowCheckedModeBanner: false,
          builder: (context, child) {
            return Directionality(
              textDirection: state.selectedLocale.isRightToLeft
                  ? TextDirection.rtl
                  : TextDirection.ltr,
              child: child ?? const SizedBox.shrink(),
            );
          },
          home: const MainScreenWrapper(),
        );
      },
    );
  }
}

Locale _flutterLocaleFromInstaller(InstallerLocale locale) {
  final localeName = locale.locale.split('.').first.replaceAll('-', '_');
  final parts = localeName.split('_');
  if (parts.length >= 2 && parts.first.isNotEmpty && parts[1].isNotEmpty) {
    return Locale(parts.first, parts[1]);
  }
  return Locale(locale.code);
}

class MainScreenWrapper extends StatelessWidget {
  const MainScreenWrapper({super.key});

  @override
  Widget build(BuildContext context) {
    final state = Provider.of<InstallerState>(context);

    // Etkin sihirbaz adımına göre ekran getirme
    String stepName = state.steps[state.currentStep];
    Widget currentScreen;

    switch (stepName) {
      case "Welcome":
        currentScreen = const LanguageStep();
        break;
      case "Disk":
        currentScreen = const DiskStep();
        break;
      case "Install":
        currentScreen = const InstallStep();
        break;
      default:
        currentScreen = Center(child: Text(state.t('page_not_found')));
    }

    return InstallerLayout(child: currentScreen);
  }
}

Future<int> runAutoInstall(
  String profilePath,
  CommandRunner commandRunner,
  InstallerTranslationCatalog translationCatalog, {
  InstallService? installService,
  SessionExporter? exportSession,
}) async {
  final startedAt = DateTime.now();
  final statusHistory = <String>[];
  final technicalLogs = <String>[];

  void pushStatus(String message) {
    final line = '[DURUM] $message';
    stdout.writeln(line);
    statusHistory.add(message);
    if (statusHistory.length > 1000) statusHistory.removeAt(0);
  }

  void pushLog(String message) {
    final sanitized = exportSession == null
        ? 'AUTO_DETAIL_SUPPRESSED'
        : _sanitizeAutoInstallLog(message);
    stdout.writeln('[TEKNIK] $sanitized');
    if (exportSession != null) {
      technicalLogs.add(sanitized);
      if (technicalLogs.length > 3000) technicalLogs.removeAt(0);
    }
  }

  try {
    final profile = InstallProfile.fromJsonFile(profilePath);
    final selectedLanguage =
        translationCatalog.localeFor(profile.selectedLanguage) != null
        ? profile.selectedLanguage
        : translationCatalog.fallbackLocale;
    String t(String key, [Map<String, String> placeholders = const {}]) {
      var value = translationCatalog.translate(selectedLanguage, key);
      for (final entry in placeholders.entries) {
        value = value.replaceAll('{${entry.key}}', entry.value);
      }
      return value;
    }

    final validationErrors = profile.validate();
    if (validationErrors.isNotEmpty) {
      pushStatus(t('auto_profile_validation_failed'));
      for (final error in validationErrors) {
        pushLog(error);
      }
      return 2;
    }

    final stateMap = profile.toStateMap();
    stateMap['selectedLanguage'] = selectedLanguage;
    stateMap['vmTestMode'] = _envFlag('RO_INSTALLER_VM_TEST_MODE');

    final extraKernelArgs =
        Platform.environment['RO_INSTALLER_EXTRA_KERNEL_ARGS']?.trim() ?? '';
    if (extraKernelArgs.isNotEmpty) {
      stateMap['extraKernelArgs'] = extraKernelArgs;
    }

    pushStatus(t('auto_profile_loaded', {'path': '[profile]'}));
    pushStatus(
      t('auto_profile_summary', {
        'disk': '[target]',
        'method': 'full',
        'filesystem': 'btrfs',
      }),
    );

    final success =
        await (installService ?? InstallService(commandRunner: commandRunner))
            .runInstall(
              stateMap,
              (progress, status) {
                final percent = progress < 0
                    ? '--'
                    : '${(progress * 100).round()}%';
                pushStatus(
                  t('auto_progress_line', {
                    'percent': percent,
                    'status': status,
                  }),
                );
              },
              pushLog,
              translate: t,
            );

    final finishedAt = DateTime.now();
    if (exportSession != null) {
      try {
        final exportResult = await exportSession(
          startedAt: startedAt,
          finishedAt: finishedAt,
          success: success,
          finalStatus: success
              ? t('auto_install_success')
              : t('auto_install_failure'),
          statusHistory: statusHistory,
          technicalLogs: technicalLogs,
          installContext: {
            ...profile.toJson(),
            'autoInstallMode': true,
            'vmTestMode': stateMap['vmTestMode'],
          },
        );

        if (exportResult.success) {
          pushLog('Oturum kaydi yazildi: ${exportResult.logPath}');
          pushLog('Oturum ozeti yazildi: ${exportResult.summaryPath}');
          pushLog('Oturum manifesti yazildi: ${exportResult.manifestPath}');
        } else {
          pushLog('Oturum disa aktarimi basarisiz: ${exportResult.error}');
        }
      } catch (_) {
        pushLog('Oturum disa aktarimi tamamlanamadi.');
      }
    }
    if (!success) {
      pushStatus(t('auto_install_failed_done'));
      return 1;
    }

    if (_envFlag('RO_INSTALLER_AUTO_REBOOT')) {
      pushStatus(t('auto_rebooting'));
      final rebootResult = await commandRunner.run('systemctl', ['reboot']);
      if (!rebootResult.started) {
        pushLog('systemctl reboot baslatilamadi: ${rebootResult.stderr}');
        return 1;
      }
    } else {
      pushStatus(t('auto_reboot_disabled'));
    }

    return 0;
  } catch (e, stack) {
    pushLog('FATAL AUTO INSTALL: ${e.runtimeType}');
    pushLog(stack.toString());
    return 2;
  }
}

bool _envFlag(String key) {
  final raw = Platform.environment[key]?.trim().toLowerCase() ?? '';
  return raw == '1' || raw == 'true' || raw == 'yes' || raw == 'on';
}

String _sanitizeAutoInstallLog(String raw) {
  return SecretRedactor.redactText(raw);
}
