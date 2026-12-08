package si.insightflo.peers_bridge_mobile.stt

import java.io.ByteArrayOutputStream
import java.nio.charset.StandardCharsets
import org.json.JSONObject

class BpeTokenizer(tokenizerJson: String) {
    private val vocab: Array<String?>
    private val specialIds: Set<Int>

    init {
        val root = JSONObject(tokenizerJson)
        val model = root.getJSONObject("model")
        val vocabObject = model.getJSONObject("vocab")
        var maxId = -1
        val keys = vocabObject.keys()
        while (keys.hasNext()) {
            val token = keys.next()
            maxId = maxOf(maxId, vocabObject.getInt(token))
        }
        require(maxId >= 0) { "tokenizer vocab is empty" }
        val parsedVocab = arrayOfNulls<String>(maxId + 1)
        val secondPassKeys = vocabObject.keys()
        while (secondPassKeys.hasNext()) {
            val token = secondPassKeys.next()
            parsedVocab[vocabObject.getInt(token)] = token
        }
        vocab = parsedVocab

        val specials = HashSet<Int>()
        val added = root.optJSONArray("added_tokens")
        if (added != null) {
            for (i in 0 until added.length()) {
                val item = added.optJSONObject(i) ?: continue
                if (item.optBoolean("special", false)) {
                    specials.add(item.getInt("id"))
                }
            }
        }
        specialIds = specials
    }

    fun decode(tokenIds: List<Int>): String {
        val bytes = ByteArrayOutputStream()
        for (id in tokenIds) {
            if (id in specialIds || id !in vocab.indices) continue
            val token = vocab[id] ?: continue
            val replaced = token.replace('\u2581', ' ')
            val byteMatch = BYTE_FALLBACK_REGEX.matchEntire(replaced)
            if (byteMatch != null) {
                bytes.write(byteMatch.groupValues[1].toInt(16))
            } else {
                val encoded = replaced.toByteArray(StandardCharsets.UTF_8)
                bytes.write(encoded, 0, encoded.size)
            }
        }
        val text = String(bytes.toByteArray(), StandardCharsets.UTF_8)
        val withoutOneLeadingSpace = if (text.startsWith(' ')) text.substring(1) else text
        return withoutOneLeadingSpace.trim()
    }

    companion object {
        private val BYTE_FALLBACK_REGEX = Regex("^<0x([0-9A-Fa-f]{2})>$")
    }
}
