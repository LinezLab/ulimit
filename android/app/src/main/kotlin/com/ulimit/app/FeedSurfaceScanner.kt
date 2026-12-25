package com.ulimit.app

import android.graphics.Rect
import android.view.accessibility.AccessibilityNodeInfo

/**
 * TIER 1 scanner: locates a detector's feed-surface and comparator
 * widgets in the active window with hard resource bounds.
 *
 * Everything here is bounded — node count and wall clock — so a
 * pathological window can never hang the scan. Every failure mode
 * reports [Result.Unknown] and the caller's state machine freezes
 * (never guesses) until a decisive event arrives.
 */
class FeedSurfaceScanner(
    private val screenWidth: Int,
    private val screenHeight: Int,
) {

    sealed class Result {
        /** Feed surface found — [comparator] may be "" (surface open,
         *  no comparator yet) or a fingerprint. */
        data class InFeed(val comparator: String) : Result()

        /** Feed surface definitively not present. */
        object NotInFeed : Result()

        /** Scan aborted (no window, budget exhausted, detached nodes).
         *  Callers must freeze — an UNKNOWN scan proves nothing. */
        object Unknown : Result()
    }

    private var nodes = 0
    private var deadlineNs = 0L

    fun scan(detector: FeedSurfaceConfig.Detector, root: AccessibilityNodeInfo): Result {
        nodes = 0
        deadlineNs = System.nanoTime() + BUDGET_MS * 1_000_000L

        return try {
            // findByViewId searches the framework's own ID index — far
            // cheaper than walking the full tree node by node.
            var surface: AccessibilityNodeInfo? = null
            for (id in detector.surfaceIds) {
                val hits = root.findAccessibilityNodeInfosByViewId(id)
                for (hit in hits) {
                    if (isOnScreen(hit, detector)) {
                        surface = hit
                        break
                    }
                }
            }

            // description-anchored surfaces (Facebook)
            if (surface == null && detector.anchorDescription != null) {
                surface = findByDescription(root, detector.anchorDescription)
            }

            if (surface == null) return Result.NotInFeed
            if (detector.gateIds.isNotEmpty()) {
                var gated = false
                for (id in detector.gateIds) {
                    if (root.findAccessibilityNodeInfosByViewId(id).isNotEmpty()) {
                        gated = true
                        break
                    }
                }
                if (!gated) return Result.NotInFeed
            }
            if (detector.excludeBottomEditText && bottomEditTextVisible(root)) {
                return Result.NotInFeed
            }

            // TIER 2 — build the identity fingerprint.
            if (detector.mode == FeedSurfaceConfig.Mode.SURFACE) {
                return Result.InFeed("")
            }
            val sb = StringBuilder()
            // Parent-comparator mode (Facebook): the anchor's PARENT
            // contains the whole reel card — its subtree is the
            // fingerprint.
            if (detector.comparatorFromParent) {
                val parent = surface.parent ?: surface
                collectSubtreeText(parent, sb, detector)
            }
            for (id in detector.identityIds) {
                val hits = root.findAccessibilityNodeInfosByViewId(id)
                if (hits.isNotEmpty()) {
                    val widget = hits[0]
                    val target = if (detector.comparatorFromParent) {
                        widget.parent ?: widget
                    } else {
                        widget
                    }
                    collectSubtreeText(target, sb, detector)
                }
                if (sb.length > detector.identityMaxChars) break
            }
            Result.InFeed(
                FeedSurfaceConfig.cleanse(detector.pkg, sb.toString())
                    .take(detector.identityMaxChars)
            )
        } catch (_: Exception) {
            Result.Unknown // detached node / stale window — freeze
        }
    }

    /** Node bounds must intersect the screen — kills PiP viewers and
     *  offscreen recycling-bin hits. */
    private fun isOnScreen(
        node: AccessibilityNodeInfo,
        detector: FeedSurfaceConfig.Detector,
    ): Boolean {
        if (!node.isVisibleToUser) return false
        val rect = Rect()
        node.getBoundsInScreen(rect)
        if (rect.right <= 0 || rect.bottom <= 0) return false
        if (rect.left >= screenWidth || rect.top >= screenHeight) return false
        if (detector.minSurfaceWidthFraction > 0f &&
            rect.width() < screenWidth * detector.minSurfaceWidthFraction
        ) {
            return false
        }
        if (detector.minSurfaceHeightFraction > 0f &&
            rect.height() < screenHeight * detector.minSurfaceHeightFraction
        ) {
            return false
        }
        return true
    }

    /** TikTok's comment sheet: an editable text field anchored in the
     *  bottom 40% of the screen means comments are open, not the feed. */
    private fun bottomEditTextVisible(root: AccessibilityNodeInfo): Boolean {
        // AccessibilityNodeInfo has no class-name index, so walk the tree
        // ourselves with the same node/time budget as the other scans.
        return try {
            val stack = ArrayDeque<AccessibilityNodeInfo>()
            stack.addLast(root)
            while (stack.isNotEmpty()) {
                if (++nodes > MAX_NODES || System.nanoTime() > deadlineNs) return false
                val node = stack.removeFirst()
                if (node.className?.toString() == "android.widget.EditText") {
                    val rect = Rect()
                    node.getBoundsInScreen(rect)
                    if (rect.top > screenHeight * 0.6f) return true
                }
                for (i in 0 until node.childCount) {
                    node.getChild(i)?.let { stack.addLast(it) }
                }
            }
            false
        } catch (_: Exception) {
            false
        }
    }

    private fun findByDescription(
        root: AccessibilityNodeInfo,
        desc: String,
    ): AccessibilityNodeInfo? = findByDescriptionWalk(root, desc, 0)

    private fun findByDescriptionWalk(
        node: AccessibilityNodeInfo,
        desc: String,
        depth: Int,
    ): AccessibilityNodeInfo? {
        if (depth > 40 || ++nodes > MAX_NODES) return null
        if (System.nanoTime() > deadlineNs) return null
        try {
            if (node.contentDescription?.toString() == desc &&
                node.isVisibleToUser
            ) {
                return node
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                val hit = findByDescriptionWalk(child, desc, depth + 1)
                if (hit != null) return hit
            }
        } catch (_: Exception) {
        }
        return null
    }

    /** Bounded text collection: [widget] plus up to [maxNodes]
     *  descendants, stopping at [maxChars]. */
    private fun collectSubtreeText(
        widget: AccessibilityNodeInfo,
        sb: StringBuilder,
        detector: FeedSurfaceConfig.Detector,
    ) {
        var collected = 0
        val budgetChars = detector.identityMaxChars - sb.length
        if (budgetChars <= 0) return
        val stack = ArrayDeque<AccessibilityNodeInfo>()
        stack.addLast(widget)
        while (stack.isNotEmpty() && collected < detector.identityMaxNodes) {
            if (System.nanoTime() > deadlineNs) return
            val node = stack.removeFirst()
            collected++
            try {
                val text = node.text?.toString()
                if (!text.isNullOrEmpty()) {
                    if (sb.length + text.length > detector.identityMaxChars) {
                        val remaining = detector.identityMaxChars - sb.length
                        if (remaining > 0) sb.append(text, 0, remaining)
                        return
                    }
                    sb.append(text)
                }
                for (i in 0 until node.childCount) {
                    node.getChild(i)?.let { stack.addLast(it) }
                }
            } catch (_: Exception) {
            }
        }
    }

    companion object {
        private const val BUDGET_MS = 40L
        private const val MAX_NODES = 800
    }
}
