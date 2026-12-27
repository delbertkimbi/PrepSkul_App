import 'package:prepskul/features/onboarding/learner/learner_onboarding_persist.dart';

/// Navigation Service
///
/// Centralized navigation logic with route determination, guards, and deep link queue
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:prepskul/core/services/auth_service.dart' hide LogService;
import 'package:prepskul/core/services/supabase_service.dart';
import 'package:prepskul/core/services/log_service.dart';
import 'package:prepskul/core/services/tutor_onboarding_progress_service.dart';
import 'package:prepskul/core/services/connectivity_service.dart';
import 'package:prepskul/core/services/offline_cache_service.dart';
import 'package:prepskul/core/navigation/route_guards.dart';
import 'package:prepskul/core/navigation/navigation_state.dart';
import 'package:prepskul/core/navigation/navigation_analytics.dart';
import 'package:prepskul/features/dashboard/utils/home_stats_prefs.dart';
import 'package:prepskul/features/skulmate/services/skulmate_welcome_service.dart';

class NavigationService {
  static final NavigationService _instance = NavigationService._internal();
  factory NavigationService() => _instance;
  NavigationService._internal();

  final List<Uri> _pendingDeepLinks = [];
  bool _isNavigationReady = false;
  GlobalKey<NavigatorState>? _navigatorKey;
  final NavigationState _state = NavigationState();
  final NavigationAnalytics _analytics = NavigationAnalytics();

  /// Max time to wait on Supabase profile during startup (captive / offline Wi‑Fi).
  static const Duration _profileFetchTimeout = Duration(seconds: 5);

  /// Get current route from navigation state
  String? get currentRoute => _state.currentRoute;

  /// Initialize navigation service with navigator key
  void initialize(GlobalKey<NavigatorState> navigatorKey) {
    _navigatorKey = navigatorKey;
    _isNavigationReady = true;
    _analytics.initialize();
    LogService.success('[NAV_SERVICE] Navigation service initialized');
  }

  /// Check if navigation is ready
  bool get isReady => _isNavigationReady && _navigatorKey != null;

  /// Get navigator key
  GlobalKey<NavigatorState>? get navigatorKey => _navigatorKey;

  /// Get current context
  BuildContext? get context => _navigatorKey?.currentContext;

  /// Resolve user_type from profile map, then SharedPreferences (offline / stale cache).
  Future<String?> _resolveUserType(
    Map<String, dynamic>? profile, {
    required bool isOnline,
  }) async {
    final raw = profile?['user_type'];
    if (raw != null && raw.toString().trim().isNotEmpty) {
      return raw.toString().trim();
    }

    final prefs = await SharedPreferences.getInstance();
    final cachedRole = prefs.getString('user_role')?.trim();
    if (cachedRole != null && cachedRole.isNotEmpty) {
      LogService.info(
        isOnline
            ? '[NAV_SERVICE] Profile missing user_type — using cached prefs role: $cachedRole'
            : '[NAV_SERVICE] Offline — resolved user_type from prefs: $cachedRole',
      );
      return cachedRole;
    }

    return null;
  }

  /// Fill gaps in a partial offline profile from local session prefs.
  Future<Map<String, dynamic>> _enrichProfileFromPrefs(
    Map<String, dynamic> profile,
    String userId,
  ) async {
    final synthetic = await _prefsSyntheticProfile(userId);
    if (synthetic == null) return profile;

    final enriched = Map<String, dynamic>.from(profile);
    for (final entry in synthetic.entries) {
      final value = enriched[entry.key];
      if (value == null || value.toString().trim().isEmpty) {
        enriched[entry.key] = entry.value;
      }
    }
    return enriched;
  }

  /// Minimal profile from SharedPreferences when network is too slow for Supabase.
  Future<Map<String, dynamic>?> _prefsSyntheticProfile(String userId) async {
    final prefs = await SharedPreferences.getInstance();
    final cachedRole = prefs.getString('user_role');
    final cachedLoggedIn = prefs.getBool('is_logged_in') ?? false;
    if (!cachedLoggedIn || cachedRole == null || cachedRole.isEmpty) {
      return null;
    }
    return <String, dynamic>{
      'user_type': cachedRole,
      'survey_completed': prefs.getBool('survey_completed') ?? false,
      'full_name': prefs.getString('user_name') ?? '',
      'phone_number': prefs.getString('user_phone') ?? '',
      'id': userId,
    };
  }

  /// Last-resort route when [determineInitialRoute] exceeds a startup budget.
  Future<NavigationResult> emergencyDashboardFromPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final role = prefs.getString('user_role');
    final logged = prefs.getBool('is_logged_in') ?? false;
    if (logged && role != null && role.isNotEmpty) {
      LogService.warning(
        '[NAV_SERVICE] Emergency dashboard route from prefs (startup budget)',
      );
      return _getDashboardRoute(role);
    }
    return NavigationResult('/auth-method-selection');
  }

  /// Determine initial route based on user state
  /// This is the single source of truth for route determination
  Future<NavigationResult> determineInitialRoute() async {
    try {
      LogService.debug('[NAV_SERVICE] Determining initial route...');

      // PRIORITY 1: Check Supabase session (most reliable)
      // CRITICAL: Verify session is actually valid, not just that currentUser exists
      // A user object can exist even if the session refresh failed
      final user = SupabaseService.currentUser;
      final session = SupabaseService.client.auth.currentSession;

      // If user exists but session is null/invalid, user is not actually authenticated
      if (user != null && session != null) {
        LogService.success(
          '[NAV_SERVICE] User authenticated via Supabase with valid session',
        );

        // Check connectivity - if offline, use cached profile data
        final connectivity = ConnectivityService();
        await connectivity.initialize();
        final isOnline = await connectivity.checkConnectivity();

        Map<String, dynamic>? profile;

        if (!isOnline) {
          LogService.info('[NAV_SERVICE] Offline - checking cached profile');
          // Try to get cached profile
          final cachedProfile = await OfflineCacheService.getCachedUserProfile(
            user.id,
          );
          if (cachedProfile != null) {
            profile = await _enrichProfileFromPrefs(cachedProfile, user.id);
            LogService.success(
              '[NAV_SERVICE] Using cached profile data (offline mode)',
            );
          } else {
            profile = await _prefsSyntheticProfile(user.id);
            if (profile != null) {
              LogService.info(
                '[NAV_SERVICE] No profile cache — using prefs-only profile (offline)',
              );
            }
          }
        }

        // If online or no cached profile, fetch from Supabase (with strict timeout)
        if (profile == null) {
          try {
            profile = await SupabaseService.client
                .from('profiles')
                .select('user_type, survey_completed, full_name, phone_number')
                .eq('id', user.id)
                .maybeSingle()
                .timeout(_profileFetchTimeout);

            if (profile != null && isOnline) {
              await OfflineCacheService.cacheUserProfile(user.id, profile);
            }
          } catch (e) {
            final isTimeout = e is TimeoutException;
            if (!isOnline || isTimeout) {
              final cachedProfile =
                  await OfflineCacheService.getCachedUserProfile(user.id);
              if (cachedProfile != null) {
                profile = cachedProfile;
                LogService.info(
                  '[NAV_SERVICE] Using cached profile after query failure (offline or slow)',
                );
              }
            }
            if (profile == null &&
                (isTimeout || _isTransientAuthNetworkError(e))) {
              profile = await _prefsSyntheticProfile(user.id);
              if (profile != null) {
                LogService.warning(
                  '[NAV_SERVICE] Using prefs-only profile (timeout / transient network)',
                );
              }
            }
            if (profile == null) {
              throw e;
            }
          }
        }

        try {
          if (profile == null) {
            LogService.debug(
              '⚠️ [NAV_SERVICE] Authenticated user has no profile - redirecting to role selection',
            );
            // If profile doesn't exist, sending to role selection will allow creating it
            return NavigationResult('/role-selection');
          }

          if (profile != null) {
            // Sync local session with user ID verification
            final prefs = await SharedPreferences.getInstance();
            final cachedUserId = prefs.getString('user_id');
            final currentUserId = user.id;

            // CRITICAL: Verify user ID matches before syncing
            // If different user detected, clear old session data first
            if (cachedUserId != null && cachedUserId != currentUserId) {
              LogService.warning(
                '[NAV_SERVICE] Different user detected! Clearing old session data.',
              );
              LogService.warning(
                '[NAV_SERVICE] Cached user: $cachedUserId, Current user: $currentUserId',
              );
              // Clear old session data
              await prefs.remove('is_logged_in');
              await prefs.remove('user_role');
              await prefs.remove('user_id');
              await prefs.remove('user_phone');
              await prefs.remove('user_name');
              await prefs.remove('survey_completed');
              await prefs.remove('signup_user_role');
              await prefs.remove('signup_email');
              await prefs.remove('signup_full_name');
              await prefs.remove('pending_deep_link');
              await SkulMateWelcomeService.clearForUser(cachedUserId);
              await HomeStatsPrefs.clearForUser(prefs, cachedUserId);
              await HomeStatsPrefs.clearLegacy(prefs);
            }

            final localIsLoggedIn = prefs.getBool('is_logged_in') ?? false;

            if (!localIsLoggedIn) {
              final profileRole = profile['user_type']?.toString().trim() ?? '';
              await AuthService.saveSession(
                userId: currentUserId,
                userRole: profileRole,
                phone: profile['phone_number'] ?? '',
                fullName: profile['full_name'] ?? '',
                surveyCompleted: profile['survey_completed'] ?? false,
              );
              LogService.success(
                '[NAV_SERVICE] Session synced to local storage for user: ${profile['full_name']} (${profile['user_type']})',
              );
            }

            final resolvedRole = await _resolveUserType(
              profile,
              isOnline: isOnline,
            );
            if (resolvedRole == null) {
              LogService.debug(
                '[NAV_SERVICE] user_type missing and no cached role — redirecting to role selection',
              );
              return NavigationResult('/role-selection');
            }

            if (profile['user_type'] == null ||
                profile['user_type'].toString().trim().isEmpty) {
              profile = Map<String, dynamic>.from(profile)
                ..['user_type'] = resolvedRole;
            }

            final userRole = resolvedRole;
            LogService.debug('[NAV_SERVICE] User role from profile: $userRole');
            LogService.debug(
              '[NAV_SERVICE] User email: ${user.email ?? "unknown"}',
            );
            if (userRole == 'tutor' &&
                user.email?.contains('student') == true) {
              LogService.warning(
                '[NAV_SERVICE] WARNING: User has tutor role but email suggests student!',
              );
            }
            final hasCompletedSurvey = profile['survey_completed'] ?? false;

            // If user_type exists and is valid (student, parent, or tutor), continue with normal flow
            // Don't redirect to role selection for email signups who already selected their role

            // If user came from a shared tutor link, take them to that tutor
            // after auth (even if survey/profile setup isn't completed yet).
            final pendingTutorId = await getAndClearPendingTutorLink();
            if (pendingTutorId != null) {
              if (userRole == 'student' ||
                  userRole == 'learner' ||
                  userRole == 'parent') {
                LogService.debug(
                  '[NAV_SERVICE] Navigating to pending tutor profile (pre-survey): $pendingTutorId',
                );
                return NavigationResult(
                  '/tutor/$pendingTutorId',
                  arguments: {'tutorId': pendingTutorId},
                );
              } else {
                LogService.debug(
                  '[NAV_SERVICE] Pending tutor link present but user is tutor; navigating to dashboard',
                );
                final result = _getDashboardRoute(userRole);
                _analytics.trackRouteDetermined(
                  result.route,
                  metadata: {
                    'user_role': userRole,
                    'source': 'supabase',
                    'pending_tutor_skipped': true,
                  },
                );
                return result;
              }
            }

            if (!hasCompletedSurvey) {
              // For authenticated users, we prioritize survey/profile completion over onboarding screens
              // Note: Our previous check profile['user_type'] ?? 'student' defaults to student
              // which is fine as profile-setup will allow them to proceed
              return NavigationResult(
                '/profile-setup',
                arguments: {'userRole': userRole},
              );
            } else {
              final prefs = await SharedPreferences.getInstance();
              await prefs.remove('learner_onboarding_draft');
              final result = _getDashboardRoute(userRole);
              _analytics.trackRouteDetermined(
                result.route,
                metadata: {'user_role': userRole, 'source': 'supabase'},
              );
              return result;
            }
          }
        } catch (e) {
          LogService.warning('[NAV_SERVICE] Error fetching profile: $e');

          // Transient auth/network failures should NOT force logout.
          // Keep users in cached session flow when possible.
          if (_isTransientAuthNetworkError(e)) {
            try {
              final prefs = await SharedPreferences.getInstance();
              final cachedRole = prefs.getString('user_role');
              final cachedLoggedIn = prefs.getBool('is_logged_in') ?? false;
              if (cachedLoggedIn &&
                  cachedRole != null &&
                  cachedRole.isNotEmpty) {
                LogService.info(
                  '[NAV_SERVICE] Transient auth/network error - preserving cached route for role: $cachedRole',
                );
                return _getDashboardRoute(cachedRole);
              }
            } catch (_) {}
          }

          // If error is due to invalid session/auth, redirect to login
          final errorStr = e.toString().toLowerCase();
          if (errorStr.contains('not authenticated') ||
              errorStr.contains('invalid') ||
              errorStr.contains('session') ||
              errorStr.contains('unauthorized')) {
            LogService.warning(
              '[NAV_SERVICE] Session invalid - redirecting to login',
            );
            // Clear invalid session
            try {
              await SupabaseService.signOut();
            } catch (_) {
              // Ignore sign out errors
            }
            return NavigationResult('/auth-method-selection');
          }

          _analytics.trackNavigationError(
            '/',
            'Error fetching profile: $e',
            metadata: {'step': 'route_determination'},
          );
        }
      } else if (user != null && session == null) {
        // User object can exist while token refresh is temporarily failing (network glitch).
        // Prefer cached role route instead of forcing logout immediately.
        final prefs = await SharedPreferences.getInstance();
        final cachedRole = prefs.getString('user_role');
        final cachedLoggedIn = prefs.getBool('is_logged_in') ?? false;
        if (cachedLoggedIn && cachedRole != null && cachedRole.isNotEmpty) {
          LogService.warning(
            '[NAV_SERVICE] User exists without session; using cached route to avoid auth bounce',
          );
          return _getDashboardRoute(cachedRole);
        }
        LogService.warning(
          '[NAV_SERVICE] User exists but no usable cached session - redirecting to login',
        );
        return NavigationResult('/auth-method-selection');
      }

      // PRIORITY 2: Check local storage (Only if Supabase session check failed or returned no user)
      final prefs = await SharedPreferences.getInstance();
      final hasCompletedOnboarding =
          prefs.getBool('onboarding_completed') ?? false;

      // If offline but local session exists, keep users on dashboards
      final connectivity = ConnectivityService();
      await connectivity.initialize();
      final isOnline = await connectivity.checkConnectivity();
      if (!isOnline) {
        final isLoggedIn = await AuthService.isLoggedIn();
        final userRole = await AuthService.getUserRole();
        if (isLoggedIn && userRole != null && userRole.isNotEmpty) {
          LogService.info(
            '[NAV_SERVICE] Offline with cached session - routing to dashboard',
          );
          return _getDashboardRoute(userRole);
        }
      }

      // If we reach here, it means user is NOT authenticated via Supabase (or we couldn't verify)
      // So now we check onboarding status
      if (!hasCompletedOnboarding) {
        return NavigationResult('/onboarding');
      }
      final isLoggedIn = await AuthService.isLoggedIn();
      final hasSupabaseSession = SupabaseService.isAuthenticated;
      final hasCompletedSurvey = await AuthService.isSurveyCompleted();

      // CRITICAL FIX: If Supabase session exists, always fetch user role from database
      // NEVER use SharedPreferences as fallback when Supabase session is valid
      String? userRole;
      if (hasSupabaseSession && SupabaseService.currentUser != null) {
        try {
          final profile = await SupabaseService.client
              .from('profiles')
              .select('user_type')
              .eq('id', SupabaseService.currentUser!.id)
              .maybeSingle();
          userRole = profile?['user_type'] as String?;
          LogService.debug(
            '[NAV_SERVICE] Fetched user role from database: $userRole',
          );
        } catch (e) {
          LogService.warning(
            '[NAV_SERVICE] Error fetching user role from DB: $e - falling back to SharedPreferences',
          );
          // Only fall back to SharedPreferences if database fetch fails
          userRole = await AuthService.getUserRole();
        }
      } else {
        // Only use SharedPreferences if no Supabase session exists
        userRole = await AuthService.getUserRole();
      }

      LogService.debug(
        '📊 [NAV_SERVICE] State: onboarding=$hasCompletedOnboarding, loggedIn=$isLoggedIn, supabase=$hasSupabaseSession, survey=$hasCompletedSurvey, role=$userRole',
      );

      NavigationResult result;

      // For tutors, check tutor-specific onboarding first (not general onboarding)
      // Tutors should go directly to dashboard if they've completed tutor onboarding
      if (userRole == 'tutor' && (isLoggedIn || hasSupabaseSession)) {
        try {
          final userId = await AuthService.getCurrentUser();
          final userIdStr = userId['userId'] as String?;
          if (userIdStr != null && userIdStr.isNotEmpty) {
            final onboardingSkipped =
                await TutorOnboardingProgressService.isOnboardingSkipped(
                  userIdStr,
                );
            final onboardingComplete =
                await TutorOnboardingProgressService.isOnboardingComplete(
                  userIdStr,
                );

            if (onboardingComplete || onboardingSkipped) {
              // Tutor onboarding complete or skipped - go directly to dashboard
              LogService.success(
                'Tutor onboarding complete - navigating to dashboard',
              );
              result = _getDashboardRoute('tutor');
            } else {
              // Check if it's a new tutor (no progress at all)
              final progress =
                  await TutorOnboardingProgressService.loadProgress(userIdStr);
              if (progress == null && !onboardingSkipped) {
                // New tutor - show choice screen
                result = NavigationResult('/tutor-onboarding-choice');
              } else {
                // Resume onboarding
                result = NavigationResult(
                  '/profile-setup',
                  arguments: {'userRole': userRole},
                );
              }
            }
          } else {
            // No user ID - check general onboarding
            if (!hasCompletedOnboarding) {
              result = NavigationResult('/onboarding');
            } else {
              result = NavigationResult(
                '/profile-setup',
                arguments: {'userRole': userRole},
              );
            }
          }
        } catch (e) {
          LogService.warning('Error checking tutor onboarding status: $e');
          // If error, check general onboarding as fallback
          if (!hasCompletedOnboarding) {
            result = NavigationResult('/onboarding');
          } else {
            result = NavigationResult(
              '/profile-setup',
              arguments: {'userRole': userRole},
            );
          }
        }
      } else if (!hasCompletedOnboarding) {
        // For non-tutors or unauthenticated users, check general onboarding
        result = NavigationResult('/onboarding');
      } else if (!isLoggedIn && !hasSupabaseSession) {
        result = NavigationResult('/auth-method-selection');
      } else if (!hasCompletedSurvey && userRole != null) {
        // Check if user has seen the survey intro screen
        final surveyIntroSeen =
            (prefs.getBool('survey_intro_seen') ?? false) ||
            await LearnerOnboardingPersist.loadDraft() != null;

        // For students and parents, show intro screen first (if not seen)
        if ((userRole == 'student' ||
                userRole == 'learner' ||
                userRole == 'parent') &&
            !surveyIntroSeen) {
          result = NavigationResult(
            '/survey-intro',
            arguments: {'userType': userRole},
          );
        } else {
          result = NavigationResult(
            '/profile-setup',
            arguments: {'userRole': userRole},
          );
        }
      } else if (isLoggedIn && hasCompletedSurvey && userRole != null) {
        // Check for pending tutor deep link
        final pendingTutorId = await getAndClearPendingTutorLink();
        if (pendingTutorId != null) {
          // Navigate to tutor profile if user is student/parent
          // Navigate to dashboard if user is tutor (can't book themselves)
          if (userRole == 'student' ||
              userRole == 'learner' ||
              userRole == 'parent') {
            LogService.debug(
              '[NAV_SERVICE] Navigating to pending tutor profile: $pendingTutorId',
            );
            result = NavigationResult(
              '/tutor/$pendingTutorId',
              arguments: {'tutorId': pendingTutorId},
            );
          } else {
            // Tutor viewing another tutor - go to dashboard
            LogService.debug(
              '[NAV_SERVICE] User is tutor, navigating to dashboard instead of tutor profile',
            );
            result = _getDashboardRoute(userRole);
          }
        } else {
          result = _getDashboardRoute(userRole);
        }
      } else {
        result = NavigationResult('/auth-method-selection');
      }

      _analytics.trackRouteDetermined(
        result.route,
        metadata: {
          'user_role': userRole,
          'source': 'local_storage',
          'onboarding_completed': hasCompletedOnboarding,
          'is_logged_in': isLoggedIn,
          'survey_completed': hasCompletedSurvey,
        },
      );

      return result;
    } catch (e) {
      LogService.error('[NAV_SERVICE] Error determining route: $e');
      if (_isTransientAuthNetworkError(e)) {
        try {
          final prefs = await SharedPreferences.getInstance();
          final cachedRole = prefs.getString('user_role');
          final cachedLoggedIn = prefs.getBool('is_logged_in') ?? false;
          if (cachedLoggedIn && cachedRole != null && cachedRole.isNotEmpty) {
            LogService.info(
              '[NAV_SERVICE] determineInitialRoute transient failure - keeping cached dashboard route',
            );
            return _getDashboardRoute(cachedRole);
          }
        } catch (_) {}
      }
      _analytics.trackNavigationError(
        '/',
        'Error determining route: $e',
        stackTrace: e.toString(),
      );
      return NavigationResult('/auth-method-selection');
    }
  }

  bool _isTransientAuthNetworkError(dynamic error) {
    if (error is TimeoutException) return true;
    final s = error.toString().toLowerCase();
    return s.contains('timeoutexception') ||
        s.contains('connection timed out') ||
        s.contains('timed out') ||
        s.contains('authretryablefetchexception') ||
        s.contains('socketexception') ||
        s.contains('clientexception') ||
        s.contains('failed host lookup') ||
        s.contains('connection abort') ||
        s.contains('connection reset') ||
        s.contains('network is unreachable') ||
        s.contains('software caused connection abort');
  }

  /// Get dashboard route based on user role
  NavigationResult _getDashboardRoute(String userRole) {
    if (userRole == 'tutor') {
      return NavigationResult('/tutor-nav');
    } else if (userRole == 'parent') {
      return NavigationResult('/parent-nav');
    } else {
      return NavigationResult('/student-nav');
    }
  }

  /// Clears the entire navigation stack — use after login/signup so back never
  /// returns to auth screens.
  Future<void> navigateAndResetStack(
    String route, {
    Map<String, dynamic>? arguments,
  }) => navigateToRoute(route, arguments: arguments, clearStack: true);

  /// Direct stack reset when [NavigationService] is not ready.
  static void resetStackNamed(
    BuildContext context,
    String route, {
    Object? arguments,
  }) {
    Navigator.of(
      context,
    ).pushNamedAndRemoveUntil(route, (route) => false, arguments: arguments);
  }

  /// Navigate to route with guards and state management
  Future<void> navigateToRoute(
    String route, {
    Map<String, dynamic>? arguments,
    bool replace = false,
    bool clearStack = false,
  }) async {
    if (!isReady) {
      LogService.warning(
        '[NAV_SERVICE] Navigation not ready, queueing route: $route',
      );
      // Queue for later if not ready
      _pendingDeepLinks.add(
        Uri(
          path: route,
          queryParameters: {
            ...?arguments?.map((k, v) => MapEntry(k, v.toString())),
          },
        ),
      );
      return;
    }

    if (!_state.canNavigate()) {
      LogService.warning('[NAV_SERVICE] Navigation debounced or in progress');
      return;
    }

    // Check route guards
    final guardResult = await RouteGuard.canNavigateTo(route);
    if (!guardResult.allowed) {
      LogService.debug(
        '🚫 [NAV_SERVICE] Route guard failed, redirecting to: ${guardResult.redirectRoute}',
      );
      _analytics.trackRouteGuardBlocked(
        route,
        guardResult.redirectRoute!,
        metadata: arguments,
      );
      // Recursively navigate to redirect route
      await navigateToRoute(
        guardResult.redirectRoute!,
        arguments: guardResult.arguments,
        replace: true,
      );
      return;
    }

    final context = this.context;
    if (context == null) {
      // This is expected during app initialization - deep links are queued
      // Only log as debug, not error, to reduce noise
      LogService.debug(
        'ℹ️ [NAV_SERVICE] Navigator not ready yet (deep link will be queued)',
      );
      return;
    }

    _state.startNavigation();
    _state.setCurrentRoute(route);

    try {
      LogService.info('[NAV_SERVICE] Navigating to: $route');
      final startTime = DateTime.now();

      if (clearStack) {
        Navigator.of(context).pushNamedAndRemoveUntil(
          route,
          (route) => false,
          arguments: arguments,
        );
      } else if (replace) {
        // Use pushReplacementNamed with a custom transition
        // The MaterialApp routes will handle the widget building
        // We'll use the default transition which should be smooth
        Navigator.of(context).pushReplacementNamed(route, arguments: arguments);
        // Wait for next frame to ensure route is built before continuing
        await Future.delayed(const Duration(milliseconds: 16));
      } else {
        Navigator.of(context).pushNamed(route, arguments: arguments);
      }

      final loadTime = DateTime.now().difference(startTime);
      _state.completeNavigation();

      _analytics.trackRouteNavigated(
        route,
        metadata: {
          ...?arguments,
          'load_time_ms': loadTime.inMilliseconds,
          'replace': replace,
          'clear_stack': clearStack,
        },
      );
    } catch (e, stackTrace) {
      _state.completeNavigation();
      LogService.error('[NAV_SERVICE] Navigation error: $e');
      _analytics.trackNavigationError(
        route,
        e.toString(),
        stackTrace: stackTrace.toString(),
        metadata: arguments,
      );
      rethrow;
    }
  }

  /// Queue deep link for processing after app is ready
  void queueDeepLink(Uri uri) {
    _pendingDeepLinks.add(uri);
    _analytics.trackDeepLinkQueued(
      uri.path,
      metadata: {
        'query_params': uri.queryParameters,
        'queue_size': _pendingDeepLinks.length,
      },
    );
    LogService.debug('📥 [NAV_SERVICE] Deep link queued: ${uri.path}');
  }

  /// Store pending tutor deep link for navigation after authentication
  /// This allows unauthenticated users to sign up and then navigate to the tutor profile
  static Future<void> storePendingTutorLink(String tutorId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('pending_tutor_deep_link', tutorId);
      LogService.debug('📥 [NAV_SERVICE] Pending tutor link stored: $tutorId');
    } catch (e) {
      LogService.error('Error storing pending tutor link: $e');
    }
  }

  /// Get and clear pending tutor deep link
  static Future<String?> getAndClearPendingTutorLink() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final tutorId = prefs.getString('pending_tutor_deep_link');
      if (tutorId != null) {
        await prefs.remove('pending_tutor_deep_link');
        LogService.debug(
          '📤 [NAV_SERVICE] Pending tutor link retrieved and cleared: $tutorId',
        );
      }
      return tutorId;
    } catch (e) {
      LogService.error('Error getting pending tutor link: $e');
      return null;
    }
  }

  /// Check if there's a pending tutor link
  static Future<bool> hasPendingTutorLink() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.containsKey('pending_tutor_deep_link');
    } catch (e) {
      LogService.error('Error checking pending tutor link: $e');
      return false;
    }
  }

  /// Process all pending deep links
  Future<void> processPendingDeepLinks() async {
    if (!isReady) {
      LogService.warning(
        '[NAV_SERVICE] Navigation not ready, cannot process deep links',
      );
      return;
    }

    if (_pendingDeepLinks.isEmpty) {
      return;
    }

    LogService.debug(
      '📤 [NAV_SERVICE] Processing ${_pendingDeepLinks.length} pending deep links',
    );

    // Process in order, but only the last one if multiple
    final lastLink = _pendingDeepLinks.last;
    _pendingDeepLinks.clear();

    final path = lastLink.path;
    final queryParams = lastLink.queryParameters;

    // Convert query params to arguments
    final arguments = <String, dynamic>{};
    queryParams.forEach((key, value) {
      arguments[key] = value;
    });

    // Navigate to deep link route
    _analytics.trackDeepLinkProcessed(
      path,
      metadata: {
        'query_params': queryParams,
        'queue_size_before': _pendingDeepLinks.length,
      },
    );
    await navigateToRoute(
      path,
      arguments: arguments.isEmpty ? null : arguments,
    );
  }

  /// Navigate to dashboard based on user role
  Future<void> navigateToDashboard({bool clearStack = true}) async {
    final userRole = await AuthService.getUserRole();
    if (userRole == null) {
      await navigateToRoute('/auth-method-selection', clearStack: clearStack);
      return;
    }

    final route = _getDashboardRoute(userRole).route;
    await navigateToRoute(route, clearStack: clearStack);
  }

  /// Navigate back
  void navigateBack() {
    final context = this.context;
    if (context != null && Navigator.of(context).canPop()) {
      final fromRoute = _state.currentRoute;
      Navigator.of(context).pop();
      final toRoute = _state.getLastRoute() ?? '/';
      _state.setCurrentRoute(toRoute);
      _analytics.trackBackNavigation(fromRoute ?? '/', toRoute);
    }
  }

  /// Check if can navigate back
  bool canNavigateBack() {
    final context = this.context;
    return context != null && Navigator.of(context).canPop();
  }

  /// Get navigation analytics
  NavigationAnalytics get analytics => _analytics;
}

/// Navigation result containing route and arguments
class NavigationResult {
  final String route;
  final Map<String, dynamic>? arguments;

  NavigationResult(this.route, {this.arguments});
}
