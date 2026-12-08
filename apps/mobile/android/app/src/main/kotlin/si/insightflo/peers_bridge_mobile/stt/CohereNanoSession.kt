package si.insightflo.peers_bridge_mobile.stt

import ai.onnxruntime.NodeInfo
import ai.onnxruntime.OnnxJavaType
import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OnnxValue
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import ai.onnxruntime.TensorInfo
import android.os.Handler
import android.os.HandlerThread
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.nio.IntBuffer
import java.nio.LongBuffer
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import org.json.JSONObject

class CohereNanoSession(
    private val modelDir: File,
) : AutoCloseable {
    private val workerThread = HandlerThread("CohereNanoStt").apply { start() }
    private val workerHandler = Handler(workerThread.looper)
    private val closed = AtomicBoolean(false)

    private var ortEnvironment: OrtEnvironment? = null
    private var encoderSession: OrtSession? = null
    private var cacheInitSession: OrtSession? = null
    private var decoderSession: OrtSession? = null
    private var frontend: MelFrontend? = null
    private var tokenizer: BpeTokenizer? = null
    private var runtimeConfig: RuntimeConfig? = null
    private var loaded = false

    private data class RuntimeConfig(
        val eosTokenId: Int,
        val maxLength: Int,
        val prompts: Map<String, Map<String, IntArray>>,
    )

    fun transcribeAsync(
        pcm: FloatArray,
        language: String?,
        mode: String?,
        onResult: (String) -> Unit,
        onError: (String) -> Unit,
    ) {
        if (closed.get()) {
            onError("local_stt_closed")
            return
        }
        val audioCopy = pcm.copyOf()
        workerHandler.post {
            if (closed.get()) {
                onError("local_stt_closed")
                return@post
            }
            try {
                onResult(transcribeBlocking(audioCopy, language, mode))
            } catch (error: Throwable) {
                onError(error.message ?: error.javaClass.simpleName)
            }
        }
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        workerHandler.post {
            closeResources()
            workerThread.quitSafely()
        }
    }

    private fun closeResources() {
        runCatching { encoderSession?.close() }
        runCatching { cacheInitSession?.close() }
        runCatching { decoderSession?.close() }
        encoderSession = null
        cacheInitSession = null
        decoderSession = null
        ortEnvironment = null
        frontend = null
        tokenizer = null
        runtimeConfig = null
        loaded = false
    }

    private fun transcribeBlocking(pcm: FloatArray, language: String?, mode: String?): String {
        ensureLoaded()
        val activeFrontend = frontend ?: throw IllegalStateException("missing_frontend")
        val activeConfig = runtimeConfig ?: throw IllegalStateException("missing_config")
        val chunks = activeFrontend.chunkRanges(pcm)
        val texts = ArrayList<String>()
        for (range in chunks) {
            val chunk = if (range[0] == 0 && range[1] == pcm.size) {
                pcm
            } else {
                pcm.copyOfRange(range[0], range[1])
            }
            val text = transcribeChunk(chunk, language, mode, activeConfig)
            if (text.isNotEmpty()) texts.add(text)
        }
        return texts.joinToString(" ").trim()
    }

    private fun ensureLoaded() {
        if (loaded) return
        val configFile = File(modelDir, "config.json")
        val frontendFile = File(modelDir, "frontend.f32")
        val tokenizerFile = File(modelDir, "tokenizer.json")
        if (!configFile.isFile || !frontendFile.isFile || !tokenizerFile.isFile) {
            throw IllegalStateException("local_model_not_installed")
        }
        val root = JSONObject(configFile.readText(Charsets.UTF_8))
        runtimeConfig = parseRuntimeConfig(root.getJSONObject("onnx_bundle"))
        frontend = MelFrontend(frontendFile.readBytes())
        tokenizer = BpeTokenizer(tokenizerFile.readText(Charsets.UTF_8))

        val env = OrtEnvironment.getEnvironment()
        runCatching { env.setTelemetry(false) }
        ortEnvironment = env
        try {
            encoderSession = createSession(env, File(modelDir, "encoder/model.onnx"), isDecoder = false)
            cacheInitSession = createSession(env, File(modelDir, "cache_init/model.onnx"), isDecoder = false)
            decoderSession = createSession(env, File(modelDir, "decoder/model.onnx"), isDecoder = true)
            loaded = true
        } catch (error: Throwable) {
            runCatching { encoderSession?.close() }
            runCatching { cacheInitSession?.close() }
            runCatching { decoderSession?.close() }
            encoderSession = null
            cacheInitSession = null
            decoderSession = null
            ortEnvironment = null
            throw error
        }
    }

    private fun createSession(env: OrtEnvironment, file: File, isDecoder: Boolean): OrtSession {
        if (!file.isFile) throw IllegalStateException("missing_onnx_graph:${file.path}")
        val options = OrtSession.SessionOptions()
        try {
            val cores = Runtime.getRuntime().availableProcessors()
            options.setOptimizationLevel(OrtSession.SessionOptions.OptLevel.ALL_OPT)
            options.setIntraOpNumThreads(minOf(4, maxOf(1, cores / 2)))
            options.setInterOpNumThreads(1)
            options.setMemoryPatternOptimization(true)
            options.setCPUArenaAllocator(isDecoder)
            return env.createSession(file.absolutePath, options)
        } finally {
            runCatching { options.close() }
        }
    }

    private fun parseRuntimeConfig(bundle: JSONObject): RuntimeConfig {
        val promptObject = bundle.getJSONObject("prompts")
        val prompts = LinkedHashMap<String, Map<String, IntArray>>()
        val languageKeys = promptObject.keys()
        while (languageKeys.hasNext()) {
            val language = languageKeys.next()
            val modesObject = promptObject.getJSONObject(language)
            val modes = LinkedHashMap<String, IntArray>()
            val modeKeys = modesObject.keys()
            while (modeKeys.hasNext()) {
                val mode = modeKeys.next()
                val array = modesObject.getJSONArray(mode)
                val ids = IntArray(array.length())
                for (i in 0 until array.length()) ids[i] = array.getInt(i)
                modes[mode] = ids
            }
            prompts[language] = modes
        }
        return RuntimeConfig(
            eosTokenId = bundle.optInt("eos_token_id", 3),
            maxLength = bundle.optInt("max_length", 512),
            prompts = prompts,
        )
    }

    private fun transcribeChunk(
        pcm: FloatArray,
        language: String?,
        mode: String?,
        config: RuntimeConfig,
    ): String {
        val env = ortEnvironment ?: throw IllegalStateException("missing_ort_environment")
        val encoder = encoderSession ?: throw IllegalStateException("missing_encoder")
        val cacheInit = cacheInitSession ?: throw IllegalStateException("missing_cache_init")
        val decoder = decoderSession ?: throw IllegalStateException("missing_decoder")
        val activeFrontend = frontend ?: throw IllegalStateException("missing_frontend")
        val activeTokenizer = tokenizer ?: throw IllegalStateException("missing_tokenizer")

        val features = activeFrontend.extractFeatures(pcm)
        var inputFeaturesTensor: OnnxTensor? = null
        var inputMaskTensor: OnnxTensor? = null
        var hiddenStateTensor: OnnxTensor? = null
        var encoderMaskTensor: OnnxTensor? = null
        val crossCacheTensors = LinkedHashMap<String, OnnxTensor>()
        var encoderMaskValues: IntArray? = null

        try {
            inputFeaturesTensor = OnnxTensor.createTensor(
                env,
                FloatBuffer.wrap(features.data),
                features.shape,
            )
            val maskBytes = ByteArray(features.attentionMask.size) { index ->
                if (features.attentionMask[index]) 1 else 0
            }
            inputMaskTensor = OnnxTensor.createTensor(
                env,
                ByteBuffer.wrap(maskBytes),
                longArrayOf(1L, features.attentionMask.size.toLong()),
                OnnxJavaType.BOOL,
            )

            var encoderResult: OrtSession.Result? = null
            try {
                encoderResult = runCanonical(
                    encoder,
                    mapOf(
                        "input_features" to inputFeaturesTensor,
                        "attention_mask" to inputMaskTensor,
                    ),
                )
                for ((outputName, outputValue) in encoderResult) {
                    when (canonical(outputName)) {
                        "last_hidden_state" -> hiddenStateTensor = copyFloatTensor(env, outputValue)
                        "attention_mask" -> {
                            encoderMaskTensor = copyPrimitiveTensor(env, outputValue)
                            encoderMaskValues = readMaskValues(outputValue)
                        }
                    }
                }
            } finally {
                runCatching { encoderResult?.close() }
            }
            val hidden = hiddenStateTensor ?: throw IllegalStateException("missing_encoder_hidden_state")
            val encodedMask = encoderMaskTensor ?: throw IllegalStateException("missing_encoder_attention_mask")
            val maskValues = encoderMaskValues ?: throw IllegalStateException("missing_encoder_attention_mask")

            var cacheInitResult: OrtSession.Result? = null
            try {
                cacheInitResult = runCanonical(
                    cacheInit,
                    mapOf(
                        "encoder_outputs.last_hidden_state" to hidden,
                        "encoder_outputs.attention_mask" to encodedMask,
                    ),
                )
                for ((outputName, outputValue) in cacheInitResult) {
                    crossCacheTensors[canonical(outputName)] = copyFloatTensor(env, outputValue)
                }
            } finally {
                runCatching { cacheInitResult?.close() }
            }
            if (crossCacheTensors.isEmpty()) {
                throw IllegalStateException("missing_cross_attention_cache")
            }

            val prompt = selectPrompt(config, language, mode)
            val generated = if ("position_ids" in decoder.inputNames) {
                decodeMerged(decoder, env, crossCacheTensors, maskValues, prompt, config)
            } else {
                decodeSingleToken(decoder, env, crossCacheTensors, encodedMask, prompt, config)
            }
            return activeTokenizer.decode(generated.toList())
        } finally {
            runCatching { inputFeaturesTensor?.close() }
            runCatching { inputMaskTensor?.close() }
            runCatching { hiddenStateTensor?.close() }
            runCatching { encoderMaskTensor?.close() }
            crossCacheTensors.values.forEach { tensor -> runCatching { tensor.close() } }
        }
    }

    private fun decodeMerged(
        decoder: OrtSession,
        env: OrtEnvironment,
        crossCache: Map<String, OnnxTensor>,
        encoderMaskValues: IntArray,
        prompt: IntArray,
        config: RuntimeConfig,
    ): IntArray {
        val values = LinkedHashMap<String, OnnxTensor>()
        values.putAll(crossCache)
        val selfCacheTensors = LinkedHashMap<String, OnnxTensor>()
        var crossBiasTensor: OnnxTensor? = null
        val generated = ArrayList<Int>()

        try {
            val crossBias = FloatArray(encoderMaskValues.size) { index ->
                if (encoderMaskValues[index] != 0) 0f else -1e4f
            }
            crossBiasTensor = OnnxTensor.createTensor(
                env,
                FloatBuffer.wrap(crossBias),
                longArrayOf(1L, 1L, 1L, encoderMaskValues.size.toLong()),
            )
            values["cross_bias"] = crossBiasTensor

            val inputInfo = decoder.inputInfo
            for ((inputName, nodeInfo) in inputInfo) {
                if (!inputName.startsWith("past_key_values.")) continue
                val tensorInfo = nodeInfo.info as? TensorInfo ?: continue
                val heads = dimensionAsPositiveInt(tensorInfo, 1)
                val headDim = dimensionAsPositiveInt(tensorInfo, 3)
                val zeroTensor = createZeroFloatTensor(env, longArrayOf(1L, heads.toLong(), 0L, headDim.toLong()))
                selfCacheTensors[inputName] = zeroTensor
                values[inputName] = zeroTensor
            }

            var tokens = prompt.copyOf()
            var position = 0
            val generationLimit = maxOf(0, config.maxLength - prompt.size)
            for (step in 0 until generationLimit) {
                if (closed.get()) throw IllegalStateException("local_stt_closed")
                var inputIdsTensor: OnnxTensor? = null
                var positionTensor: OnnxTensor? = null
                var nextToken = -1
                val newSelfCaches = LinkedHashMap<String, OnnxTensor>()
                var result: OrtSession.Result? = null
                try {
                    inputIdsTensor = createTokenTensor(env, tokens)
                    val positions = IntArray(tokens.size) { position + it }
                    positionTensor = createTokenTensor(env, positions)
                    values["input_ids"] = inputIdsTensor
                    values["position_ids"] = positionTensor

                    result = runCanonical(decoder, values)
                    val presentOutputs = ArrayList<Pair<String, OnnxValue>>()
                    for ((outputName, outputValue) in result) {
                        val outputCanonical = canonical(outputName)
                        if (outputCanonical == "logits") {
                            nextToken = argmaxLastToken(outputValue)
                        } else if (outputCanonical.startsWith("present.")) {
                            presentOutputs.add(outputCanonical to outputValue)
                        }
                    }
                    if (nextToken < 0) throw IllegalStateException("missing_decoder_logits")

                    if (nextToken != config.eosTokenId) {
                        try {
                            for ((outputCanonical, outputValue) in presentOutputs) {
                                val cacheName = "past_key_values." + outputCanonical.removePrefix("present.")
                                val copied = copyFloatTensor(env, outputValue)
                                newSelfCaches.put(cacheName, copied)?.let { replaced ->
                                    runCatching { replaced.close() }
                                }
                            }
                        } catch (error: Throwable) {
                            newSelfCaches.values.forEach { tensor -> runCatching { tensor.close() } }
                            newSelfCaches.clear()
                            throw error
                        }
                        adoptCacheTensors(newSelfCaches, selfCacheTensors, values)
                    }
                } catch (error: Throwable) {
                    newSelfCaches.values.forEach { tensor -> runCatching { tensor.close() } }
                    newSelfCaches.clear()
                    throw error
                } finally {
                    runCatching { result?.close() }
                    runCatching { inputIdsTensor?.close() }
                    runCatching { positionTensor?.close() }
                }

                if (nextToken == config.eosTokenId) break
                generated.add(nextToken)
                position += tokens.size
                tokens = intArrayOf(nextToken)
            }
            return generated.toIntArray()
        } finally {
            selfCacheTensors.values.forEach { tensor -> runCatching { tensor.close() } }
            runCatching { crossBiasTensor?.close() }
        }
    }

    private fun decodeSingleToken(
        decoder: OrtSession,
        env: OrtEnvironment,
        crossCache: Map<String, OnnxTensor>,
        encoderMaskTensor: OnnxTensor,
        prompt: IntArray,
        config: RuntimeConfig,
    ): IntArray {
        val values = LinkedHashMap<String, OnnxTensor>()
        values.putAll(crossCache)
        values["encoder_outputs.attention_mask"] = encoderMaskTensor
        val ownedCaches = LinkedHashMap<String, OnnxTensor>()

        try {
            for ((inputName, nodeInfo) in decoder.inputInfo) {
                val canonicalInput = canonical(inputName)
                if (!canonicalInput.contains("self_attention_cache")) continue
                val tensorInfo = nodeInfo.info as? TensorInfo ?: continue
                val heads = dimensionAsPositiveInt(tensorInfo, 1)
                val headDim = dimensionAsPositiveInt(tensorInfo, 3)
                val zeroTensor = createZeroFloatTensor(env, longArrayOf(1L, heads.toLong(), 0L, headDim.toLong()))
                ownedCaches[canonicalInput] = zeroTensor
                values[canonicalInput] = zeroTensor
            }

            fun step(token: Int, copyCachesOnEos: Boolean): Int {
                if (closed.get()) throw IllegalStateException("local_stt_closed")
                var tokenTensor: OnnxTensor? = null
                val newCaches = LinkedHashMap<String, OnnxTensor>()
                var result: OrtSession.Result? = null
                try {
                    tokenTensor = createTokenTensor(env, intArrayOf(token))
                    values["decoder_input_ids"] = tokenTensor
                    result = runCanonical(decoder, values)

                    var nextToken = -1
                    val cacheOutputs = ArrayList<Pair<String, OnnxValue>>()
                    for ((outputName, outputValue) in result) {
                        val outputCanonical = canonical(outputName)
                        if (outputCanonical == "logits") {
                            nextToken = argmaxFlat(outputValue)
                        } else if (outputCanonical.startsWith("cache.")) {
                            cacheOutputs.add(outputCanonical to outputValue)
                        }
                    }
                    if (nextToken < 0) throw IllegalStateException("missing_decoder_logits")

                    if (nextToken != config.eosTokenId || copyCachesOnEos) {
                        try {
                            for ((outputCanonical, outputValue) in cacheOutputs) {
                                val copied = copyFloatTensor(env, outputValue)
                                newCaches.put(outputCanonical, copied)?.let { replaced ->
                                    runCatching { replaced.close() }
                                }
                            }
                        } catch (error: Throwable) {
                            newCaches.values.forEach { tensor -> runCatching { tensor.close() } }
                            newCaches.clear()
                            throw error
                        }
                        adoptCacheTensors(newCaches, ownedCaches, values)
                    }
                    return nextToken
                } catch (error: Throwable) {
                    newCaches.values.forEach { tensor -> runCatching { tensor.close() } }
                    newCaches.clear()
                    throw error
                } finally {
                    runCatching { result?.close() }
                    runCatching { tokenTensor?.close() }
                }
            }

            var nextToken = -1
            for (token in prompt) {
                if (closed.get()) throw IllegalStateException("local_stt_closed")
                nextToken = step(token, copyCachesOnEos = true)
            }
            val generated = ArrayList<Int>()
            val generationLimit = maxOf(0, config.maxLength - prompt.size)
            for (ignored in 0 until generationLimit) {
                if (closed.get()) throw IllegalStateException("local_stt_closed")
                if (nextToken == config.eosTokenId) break
                generated.add(nextToken)
                nextToken = step(nextToken, copyCachesOnEos = false)
            }
            return generated.toIntArray()
        } finally {
            ownedCaches.values.forEach { tensor -> runCatching { tensor.close() } }
        }
    }

    private fun adoptCacheTensors(
        newCaches: LinkedHashMap<String, OnnxTensor>,
        ownedCaches: LinkedHashMap<String, OnnxTensor>,
        values: LinkedHashMap<String, OnnxTensor>,
    ) {
        val cacheNames = ArrayList(newCaches.keys)
        for (cacheName in cacheNames) {
            val tensor = newCaches.getValue(cacheName)
            values[cacheName] = tensor
            val replaced = ownedCaches.put(cacheName, tensor)
            newCaches.remove(cacheName)
            if (replaced !== tensor) {
                runCatching { replaced?.close() }
            }
        }
    }

    private fun selectPrompt(config: RuntimeConfig, language: String?, mode: String?): IntArray {
        val normalized = normalizeLanguage(language, config.prompts.keys)
        val modeName = if (mode.equals("clean", ignoreCase = true)) "clean" else "verbatim"
        val byLanguage = config.prompts[normalized] ?: config.prompts["ko"] ?: throw IllegalStateException("missing_prompt_language")
        return byLanguage[modeName] ?: byLanguage["verbatim"] ?: throw IllegalStateException("missing_prompt_mode")
    }

    private fun normalizeLanguage(language: String?, available: Set<String>): String {
        val raw = language.orEmpty().trim().lowercase(Locale.ROOT).replace('_', '-')
        if (raw.isEmpty() || raw == "auto") return if ("auto" in available) "auto" else "ko"
        val primary = raw.substringBefore('-')
        return if (primary in available) primary else "ko"
    }

    private fun runCanonical(
        session: OrtSession,
        values: Map<String, OnnxTensor>,
    ): OrtSession.Result {
        val feeds = LinkedHashMap<String, OnnxTensor>()
        for (inputName in session.inputNames) {
            val tensor = values[inputName] ?: values[canonical(inputName)]
                ?: throw IllegalStateException("missing_onnx_input:$inputName")
            feeds[inputName] = tensor
        }
        return session.run(feeds)
    }

    private fun canonical(name: String): String {
        return name.removePrefix("input.").removePrefix("output.")
    }

    private fun dimensionAsPositiveInt(info: TensorInfo, index: Int): Int {
        val shape = info.shape
        if (index < shape.size && shape[index] > 0L && shape[index] <= Int.MAX_VALUE) {
            return shape[index].toInt()
        }
        val names = info.dimensionNames
        if (names != null && index < names.size) {
            val parsed = names[index]?.toIntOrNull()
            if (parsed != null && parsed > 0) return parsed
        }
        throw IllegalStateException("unknown_static_cache_dimension:$index")
    }

    private fun createZeroFloatTensor(env: OrtEnvironment, shape: LongArray): OnnxTensor {
        val count = shape.fold(1L) { acc, dim -> acc * maxOf(0L, dim) }
        val buffer = if (count == 0L) {
            FloatBuffer.allocate(0)
        } else {
            val direct = ByteBuffer.allocateDirect(count.toInt() * 4)
                .order(ByteOrder.nativeOrder())
                .asFloatBuffer()
            while (direct.hasRemaining()) direct.put(0f)
            direct.flip()
            direct
        }
        return OnnxTensor.createTensor(env, buffer, shape)
    }

    private fun createTokenTensor(
        env: OrtEnvironment,
        tokens: IntArray,
    ): OnnxTensor {
        val longs = LongArray(tokens.size) { tokens[it].toLong() }
        return OnnxTensor.createTensor(
            env,
            LongBuffer.wrap(longs),
            longArrayOf(1L, tokens.size.toLong()),
        )
    }

    private fun copyFloatTensor(env: OrtEnvironment, value: OnnxValue): OnnxTensor {
        val tensor = value as? OnnxTensor ?: throw IllegalStateException("output_is_not_tensor")
        val info = tensor.info as? TensorInfo ?: throw IllegalStateException("tensor_info_missing")
        if (info.type != OnnxJavaType.FLOAT) throw IllegalStateException("expected_float_tensor")
        val count = info.numElements.toInt()
        val source = tensor.floatBuffer.duplicate()
        source.position(0)
        val target = if (count == 0) {
            FloatBuffer.allocate(0)
        } else {
            ByteBuffer.allocateDirect(count * 4)
                .order(ByteOrder.nativeOrder())
                .asFloatBuffer()
        }
        for (i in 0 until count) {
            if (!source.hasRemaining()) throw IllegalStateException("truncated_float_tensor_copy")
            target.put(source.get())
        }
        target.flip()
        return OnnxTensor.createTensor(env, target, info.shape)
    }

    private fun copyPrimitiveTensor(env: OrtEnvironment, value: OnnxValue): OnnxTensor {
        val tensor = value as? OnnxTensor ?: throw IllegalStateException("output_is_not_tensor")
        val info = tensor.info as? TensorInfo ?: throw IllegalStateException("tensor_info_missing")
        return when (info.type) {
            OnnxJavaType.FLOAT -> copyFloatTensor(env, value)
            OnnxJavaType.INT32 -> copyInt32Tensor(env, tensor, info)
            OnnxJavaType.INT64 -> copyInt64Tensor(env, tensor, info)
            OnnxJavaType.BOOL -> copyBoolTensor(env, tensor, info)
            else -> throw IllegalStateException("unsupported_tensor_type:${info.type}")
        }
    }

    private fun copyInt32Tensor(env: OrtEnvironment, tensor: OnnxTensor, info: TensorInfo): OnnxTensor {
        val count = info.numElements.toInt()
        val source = tensor.intBuffer.duplicate()
        source.position(0)
        val target = if (count == 0) {
            IntBuffer.allocate(0)
        } else {
            ByteBuffer.allocateDirect(count * 4)
                .order(ByteOrder.nativeOrder())
                .asIntBuffer()
        }
        for (i in 0 until count) {
            if (!source.hasRemaining()) throw IllegalStateException("truncated_int32_tensor_copy")
            target.put(source.get())
        }
        target.flip()
        return OnnxTensor.createTensor(env, target, info.shape)
    }

    private fun copyInt64Tensor(env: OrtEnvironment, tensor: OnnxTensor, info: TensorInfo): OnnxTensor {
        val count = info.numElements.toInt()
        val source = tensor.longBuffer.duplicate()
        source.position(0)
        val target = if (count == 0) {
            LongBuffer.allocate(0)
        } else {
            ByteBuffer.allocateDirect(count * 8)
                .order(ByteOrder.nativeOrder())
                .asLongBuffer()
        }
        for (i in 0 until count) {
            if (!source.hasRemaining()) throw IllegalStateException("truncated_int64_tensor_copy")
            target.put(source.get())
        }
        target.flip()
        return OnnxTensor.createTensor(env, target, info.shape)
    }

    private fun copyBoolTensor(env: OrtEnvironment, tensor: OnnxTensor, info: TensorInfo): OnnxTensor {
        val count = info.numElements.toInt()
        val source = tensor.byteBuffer.duplicate()
        source.position(0)
        val target = if (count == 0) {
            ByteBuffer.allocate(0)
        } else {
            ByteBuffer.allocateDirect(count)
        }
        for (i in 0 until count) {
            if (!source.hasRemaining()) throw IllegalStateException("truncated_bool_tensor_copy")
            target.put(source.get())
        }
        target.flip()
        return OnnxTensor.createTensor(env, target, info.shape, OnnxJavaType.BOOL)
    }

    private fun readMaskValues(value: OnnxValue): IntArray {
        val tensor = value as? OnnxTensor ?: throw IllegalStateException("mask_is_not_tensor")
        val info = tensor.info as? TensorInfo ?: throw IllegalStateException("tensor_info_missing")
        val count = info.numElements.toInt()
        val output = IntArray(count)
        when (info.type) {
            OnnxJavaType.INT32 -> {
                val buffer = tensor.intBuffer.duplicate()
                buffer.position(0)
                for (i in 0 until count) output[i] = buffer.get()
            }
            OnnxJavaType.INT64 -> {
                val buffer = tensor.longBuffer.duplicate()
                buffer.position(0)
                for (i in 0 until count) output[i] = buffer.get().toInt()
            }
            OnnxJavaType.BOOL -> {
                val buffer = tensor.byteBuffer.duplicate()
                buffer.position(0)
                for (i in 0 until count) output[i] = if (buffer.get().toInt() != 0) 1 else 0
            }
            else -> throw IllegalStateException("unsupported_attention_mask_type:${info.type}")
        }
        return output
    }

    private fun argmaxLastToken(value: OnnxValue): Int {
        val tensor = value as? OnnxTensor ?: throw IllegalStateException("logits_is_not_tensor")
        val info = tensor.info as? TensorInfo ?: throw IllegalStateException("tensor_info_missing")
        val shape = info.shape
        require(shape.size == 3) { "decoder logits must be [batch, sequence, vocab]" }
        val sequenceLength = shape[1].toInt()
        val vocabSize = shape[2].toInt()
        require(sequenceLength > 0 && vocabSize > 0) { "invalid logits shape" }
        val offset = (sequenceLength - 1) * vocabSize
        val buffer = tensor.floatBuffer.duplicate()
        buffer.position(0)
        var bestIndex = 0
        var bestValue = Float.NEGATIVE_INFINITY
        for (i in 0 until vocabSize) {
            val item = buffer.get(offset + i)
            if (item > bestValue) {
                bestValue = item
                bestIndex = i
            }
        }
        return bestIndex
    }

    private fun argmaxFlat(value: OnnxValue): Int {
        val tensor = value as? OnnxTensor ?: throw IllegalStateException("logits_is_not_tensor")
        val buffer = tensor.floatBuffer.duplicate()
        buffer.position(0)
        var bestIndex = 0
        var bestValue = Float.NEGATIVE_INFINITY
        for (i in 0 until buffer.remaining()) {
            val item = buffer.get(i)
            if (item > bestValue) {
                bestValue = item
                bestIndex = i
            }
        }
        return bestIndex
    }
}
