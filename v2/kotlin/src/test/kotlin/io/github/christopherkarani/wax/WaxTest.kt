package io.github.christopherkarani.wax

import java.io.DataInputStream
import java.io.File
import java.net.InetAddress
import java.net.ServerSocket
import java.time.Duration
import java.time.Instant
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

class WaxTest {
    private val top: File = File.createTempFile("wax", "").also { it.delete() }
    private val folder = File(top, "é memory.wax")
    private val wax: Wax

    init {
        top.mkdirs()
        wax = Wax.open(folder)
    }

    @After
    fun end() {
        wax.close()
        top.deleteRecursively()
    }

    private fun kind(what: () -> Unit) = assertThrows(WaxException::class.java, what).kind

    @Test
    fun remembersAndFinds() {
        val text = "The rent is due on the first. 🏠"
        val rent = wax.remember(text, space = "home", meta = mapOf("from" to listOf("a letter"), "by" to null, "a" to 1.5))
        wax.rememberAll(listOf(NewMemory("Mira is allergic to peanuts."), NewMemory("The tests pass now.", Who.AGENT)))
        val answer = wax.recall("when do I have to pay for the flat?", explain = true)
        assertTrue(answer.isComplete)
        val best = answer.hits[0]
        assertEquals(listOf(rent, text, "home"), listOf(best.memory.id, best.text, best.memory.space))
        val meta = best.memory.meta as Map<*, *>
        assertEquals(mapOf("from" to listOf("a letter"), "by" to null, "a" to 1.5), meta)
        assertEquals(listOf("from", "by", "a"), meta.keys.toList())
        assertEquals(1.0, best.why.sumOf { it.share }, 1e-4)
        assertTrue("rent" in best.why.map { it.found })
        assertEquals(listOf(Who.AGENT), wax.recall("tests", where = Where(who = listOf(Who.AGENT))).hits.map { it.memory.who })
        assertEquals(1, wax.recall("rent", where = Where(spaces = listOf("home"))).hits.size)
        assertTrue(answer.took.total > 0)
        // Someone cut the question in the middle of a character.
        val cut = wax.recall("\ud83c rent", explain = true).hits[0].why
        assertTrue(cut.any { it.asked == "rent" && it.found == "rent" })
    }

    @Test
    fun keepsEveryText() {
        val odd = listOf("\u0000 \u0001\n\t\"\\/", "Ä你好🏠\ufeff\u2028", "x\ud800y", "z".repeat(100_000))
        val ids = wax.rememberAll(odd.map { NewMemory(it, meta = listOf(it, Long.MIN_VALUE, 1e300, true, emptyMap<String, Any>())) }).ids
        for ((id, text) in ids.zip(odd)) {
            assertEquals(text.replace('\ud800', '\ufffd'), wax.get(id)!!.text)
            val more = wax.get(id)!!.meta as List<*>
            assertEquals(listOf(Long.MIN_VALUE, 1e300, true, emptyMap<String, Any>()), more.drop(1))
        }
        assertThrows(IllegalArgumentException::class.java) { wax.remember("x", meta = Double.NaN) }
        assertThrows(IllegalArgumentException::class.java) { wax.remember("x", meta = Thread()) }
    }

    @Test
    fun knowsTimes() {
        val at = Instant.parse("2024-02-29T12:30:00.123Z")
        val day = Duration.ofDays(1)
        val old = wax.remember("The boat is red.", at = at)
        val new = wax.remember("The boat is blue.", at = at + day + day)
        assertEquals(at, wax.get(old)!!.at)
        assertEquals(listOf(old), wax.recall("boat", where = Where(until = at + day)).hits.map { it.memory.id })
        assertEquals(listOf(new), wax.recall("boat", where = Where(since = at + day)).hits.map { it.memory.id })
        wax.remember("Gone soon.", until = at)
        assertFalse("Gone soon." in wax.memories().map { it.text })
    }

    @Test
    fun keepsNotesThatAModelWrote() {
        assertEquals(Pair(null, 0), Pair(wax.nextNote(), wax.notesWanted()))
        val said = listOf("We paint the hull green. " + "The weather is good. ".repeat(150), "It is painted now.")
        val day = Instant.parse("2026-03-02T12:00:00Z")
        val ids = wax.rememberAll(said.map { NewMemory(it, space = "boat", thread = "1", at = day) }).ids
        val wanted = wax.nextNote()!!
        assertEquals(Pair("boat", 2), Pair(wanted.space, wanted.messages))
        assertTrue("We paint the hull green." in wanted.prompt)
        assertNull(wax.saveNote(wanted, null))
        val note = wax.saveNote(wax.nextNote()!!, "- The hull is green.")!!
        assertEquals(Pair(Who.NOTE, "The hull is green."), wax.get(note)!!.run { Pair(who, text) })
        assertEquals(1, wax.forget(ids[1]).notes)
        assertNull(wax.get(note)!!.text)
    }

    @Test
    fun correctsAndForgets() {
        val first = wax.remember("The door code is 1234.")
        val second = wax.correct(first, "The door code is 9876.")
        assertEquals(listOf("The door code is 1234.", "The door code is 9876."), wax.history(second).map { it.text })
        assertEquals(listOf(null, first), wax.history(first).map { it.replaces })
        assertEquals(listOf(second), wax.memories().map { it.id })
        assertEquals(setOf(first, second), wax.memories(ended = true).map { it.id }.toSet())
        assertEquals(Forgotten(listOf(first, second), true), wax.forget(second).run { copy(ids = ids.sortedBy { it != first }) })
        assertEquals(Pair(null, false), wax.get(first)!!.run { Pair(text, isCurrent) })
        assertNull(wax.get("00000000-0000-0000-0000-000000000000"))
        assertEquals(emptyList<Hit>(), wax.recall("door code").hits)
    }

    @Test
    fun makesBriefsWithRules() {
        val asked = wax.remember("The boat leaks. Always run the tests first.", space = "boat")
        val rule = wax.rules().single()
        assertEquals(Triple(asked, listOf("Always run the tests first."), false), Triple(rule.memory.id, rule.parts, rule.isMarked))
        val brief = wax.brief("what is wrong with the boat?", tokens = 500, ahead = 0)
        assertTrue("The boat leaks." in brief.text && brief.tokens <= 500)
        assertEquals(listOf(true, false), brief.sources.map { it.isRule })
        assertEquals(listOf(false), wax.brief("the boat", rulesIn = emptyList()).sources.map { it.isRule })
        assertEquals(1, wax.brief("the boat", rulesIn = emptyList(), wide = true).sources.size)
        wax.setRule(asked, false)
        assertEquals(emptyList<Rule>(), wax.rules("boat"))
        val wish = wax.remember("The user wants short answers.", Who.AGENT, isRule = true)
        assertEquals(listOf(wish), wax.suggestions().map { it.id })
        val agreed = wax.setRule(wish, true)
        assertNotEquals(wish, agreed)
        assertEquals(agreed, wax.rules().first().memory.id)
        assertTrue(wax.rules().first().isMarked)
    }

    @Test
    fun showsWhatThereIs() {
        val notes = List(12) { NewMemory("Note $it", key = "$it") }
        assertEquals(12, wax.rememberAll(notes).new)
        assertEquals(0, wax.rememberAll(notes.take(1)).new)
        val page = wax.memories(limit = 5)
        assertEquals((11 downTo 7).map { "Note $it" }, page.map { it.text })
        assertEquals("Note 6", wax.memories(before = page.last(), limit = 1).single().text)
        assertEquals(listOf(Space("", 12)), wax.spaces())
        assertTrue(wax.settle())
        assertEquals(Triple(12L, 0L, null), wax.stats().run { Triple(current, unread, trouble) })
        assertEquals(0, wax.check())
    }

    @Test
    fun keepsTwoDevicesTheSame() {
        val cloud = File(top, "cloud")
        assertNull(wax.sharing())
        wax.remember("The boat is red.")
        val shared = wax.share(cloud, "Phone")
        assertFalse(shared.code in shared.toString())
        assertEquals(1L, wax.sync()!!.sent)
        Wax.open(File(top, "other.wax")).use { other ->
            assertEquals("folder", kind { other.join(File(top, "nowhere"), shared.code, "Tablet") })
            other.join(cloud, shared.code, "Tablet")
            assertEquals(1L, other.sync()!!.new)
            assertEquals(listOf("The boat is red."), other.memories().map { it.text })
            assertEquals(listOf("Tablet", "Phone"), other.sharing()!!.devices.map { it.name })
            other.stopSharing()
        }
    }

    @Test
    fun remembersTogetherInATeam() {
        val place = File(top, "garden")
        val question = "where is the key of the shed?"
        val shed = wax.remember("The shed key is under the blue pot.", space = "beds")
        wax.remember("Ana is moving house.")
        val garden = wax.beginTeam("Garden", "Ana", place)
        assertEquals(emptyList<Memory>(), garden.memories())
        val copies = wax.shareWith(garden, listOf(shed)).ids
        assertEquals(copies, wax.sharedWith(shed).map { it.id })
        assertNotNull(garden.sync())
        Wax.open(File(top, "ben.wax")).use { ben ->
            assertEquals("invalid", kind { ben.joinTeam("hello", "Ben", place) })
            val theirs = ben.joinTeam(garden.invitation(), "Ben", place)
            theirs.remember("The hose leaks at the tap.")
            assertNotNull(theirs.sync())
            assertNotNull(garden.sync())
            assertTrue(ben.settle() && theirs.settle())
            assertEquals(listOf("Garden" to "Ben"), ben.teams().map { it.name to it.me })
            val found = ben.recall(question, limit = 1).hits.single().memory
            assertEquals(listOf(Who.MEMBER, "Ana", "Garden", "beds"), listOf(found.who, found.by, found.team, found.space))
            assertEquals(emptyList<Hit>(), ben.recall(question, where = Where(onlyOwn = true)).hits)
            assertTrue("Teammate \"Ana\": The shed key" in ben.brief(question).text)
            assertEquals(listOf("Ben", "Ana"), garden.memories().map { it.by })
            assertEquals(listOf("Ana", "Ben"), garden.sharing()!!.devices.map { it.name })

            wax.forget(shed)
            assertNotNull(garden.sync())
            assertEquals(1L, theirs.sync()!!.erased)
            assertNotEquals(garden.renew(File(top, "again")), theirs.invitation())
            assertTrue(ben.leaveTeam(theirs))
            assertEquals(emptyList<Team>(), ben.teams())
            assertEquals("invalid", kind { theirs.memories() })
        }
    }

    @Suppress("DEPRECATION") // The other readers of lines take more than the line.
    @Test
    fun talksToAServer() {
        val asked = AtomicReference("")
        ServerSocket(0, 50, InetAddress.getByName("127.0.0.1")).use { socket ->
            thread(isDaemon = true) {
                // It says that there is nothing yet, and that anybody may begin, and takes what comes.
                val nothing = """{"error":"nothing","may_begin":true}"""
                val none = "HTTP/1.1 404 Not Found\r\nContent-Length: ${nothing.length}\r\nConnection: close\r\n\r\n$nothing"
                val taken = "HTTP/1.1 201 Created\r\nETag: \"1\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                while (true) {
                    val one = runCatching { socket.accept() }.getOrNull() ?: break
                    one.use {
                        val sent = DataInputStream(it.getInputStream())
                        val head = generateSequence { sent.readLine() }.takeWhile { line -> line.isNotEmpty() }.toList()
                        asked.compareAndSet("", head.first())
                        val length = head.firstOrNull { line -> line.startsWith("content-length:", ignoreCase = true) }
                        sent.readFully(ByteArray(length?.substringAfter(":")?.trim()?.toInt() ?: 0))
                        it.getOutputStream().write((if (head.first().startsWith("PUT")) taken else none).toByteArray())
                    }
                }
            }
            val address = "http://127.0.0.1:${socket.localPort}"
            val shared = wax.share(address, "Phone")
            assertEquals(listOf(address, null), listOf(shared.server, shared.folder))
            assertTrue(asked.get(), asked.get().startsWith("GET /v1/"))
            assertEquals(address, wax.sharing()!!.server)
        }
        Wax.open(File(top, "other.wax")).use {
            assertEquals("server", kind { it.share("https://127.0.0.1:1", "Tablet") })
            assertEquals("invalid", kind { it.share("http://wax.example.com", "Tablet") })
        }
    }

    @Test
    fun bringsInConversations() {
        val chats = File(top, "projects/boat").also { it.mkdirs() }
        val line = """{"type":"user","uuid":"1","sessionId":"s","cwd":"/code/boat","message":{"content":"Paint it red."}}"""
        File(chats, "s.jsonl").writeText(line + "\n")
        assertEquals(1L, wax.importClaudeCode(chats.parentFile!!).new)
        assertEquals("s", wax.memories("boat").single().thread)
        assertEquals(0L, wax.importCodex(chats).conversations)
        assertEquals(1, wax.importWax1(listOf(File(chats, "none.wax"))).failed.size)
    }

    @Test
    fun saysWhatIsWrong() {
        assertEquals("invalid", kind { wax.correct("nonsense", "x") })
        val other = File(top, "a file").also { it.writeText("x") }
        kind { Wax.open(other) }
        wax.close()
        wax.close()
        assertEquals("invalid", kind { wax.stats() })
        Wax.open(folder).close()
    }

    /** Starts another program that saves something again and again, and writes into a file what was confirmed. */
    private fun writer(folder: File, name: String, said: File): Process {
        val own = { name: String -> System.getProperty(name)!! }
        val isAndroid = own("java.vm.name") == "Dalvik"
        val given = listOf("-Djava.library.path=${own("java.library.path")}")
        val command = if (isAndroid) listOf("app_process") + given + "/system/bin"
        else listOf(File(own("java.home"), "bin/java").path) + given
        return ProcessBuilder(command + listOf("io.github.christopherkarani.wax.Writer", folder.path, name))
            .apply { environment()["CLASSPATH"] = own("java.class.path") }
            .redirectError(ProcessBuilder.Redirect.INHERIT)
            .redirectOutput(said)
            .start()
    }

    @Test
    fun losesNothingWhenProgramsAreKilled() {
        // Java does not give other programs every letter on every computer.
        val folder = File(top, "killed.wax")
        val wax = Wax.open(folder)
        val confirmed = mutableListOf<String>()
        // The last line may be cut in half.
        fun lines(said: File) = said.readText().split("\n").dropLast(1)
        repeat(5) { round ->
            val files = List(2) { File(top, "said $round $it") }
            val writers = files.mapIndexed { i, said -> writer(folder, "Round $round, program $i", said) }
            while (files.any { lines(it).size < 3 + round }) {
                assertTrue(writers.all { it.isAlive })
                Thread.sleep(5)
            }
            wax.remember("Round $round, here")
            writers.forEach { it.destroyForcibly().waitFor() }
            files.forEach { confirmed += lines(it) }
        }
        assertTrue(confirmed.size >= 50)
        assertTrue("${wax.stats()}", wax.settle(Duration.ofMinutes(5)))
        val texts = wax.memories(limit = 100_000).map { it.text }
        assertEquals(emptyList<String>(), confirmed - texts.toSet())
        assertEquals(texts.size, texts.toSet().size)
        assertEquals(5, texts.count { it!!.endsWith("here") })
        assertEquals(0, wax.check())
        wax.close()
    }

    @Test
    fun timesMayBeFarAway() {
        val always = wax.remember("The cat is called Miso.", at = Instant.MIN, until = Instant.MAX, meta = 123456789.12345679)
        val patient = Where(since = Instant.MIN, until = Instant.MAX, patience = Duration.ofSeconds(Long.MAX_VALUE))
        assertEquals(always, wax.recall("what is the cat called?", where = patient).hits.single().memory.id)
        assertTrue("Miso" in wax.brief("what is the cat called?", where = patient).text)
        val memory = wax.get(always)!!
        assertEquals(listOf(Long.MIN_VALUE, Long.MAX_VALUE), listOf(memory.at, memory.until!!).map { it.toEpochMilli() })
        assertEquals(123456789.12345679, memory.meta)
    }

    @Test
    fun whatIsLeftBehindIsClosed() {
        val open = File("/proc/self/fd")
        assumeTrue(open.exists())
        val before = open.list()!!.size
        repeat(20) { Wax.open(File(top, "store $it")).remember("Note $it") }
        assertTrue(open.list()!!.size > before)
        // Java may still hold on to the last of them.
        val most = before + 20
        for (i in 1..500) {
            System.gc()
            if (open.list()!!.size <= most) break
            Thread.sleep(20)
        }
        assertTrue("${open.list()!!.size} files are open, and $before were", open.list()!!.size <= most)
        assertEquals("Note 7", Wax.open(File(top, "store 7")).use { it.memories().single().text })
        assertEquals(0L, wax.stats().current)
    }

    @Test
    fun manyThreadsUseIt() {
        val wrong = AtomicReference<Throwable>()
        val all = List(6) { n ->
            thread {
                try {
                    repeat(20) {
                        wax.remember("Thread $n says $it", space = "$n")
                        assertTrue(wax.recall("what does thread $n say?", where = Where(spaces = listOf("$n"))).hits.isNotEmpty())
                    }
                } catch (e: Throwable) {
                    wrong.set(e)
                }
            }
        }
        all.forEach { it.join() }
        wrong.get()?.let { throw it }
        assertEquals(120L, wax.stats().current)
        // Whoever closes it waits for the others.
        val busy = List(4) { thread { kind { while (true) wax.recall("thread") } } }
        Thread.sleep(50)
        wax.close()
        busy.forEach { it.join() }
    }
}

/** Another program, which saves until it is killed. */
object Writer {
    @JvmStatic
    fun main(args: Array<String>) {
        val wax = Wax.open(File(args[0]))
        for (i in generateSequence(0) { it + 1 }) {
            val text = "${args[1]}, save $i"
            wax.remember(text)
            println(text)
            System.out.flush()
            // So that a quick computer does not save far more than a slow one can read.
            Thread.sleep(5)
        }
    }
}
