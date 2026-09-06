package com.ulimit.app

import android.util.LruCache

/**
 * TIER 2 — reel progression state machine.
 *
 * A feed surface with a changed identity fingerprint is ONE reel
 * watched. Substantial change = word-bag overlap ratio < 0.90, so a
 * like-count ticking up or a progress bar repaint never inflates the
 * count, while a genuinely new video (different caption/author/sound
 * words) does. Per-app LRU caches dedupe re-watch loops and rubber-
 * band scrolls; `deduplicateComparators=false` apps (index-based
 * comparators that legitimately repeat) skip the cache.
 */
class ReelProgressionTracker {

    private val lastComparator = HashMap<String, String>()
    private val seenCache = HashMap<String, LruCache<String, Boolean>>()

    /** @return true when [comparator] represents a NEW reel for [pkg]. */
    fun isProgression(pkg: String, comparator: String): Boolean {
        val previous = lastComparator[pkg] ?: ""
        if (comparator == previous) return false

        val substantial = isSubstantialTextChange(comparator, previous)
        if (!substantial) {
            // Churn, not progression — keep the longer text (it usually
            // accumulates detail; shorter snapshots would regress).
            if (comparator.length > previous.length) lastComparator[pkg] = comparator
            return false
        }

        lastComparator[pkg] = comparator
        // Blank comparators are handled by the caller as "surface open,
        // nothing countable yet" — only track them as state.
        if (comparator.isBlank()) return false

        val cache = seenCache.getOrPut(pkg) { LruCache(48) }
        if (cache.get(comparator) != null) return false
        cache.put(comparator, true)
        return true
    }

    /** Called when the user leaves the feed surface — the NEXT entry
     *  re-seeds from scratch (first paint must not count as watched). */
    fun reset(pkg: String) {
        lastComparator.remove(pkg)
    }

    fun resetAll() {
        lastComparator.clear()
    }

    /**
     * Word-bag overlap: intersection over the smaller bag's total.
     * >= 0.90 overlap = same reel with cosmetic churn.
     */
    fun isSubstantialTextChange(currentText: String, previousText: String): Boolean {
        if (currentText.isEmpty() || previousText.isEmpty()) return true

        val currentWords = HashMap<String, Int>()
        val previousWords = HashMap<String, Int>()
        countWords(currentText, currentWords)
        countWords(previousText, previousWords)

        if (currentWords.isEmpty() || previousWords.isEmpty()) return true

        var intersectionSize = 0
        var totalSmaller = 0

        val smallerMap = if (currentWords.size < previousWords.size) currentWords else previousWords
        val largerMap = if (currentWords.size < previousWords.size) previousWords else currentWords

        for ((word, count) in smallerMap) {
            totalSmaller += count
            intersectionSize += minOf(count, largerMap[word] ?: 0)
        }

        if (totalSmaller == 0) return true
        val overlapRatio = intersectionSize.toFloat() / totalSmaller
        return overlapRatio < 0.90f
    }

    private fun countWords(text: String, wordCounts: HashMap<String, Int>) {
        val len = text.length
        var start = -1
        for (i in 0 until len) {
            if (text[i].isWhitespace()) {
                if (start != -1) {
                    val word = text.substring(start, i)
                    wordCounts[word] = (wordCounts[word] ?: 0) + 1
                    start = -1
                }
            } else if (start == -1) {
                start = i
            }
        }
        if (start != -1) {
            val word = text.substring(start, len)
            wordCounts[word] = (wordCounts[word] ?: 0) + 1
        }
    }
}
