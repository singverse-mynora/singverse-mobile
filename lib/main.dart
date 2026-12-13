import 'dart:async';

import 'package:fluid_glass/fluid_glass.dart' show FluidGlass;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app/design.dart';
import 'app/mini_player.dart';
import 'app/shell.dart';
import 'core/api.dart';
import 'core/app_state.dart';
import 'core/local_store.dart';
import 'features/library/widgets.dart';
import 'features/player/player_page.dart';
import 'features/updates/update_dialog.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  _registerThirdPartyLicenses();
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  try {
    await FluidGlass.ensureInitialized();
  } catch (_) {}
  try {
    final state = AppState(
      api: NativeNasApi(),
      store: await LocalStore.open(),
      preferences: await SharedPreferences.getInstance(),
    );
    runApp(SingVerseApp(state: state));
    await state.initialize();
  } catch (_) {
    runApp(
      MaterialApp(
        theme: singVerseTheme(Brightness.light),
        home: const Scaffold(
          body: SafeArea(
            child: Center(
              child: Padding(
                padding: EdgeInsets.all(20),
                child: Text('无法打开本机数据。请检查手机存储空间后重新启动 SingVerse。'),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

bool _licensesRegistered = false;

void _registerThirdPartyLicenses() {
  if (_licensesRegistered) return;
  _licensesRegistered = true;
  LicenseRegistry.addLicense(() async* {
    yield const LicenseEntryWithLineBreaks(
      ['fluid_glass'],
      'FluidGlass (Copyright 2026 Tianli, Apache-2.0)\n'
      'Portions derived from Kyant0/AndroidLiquidGlass ("backdrop", '
      'Copyright 2025 Kyant, Apache-2.0) and Kyant0/Shapes '
      '(Copyright 2025 Kyant, Apache-2.0).',
    );
  });
}

class SingVerseApp extends StatefulWidget {
  const SingVerseApp({super.key, required this.state});
  final AppState state;
  @override
  State<SingVerseApp> createState() => _SingVerseAppState();
}

class _SingVerseAppState extends State<SingVerseApp>
    with WidgetsBindingObserver {
  final navigator = GlobalKey<NavigatorState>();
  final pages = PageTracker();
  int stageRequest = 0;
  bool _updatePromptScheduled = false, _updateDialogOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.state.addListener(openRequestedStage);
    widget.state.addListener(_scheduleUpdatePrompt);
    widget.state.updates.addListener(_scheduleUpdatePrompt);
    pages.current.addListener(_scheduleUpdatePrompt);
    pages.modalOpen.addListener(_scheduleUpdatePrompt);
    openRequestedStage();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(widget.state.updates.checkOnStartup());
    });
  }

  bool get _canPromptForUpdate {
    final state = widget.state;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return mounted &&
        state.updates.promptPending &&
        !state.updates.busy &&
        !_updateDialogOpen &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
        !state.taking &&
        !const {'TESTING', 'RENDERING'}.contains(state.singingPhase) &&
        !const {
          'player',
          'review',
          'tv',
          'scan',
        }.contains(pages.current.value) &&
        pages.popups.isEmpty;
  }

  void _scheduleUpdatePrompt() {
    if (_updatePromptScheduled || !_canPromptForUpdate) return;
    _updatePromptScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      _updatePromptScheduled = false;
      if (!_canPromptForUpdate) return;
      final context = navigator.currentContext;
      final updates = widget.state.updates;
      final release = updates.release;
      if (context == null || release == null) return;
      updates.consumePrompt();
      _updateDialogOpen = true;
      try {
        await showUpdateDialog(context, updates, release);
      } finally {
        _updateDialogOpen = false;
        if (mounted) {
          openRequestedStage();
          _scheduleUpdatePrompt();
        }
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _scheduleUpdatePrompt();
  }

  void openRequestedStage() {
    if (_updateDialogOpen || widget.state.stageRequests == stageRequest) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _updateDialogOpen ||
          widget.state.stageRequests == stageRequest) {
        return;
      }
      stageRequest = widget.state.stageRequests;
      final page = pages.current.value;
      final recordingBehindReview = page == 'review' && widget.state.taking;
      if (page != 'player' && (page != 'review' || recordingBehindReview)) {
        navigator.currentState?.push(
          playerStageRoute<void>(
            settings: const RouteSettings(name: 'player'),
            builder: (_) => performancePage(widget.state),
          ),
        );
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.state.removeListener(openRequestedStage);
    widget.state.removeListener(_scheduleUpdatePrompt);
    widget.state.updates.removeListener(_scheduleUpdatePrompt);
    pages.current.removeListener(_scheduleUpdatePrompt);
    pages.modalOpen.removeListener(_scheduleUpdatePrompt);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.state,
    builder: (context, _) {
      final state = widget.state;
      final compact = MediaQuery.sizeOf(context).width < 375;
      final motion = state.performanceMode
          ? AppMotionLevel.none
          : state.senior ||
                MediaQuery.disableAnimationsOf(context) ||
                MediaQuery.accessibleNavigationOf(context)
          ? AppMotionLevel.reduced
          : AppMotionLevel.full;
      return MaterialApp(
        title: 'SingVerse',
        debugShowCheckedModeBanner: false,
        navigatorKey: navigator,
        navigatorObservers: [pages],
        theme: singVerseTheme(
          Brightness.light,
          senior: state.senior,
          compact: compact,
          motion: motion,
        ),
        darkTheme: singVerseTheme(
          Brightness.dark,
          senior: state.senior,
          compact: compact,
          motion: motion,
        ),
        themeMode: state.themeMode,
        themeAnimationDuration: switch (motion) {
          AppMotionLevel.full => AppMotion.release,
          AppMotionLevel.reduced => const Duration(milliseconds: 100),
          AppMotionLevel.none => Duration.zero,
        },
        themeAnimationCurve: Curves.easeOutCubic,
        builder: (context, child) {
          final baseMedia = MediaQuery.of(context);
          return AppMotionScope(
            performanceMode: state.performanceMode,
            senior: state.senior,
            reduceTransparency: state.reduceTransparency,
            child: MediaQuery(
              data: baseMedia.copyWith(
                disableAnimations:
                    state.performanceMode || baseMedia.disableAnimations,
              ),
              child: ValueListenableBuilder<String>(
                valueListenable: pages.current,
                builder: (context, page, _) {
                  final nativePage = const {
                    'player',
                    'tv',
                    'scan',
                    'admin',
                  }.contains(page);
                  final showGlobalMini =
                      state.current != null &&
                      !const {
                        '/',
                        'player',
                        'review',
                        'tv',
                        'scan',
                      }.contains(page) &&
                      baseMedia.viewInsets.bottom == 0;
                  final miniInset = showGlobalMini
                      ? MiniPlayer.heightOf(context, state) + 16
                      : 0.0;
                  final routeMedia = baseMedia.copyWith(
                    disableAnimations:
                        state.performanceMode || baseMedia.disableAnimations,
                    padding: baseMedia.padding.copyWith(
                      bottom: baseMedia.padding.bottom + miniInset,
                    ),
                    viewPadding: baseMedia.viewPadding.copyWith(
                      bottom: baseMedia.viewPadding.bottom + miniInset,
                    ),
                  );
                  return Overlay.wrap(
                    child: AppBackdropCapture(
                      solid: nativePage,
                      builder: (context, rootEnvBackdrop) => AppBackdropCapture(
                        solid: nativePage,
                        builder: (context, rootNavBackdrop) => Stack(
                          fit: StackFit.expand,
                          children: [
                            Positioned.fill(
                              child: AppBackdropSource(
                                backdrop: rootNavBackdrop,
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    Positioned.fill(
                                      child: AppBackdropSource(
                                        backdrop: rootEnvBackdrop,
                                        child: AppEnvironment(
                                          child: nativePage
                                              ? const SizedBox.shrink()
                                              : ShellAmbientGlow(state: state),
                                        ),
                                      ),
                                    ),
                                    AppBackdropScope(
                                      environment: nativePage
                                          ? null
                                          : rootEnvBackdrop,
                                      content: null,
                                      child: MediaQuery(
                                        data: routeMedia,
                                        child: child!,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              child: AppBackdropScope(
                                environment: nativePage
                                    ? null
                                    : rootEnvBackdrop,
                                content: nativePage ? null : rootNavBackdrop,
                                child: MotionVisibility(
                                  immediate: baseMedia.viewInsets.bottom > 0,
                                  visible: showGlobalMini,
                                  child: Material(
                                    color: Colors.transparent,
                                    child: SafeArea(
                                      top: false,
                                      child: ValueListenableBuilder<bool>(
                                        valueListenable: pages.modalOpen,
                                        builder: (context, modal, _) =>
                                            IgnorePointer(
                                              ignoring: modal,
                                              child: ExcludeSemantics(
                                                excluding: modal,
                                                child: ContentWidth(
                                                  child: Padding(
                                                    padding:
                                                        EdgeInsets.symmetric(
                                                          horizontal:
                                                              page ==
                                                                  'connection'
                                                              ? 12
                                                              : 0,
                                                        ),
                                                    child: MiniPlayer(
                                                      state: state,
                                                      navigator: navigator
                                                          .currentState,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          );
        },
        home: state.initialized
            ? AppShell(state: state)
            : const Scaffold(body: Center(child: CircularProgressIndicator())),
      );
    },
  );
}
