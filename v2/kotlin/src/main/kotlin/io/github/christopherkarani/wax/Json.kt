package io.github.christopherkarani.wax

/** As much of JSON as Wax needs: maps, lists, texts, numbers, true, false and null. */
internal object Json {
    fun write(value: Any?): ByteArray = StringBuilder().also { write(value, it) }.toString().toByteArray()

    private fun write(value: Any?, out: StringBuilder) {
        when (value) {
            null, is Boolean, is Byte, is Short, is Int, is Long -> out.append(value)
            is Float, is Double -> {
                require((value as Number).toDouble().isFinite()) { "$value cannot be saved" }
                out.append(value)
            }
            is CharSequence -> write(value, out)
            is Map<*, *> -> {
                out.append('{')
                var isFirst = true
                for ((key, one) in value) {
                    require(key is String) { "the names in a map have to be texts" }
                    if (!isFirst) out.append(',')
                    isFirst = false
                    write(key as CharSequence, out)
                    out.append(':')
                    write(one, out)
                }
                out.append('}')
            }
            is Iterable<*> -> {
                out.append('[')
                value.forEachIndexed { i, one ->
                    if (i > 0) out.append(',')
                    write(one, out)
                }
                out.append(']')
            }
            else -> throw IllegalArgumentException("a ${value.javaClass.name} cannot be saved")
        }
    }

    private fun write(text: CharSequence, out: StringBuilder) {
        out.append('"')
        for ((i, c) in text.withIndex()) {
            val isWhole = when {
                c.isHighSurrogate() -> i + 1 < text.length && text[i + 1].isLowSurrogate()
                c.isLowSurrogate() -> i > 0 && text[i - 1].isHighSurrogate()
                else -> c >= ' '
            }
            when {
                c == '"' || c == '\\' -> out.append('\\').append(c)
                isWhole -> out.append(c)
                else -> out.append("\\u").append(c.code.toString(16).padStart(4, '0'))
            }
        }
        out.append('"')
    }

    /** Whole numbers become a [Long], and others a [Double]. */
    fun read(bytes: ByteArray): Any? = Reading(String(bytes)).run { value() }

    private class Reading(val text: String) {
        var at = 0

        fun value(): Any? {
            space()
            return when (text[at]) {
                '{' -> map()
                '[' -> list()
                '"' -> string()
                't' -> true.also { at += 4 }
                'f' -> false.also { at += 5 }
                'n' -> null.also { at += 4 }
                else -> number()
            }
        }

        private fun space() {
            while (text[at] <= ' ') at++
        }

        /** Whether another one follows, in a list or a map that ends with this. */
        private fun goesOn(end: Char): Boolean {
            space()
            return text[at++] != end
        }

        private fun map(): Map<String, Any?> {
            val all = LinkedHashMap<String, Any?>()
            at++
            space()
            if (text[at] == '}') return all.also { at++ }
            do {
                space()
                val name = string()
                space()
                at++
                all[name] = value()
            } while (goesOn('}'))
            return all
        }

        private fun list(): List<Any?> {
            val all = ArrayList<Any?>()
            at++
            space()
            if (text[at] == ']') return all.also { at++ }
            do all.add(value()) while (goesOn(']'))
            return all
        }

        private fun string(): String {
            val start = ++at
            while (text[at] != '"' && text[at] != '\\') at++
            if (text[at] == '"') return text.substring(start, at++)
            val out = StringBuilder().append(text, start, at)
            while (text[at] != '"') {
                val c = text[at++]
                if (c != '\\') {
                    out.append(c)
                    continue
                }
                when (val escaped = text[at++]) {
                    'b' -> out.append('\b')
                    'f' -> out.append('\u000c')
                    'n' -> out.append('\n')
                    'r' -> out.append('\r')
                    't' -> out.append('\t')
                    'u' -> out.append(text.substring(at, at + 4).toInt(16).toChar()).also { at += 4 }
                    else -> out.append(escaped)
                }
            }
            at++
            return out.toString()
        }

        private fun number(): Any {
            val start = at
            while (at < text.length && text[at] in "+-.0123456789eE") at++
            val number = text.substring(start, at)
            return number.toLongOrNull() ?: number.toDouble()
        }
    }
}
