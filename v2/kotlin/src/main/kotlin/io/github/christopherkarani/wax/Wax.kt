package io.github.christopherkarani.wax

import java.io.Closeable
import java.io.File
import java.time.Duration
import java.time.Instant

/**
 * A store of memories, in a folder on this device.
 *
 * ```kotlin
 * val wax = Wax.open(File(context.noBackupFilesDir, "memory.wax"))
 * wax.remember("The rent is due on the first.")
 * val answer = wax.recall("when do I have to pay for the flat?")
 * println(answer.hits.first().text)
 * ```
 *
 * Any number of threads may use it at once, and several programs may have the same store open. An app needs
 * only one of these, which it can keep for as long as it runs. Every function waits until it is done, so do not
 * call them on the main thread of an app. In a coroutine, use `withContext(Dispatchers.IO) { ... }`.
 */
class Wax private constructor(val folder: File, private val store: Store) : Closeable {
    @Volatile
    private var isUsed = false

    init {
        Left.watch(this, store)
    }

    companion object {
        /** Opens the store in a folder, or makes one if there is none. */
        @JvmStatic
        fun open(folder: File): Wax {
            // The program may go to another folder later.
            val place = folder.absoluteFile
            return Wax(place, Store.open(place.path))
        }
    }

    /** Waits for what other threads are doing with the store, and closes it. What is saved is on disk anyway. */
    override fun close() = store.close()

    private fun call(what: String, vararg more: Pair<String, Any?>): Map<String, Any?> {
        val request = Json.write(mapOf("do" to what) + more.filter { it.second != null })
        return result(store.call(request)).also {
            // So that nobody can think before this that the store is left behind.
            isUsed = true
        }
    }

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
        return call("remember", "memories" to new).run { Saved(texts("ids"), number("new").toInt()) }
    }

    /**
     * Replaces the text of a memory, and gives back the new id. The old text stays in its history, but is no
     * longer found.
     */
    @JvmOverloads
    fun correct(id: String, text: String, who: Who = Who.USER): String =
        call("correct", "id" to id, "text" to text, "who" to who.word).text("id")

    /** Erases memories and every version of them, for good. */
    fun forget(vararg ids: String): Forgotten =
        call("forget", "ids" to ids.asList()).run { Forgotten(texts("ids"), flag("complete")) }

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
     */
    @JvmOverloads
    fun brief(
        question: String = "",
        tokens: Int = 2000,
        where: Where = Where(),
        rulesIn: List<String>? = null,
        ahead: Int? = null,
    ): Brief {
        val more = arrayOf("question" to question, "tokens" to tokens, "rules" to rulesIn, "ahead" to ahead)
        return call("brief", *more, *where.asked()).brief()
    }

    // Rules

    /**
     * What the user asked for from now on, such as "always run the tests first", the newest first. Wax finds
     * it in the user's own words, but only if they are English.
     */
    fun rules(vararg spaces: String): List<Rule> = call("rules", "spaces" to spaces.asList()).maps("rules").map {
        val memory = it.map("entry").memory()
        Rule(memory, it.parts("parts", memory.text.bytes()), it.flag("marked"))
    }

    /**
     * What agents and others say that the user wants from now on, the newest first. None of it is a rule until
     * the user agrees, which [setRule] is for.
     */
    fun suggestions(vararg spaces: String): List<Memory> =
        call("suggestions", "spaces" to spaces.asList()).maps("memories").map { it.memory() }

    /**
     * The user says that something is a rule, all of it, or that nothing in it is one. If it was a suggestion
     * of somebody else, a rule takes its place, which the user says. Gives back the id of that, or the same one
     * if there is no new one.
     */
    fun setRule(id: String, isRule: Boolean): String = call("set_rule", "id" to id, "rule" to isRule).text("id")

    // Looking around

    fun get(id: String): Memory? = call("get", "id" to id).mapOrNull("memory")?.memory()

    /** Every version of a memory, the oldest first. */
    fun history(id: String): List<Memory> = call("history", "id" to id).maps("memories").map { it.memory() }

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

    // Bringing in what is already there

    /**
     * Saves the conversations that Claude Code keeps on a computer. Each project becomes a space and each
     * conversation a thread. Doing it again adds only what is new.
     */
    @JvmOverloads
    fun importClaudeCode(folder: File = home(".claude/projects")): Imported =
        call("import_claude_code", "folder" to folder.path).imported()

    /** The same for Codex. */
    @JvmOverloads
    fun importCodex(folder: File = home(".codex")): Imported = call("import_codex", "folder" to folder.path).imported()

    /** Saves what Wax 1 remembers: in these files, or else in the usual place. They are not changed. */
    @JvmOverloads
    fun importWax1(stores: List<File>? = null): Moved = call("import_wax_1", "stores" to stores?.map { it.path }).run {
        Moved(
            number("stores"),
            maps("failed").associate { File(it.text("store")) to it.text("why") },
            number("memories"),
            number("new"),
            number("withdrawn"),
            number("forgotten"),
            number("over"),
            number("unreadable"),
            number("too_long"),
            number("private"),
        )
    }

    // Sharing with other devices

    /**
     * Shares the store through a Wax server, such as `https://wax.example.com`. If it wants a key, that goes in
     * front: `https://key@wax.example.com`. What goes there is encrypted. Every other device needs the address and
     * the code to [join]. [name] is what this device is called.
     *
     * From then on, what is new is shared by itself while the store is open. On Android, the app needs the
     * permission `android.permission.INTERNET`.
     */
    fun share(server: String, name: String): Sharing = call("share", "server" to server, "name" to name).sharing()

    /**
     * The same, through a folder that is empty or not there yet, and that a service such as Dropbox or Syncthing
     * brings to other devices.
     */
    fun share(folder: File, name: String): Sharing =
        call("share", "folder" to folder.absolutePath, "name" to name).sharing()

    /** Makes this store and one that another device shares the same. Both keep all they have. */
    fun join(server: String, code: String, name: String): Sharing =
        call("join_sharing", "server" to server, "code" to code, "name" to name).sharing()

    fun join(folder: File, code: String, name: String): Sharing =
        call("join_sharing", "folder" to folder.absolutePath, "code" to code, "name" to name).sharing()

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
                number("waiting"),
                number("unreadable"),
                texts("damaged").map { File(it) },
                flag("clean"),
                maps("devices").map { it.device() },
            )
        }
    }

    /** Takes a device off the list, such as one that is lost. It keeps its memories and the code. */
    fun removeDevice(id: String) {
        call("remove_device", "id" to id)
    }

    /**
     * The memories stay here, in the folder and on the other devices. A server deletes what it has if there is no
     * other device. False if it is out of reach now, and hears of this later while the store is open.
     */
    fun stopSharing(): Boolean = call("stop_sharing").flag("told")

    // Upkeep

    /** Waits until everything that was saved can be found. False if that takes longer than [patience]. */
    @JvmOverloads
    fun settle(patience: Duration = MINUTE): Boolean = call("settle", "patience" to patience.ms()).flag("settled")

    /** Looks for damage in the index, and says in how many files there is some. They are made again. */
    fun check(): Int = call("check").number("damaged").toInt()
}

private val MINUTE = Duration.ofMinutes(1)

private fun home(inside: String) = File(System.getProperty("user.home") ?: "", inside)
