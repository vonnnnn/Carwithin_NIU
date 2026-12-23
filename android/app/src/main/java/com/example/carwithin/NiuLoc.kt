package com.example.carwithin

import android.graphics.Canvas
import android.graphics.Paint
import android.widget.Toast
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap

/**
 * Offline UI-string localization for explicitly selected display text.
 *
 * Chinese is the source/default language. English is returned only when the
 * current locale language is "en" (en-US, en-GB, ...). Callers must not pass raw
 * logs, credentials, device/hotspot/file/user text or external data here; such
 * values are displayed with Material3 Text directly. Template captures are never
 * re-translated, so captured user data is preserved verbatim.
 */
internal object NiuLoc {
    private val placeholder = Regex("\\{\\d+\\}")
    private val slotRef = Regex("\\{(\\d+)\\}")
    private val exact = HashMap<String, String>(8192)
    private val templateEnglish = HashMap<String, String>(1024)
    private val templatesByAnchorChar = HashMap<Char, MutableList<Template>>(512)
    private val cache = ConcurrentHashMap<String, String>()
    @Volatile private var loaded = false

    private class Template(
        val literals: Array<String>,
        val anchor: String,
        val anchorChar: Char,
        val english: String,
        val slots: Int,
        val specificity: Int,
    ) {
        /**
         * Anchored, linear, backtracking-free match equivalent to the old
         * non-greedy anchored template but using literal search/indexOf only.
         * Captures may be empty; fixed non-empty literals are matched in order.
         */
        fun captures(text: String): Array<String>? {
            val first = literals[0]
            val last = literals[slots]
            if (first.isNotEmpty() && !text.startsWith(first)) return null
            if (last.isNotEmpty() && !text.endsWith(last)) return null
            var pos = first.length
            val endLimit = if (last.isEmpty()) text.length else text.length - last.length
            if (pos > endLimit) return null
            val out = Array(slots) { "" }
            for (i in 1 until slots) {
                val lit = literals[i]
                val found = text.indexOf(lit, pos)
                if (found < 0 || found > endLimit - lit.length) return null
                out[i - 1] = text.substring(pos, found)
                pos = found + lit.length
                if (pos > endLimit) return null
            }
            out[slots - 1] = text.substring(pos, endLimit)
            return out
        }
    }

    private fun isHan(c: Char): Boolean = c in '\u3400'..'\u9fff' || c in '\uf900'..'\ufaff'

    private fun hasHan(text: String): Boolean {
        for (c in text) if (isHan(c)) return true
        return false
    }

    @Synchronized
    private fun ensureLoaded() {
        if (loaded) return
        for (table in NiuLocTables.tables) {
            for ((zh, en) in table) {
                if (en.isEmpty() || zh == en) continue
                if (!placeholder.containsMatchIn(zh)) {
                    exact[zh] = en
                    continue
                }
                val parts = placeholder.split(zh)
                val slots = parts.size - 1
                if (slots <= 0) continue
                // Every English slot reference must point at an existing capture.
                val refs = slotRef.findAll(en).map { it.groupValues[1].toInt() }.toList()
                if (refs.isEmpty() || refs.any { it !in 1..slots }) continue
                // Reject ambiguous adjacent placeholders and templates without a
                // meaningful fixed Chinese fragment. Those must use explicit
                // NiuLoc.template(...) calls at the UI site instead.
                if (parts.drop(1).dropLast(1).any { it.isEmpty() }) continue
                val fixed = parts.joinToString("")
                if (!hasHan(fixed)) continue
                if (fixed.count { !it.isWhitespace() } < 2) continue
                var anchorIndex = 0
                var bestScore = -1
                for (i in parts.indices) {
                    val p = parts[i]
                    val score = p.count(::isHan) * 1000 + p.length
                    if (score > bestScore) {
                        bestScore = score
                        anchorIndex = i
                    }
                }
                val anchor = parts[anchorIndex]
                val anchorChar = anchor.firstOrNull(::isHan) ?: continue
                val template = Template(
                    literals = parts.toTypedArray(),
                    anchor = anchor,
                    anchorChar = anchorChar,
                    english = en,
                    slots = slots,
                    specificity = fixed.length * 100 + slots,
                )
                templateEnglish[zh] = en
                templatesByAnchorChar.getOrPut(anchorChar) { ArrayList() }.add(template)
            }
        }
        for (bucket in templatesByAnchorChar.values) {
            // More specific templates win; tie-break deterministically by English.
            bucket.sortWith(compareByDescending<Template> { it.specificity }.thenBy { it.english })
        }
        loaded = true
    }

    fun isEnglish(): Boolean = Locale.getDefault().language == "en"

    fun pick(zh: String, en: String): String = if (isEnglish()) en else zh

    /**
     * One-pass placeholder expansion. Inserted values are never scanned for
     * further placeholders, so a value containing "{2}" is preserved literally.
     */
    private fun expand(template: String, values: Array<out Any?>): String {
        if (values.isEmpty()) return template
        val out = StringBuilder(template.length + 16)
        var i = 0
        while (i < template.length) {
            val c = template[i]
            if (c == '{') {
                var j = i + 1
                var number = 0
                while (j < template.length && template[j] in '0'..'9') {
                    number = number * 10 + (template[j] - '0')
                    j++
                }
                if (j > i + 1 && j < template.length && template[j] == '}' && number in 1..values.size) {
                    out.append(values[number - 1]?.toString() ?: "")
                    i = j + 1
                    continue
                }
            }
            out.append(c)
            i++
        }
        return out.toString()
    }

    /**
     * Explicit UI template formatting. Uses the translated template when English
     * is active, otherwise returns the Chinese source template with arguments
     * substituted. Never performs runtime template discovery.
     */
    fun template(template: String, vararg args: Any?): String {
        if (!isEnglish()) return expand(template, args)
        ensureLoaded()
        val english = templateEnglish[template] ?: return expand(template, args)
        return expand(english, args)
    }

    /** Exact dictionary lookup only; used for app-authored descriptive strings. */
    fun exact(text: String): String {
        if (text.isEmpty() || !isEnglish()) return text
        ensureLoaded()
        return exact[text] ?: text
    }

    fun tr(text: String): String {
        if (text.isEmpty() || !isEnglish()) return text
        var hasNonAscii = false
        for (c in text) if (c.code >= 0x80) { hasNonAscii = true; break }
        if (!hasNonAscii) return text
        ensureLoaded()
        cache[text]?.let { return it }
        val direct = exact[text]
        if (direct != null) {
            if (direct != text) remember(text, direct)
            return direct
        }
        if (!hasHan(text)) return text
        // Candidate lookup is indexed by the first Han character of each
        // template's longest fixed fragment; no full-table scan, no regex.
        var bestEnglish: String? = null
        var bestScore = -1
        val seenChars = HashSet<Char>()
        for (c in text) {
            if (!isHan(c) || !seenChars.add(c)) continue
            val bucket = templatesByAnchorChar[c] ?: continue
            for (template in bucket) {
                if (template.specificity <= bestScore) continue
                if (!text.contains(template.anchor)) continue
                val captures = template.captures(text) ?: continue
                bestEnglish = expand(template.english, captures)
                bestScore = template.specificity
                // Buckets are sorted by specificity; nothing later in this
                // bucket can beat the current best.
                break
            }
        }
        if (bestEnglish != null) {
            if (bestEnglish != text) remember(text, bestEnglish)
            return bestEnglish
        }
        return text
    }

    private fun remember(source: String, translated: String) {
        // Retain only bounded, single-line positive matches; never cache arbitrary
        // unknown/user/diagnostic payloads.
        if (translated == source) return
        if (source.length > 512 || source.indexOf('\n') >= 0 || source.indexOf('\r') >= 0) return
        for (c in source) if (c.code < 0x20 || c.code == 0x7f) return
        if (cache.size >= 1024) cache.clear()
        cache[source] = translated
    }

    fun tr(text: CharSequence?): CharSequence? = if (text == null) null else tr(text.toString())
}

/** Toast boundary: the message is translated, duration and context are unchanged. */
internal object NiuToast {
    @JvmStatic
    fun makeText(context: android.content.Context, text: CharSequence, duration: Int): Toast =
        Toast.makeText(context, NiuLoc.tr(text), duration)

    @JvmStatic
    fun makeText(context: android.content.Context, resId: Int, duration: Int): Toast =
        Toast.makeText(context, resId, duration)
}

/** Canvas text boundary for already-bound display strings. */
internal fun NiuLoc.canvasText(canvas: Canvas, text: String, x: Float, y: Float, paint: Paint) {
    canvas.drawText(tr(text), x, y, paint)
}
