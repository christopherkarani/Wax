package io.github.christopherkarani.wax

import java.io.File
import java.time.Duration
import java.time.Instant

/** What can be done with a store of the user, [Wax], as well as with that of a [Team]. */
sealed class Memories {
    internal abstract fun call(what: String, vararg more: Pair<String, Any?>): Map<String, Any?>

    // Saving

    /** Saves a text, and gives back its id. It is on disk when this returns. */
    @JvmOverloads
    fun remember(
        text: String,
        who: Who = Who.USER,
        space: String = "",
        thread: String = "",
        at: Instant? = null,
        key: String? = null,
        meta: Any? = null,
        until: Instant? = null,
        isRule: Boolean = false,
    ): String = rememberAll(listOf(NewMemory(text, who, space, thread, at, key, meta, until, isRule))).ids[0]

    /** Saves many texts at once, all or none. Much quicker than one by one. */
    fun rememberAll(memories: Iterable<NewMemory>): Saved {
        val new = memories.map {
            mapOf(
                "text" to it.text,
                "who" to it.who.word,
                "space" to it.space,
                "thread" to it.thread,
                "at" to it.at?.ms(),
                "key" to it.key,
                "meta" to it.meta,
                "until" to it.until?.ms(),
                "rule" to it.isRule,
            ).filterValues { value -> value != null }
        }
        return call("remember", "memories" to new).saved()
    }

    // Finding

    /** Finds the memories that fit a question. */
    @JvmOverloads
    fun recall(question: String, limit: Int = 10, where: Where = Where(), explain: Boolean = false): Answer {
        val limits = arrayOf("question" to question, "limit" to limit, "explain" to explain)
        return call("recall", *limits, *where.asked()).answer(question)
    }

    /**
     * Packs what fits a question into about so many tokens, for a language model to read. Without a question,
     * it says how the latest conversations ended.
     *
     * It begins with what the user asked for from now on, in all spaces where the question looks, or only in
     * those that [rulesIn] names. Dates are those of this device, or of a clock so many minutes [ahead] of UTC.
     *
     * A [wide] brief tells a little of everything instead of only what fits best, such as for how a project went
     * or in what order things were done. If it is null, the words of the question decide.
     */
    @JvmOverloads
    fun brief(
        question: String = "",
        tokens: Int = 2000,
        where: Where = Where(),
        rulesIn: List<String>? = null,
        ahead: Int? = null,
        wide: Boolean? = null,
    ): Brief {
        val how = arrayOf("tokens" to tokens, "rules" to rulesIn, "ahead" to ahead, "wide" to wide)
        return call("brief", "question" to question, *how, *where.asked()).brief()
    }

    // Looking around

    /**
     * The memories, the newest first. For the next page, pass the last one as [before]. With [ended], also those
     * that were replaced or are no longer true.
     */
    @JvmOverloads
    fun memories(space: String? = null, before: Memory? = null, ended: Boolean = false, limit: Int = 50): List<Memory> =
        call("list", "space" to space, "before" to before?.seq, "ended" to ended, "limit" to limit)
            .maps("memories").map { it.memory() }

    fun spaces(): List<Space> = call("spaces").maps("spaces").map { Space(it.text("name"), it.number("current")) }

    fun stats(): Stats = call("stats").run {
        Stats(
            number("current"),
            number("ever"),
            number("spaces"),
            number("unread"),
            number("segments"),
            number("log_bytes"),
            number("index_bytes"),
            textOrNull("trouble"),
        )
    }

    // Sharing

    /** How the store is shared, if it is. */
    fun sharing(): Sharing? = call("sharing").mapOrNull("sharing")?.sharing()

    /**
     * Shares what is new now. `null` if that takes longer than [patience]. Then the next time goes on from
     * there.
     */
    @JvmOverloads
    fun sync(patience: Duration = MINUTE): Synced? {
        val done = call("sync", "patience" to patience.ms())
        if (!done.flag("done")) return null
        return done.run {
            Synced(
                number("new"),
                number("sent"),
                number("erased"),
                number("told"),
                number("waiting"),
                number("unreadable"),
                texts("damaged").map { File(it) },
                flag("clean"),
                maps("devices").map { it.device() },
            )
        }
    }

    /**
     * Takes a device off the list, such as one that is lost. It keeps its memories and the code, so this keeps nobody
     * out of a team. [Team.renew] does.
     */
    fun removeDevice(id: String) {
        call("remove_device", "id" to id)
    }

    // Upkeep

    /** Waits until everything that was saved can be found. False if that takes longer than [patience]. */
    @JvmOverloads
    fun settle(patience: Duration = MINUTE): Boolean = call("settle", "patience" to patience.ms()).flag("settled")
}

/**
 * Some people who share memories. This finds and changes only what the team has, while [Wax] finds that along with
 * what is the user's own.
 *
 * What the members save is from a [Who.MEMBER] to each other, and [Memory.by] says which one. To correct or forget one
 * of these memories, use [Wax]. That is then so for everybody in the team. What is saved here as a rule is only a
 * suggestion to the others. An id is good on this device only, for as long as the user is in the team.
 */
class Team internal constructor(
    private val wax: Wax,
    val number: Long,
    val name: String,
    /** What the others call the user. */
    val me: String,
) : Memories() {
    override fun call(what: String, vararg more: Pair<String, Any?>) = wax.call(what, "team" to number, *more)

    /** What someone needs to join. Whoever has it can read all that is in the team. */
    fun invitation(): String = call("invitation").text("invitation")

    /**
     * Has the team go on without some of its members, on a server, which can be the same one. Everybody who is to
     * stay needs the new invitation that this gives back. The others keep what they have, but get nothing new.
     */
    fun renew(server: String): String = call("renew_team", "server" to server).text("invitation")

    /** The same, in another folder. */
    fun renew(folder: File): String = call("renew_team", "folder" to folder.absolutePath).text("invitation")

    override fun toString() = "Team(name=$name, me=$me)"
}

private val MINUTE = Duration.ofMinutes(1)
