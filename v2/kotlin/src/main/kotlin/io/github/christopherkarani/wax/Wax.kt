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
class Wax private constructor(val folder: File, private val store: Store) : Memories(), Closeable {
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

    override fun call(what: String, vararg more: Pair<String, Any?>): Map<String, Any?> {
        val request = Json.write(mapOf("do" to what) + more.filter { it.second != null })
        return result(store.call(request)).also {
            // So that nobody can think before this that the store is left behind.
            isUsed = true
        }
    }

    // Changing

    /**
     * Replaces the text of a memory, and gives back the new id. The old text stays in its history, but is no
     * longer found.
     */
    @JvmOverloads
    fun correct(id: String, text: String, who: Who = Who.USER): String =
        call("correct", "id" to id, "text" to text, "who" to who.word).text("id")

    /** Erases memories and every version of them, for good. */
    fun forget(vararg ids: String): Forgotten =
        call("forget", "ids" to ids.asList()).run { Forgotten(texts("ids"), flag("complete"), number("notes").toInt()) }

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

    // Notes about conversations

    /**
     * What to ask a language model next, if anything needs a note: something long that was said in one conversation,
     * of which nobody has said anything for half an hour, or that is already much longer. A question about months of
     * work finds far more with such notes than without.
     *
     * What the user said goes to that model, so do this only if the user wants it. The same is not asked again for ten
     * minutes, and not for a week if nothing came of it twice.
     */
    fun nextNote(): WantedNote? = call("next_note").mapOrNull("note")?.run {
        WantedNote(text("ticket"), text("prompt"), text("space"), number("messages").toInt())
    }

    /** How many are wanted now. */
    fun notesWanted(): Int = call("notes_wanted").number("wanted").toInt()

    /**
     * Saves what the model answered, and gives back the id of the note. Null if there was nothing to note, or if
     * something that it was about was forgotten or corrected in the meantime. A note is erased as soon as anything
     * goes that the model was shown for it.
     *
     * Without an answer, the same can be asked again at once. This is for when the model was not there.
     */
    fun saveNote(wanted: WantedNote, answer: String?): String? =
        call("save_note", "ticket" to wanted.ticket, "answer" to answer).textOrNull("id")

    // Looking around

    fun get(id: String): Memory? = call("get", "id" to id).mapOrNull("memory")?.memory()

    /** Every version of a memory, the oldest first. */
    fun history(id: String): List<Memory> = call("history", "id" to id).maps("memories").map { it.memory() }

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

    /**
     * The memories stay here, in the folder and on the other devices. A server deletes what it has if there is no
     * other device. False if it is out of reach now, and hears of this later while the store is open.
     */
    fun stopSharing(): Boolean = call("stop_sharing").flag("told")

    // Teams

    /** The teams that the user is in. */
    fun teams(): List<Team> = call("teams").maps("teams").map { team(it) }

    /**
     * Begins a team, whose members share memories through a Wax server, which gets an address as for [share]. [me]
     * is what the others call the user.
     *
     * Nothing of the user's is in it until [shareWith] puts it there. Whoever is to join needs the
     * [invitation][Team.invitation].
     */
    fun beginTeam(name: String, me: String, server: String): Team =
        team(call("begin_team", "name" to name, "me" to me, "server" to server).map("team"))

    /** The same, through a folder of the team's own that a service brings to the devices of all members. */
    fun beginTeam(name: String, me: String, folder: File): Team =
        team(call("begin_team", "name" to name, "me" to me, "folder" to folder.absolutePath).map("team"))

    /**
     * Only a team that shares through a [folder] needs one here: where that is on this device.
     *
     * If the user is in this team already and the invitation takes it to another place, this fails with an error of
     * the kind "moves", unless the user wants that [anyway]: somebody who was kept out of the team can make such an
     * invitation too.
     */
    @JvmOverloads
    fun joinTeam(invitation: String, me: String, folder: File? = null, anyway: Boolean = false): Team {
        val at = folder?.absolutePath
        val joined = call("join_team", "invitation" to invitation, "me" to me, "folder" to at, "anyway" to anyway)
        return team(joined.map("team"))
    }

    /**
     * Erases what the team has on this device. The others keep it. If something that the user did in it has not reached
     * them, this fails with an error of the kind "unsent", and the user stays in it, unless it is to be left [anyway].
     * False if its server is out of reach now, and still has this device on its list.
     */
    @JvmOverloads
    fun leaveTeam(team: Team, anyway: Boolean = false): Boolean =
        call("leave_team", "team" to team.number, "anyway" to anyway).flag("told")

    /**
     * Gives a team a copy of some of the user's own memories. They have the name of their space there too, or another
     * one if you give it. Once the user forgets one of them, it goes away for the whole team.
     */
    @JvmOverloads
    fun shareWith(team: Team, ids: List<String>, space: String? = null): Saved =
        call("share_with", "team" to team.number, "ids" to ids, "space" to space).saved()

    /** The copies that teams have of one of the user's own memories. */
    fun sharedWith(id: String): List<Memory> = call("shared_with", "id" to id).maps("memories").map { it.memory() }

    private fun team(it: Map<String, Any?>) = Team(this, it.number("number"), it.text("name"), it.text("me"))

    // Upkeep

    /** Looks for damage in the index, and says in how many files there is some. They are made again. */
    fun check(): Int = call("check").number("damaged").toInt()
}

private fun home(inside: String) = File(System.getProperty("user.home") ?: "", inside)
