package com.ulimit.app

/**
 * Per-platform feed-surface detectors — TIER 1 of the doomscroll
 * detector (view-ID anchored), with TIER 2 comparator sources.
 *
 * Technique (validated by Curbox's production configs): every short-
 * form platform renders its feed inside a specific, stable
 * AccessibilityNodeInfo whose `viewIdResourceName` survives app
 * updates and locale changes — unlike text markers, which break on
 * redesigns and translations. A detector declares:
 *
 *  - [surfaceIds] — the feed viewer itself; present + on-screen means
 *    the user is IN the feed. IDs are matched exactly.
 *  - [gateIds] — views that must exist anywhere in the window for the
 *    feed to count (TikTok's long-press layer reports the video node
 *    as hidden even when the viewer is visible — its presence is the
 *    tell).
 *  - [identityIds] — content widgets (captions, authors, sounds) whose
 *    subtree text forms the reel's fingerprint. A fingerprint CHANGE
 *    = one reel watched.
 *  - [anchorDescription] — contentDescription-based anchor for apps
 *    whose feed surface has no usable ID (Facebook's "Reels tab
 *    details" desc).
 *  - size gates + [excludeBottomEditText] — kill the two known false
 *    positives: PiP-style small viewers and TikTok's open comment
 *    sheet.
 *
 * Modes:
 *  - [Mode.COMPARATOR] — the daily budget counts REELS (fingerprint
 *    progressions), tracked in [ReelProgressionTracker].
 *  - [Mode.SURFACE] — no reliable comparator (mixed text/image feeds
 *    like X's timeline); the surface anchor only sharpens ejection
 *    accuracy; the budget still counts feed opens (scroll sessions).
 *
 * A MISSING or DRIFTING config degrades gracefully: the service falls
 * back to scroll sessions (tier 3) and text markers (tier 4), which
 * remain armed for every section-level package.
 *
 * Kotlin mirror of the Dart-side `countsReels` flags in
 * lib/data/doomscroll_apps.dart — keep both in sync.
 */
object FeedSurfaceConfig {

    enum class Mode { COMPARATOR, SURFACE }

    data class Detector(
        val pkg: String,
        val mode: Mode,
        val surfaceIds: List<String> = emptyList(),
        val gateIds: List<String> = emptyList(),
        val identityIds: List<String> = emptyList(),
        val anchorDescription: String? = null,
        val comparatorFromParent: Boolean = false,
        val minSurfaceWidthFraction: Float = 0f,
        val minSurfaceHeightFraction: Float = 0f,
        val excludeBottomEditText: Boolean = false,
        val identityMaxNodes: Int = 64,
        val identityMaxChars: Int = 2000,
    )

    private fun instagram(pkg: String) = Detector(
        pkg = pkg,
        mode = Mode.COMPARATOR,
        surfaceIds = listOf("$pkg:id/clips_viewer_view_pager"),
        gateIds = listOf("$pkg:id/clips_ufi_component"),
        identityIds = listOf(
            "$pkg:id/clips_captions_component",
            "$pkg:id/clips_author_username",
        ),
    )

    private fun youtube(pkg: String) = Detector(
        pkg = pkg,
        mode = Mode.COMPARATOR,
        surfaceIds = listOf("$pkg:id/reel_recycler"),
        identityIds = listOf("$pkg:id/reel_player_page_content"),
    )

    val detectors: List<Detector> = listOf(
        instagram("com.instagram.android"),
        youtube("com.google.android.youtube"),
        // Forks ship the same resource IDs under their own package.
        youtube("app.revanced.android.youtube"),
        youtube("app.morphe.android.youtube"),
        Detector(
            pkg = "com.facebook.katana",
            mode = Mode.COMPARATOR,
            anchorDescription = "Reels tab details",
            comparatorFromParent = true,
            identityMaxNodes = 16,
            identityMaxChars = 4000,
        ),
        Detector(
            pkg = "com.snapchat.android",
            mode = Mode.COMPARATOR,
            surfaceIds = listOf("com.snapchat.android:id/spotlight_container"),
            identityIds = listOf("com.snapchat.android:id/opera_viewer"),
        ),
        Detector(
            pkg = "com.zhiliaoapp.musically",
            mode = Mode.COMPARATOR,
            surfaceIds = listOf("com.zhiliaoapp.musically:id/view_pager_layout_wrapper"),
            gateIds = listOf("com.zhiliaoapp.musically:id/long_press_layout"),
            identityIds = listOf(
                "com.zhiliaoapp.musically:id/title",
                "com.zhiliaoapp.musically:id/p89",
            ),
            minSurfaceWidthFraction = 0.9f,
            minSurfaceHeightFraction = 0.75f,
            excludeBottomEditText = true,
        ),
        // X's home timeline is a distinct surface (DMs/profile/search
        // are different views) but a mixed feed — surface mode only.
        Detector(
            pkg = "com.twitter.android",
            mode = Mode.SURFACE,
            surfaceIds = listOf("com.twitter.android:id/timeline_recycler"),
        ),
    )

    fun forPackage(pkg: String): Detector? = detectors.firstOrNull { it.pkg == pkg }

    /** Strips navigation chrome that churns without content changing
     *  (YouTube is the worst offender — progress bars and tab labels
     *  repaint every frame). Returns "" when nothing identity-bearing
     *  remains. */
    fun cleanse(pkg: String, raw: String): String {
        val isYouTube = pkg == "com.google.android.youtube" ||
            pkg == "app.revanced.android.youtube" ||
            pkg == "app.morphe.android.youtube"
        if (!isYouTube) return raw
        val compact = raw.replace("\n", " ")
        if (compact.contains("PostPostPostlike") || compact.length <= 15) return ""
        return compact
            .replace("Video Progress", "")
            .replace("Tap to watch live", "")
            .replace("Go to channel", "")
            .replace("soundVideo ProgressSearchMoreHomeHomeShortsShortsCreateSubscriptions", "")
            .replace("soundSearchMoreHomeHomeShortsShortsCreateSubscriptions", "")
    }
}
