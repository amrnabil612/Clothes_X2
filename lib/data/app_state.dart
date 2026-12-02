import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/api/api_client.dart';
import '../core/api/smartwardrobe_api.dart';
import 'assets.dart';
import 'backend_status.dart';
import 'controllers/account_controller.dart';
import 'controllers/discover_controller.dart';
import 'controllers/insights_controller.dart';
import 'controllers/outfits_controller.dart';
import 'controllers/planner_controller.dart';
import 'controllers/shop_controller.dart';
import 'controllers/stylist_controller.dart';
import 'controllers/wardrobe_controller.dart';
import 'models.dart';

/// Outcome of [AppState.createOutfit].
enum SaveOutfitResult {
  /// A new outfit was persisted and [AppState.savedOutfits] refreshed.
  saved,

  /// An identical outfit was already saved; nothing was posted.
  duplicate,

  /// The backend rejected the save or was unreachable.
  failed,
}

/// Central data store: every screen reads backend data through here and
/// falls back to [MockData] when the backend is unreachable (offline demo).
///
/// Usage: `AppState.instance.loadWardrobe()` then
/// `ListenableBuilder(listenable: AppState.instance, builder: …)`.
class AppState extends ChangeNotifier {
  AppState._() {
    _status = BackendStatus();
    final client = ApiClient();
    api = SmartWardrobeApi(client);
    _account = AccountController(client: client, api: api, status: _status);
    _wardrobe = WardrobeController(api: api, status: _status);
    _outfits = OutfitsController(api: api, status: _status);
    _planner = PlannerController(api: api, status: _status);
    _shop = ShopController(api: api, status: _status);
    _stylist = StylistController(api: api, status: _status);
    _discover = DiscoverController(api: api, status: _status);
    _insights = InsightsController(api: api, status: _status);

    _account.onSessionCleared = _resetUserScopedState;

    for (final listenable in <ChangeNotifier>[
      _status,
      _account,
      _wardrobe,
      _outfits,
      _planner,
      _shop,
      _stylist,
      _discover,
      _insights,
    ]) {
      listenable.addListener(notifyListeners);
    }
  }

  static final AppState instance = AppState._();

  final ApiClient _client = ApiClient();

  /// The real backend client. Lazy so an injected [apiOverride] is used
  /// instead when one is set (tests).
  late final SmartWardrobeApi _defaultApi = SmartWardrobeApi(_client);

  /// Test-only replacement for [api]. Production code never sets this; a test
  /// assigns it before driving a flow and clears it in `tearDown`.
  @visibleForTesting
  SmartWardrobeApi? apiOverride;

  /// The backend API for the current process (real, unless overridden).
  SmartWardrobeApi get api => apiOverride ?? _defaultApi;

  /// True once a backend call has succeeded at least once.
  bool backendOnline = false;
  bool wardrobeLoading = false;
  String? lastError;

  List<ClothingItem> wardrobe = [...MockData.wardrobe];
  List<String> wardrobeFilters = [...MockData.wardrobeFilters];

  /// The signed-in user's saved outfits (`GET /outfits`), in the order the
  /// backend returned them. Empty until the first successful response — never
  /// seeded from [MockData], so the Saved grid can only ever show real records
  /// rather than demo data presented as the user's own.
  List<Outfit> savedOutfits = const [];

  /// True while a [loadOutfits] request is in flight, so the Saved grid can
  /// show a loading state instead of flashing an empty one on a slow network.
  bool outfitsLoading = false;

  /// True once [loadOutfits] has settled at least once, successfully or not.
  ///
  /// Distinguishes "nothing requested yet" (first frame) from "the backend
  /// answered with an empty list", so the section shows a skeleton instead of
  /// briefly flashing an empty state.
  bool outfitsSettled = false;

  /// Failure message of the last [loadOutfits] request, surfaced so the Saved
  /// grid can offer a retry instead of silently keeping stale or demo data.
  String? outfitsError;

  Outfit todayOutfit = MockData.todaySelection;
  Map<String, dynamic>? weather;

  // ------------------------------------------------------ outfit ratings (§8.5)
  //
  // The user's 1–5 star opinion of an outfit, persisted server-side so it
  // survives a reopen. Saving a rating also teaches the backend's StyleMemory
  // (with replace semantics), so the next recommendation reflects it. Keyed by
  // outfit id; an outfit with no entry has not been rated yet.
  final Map<String, int> outfitRatings = {};

  /// Ids with a rating save in flight, so a double tap cannot duplicate it.
  final Set<String> _ratingInFlight = {};

  /// The just-tapped value being shown while its save is in flight, keyed by
  /// outfit id. Lets the control read as selected immediately and fall back to
  /// the last saved value if the request fails.
  final Map<String, int> _ratingPending = {};

  // ------------------------------------------------- home recommendations
  //
  // Everything below is owned by `GET /outfits/recommended` (§8.5) and ranked
  // by the backend's recommendation engine. Home renders it as-is: no ranking,
  // filtering, scoring or weather logic lives on this side.

  /// The ranked outfits from `GET /outfits/recommended`, stored in exactly the
  /// order the backend returned them. Empty until the first successful
  /// response — never seeded from [MockData], so the Home recommendation rail
  /// can only ever show outfits the engine actually produced.
  List<Outfit> recommendedOutfits = const [];

  /// True while the Home recommendation request is in flight. Doubles as the
  /// in-flight guard: [loadToday] refuses to start a second request while one
  /// is running, so tab rebuilds and double taps cannot duplicate it.
  bool recommendationsLoading = false;

  /// True once [loadToday] has settled at least once, successfully or not.
  ///
  /// Distinguishes "nothing has been requested yet" (first frame) from "the
  /// backend answered with an empty list", so the section shows a skeleton
  /// instead of flashing an empty state.
  bool recommendationsSettled = false;

  /// Failure message of the Home recommendation request, surfaced so Home can
  /// offer a retry instead of silently keeping stale or demo data on screen.
  String? recommendationsError;

  /// How many outfits Home requests in one call: the first one powers
  /// "Today's AI Selection", the whole list powers the recommendation rail.
  static const int _homeRecommendationCount = 4;

  // Public getters for dependency injection in screens
  AccountController get accountController => _account;
  WardrobeController get wardrobeController => _wardrobe;
  OutfitsController get outfitsController => _outfits;
  PlannerController get plannerController => _planner;
  ShopController get shopController => _shop;
  StylistController get stylistController => _stylist;
  DiscoverController get discoverController => _discover;
  InsightsController get insightsController => _insights;
  BackendStatus get backendStatus => _status;

  /// Defer notifications that happen during build.
  ///
  /// Screens call `load*()` from `initState`, which runs while the framework is
  /// building. A synchronous [notifyListeners] would throw
  /// "setState() called during build"; deferring to the next frame keeps the
  /// same listener contract without masking the call site.
  @override
  void notifyListeners() {
    final phase = SchedulerBinding.instance.schedulerPhase;
    final building = phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks;
    if (!building) {
      super.notifyListeners();
      return;
    }
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (hasListeners) super.notifyListeners();
    });
  }

  // ------------------------------------------------------- shopping (§8.7)
  List<ShoppingPick> shopPicks = [...MockData.shoppingPicks];

  Future<void> loadShop() async {
    try {
      final res = await api.shopRecommended();
      final picks = (res['picks'] as List?) ?? [];
      if (picks.isNotEmpty) {
        shopPicks = [
          for (final j in picks)
            ShoppingPick(
              name: '${(j as Map)['name'] ?? ''}',
              price: '${(j)['price'] ?? ''}',
              image: '${(j)['image'] ?? 'assets/images/item_tee_white.jpg'}',
              reason: '${(j)['reason'] ?? ''}',
            ),
        ];
        notifyListeners();
      }
      _markOnline();
    } catch (e) {
      _markOffline(e);
    }
  }

  void _markOnline() {
    if (!backendOnline) {
      backendOnline = true;
      notifyListeners();
    }
  }

  void _markOffline(Object e) {
    lastError = e.toString();
    if (backendOnline) {
      backendOnline = false;
      notifyListeners();
    }
  }

  // ------------------------------------------------------------ auth (§8.1)
  //
  // The bearer token lives on [ApiClient] in memory, and is mirrored into
  // SharedPreferences so a cold start can restore the session. Only the token
  // is cached — every profile field is read from the backend on demand, so a
  // stale cache can never be mistaken for real data.

  static const String _tokenKey = 'sw.authToken';

  SharedPreferences? _prefs;

  /// True once the stored session has been checked (or confirmed absent) on
  /// startup. The splash screen waits for this before routing.
  bool authChecked = false;

  /// True while a session restore is in flight.
  bool authRestoring = false;

  /// The signed-in user, or null when signed out. Mirrors the backend
  /// `/users/me` payload; never a locally invented object.
  UserProfile? _profile;
  UserProfile? get profile => _profile;

  bool get isAuthenticated => _profile != null;

  /// Profile fetch state, used by the Profile screen for its loading and error
  /// states. [profileError] is only ever set from a real API failure.
  bool profileLoading = false;
  String? profileError;

  /// True once a `loadProfile` attempt has settled, successfully or not.
  ///
  /// Distinguishes "the request failed" from "nothing has been requested yet",
  /// so the very first frame renders the skeleton instead of an error card.
  bool profileSettled = false;

  /// True while a profile picture is being uploaded, so the avatar can show a
  /// spinner and the UI cannot claim a save that has not been confirmed.
  bool avatarUploading = false;

  /// Restores a stored token on startup and validates it against
  /// `GET /users/me`. A rejected token is discarded so the app falls back to
  /// the login screen rather than showing a broken profile.
  Future<bool> restoreSession() async {
    _prefs ??= await SharedPreferences.getInstance();
    authRestoring = true;
    notifyListeners();
    try {
      final token = _prefs?.getString(_tokenKey);
      if (token == null || token.isEmpty) {
        _profile = null;
        _client.clearToken();
        return false;
      }
      _client.setToken(token);
      final user = await api.currentUser();
      _profile = UserProfile.fromJson(user);
      _markOnline();
      return true;
    } on ApiException catch (e) {
      // 401/403 means the server dropped the session (logged out elsewhere,
      // or the session was invalidated). Anything else is a network problem:
      // keep the token so the next launch can retry.
      if (e.status == 401 || e.status == 403) {
        _profile = null;
        _client.clearToken();
        await _prefs?.remove(_tokenKey);
      }
      _markOffline(e);
      return false;
    } finally {
      authRestoring = false;
      authChecked = true;
      notifyListeners();
    }
  }

  Future<void> _persistToken(String token) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs?.setString(_tokenKey, token);
  }

  Future<bool> login(String email, String password) async {
    try {
      final res = await api.login(email, password);
      final user = res['user'];
      if (user is Map) _profile = UserProfile.fromJson(user.cast<String, dynamic>());
      await _persistToken('${res['accessToken'] ?? ''}');
      _markOnline();
      notifyListeners();
      return true;
    } catch (e) {
      _markOffline(e);
      return false;
    }
  }

  Future<bool> register(String name, String email, String password) async {
    try {
      final res = await api.register(name, email, password);
      final user = res['user'];
      if (user is Map) _profile = UserProfile.fromJson(user.cast<String, dynamic>());
      await _persistToken('${res['accessToken'] ?? ''}');
      _markOnline();
      notifyListeners();
      return true;
    } catch (e) {
      _markOffline(e);
      return false;
    }
  }

  /// Clears the session locally and server-side, then drops every user-scoped
  /// cache so nothing from the previous account can leak into the next one.
  Future<void> logout() async {
    try {
      await api.logout();
    } catch (_) {
      // Even if the revoke call fails the local session must still be dropped,
      // otherwise the user is stuck in an authenticated shell.
    }
    _client.clearToken();
    await _prefs?.remove(_tokenKey);
    _profile = null;
    profileError = null;
    profileLoading = false;
    profileSettled = false;
    avatarUploading = false;
    _resetUserScopedState();
    notifyListeners();
  }

  /// Everything cached per user. Cleared on logout so the next account never
  /// sees the previous account's wardrobe, outfits or learned style.
  void _resetUserScopedState() {
    wardrobe = [...MockData.wardrobe];
    savedOutfits = const [];
    outfitsLoading = false;
    outfitsSettled = false;
    outfitsError = null;
    todayOutfit = MockData.todaySelection;
    weather = null;
    recommendedOutfits = const [];
    recommendationsLoading = false;
    recommendationsSettled = false;
    recommendationsError = null;
    outfitRatings.clear();
    _ratingInFlight.clear();
    _ratingPending.clear();
    shopPicks = [...MockData.shoppingPicks];
    styleDnaSummary = null;
    styleDnaConfidence = 0;
    _conversationId = null;
    _chatHistory.clear();
    resetConversation();
  }

  // ------------------------------------------------------- profile (§8.2)

  /// Fetches the authenticated profile from the backend. Never falls back to
  /// mock data: on failure the error is surfaced so the UI can show a retry.
  Future<bool> loadProfile() async {
    if (_profile == null && !_client.hasToken) {
      profileError = 'You are not signed in.';
      profileSettled = true;
      notifyListeners();
      return false;
    }
    profileLoading = true;
    profileError = null;
    notifyListeners();
    try {
      final user = await api.currentUser();
      _profile = UserProfile.fromJson(user);
      _markOnline();
      profileLoading = false;
      profileSettled = true;
      notifyListeners();
      return true;
    } on ApiException catch (e) {
      profileLoading = false;
      profileSettled = true;
      profileError = e.status == 401 || e.status == 403
          ? 'Your session has expired. Please sign in again.'
          : e.message;
      if (e.status == 401 || e.status == 403) {
        _profile = null;
        _client.clearToken();
        unawaited(_prefs?.remove(_tokenKey));
      }
      notifyListeners();
      return false;
    } catch (e) {
      profileLoading = false;
      profileSettled = true;
      profileError = e.toString();
      notifyListeners();
      return false;
    }
  }

  /// Saves the style profile to the backend and adopts the values it echoes
  /// back, so the UI can only ever display what the database actually stored.
  /// Returns the saved profile, or null when the save failed — callers must
  /// treat null as "nothing was saved".
  Future<UserProfile?> saveStyleProfile(UserProfile draft) async {
    try {
      final saved = await api.updateStyleProfile(draft.toStyleProfileJson());
      // Re-read the whole user so name/email/createdAt stay authoritative and
      // the saved style fields come from the server, not from the draft.
      final user = await api.currentUser();
      _profile = UserProfile.fromJson({
        ...user,
        'styleProfile': {
          ...(user['styleProfile'] as Map? ?? const {}),
          ...saved,
        },
      });
      _markOnline();
      notifyListeners();
      return _profile;
    } on ApiException catch (e) {
      if (e.status == 401 || e.status == 403) {
        _profile = null;
        _client.clearToken();
        unawaited(_prefs?.remove(_tokenKey));
      }
      _markOffline(e);
      return null;
    }
  }

  /// Updates the account name through `PATCH /users/me`. Email is not
  /// editable here — changing it needs a verification flow that does not
  /// exist yet.
  Future<UserProfile?> updateName(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    try {
      final user = await api.updateMe({'name': trimmed});
      _profile = _profile == null
          ? UserProfile.fromJson(user)
          : _profile!.copyWith(
              name: '${user['name'] ?? trimmed}',
              avatarUrl: '${user['avatarUrl'] ?? ''}'.isEmpty
                  ? null
                  : '${user['avatarUrl']}',
            );
      _markOnline();
      notifyListeners();
      return _profile;
    } on ApiException catch (e) {
      _markOffline(e);
      return null;
    }
  }

  /// Uploads a new profile picture and adopts the URL the backend stored.
  ///
  /// Returns the refreshed profile on success, or null on failure — the caller
  /// must not treat a null result as a saved image. The local profile is only
  /// replaced with the server's response, so what the UI shows is what was
  /// actually persisted, and a 401 mid-upload clears the session rather than
  /// leaving a local-only image behind.
  Future<UserProfile?> uploadAvatar({
    required String filename,
    required List<int> bytes,
    required String mimeType,
  }) async {
    avatarUploading = true;
    notifyListeners();
    try {
      final user = await api.uploadAvatar(
        filename: filename,
        bytes: bytes,
        mimeType: mimeType,
      );
      _profile = UserProfile.fromJson(user);
      _markOnline();
      avatarUploading = false;
      notifyListeners();
      return _profile;
    } on ApiException catch (e) {
      avatarUploading = false;
      if (e.status == 401 || e.status == 403) {
        _profile = null;
        _client.clearToken();
        unawaited(_prefs?.remove(_tokenKey));
      }
      _markOffline(e);
      notifyListeners();
      return null;
    } catch (e) {
      avatarUploading = false;
      _markOffline(e);
      notifyListeners();
      return null;
    }
  }
  // ------------------------------------------------------- wardrobe (§8.3)
  Future<void> loadWardrobe({String search = '', String category = 'All'}) async {
    wardrobeLoading = true;
    notifyListeners();
    try {
      final res = await api.wardrobeItems(search: search, category: category);
      wardrobe = [
        for (final j in (res['items'] as List))
          ClothingItem.fromJson(Map<String, dynamic>.from(j as Map)),
      ];
      final cats = (res['categories'] as List?)?.map((c) => '$c').toList();
      if (cats != null && cats.isNotEmpty) wardrobeFilters = cats;
      _markOnline();
    } catch (e) {
      _markOffline(e);
      // Offline: filter the bundled data locally so search still works.
      final q = search.trim().toLowerCase();
      wardrobe = MockData.wardrobe.where((item) {
        final matchesFilter = category == 'All' || item.category == category;
        final matchesQuery = q.isEmpty ||
            item.name.toLowerCase().contains(q) ||
            item.color.toLowerCase().contains(q) ||
            item.style.toLowerCase().contains(q);
        return matchesFilter && matchesQuery;
      }).toList();
    } finally {
      wardrobeLoading = false;
      notifyListeners();
    }
  }

  /// Stages one picked photo: uploads bytes, then runs vision analysis on
  /// the stored pixels. Returns the public URL + analysis + source.
  /// Used by Add Clothes so tags are real before the user hits Save.
  Future<({String url, Map<String, dynamic> analysis, String source})>
      stagePhoto({
    required String filename,
    required List<int> bytes,
    required String mimeType,
  }) async {
    final stored = await api.uploadWardrobePhotos(
      [(filename: filename, bytes: bytes, mimeType: mimeType)],
    );
    final url = '${stored.first['url'] ?? ''}';
    try {
      final res = await api.analyzePhoto(imageUrl: url, filename: filename);
      return (
        url: url,
        analysis: Map<String, dynamic>.from(
          (res['analysis'] as Map?) ?? const {},
        ),
        source: '${res['source'] ?? 'heuristic'}',
      );
    } on ApiException catch (e) {
      if (e.status != null) {
        // The backend looked at the pixels and answered with an error status.
        // A rejection (422) or a server failure must never be wrapped in
        // default garment tags — the Add Clothes screen surfaces it instead.
        if (e.status == 422) {
          throw ApiException(_notClothingMessage, status: 422);
        }
        rethrow;
      }
      // Unreachable backend → documented offline heuristics.
      return (url: url, analysis: <String, dynamic>{}, source: 'heuristic');
    } catch (_) {
      return (url: url, analysis: <String, dynamic>{}, source: 'heuristic');
    }
  }

  /// Saves one garment with explicit attributes (Add Clothes confirmation).
  Future<ClothingItem> addItem(Map<String, dynamic> item) async {
    final res = await api.createWardrobeItem(item);
    final created = ClothingItem.fromJson(
      Map<String, dynamic>.from((res['item'] as Map?) ?? res),
    );
    _markOnline();
    await loadWardrobe();
    return created;
  }

  /// Real photo import: uploads bytes (§8.3), runs vision analysis on the
  /// actual pixels (§8.4), then saves each garment. Reports progress as
  /// (done, total, stage) where stage is 'upload', 'analyze' or 'save'.
  /// Throws [ApiException] when the backend is unreachable — no demo data.
  Future<List<ClothingItem>> importPhotos(
    List<({String filename, List<int> bytes, String mimeType})> photos, {
    void Function(int done, int total, String stage)? onProgress,
  }) async {
    final total = photos.length;
    onProgress?.call(0, total, 'upload');
    final stored = await api.uploadWardrobePhotos(photos);
    final created = <ClothingItem>[];
    for (var i = 0; i < stored.length; i++) {
      final file = stored[i];
      final url = '${file['url'] ?? ''}';
      final filename = '${file['filename'] ?? photos[i].filename}';
      onProgress?.call(i, total, 'analyze');
      Map<String, dynamic> a = const {};
      String source = 'heuristic';
      try {
        final res = await api.analyzePhoto(
          imageUrl: url,
          filename: filename,
        );
        a = (res['analysis'] as Map?)?.cast<String, dynamic>() ?? {};
        source = '${res['source'] ?? 'heuristic'}';
      } on ApiException catch (e) {
        if (e.status == 422) {
          throw ApiException(_notClothingMessage, status: 422);
        }
        if (e.status != null) rethrow;
        // Unreachable backend → keep filename heuristics below.
      } catch (_) {
        // Analyze must never block saving: fall back to filename heuristics.
      }
      onProgress?.call(i, total, 'save');
      final itemRes = await api.createWardrobeItem({
        'name': '${a['suggestedName'] ?? filename.split('.').first}',
        'image': url,
        'category': '${a['category'] ?? 'Tops'}',
        'color': '${a['color'] ?? 'White'}',
        'style': '${a['style'] ?? 'Casual'}',
        'material': '${a['material'] ?? 'Cotton'}',
        'season': '${a['season'] ?? 'All Season'}',
        'formality': '${a['formality'] ?? 'Casual'}',
        'pattern': '${a['pattern'] ?? 'Plain'}',
        'analysisSource': source,
      });
      created.add(
        ClothingItem.fromJson(
          Map<String, dynamic>.from(
            (itemRes['item'] as Map?) ?? itemRes,
          ),
        ),
      );
      onProgress?.call(i + 1, total, 'save');
    }
    _markOnline();
    await loadWardrobe();
    return created;
  }

  /// Shown when the clothing gate rejects a photo with HTTP 422 so a bottle,
  /// chair or other object is never staged as a default-tagged garment.
  static const _notClothingMessage =
      "This photo doesn't look like clothing. Tap it to retry with a garment photo.";

  /// Runs AI analysis (§8.4) then saves the garment (§8.3).
  Future<ClothingItem?> analyzeAndAdd({
    required String name,
    String filename = 'upload.jpg',
    String image = Img.teeWhite,
  }) =>
      _wardrobe.analyzeAndAdd(
        name: name,
        filename: filename,
        image: image,
      );
  Future<bool> updateItem(String id, Map<String, dynamic> patch) =>
      _wardrobe.update(id, patch);
  Future<bool> deleteItem(String id) => _wardrobe.delete(id);
  Future<bool> logWear(ClothingItem item) => _wardrobe.logWear(item);

  // -------------------------------------------------------- outfits (§8.5)
  /// Refreshes [savedOutfits] from `GET /outfits/saved`.
  ///
  /// On success the list is replaced with exactly what the backend returned —
  /// including an empty list, which clears stale entries so a collection the
  /// backend no longer has is not still shown as the user's saved outfits. On
  /// failure the previous list is kept and [outfitsError] is set, so callers
  /// can tell "the server has nothing" from "we could not ask".
  ///
  /// [outfitsLoading] is true for the duration and [outfitsSettled] is set once
  /// the request finishes, whichever way it goes, so the Saved grid can show a
  /// loading state then an empty/error state without guessing.
  Future<bool> loadOutfits() async {
    outfitsLoading = true;
    outfitsError = null;
    notifyListeners();
    try {
      final res = await api.outfits();
      savedOutfits = [
        for (final j in res)
          Outfit.fromJson(Map<String, dynamic>.from(j as Map)),
      ];
      _markOnline();
      return true;
    } catch (e) {
      outfitsError = e is ApiException ? e.message : e.toString();
      _markOffline(e);
      return false;
    } finally {
      outfitsLoading = false;
      outfitsSettled = true;
      notifyListeners();
    }
  }

  /// Identity used to collapse repeated saves: two outfits are "the same save"
  /// when they share a trimmed [Outfit.name], a case-insensitive trimmed
  /// [Outfit.occasion] and the exact same ordered [Outfit.itemIds].
  ///
  /// The rule is deliberately strict (all three fields, order-sensitive) so it
  /// can only ever under-merge: two genuinely different outfits are never
  /// collapsed into one.
  @visibleForTesting
  static bool sameOutfit(Outfit a, Outfit b) {
    if (a.name.trim() != b.name.trim()) return false;
    if (a.occasion.trim().toLowerCase() != b.occasion.trim().toLowerCase()) {
      return false;
    }
    final x = a.itemIds ?? const <String>[];
    final y = b.itemIds ?? const <String>[];
    if (x.length != y.length) return false;
    for (var i = 0; i < x.length; i++) {
      if (x[i] != y[i]) return false;
    }
    return true;
  }

  /// Saves a user-created outfit (§8.5 `POST /outfits`) and refreshes
  /// [savedOutfits] so the new outfit shows up in the Saved grid without
  /// leaving the screen.
  ///
  /// Only explicitly saved outfits land here — AI recommendations stay in
  /// [recommendedOutfits] until the user presses Save.
  ///
  /// When saving a recommendation, [compatibilityScore], [breakdown] and
  /// [explanation] carry the values the user was shown so the saved record
  /// keeps the same score and copy rather than the backend re-deriving a
  /// different one, and [sourceOutfitId] lets the backend transfer the user's
  /// existing rating onto the new record. A manual outfit passes none of these
  /// and the backend scores the actual selected pieces.
  ///
  /// Repeated saves of the exact same outfit are collapsed: the current list
  /// is refreshed first, and when [sameOutfit] matches an existing entry the
  /// POST is skipped and [SaveOutfitResult.duplicate] is returned, so a double
  /// tap (or re-saving a look already in the grid) cannot mint a second
  /// identical record. Any failure returns [SaveOutfitResult.failed], with the
  /// real API message in [lastError].
  Future<SaveOutfitResult> createOutfit({
    required String name,
    required List<String> itemIds,
    String occasion = 'Casual',
    int? compatibilityScore,
    List<Map<String, dynamic>>? breakdown,
    String? explanation,
    String? sourceOutfitId,
  }) async {
    if (name.trim().isEmpty || itemIds.isEmpty) {
      lastError = 'An outfit needs a name and at least one item.';
      return SaveOutfitResult.failed;
    }
    final candidate = Outfit(
      id: '',
      name: name,
      image: '',
      occasion: occasion,
      match: 0,
      pieces: const <String>[],
      itemIds: itemIds,
    );
    // Refresh against the server before deciding, so the duplicate check does
    // not trust a stale cache. When the refresh fails we cannot prove the look
    // is missing, so we fall through to the POST (which also fails offline).
    final loaded = await loadOutfits();
    if (loaded && savedOutfits.any((o) => sameOutfit(o, candidate))) {
      return SaveOutfitResult.duplicate;
    }
    try {
      await api.createOutfit(
        name,
        itemIds,
        occasion: occasion,
        compatibilityScore: compatibilityScore,
        breakdown: breakdown,
        explanation: explanation,
        sourceOutfitId: sourceOutfitId,
      );
      _markOnline();
      await loadOutfits();
      return SaveOutfitResult.saved;
    } catch (e) {
      _markOffline(e);
      return SaveOutfitResult.failed;
    }
  }

  /// Un-saves [outfit] for the signed-in user (`DELETE /outfits/:id/save`).
  ///
  /// Safe by design: the backend removes only the saved relationship, so the
  /// outfit record, its rating and its feedback all survive — the look can be
  /// re-saved later. [savedOutfits] is mutated only after the server confirms;
  /// on failure the list is left untouched and [lastError] carries the reason,
  /// so the UI can never claim a removal that did not happen.
  Future<bool> unsaveOutfit(Outfit outfit) async {
    if (outfit.id.isEmpty) return false;
    try {
      await api.unsaveOutfit(outfit.id);
      _markOnline();
      savedOutfits = [
        for (final o in savedOutfits)
          if (o.id != outfit.id) o,
      ];
      notifyListeners();
      return true;
    } catch (e) {
      _markOffline(e);
      return false;
    }
  }

  /// Saves an existing outfit record for the signed-in user
  /// (`POST /outfits/:id/save`).
  ///
  /// Complements [createOutfit]: that one persists a brand-new record, while
  /// this re-establishes a saved relationship to a record that already exists
  /// (for example after an unsave). The local grid is updated only once the
  /// server confirms, mirroring [unsaveOutfit].
  Future<bool> saveOutfit(Outfit outfit) async {
    if (outfit.id.isEmpty) return false;
    try {
      await api.saveOutfit(outfit.id);
      _markOnline();
      if (!savedOutfits.any((o) => o.id == outfit.id)) {
        savedOutfits = [outfit, ...savedOutfits];
      }
      notifyListeners();
      return true;
    } catch (e) {
      _markOffline(e);
      return false;
    }
  }

  /// Today's pick, the Home recommendation rail and live weather
  /// (§8.5 `GET /outfits/recommended` + `GET /weather/current`).
  ///
  /// A single request feeds the whole Home screen: the weather is read first
  /// so the recommendation call carries the real `tempC` the endpoint expects,
  /// then the ranked list arrives from one `GET /outfits/recommended` — the
  /// backend engine owns the order, so [recommendedOutfits] is stored exactly
  /// as returned and [todayOutfit] is simply its first entry.
  ///
  /// Never called concurrently: while [recommendationsLoading] is true a
  /// second call returns immediately, so a rebuild can only ever be the one
  /// request this method already runs.
  Future<void> loadToday({String occasion = 'casual'}) async {
    if (recommendationsLoading) return;
    recommendationsLoading = true;
    recommendationsError = null;
    notifyListeners();

    // Weather is context, not a dependency: if it fails the recommendation
    // request below still runs and the endpoint falls back to its own default
    // temperature, rather than Home losing its outfits to a weather hiccup.
    try {
      final res = await api.weather();
      // `GET /weather/current` answers `{ weather: {...} }`; the screen and the
      // temperature below both want the inner object (summary, tempC, ...).
      final inner = res['weather'];
      weather = inner is Map ? Map<String, dynamic>.from(inner) : res;
      _markOnline();
    } catch (e) {
      _markOffline(e);
    }

    try {
      final outfits = await api.recommendedOutfits(
        occasion: occasion,
        tempC: ((weather?['tempC'] as num?)?.toDouble()) ?? 24,
        count: _homeRecommendationCount,
      );
      recommendedOutfits = [
        for (final j in outfits)
          Outfit.fromJson(Map<String, dynamic>.from(j as Map)),
      ];
      if (recommendedOutfits.isNotEmpty) {
        todayOutfit = recommendedOutfits.first;
      }
      _markOnline();
    } catch (e) {
      // Keep whatever real outfits are already on screen; only report the
      // failure so Home can offer a retry.
      recommendationsError = e is ApiException ? e.message : e.toString();
      _markOffline(e);
    } finally {
      recommendationsLoading = false;
      recommendationsSettled = true;
      notifyListeners();
    }
  }

  Future<Map<String, dynamic>?> compatibility(
    List<String> itemIds, {
    String occasion = 'casual',
  }) async {
    try {
      final res = await api.compatibility(itemIds, occasion: occasion);
      _markOnline();
      return res;
    } catch (e) {
      _markOffline(e);
      return null;
    }
  }

  Future<bool> toggleFavorite(Outfit outfit) async {
    try {
      await api.toggleFavorite(outfit.id);
      _markOnline();
      await loadOutfits();
      return true;
    } catch (e) {
      _markOffline(e);
      return false;
    }
  }

  /// The saved rating for [outfitId], or null when it has not been rated.
  int? ratingFor(String outfitId) => outfitRatings[outfitId];

  /// True while a rating save for [outfitId] is in flight, so the UI can
  /// disable the control while the request is outstanding.
  bool ratingSaving(String outfitId) => _ratingInFlight.contains(outfitId);

  /// The just-tapped value shown for [outfitId] while its save is in flight, or
  /// null when no save is running. The control falls back to [ratingFor].
  int? ratingPending(String outfitId) => _ratingPending[outfitId];

  /// Loads the signed-in user's rating for [outfitId] (§8.5), so a reopened
  /// outfit shows the value that was saved. A null answer means "not rated";
  /// a failure is swallowed (the control simply shows no selection).
  Future<void> loadOutfitRating(String outfitId) async {
    if (outfitId.isEmpty) return;
    try {
      final value = await api.outfitRating(outfitId);
      if (value == null) {
        outfitRatings.remove(outfitId);
      } else {
        outfitRatings[outfitId] = value;
      }
      _markOnline();
      notifyListeners();
    } catch (e) {
      _markOffline(e);
    }
  }

  /// Saves a 1–5 star rating for [outfitId] (§8.5) and updates local state.
  ///
  /// Returns null on success, or a human-readable message on failure so the
  /// caller can report the real cause instead of a generic one. The tapped
  /// value is shown immediately via [ratingPending] and reverts to the last
  /// saved value when the request fails. A duplicate tap while a save is in
  /// flight is ignored, so concurrent requests cannot race.
  Future<String?> submitRating(String outfitId, int rating) async {
    if (outfitId.isEmpty || rating < 1 || rating > 5) {
      return 'Pick a rating from 1 to 5.';
    }
    if (_ratingInFlight.contains(outfitId)) return null;
    _ratingInFlight.add(outfitId);
    _ratingPending[outfitId] = rating;
    notifyListeners();
    try {
      final saved = await api.rateOutfit(outfitId, rating);
      outfitRatings[outfitId] = saved;
      _markOnline();
      return null;
    } catch (e) {
      _markOffline(e);
      return e is ApiException ? e.message : (lastError ?? 'Unknown error');
    } finally {
      _ratingPending.remove(outfitId);
      _ratingInFlight.remove(outfitId);
      notifyListeners();
    }
  }

  // ------------------------------------------------------- stylist (§8.4)
  //
  // The conversation is stateful: [askStylist] tracks a [conversationId] and
  // the turns already sent, so the backend can recall context even if the
  // client forgets to pass history.

  /// Stable id for the current conversation. Sent as `conversationId` so the
  /// server can recall previous turns for this thread.
  String? _conversationId;

  /// Turns already exchanged, oldest first, in the shape `llm.js` expects.
  final List<Map<String, dynamic>> _chatHistory = [];

  String? get conversationId => _conversationId;

  /// Human-readable one-liner of what the stylist has learned, from
  /// `GET /ai/style-dna`. Null until [loadStyleDna] succeeds.
  String? styleDnaSummary;
  double styleDnaConfidence = 0;

  /// Start a fresh thread. Learned taste is kept server-side; only the
  /// conversation is reset.
  void resetConversation() {
    _conversationId = 'c${DateTime.now().millisecondsSinceEpoch}';
    _chatHistory.clear();
  }

  /// Turns to send as `history`, capped to the last [limit] pairs so long
  /// chats do not blow the context window.
  List<Map<String, dynamic>> chatHistory({int limit = 12}) {
    if (_chatHistory.length <= limit) {
      return [for (final t in _chatHistory) Map<String, dynamic>.from(t)];
    }
    return [
      for (final t in _chatHistory.sublist(_chatHistory.length - limit))
        Map<String, dynamic>.from(t),
    ];
  }

  Future<({String text, Outfit? outfit})> askStylist(
    String message, {
    bool useHistory = true,
  }) async {
    try {
      final res = await api.chat(
        message,
        history: useHistory ? chatHistory() : const [],
        conversationId: _conversationId,
      );
      final text = '${res['reply'] ?? ''}';
      final outfit = res['outfit'] is Map
          ? Outfit.fromJson(Map<String, dynamic>.from(res['outfit'] as Map))
          : null;
      _recordTurn(message, text);
      _applyMemory(res['memory']);
      _markOnline();
      return (text: text, outfit: outfit);
    } catch (e) {
      _markOffline(e);
      // Offline fallback mirrors the previous canned behaviour.
      final text = _offlineReply(message);
      _recordTurn(message, text);
      return (text: text, outfit: null);
    }
  }

  /// Streaming stylist turn (`POST /ai/chat/stream`).
  ///
  /// [onDelta] receives text fragments as they arrive. Returns the same shape
  /// as [askStylist] once the `done` event lands. Falls back to the rule
  /// engine through the same endpoint, and to the bundled mock replies if the
  /// backend cannot be reached at all.
  Future<({String text, Outfit? outfit, String source})> streamStylist(
    String message, {
    required void Function(String partial) onDelta,
  }) async {
    try {
      var text = '';
      Map<String, dynamic>? done;
      await for (final frame in api.chatStream(
        message,
        history: chatHistory(),
        conversationId: _conversationId,
      )) {
        switch (frame.event) {
          case 'delta':
            final delta = '${frame.data['delta'] ?? ''}';
            if (delta.isEmpty) break;
            text += delta;
            onDelta(text);
          case 'error':
            // Recoverable: the server still emits `done` with a rule reply.
            break;
          case 'done':
            done = frame.data;
        }
      }
      final payload = done ?? {'reply': text};
      final finalText = '${payload['reply'] ?? text}';
      final outfit = payload['outfit'] is Map
          ? Outfit.fromJson(Map<String, dynamic>.from(payload['outfit'] as Map))
          : null;
      if (finalText.isNotEmpty && finalText != text) onDelta(finalText);
      _recordTurn(message, finalText);
      _applyMemory(payload['memory']);
      _markOnline();
      return (
        text: finalText,
        outfit: outfit,
        source: '${payload['source'] ?? 'rules'}',
      );
    } catch (e) {
      _markOffline(e);
      final text = _offlineReply(message);
      _recordTurn(message, text);
      onDelta(text);
      return (text: text, outfit: null, source: 'offline');
    }
  }

  /// Match a photographed outfit against the wardrobe
  /// (`POST /ai/match-outfit`).
  Future<OutfitMatch?> matchOutfitPhoto({
    List<int>? bytes,
    String? dataUrl,
    String mimeType = 'image/jpeg',
    String filename = 'reference.jpg',
    String note = '',
  }) async {
    try {
      final res = await api.matchOutfit(
        imageBytes: bytes,
        dataUrl: dataUrl,
        mimeType: mimeType,
        filename: filename,
        note: note,
      );
      _markOnline();
      return OutfitMatch.fromJson(res);
    } catch (e) {
      _markOffline(e);
      return null;
    }
  }

  /// Re-dress an outfit for another context (`POST /ai/remix`).
  /// Returns null when the backend is unreachable.
  Future<Outfit?> remixOutfit(List<String> itemIds, String variant) async {
    if (itemIds.isEmpty) return null;
    try {
      final res = await api.remix(itemIds, variant);
      final outfit = res['outfit'];
      _markOnline();
      return outfit is Map
          ? Outfit.fromJson(Map<String, dynamic>.from(outfit))
          : null;
    } catch (e) {
      _markOffline(e);
      return null;
    }
  }

  /// Load the learned taste summary (`GET /ai/style-dna`).
  Future<void> loadStyleDna() async {
    try {
      final res = await api.styleDna();
      final dna = res['digest'];
      _markOnline();
      if (dna is Map) {
        styleDnaSummary = _describeDna(Map<String, dynamic>.from(dna));
        styleDnaConfidence =
            ((res['styleDna'] as Map?)?['confidence'] as num?)?.toDouble() ??
                0;
        notifyListeners();
      }
    } catch (e) {
      _markOffline(e);
    }
  }

  String _describeDna(Map<String, dynamic> digest) {
    final parts = <String>[
      for (final entry in [
        ('Dislikes', digest['dislikes']),
        ('Prefers', digest['prefers']),
        ('Notes', digest['notes']),
      ])
        if (entry.$2 != null && '${entry.$2}'.trim().isNotEmpty)
          '${entry.$1}: ${entry.$2}',
    ];
    if (parts.isEmpty) return 'Still learning your taste — rate a few looks.';
    return parts.join(' · ');
  }

  void _recordTurn(String message, String reply) {
    _chatHistory.add({'fromUser': true, 'text': message});
    _chatHistory.add({'fromUser': false, 'text': reply});
    if (_chatHistory.length > 60) {
      _chatHistory.removeRange(0, _chatHistory.length - 60);
    }
  }

  void _applyMemory(Object? memory) {
    if (memory is! Map) return;
    final digest = memory['digest'];
    if (digest is Map) {
      styleDnaSummary = _describeDna(Map<String, dynamic>.from(digest));
    }
    styleDnaConfidence =
        (memory['confidence'] as num?)?.toDouble() ?? styleDnaConfidence;
  }

  String _offlineReply(String message) {
    for (final entry in MockData.stylistReplies.entries) {
      if (message.toLowerCase().contains(entry.key)) return entry.value;
    }
    return MockData.stylistFallback;
  }
}
