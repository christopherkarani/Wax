package io.github.christopherkarani.wax

import java.io.File
import java.time.Duration
import java.time.Instant

/** What went wrong. [kind] is one word for programs, such as `invalid`. */
class WaxException(val kind: String, message: String) : RuntimeException(message)

/** Who said something. */
enum class Who {
    USER,
    AGENT,
    TOOL,
    DOCUMENT,

    /** Somebody else in a team of the user. Nothing can be saved as said by one. */
    MEMBER,

    /** Notes that a language model wrote about a conversation. Only [Wax.saveNote] saves one. */
    NOTE,
}

/** Something to save. */
data class NewMemory @JvmOverloads constructor(
    val text: String,
    val who: Who = Who.USER,
    /** What it belongs to, such as a project. Empty means everything. */
    val space: String = "",
    /** The conversation that it is from. */
    val thread: String = "",
    /** When it was said. Now, if this is not given. */
    val at: Instant? = null,
    /** Your own name for it. Saving another one with the same key changes nothing. */
    val key: String? = null,
    /** Whatever you want to note down about it: maps, lists, texts, numbers, true and false. */
    val meta: Any? = null,
    /** When it stops being true, after which it is no longer found. */
    val until: Instant? = null,
    /**
     * The user asks for it from now on, so every brief begins with it. Of anybody else, it is a
     * suggestion, which becomes a rule once the user agrees.
     */
    val isRule: Boolean = false,
)

/** Something that was saved. */
data class Memory(
    val id: String,
    /** `null` once it is forgotten. */
    val text: String?,
    val who: Who,
    val space: String,
    val thread: String,
    val at: Instant,
    val saved: Instant,
    val key: String?,
    val meta: Any?,
    /** The id of the version before this one. */
    val replaces: String?,
    /** False if it was replaced or forgotten, or is no longer true. */
    val isCurrent: Boolean,
    val until: Instant?,
    /** Its place in the store, which goes up with everything that is saved. */
    val seq: Long,
    /** The team that it belongs to, if it is not the user's own. */
    val team: String?,
    /** Which member of the team saved it. */
    val by: String?,
)

data class Saved(
    /** In the order in which they were given. */
    val ids: List<String>,
    /** How many were not there yet. One with a key that was saved before is not new. */
    val new: Int,
)

data class Forgotten(
    /** Everything that was erased, older versions included. */
    val ids: List<String>,
    /**
     * False if another program is still using files with codes of these texts in them. The texts are gone,
     * and the files go as soon as nothing uses them.
     */
    val isComplete: Boolean,
    /** How many notes were erased too, because they were made from these memories. */
    val notes: Int = 0,
)

/** What to ask a language model, so that Wax can remember in few words what took many. */
data class WantedNote(
    /** Goes with the answer. */
    val ticket: String,
    /** The whole request. It needs no other instructions, and the model needs no tools for it. */
    val prompt: String,
    /** Where it was said, and how many messages it is about. */
    val space: String,
    val messages: Int,
)

/** Where to look, and at what. Without anything, it is everywhere. */
data class Where @JvmOverloads constructor(
    /** Only in some spaces. */
    val spaces: List<String> = emptyList(),
    /** Only at what some of them said. */
    val who: List<Who> = emptyList(),
    val thread: String? = null,
    /** In all threads but this one. */
    val notThread: String? = null,
    val since: Instant? = null,
    /** Up to this time, and not at it. */
    val until: Instant? = null,
    /** How long to wait for the model to read what was only just saved. */
    val patience: Duration? = null,
    /** Not in what the user's teams have, which is found as well otherwise. */
    val onlyOwn: Boolean = false,
)

/** Where the time went, in milliseconds. */
data class Took(
    /** Waiting for new memories to be read. */
    val waiting: Double,
    /** Reading the question. */
    val reading: Double,
    val searching: Double,
    /** Getting the texts. */
    val fetching: Double,
) {
    val total get() = waiting + reading + searching + fetching
}

/** How one piece of a word of the question was matched. */
data class Match(
    val asked: String,
    val found: String,
    /** How close the two are, up to 1. */
    val similarity: Double,
    /** How much this piece says about what is wanted. All of them add up to 1. */
    val share: Double,
)

/** A memory that fits a question. */
data class Hit(
    val memory: Memory,
    /** 1 would be every word of the question found with exactly its meaning. */
    val score: Double,
    /**
     * It was said at a time that the question names, such as "last week", or soon after. So it may come before what has
     * a higher score.
     */
    val timely: Boolean,
    /** The part of the text that fits best. All of it, unless it is long. */
    val text: String,
    /** Empty unless you asked to explain. */
    val why: List<Match>,
)

data class Answer(
    /** The best first. */
    val hits: List<Hit>,
    /** False if something that was saved just before could not be looked at in time. */
    val isComplete: Boolean,
    /** How many passages were searched. */
    val passages: Long,
    val took: Took,
)

/** Where a part of a brief is from. */
data class Source(
    /** In the text it is in front of it, as in `[m3]`, so that an answer can point to it. */
    val number: Int,
    val memory: Memory,
    val score: Double,
    /** What of its text is in the brief. */
    val parts: List<String>,
    /** It is there because the user asked for it from now on. */
    val isRule: Boolean,
)

/** What a language model should read before it answers a question. */
data class Brief(
    /**
     * What was said, the oldest first, under the date it was said on. Above it is what the user asked for
     * from now on. Nothing in a memory can pass for another source or for someone else, but it can say
     * what is not true or ask for something, so tell the model that these are notes.
     */
    val text: String,
    /** About how many tokens the text is. */
    val tokens: Int,
    val sources: List<Source>,
    val isComplete: Boolean,
    val passages: Long,
    val took: Took,
)

/** Something that the user asked for from now on. */
data class Rule(
    val memory: Memory,
    /** What of its text says so. */
    val parts: List<String>,
    /** The user said that it is one. Otherwise it only sounds like one. */
    val isMarked: Boolean,
)

data class Space(
    val name: String,
    /** How many memories in it can be found. */
    val current: Long,
)

data class Stats(
    /** How many memories can be found. */
    val current: Long,
    val ever: Long,
    val spaces: Long,
    /** How many are saved, but cannot be found by their meaning yet. */
    val unread: Long,
    val segments: Long,
    val logBytes: Long,
    val indexBytes: Long,
    /** Why the index does not go on, if so. */
    val trouble: String?,
)

/** A device with a copy of the store. */
data class Device(
    val id: String,
    val name: String,
    val isHere: Boolean,
    /** When it last had news to tell. */
    val at: Instant,
    /** How many memories are here that it does not have yet. */
    val behind: Long,
    /** How often it was asked to forget something that it may still have. */
    val toForget: Long,
    /**
     * What it says of itself cannot be read now. Then its name is made up, and it may still have all that it was
     * asked to forget.
     */
    val isUnreadable: Boolean,
)

/** How a store is shared with other devices. */
data class Sharing(
    /** The folder that the devices share, unless they use a server. */
    val folder: File?,
    /** The address of the Wax server that they use, if they do. */
    val server: String?,
    /** What another device needs to join. Whoever has it can read the memories. */
    val code: String,
    /** What this device is called. */
    val name: String,
    /** As far as is known here, this one first. */
    val devices: List<Device>,
    /** What went wrong the last time, if something did. */
    val trouble: String?,
) {
    // The code should not end up in a log.
    override fun toString() =
        "Sharing(folder=$folder, server=$server, name=$name, devices=$devices, trouble=$trouble)"
}

/** What came of sharing what is new since this was last asked, whether by itself or not. */
data class Synced(
    /** Memories that came from other devices. */
    val new: Long,
    val sent: Long,
    /** Memories that another device was told to forget, and that are erased here now too. */
    val erased: Long,
    /** How often others were told to forget something. */
    val told: Long,
    /** Files that have to wait for others, which may still be on their way. */
    val waiting: Long,
    /** Files that cannot be read yet. */
    val unreadable: Long,
    /** Files that nobody could read for a long time. They must be damaged, and the user can delete them. */
    val damaged: List<File>,
    /** Nothing that is forgotten here is in the folder or on the server any more. */
    val isClean: Boolean,
    val devices: List<Device>,
)

/** What came of bringing in conversations. */
data class Imported(
    val conversations: Long,
    val messages: Long,
    /** How many of the messages were not in the store yet. */
    val new: Long,
    val tooLong: Long,
    /** Files that are written in a way that Wax does not know. */
    val unread: Long,
)

/** What was brought in from stores of Wax 1. */
data class Moved(
    val stores: Long,
    /** The stores that could not be read, and why. */
    val failed: Map<File, String>,
    val memories: Long,
    val new: Long,
    /** How many were brought in earlier, and are now forgotten here too. */
    val withdrawn: Long,
    val forgotten: Long,
    val over: Long,
    val unreadable: Long,
    val tooLong: Long,
    val private: Long,
)
