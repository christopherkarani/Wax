package io.github.christopherkarani.wax.demo

import android.app.Activity
import android.os.Bundle
import android.text.InputType
import android.view.View
import android.view.WindowInsets
import android.view.inputmethod.EditorInfo
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import io.github.christopherkarani.wax.NewMemory
import io.github.christopherkarani.wax.Wax
import java.io.File
import java.util.concurrent.Executors

/** Saves texts, and finds them again by what they mean. */
class MainActivity : Activity() {
    /** Wax waits until something is done, so nothing of it runs where the screen is drawn. */
    private val background = Executors.newSingleThreadExecutor()
    private lateinit var wax: Wax

    private lateinit var state: TextView
    private lateinit var question: EditText
    private lateinit var text: EditText
    private lateinit var found: LinearLayout

    override fun onCreate(saved: Bundle?) {
        super.onCreate(saved)
        val page = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        fun <T : View> add(view: T) = view.also { page.addView(it) }
        fun button(name: String, what: () -> Unit) = add(Button(this).apply {
            text = name
            isAllCaps = false
            setOnClickListener { what() }
        })

        add(label("Wax", 34f))
        state = add(label("Starting…"))
        question = add(EditText(this).apply {
            hint = "Ask in your own words"
            inputType = InputType.TYPE_CLASS_TEXT
            imeOptions = EditorInfo.IME_ACTION_SEARCH
            setOnEditorActionListener { _, _, _ -> ask().let { true } }
        })
        button("Ask") { ask() }
        found = add(LinearLayout(this).apply { orientation = LinearLayout.VERTICAL })
        text = add(EditText(this).apply { hint = "Something to remember" })
        button("Save") { save(listOf(text.text.toString())) }
        button("Save ${EXAMPLES.size} examples") { save(EXAMPLES) }
        setContentView(ScrollView(this).apply { addView(page) })
        val space = (20 * resources.displayMetrics.density).toInt()
        page.setPadding(space, space, space, space)
        // The page is drawn under the bars of the system and under the keyboard.
        page.setOnApplyWindowInsetsListener { _, insets ->
            if (android.os.Build.VERSION.SDK_INT >= 30) {
                val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.ime())
                page.setPadding(space + bars.left, space + bars.top, space + bars.right, space + bars.bottom)
            }
            insets
        }
        work {
            wax = Wax.open(File(noBackupFilesDir, "memory.wax"))
            count()
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        background.execute { if (::wax.isInitialized) wax.close() }
        background.shutdown()
    }

    private fun label(text: String, size: Float = 16f) = TextView(this).apply {
        this.text = text
        textSize = size
        setPadding(0, 12, 0, 12)
        setTextIsSelectable(true)
    }

    /** Does something in the background, and says what is wrong if it fails. */
    private fun work(what: () -> Unit) = background.execute {
        try {
            what()
        } catch (e: Exception) {
            show("${e.message}")
        }
    }

    private fun show(what: String) = runOnUiThread { state.text = what }

    private fun count() = show("${wax.stats().current} memories, all on this device")

    private fun save(texts: List<String>) = work {
        // With a key, the same example is not saved twice.
        wax.rememberAll(texts.map { NewMemory(it, key = it) })
        runOnUiThread { text.text.clear() }
        count()
    }

    private fun ask() {
        val asked = question.text.toString()
        work {
            val answer = wax.recall(asked, limit = 5)
            show("Found in %.0f ms".format(answer.took.total - answer.took.waiting))
            runOnUiThread {
                found.removeAllViews()
                for (hit in answer.hits) found.addView(label("${(hit.score * 100).toInt()}%  ${hit.text}"))
            }
        }
    }
}

private val EXAMPLES = listOf(
    "Priya is allergic to peanuts, so no satay when she comes over.",
    "The rent is due on the first of every month, by bank transfer.",
    "We moved the weekly planning meeting from Monday to Wednesday at ten.",
    "The spare key is under the blue flower pot next to the garage.",
    "Dad's surgery went well and he comes home on Friday.",
    "The staging database is wiped every Sunday night.",
    "Tomás speaks Portuguese and Spanish, but his French is rusty.",
    "The car needs new brake pads before the winter.",
    "Our flight to Lisbon leaves at 6:40 in the morning on the 14th.",
    "The Wi-Fi at the cabin is slow, so download films before we go.",
)
