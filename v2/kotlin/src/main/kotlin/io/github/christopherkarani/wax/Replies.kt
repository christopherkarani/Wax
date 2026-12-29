package io.github.christopherkarani.wax

import java.io.File
import java.time.Duration
import java.time.Instant

// What replies are made of, and how to read them.

private typealias Reply = Map<String, Any?>

internal fun result(reply: ByteArray): Reply {
    @Suppress("UNCHECKED_CAST")
    val all = Json.read(reply) as Reply
    all.mapOrNull("error")?.let { throw WaxException(it.text("kind"), it.text("message")) }
    return all.map("ok")
}

internal val Who.word get() = name.lowercase()

internal fun Where.asked(): Array<Pair<String, Any?>> = arrayOf(
    "spaces" to spaces,
    "who" to who.map { it.word },
    "thread" to thread,
    "not_thread" to notThread,
    "since" to since?.ms(),
    "until" to until?.ms(),
    "patience" to patience?.ms(),
    "only_own" to onlyOwn,
)

internal fun Duration.ms() = coerceIn(Duration.ZERO, Duration.ofDays(10_000)).toMillis()

/** `Instant.MAX` is farther away than anyone can count in milliseconds. */
internal fun Instant.ms() = try {
    toEpochMilli()
} catch (_: ArithmeticException) {
    if (epochSecond < 0) Long.MIN_VALUE else Long.MAX_VALUE
}

internal fun Reply.text(name: String) = get(name) as String
internal fun Reply.textOrNull(name: String) = get(name) as String?
internal fun Reply.flag(name: String) = get(name) as Boolean
internal fun Reply.number(name: String) = (get(name) as Number).toLong()
private fun Reply.amount(name: String) = (get(name) as Number).toDouble()
private fun Reply.time(name: String) = Instant.ofEpochMilli(number(name))
private fun Reply.timeOrNull(name: String) = (get(name) as Number?)?.let { Instant.ofEpochMilli(it.toLong()) }

@Suppress("UNCHECKED_CAST")
internal fun Reply.mapOrNull(name: String) = get(name) as Reply?
internal fun Reply.map(name: String) = mapOrNull(name)!!

@Suppress("UNCHECKED_CAST")
private fun <T> Reply.list(name: String) = get(name) as List<T>?
internal fun Reply.maps(name: String) = list<Reply>(name).orEmpty()
internal fun Reply.texts(name: String) = list<String>(name).orEmpty()

/** Half an emoji may be in it, and Wax takes that for a character of three bytes. */
private val HALF = Regex("[\\ud800-\\udbff](?![\\udc00-\\udfff])|(?<![\\ud800-\\udbff])[\\udc00-\\udfff]")

/** Places in a text are counted in bytes. */
internal fun String?.bytes() = orEmpty().replace(HALF, "\ufffd").toByteArray()

private fun part(bytes: ByteArray, place: List<Number>): String {
    val (start, end) = place.map { it.toInt() }
    return String(bytes, start, end - start)
}

private fun Reply.part(name: String, bytes: ByteArray) = part(bytes, list(name)!!)
internal fun Reply.parts(name: String, bytes: ByteArray) = list<List<Number>>(name)!!.map { part(bytes, it) }

internal fun Reply.saved() = Saved(texts("ids"), number("new").toInt())

internal fun Reply.memory() = Memory(
    text("id"),
    textOrNull("text"),
    Who.valueOf(text("who").uppercase()),
    text("space"),
    text("thread"),
    time("at"),
    time("saved"),
    textOrNull("key"),
    get("meta"),
    textOrNull("replaces"),
    flag("current"),
    timeOrNull("until"),
    number("seq"),
    textOrNull("team"),
    textOrNull("by"),
)

private fun Reply.took() = map("took").run {
    Took(amount("waiting"), amount("reading"), amount("searching"), amount("fetching"))
}

internal fun Reply.answer(question: String): Answer {
    val asked = question.bytes()
    val hits = maps("hits").map { hit ->
        val memory = hit.map("entry").memory()
        val text = memory.text.bytes()
        val why = hit.maps("why").map {
            Match(it.part("asked", asked), it.part("found", text), it.amount("similarity"), it.amount("share"))
        }
        Hit(memory, hit.amount("score"), hit.flag("timely"), hit.part("passage", text), why)
    }
    return Answer(hits, flag("complete"), number("passages"), took())
}

internal fun Reply.brief(): Brief {
    val sources = maps("sources").map {
        val memory = it.map("entry").memory()
        val parts = it.parts("parts", memory.text.bytes())
        Source(it.number("number").toInt(), memory, it.amount("score"), parts, it.flag("rule"))
    }
    return Brief(text("text"), number("tokens").toInt(), sources, flag("complete"), number("passages"), took())
}

internal fun Reply.device() =
    Device(
        text("id"), text("name"), flag("here"), time("at"), number("behind"), number("to_forget"),
        flag("unreadable"),
    )

internal fun Reply.sharing() = Sharing(
    textOrNull("folder")?.let { File(it) },
    textOrNull("server"),
    text("code"),
    text("name"),
    maps("devices").map { it.device() },
    textOrNull("trouble"),
)

internal fun Reply.imported() =
    Imported(number("conversations"), number("messages"), number("new"), number("too_long"), number("unread"))
