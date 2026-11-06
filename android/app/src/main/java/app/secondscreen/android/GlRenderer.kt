package app.secondscreen.android

import android.graphics.SurfaceTexture
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLSurface
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import android.view.Surface
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Draws decoded frames into the window with exact texel addressing.
 *
 * Decoders allocate buffers aligned to 16 or more pixels (3000 wide becomes 3008) and mark the real picture with a
 * crop rectangle. Some compositors resample a cropped buffer when they also have to rotate it (for example a
 * portrait-native tablet held in landscape), shifting fine detail by up to a pixel. Here the decoder renders into a
 * SurfaceTexture and this class samples exactly the picture's texel centers into a window-sized buffer, so the
 * compositor only ever sees an uncropped, unscaled buffer.
 */
class GlRenderer {
    /** Called on the render thread after a frame was handed to the display (system nanoTime). */
    var onFrameShown: ((frameId: Long, shownAtNanos: Long) -> Unit)? = null

    private val thread = HandlerThread("SecondScreen GL", Process.THREAD_PRIORITY_URGENT_DISPLAY).apply { start() }
    private val handler = Handler(thread.looper)
    private var display: EGLDisplay = EGL14.EGL_NO_DISPLAY
    private var context: EGLContext = EGL14.EGL_NO_CONTEXT
    private var config: EGLConfig? = null
    private var offscreen: EGLSurface = EGL14.EGL_NO_SURFACE
    private var window: EGLSurface = EGL14.EGL_NO_SURFACE
    private var windowWidth = 0
    private var windowHeight = 0
    private var texture = 0
    private var program = 0
    private var positionLocation = 0
    private var texCoordLocation = 0
    private lateinit var surfaceTexture: SurfaceTexture
    private val transform = FloatArray(16)
    private val vertices: FloatBuffer = ByteBuffer.allocateDirect(16 * 4).order(ByteOrder.nativeOrder()).asFloatBuffer()
    private var hasFrame = false

    // Picture geometry (render thread).
    private var contentWidth = 0
    private var contentHeight = 0
    private var bufferWidth = 0
    private var bufferHeight = 0
    private var cropLeft = 0
    private var cropTop = 0

    /** The surface the decoder renders into. */
    lateinit var decoderSurface: Surface
        private set

    init {
        runOnRenderThread {
            setUpEgl()
            texture = createExternalTexture()
            program = createProgram()
            positionLocation = GLES20.glGetAttribLocation(program, "aPosition")
            texCoordLocation = GLES20.glGetAttribLocation(program, "aTexCoord")
            surfaceTexture = SurfaceTexture(texture)
            surfaceTexture.setOnFrameAvailableListener({ drawNewFrame() }, handler)
            decoderSurface = Surface(surfaceTexture)
        }
    }

    /** Size of the stream picture; until the decoder reports its buffer layout, assume an unaligned buffer. */
    fun setStream(width: Int, height: Int) = handler.post {
        contentWidth = width
        contentHeight = height
        bufferWidth = width
        bufferHeight = height
        cropLeft = 0
        cropTop = 0
        hasFrame = false
    }

    /** The decoder's real buffer size and picture offset (from its output format). */
    fun setBufferGeometry(width: Int, height: Int, cropLeft: Int, cropTop: Int) = handler.post {
        bufferWidth = width
        bufferHeight = height
        this.cropLeft = cropLeft
        this.cropTop = cropTop
    }

    fun attach(surface: Surface) = runOnRenderThread {
        releaseWindow()
        window = EGL14.eglCreateWindowSurface(display, config, surface, intArrayOf(EGL14.EGL_NONE), 0)
        check(window != EGL14.EGL_NO_SURFACE) { "eglCreateWindowSurface failed: ${EGL14.eglGetError()}" }
        EGL14.eglMakeCurrent(display, window, window, context)
        querySize()
        drawCurrent()
    }

    fun resize() = handler.post {
        querySize()
        drawCurrent()
    }

    /** Must complete before the SurfaceView's surface goes away. */
    fun detach() = runOnRenderThread { releaseWindow() }

    fun clear() = handler.post {
        hasFrame = false
        drawCurrent()
    }

    fun release() {
        runOnRenderThread {
            releaseWindow()
            decoderSurface.release()
            surfaceTexture.release()
            GLES20.glDeleteTextures(1, intArrayOf(texture), 0)
            GLES20.glDeleteProgram(program)
            EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
            EGL14.eglDestroySurface(display, offscreen)
            EGL14.eglDestroyContext(display, context)
            EGL14.eglTerminate(display)
        }
        thread.quitSafely()
    }

    private fun drawNewFrame() {
        surfaceTexture.updateTexImage()
        hasFrame = true
        val frameId = surfaceTexture.timestamp / 1000 // MediaCodec presentation time (µs) carries the frame id
        if (drawCurrent()) onFrameShown?.invoke(frameId, System.nanoTime())
    }

    /** Returns true when a frame was presented to the window. */
    private fun drawCurrent(): Boolean {
        if (window == EGL14.EGL_NO_SURFACE || windowWidth == 0 || windowHeight == 0) return false
        GLES20.glViewport(0, 0, windowWidth, windowHeight)
        GLES20.glClearColor(0f, 0f, 0f, 1f)
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
        if (hasFrame && contentWidth > 0 && contentHeight > 0 && bufferWidth > 0 && bufferHeight > 0) {
            // One picture pixel per window pixel when it fits (the normal case); otherwise scale to fit.
            val scale = minOf(1f, minOf(windowWidth.toFloat() / contentWidth, windowHeight.toFloat() / contentHeight))
            val pixelExact = scale == 1f
            val drawWidth = if (pixelExact) contentWidth else (contentWidth * scale).toInt()
            val drawHeight = if (pixelExact) contentHeight else (contentHeight * scale).toInt()
            val x = (windowWidth - drawWidth) / 2
            val y = (windowHeight - drawHeight) / 2

            // Texture coordinates of the picture's outer edges. Interpolated across a viewport of exactly
            // drawWidth pixels, each fragment center lands on a texel center.
            surfaceTexture.getTransformMatrix(transform)
            val flipped = transform[5] < 0 // the usual case: buffer rows are stored top-down
            val left = cropLeft.toFloat() / bufferWidth
            val right = (cropLeft + contentWidth).toFloat() / bufferWidth
            val top = cropTop.toFloat() / bufferHeight
            val bottom = (cropTop + contentHeight).toFloat() / bufferHeight
            val tTop = if (flipped) top else 1f - top
            val tBottom = if (flipped) bottom else 1f - bottom
            vertices.clear()
            vertices.put(floatArrayOf(
                -1f, -1f, left, tBottom,
                1f, -1f, right, tBottom,
                -1f, 1f, left, tTop,
                1f, 1f, right, tTop,
            ))
            GLES20.glViewport(x, y, drawWidth, drawHeight)
            GLES20.glUseProgram(program)
            GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
            GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, texture)
            val filter = if (pixelExact) GLES20.GL_NEAREST else GLES20.GL_LINEAR
            GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER, filter)
            GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER, filter)
            vertices.position(0)
            GLES20.glVertexAttribPointer(positionLocation, 2, GLES20.GL_FLOAT, false, 16, vertices)
            GLES20.glEnableVertexAttribArray(positionLocation)
            vertices.position(2)
            GLES20.glVertexAttribPointer(texCoordLocation, 2, GLES20.GL_FLOAT, false, 16, vertices)
            GLES20.glEnableVertexAttribArray(texCoordLocation)
            GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        }
        return EGL14.eglSwapBuffers(display, window)
    }

    private fun querySize() {
        if (window == EGL14.EGL_NO_SURFACE) return
        val value = IntArray(1)
        EGL14.eglQuerySurface(display, window, EGL14.EGL_WIDTH, value, 0)
        windowWidth = value[0]
        EGL14.eglQuerySurface(display, window, EGL14.EGL_HEIGHT, value, 0)
        windowHeight = value[0]
    }

    private fun releaseWindow() {
        if (window == EGL14.EGL_NO_SURFACE) return
        EGL14.eglMakeCurrent(display, offscreen, offscreen, context)
        EGL14.eglDestroySurface(display, window)
        window = EGL14.EGL_NO_SURFACE
        windowWidth = 0
        windowHeight = 0
    }

    private fun setUpEgl() {
        display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        val version = IntArray(2)
        check(EGL14.eglInitialize(display, version, 0, version, 1)) { "eglInitialize failed" }
        val attributes = intArrayOf(
            EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8, EGL14.EGL_BLUE_SIZE, 8, EGL14.EGL_ALPHA_SIZE, 8,
            EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
            EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT or EGL14.EGL_PBUFFER_BIT,
            EGL14.EGL_NONE,
        )
        val configs = arrayOfNulls<EGLConfig>(1)
        val count = IntArray(1)
        check(EGL14.eglChooseConfig(display, attributes, 0, configs, 0, 1, count, 0) && count[0] > 0) { "no EGL config" }
        config = configs[0]
        context = EGL14.eglCreateContext(display, config, EGL14.EGL_NO_CONTEXT, intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE), 0)
        check(context != EGL14.EGL_NO_CONTEXT) { "eglCreateContext failed" }
        offscreen = EGL14.eglCreatePbufferSurface(display, config, intArrayOf(EGL14.EGL_WIDTH, 1, EGL14.EGL_HEIGHT, 1, EGL14.EGL_NONE), 0)
        EGL14.eglMakeCurrent(display, offscreen, offscreen, context)
    }

    private fun createExternalTexture(): Int {
        val names = IntArray(1)
        GLES20.glGenTextures(1, names, 0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, names[0])
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
        return names[0]
    }

    private fun createProgram(): Int {
        fun compile(type: Int, source: String): Int {
            val shader = GLES20.glCreateShader(type)
            GLES20.glShaderSource(shader, source)
            GLES20.glCompileShader(shader)
            val status = IntArray(1)
            GLES20.glGetShaderiv(shader, GLES20.GL_COMPILE_STATUS, status, 0)
            check(status[0] != 0) { "shader compile failed: ${GLES20.glGetShaderInfoLog(shader)}" }
            return shader
        }
        val program = GLES20.glCreateProgram()
        GLES20.glAttachShader(program, compile(GLES20.GL_VERTEX_SHADER, VERTEX_SHADER))
        GLES20.glAttachShader(program, compile(GLES20.GL_FRAGMENT_SHADER, FRAGMENT_SHADER))
        GLES20.glLinkProgram(program)
        val status = IntArray(1)
        GLES20.glGetProgramiv(program, GLES20.GL_LINK_STATUS, status, 0)
        check(status[0] != 0) { "program link failed: ${GLES20.glGetProgramInfoLog(program)}" }
        return program
    }

    private fun runOnRenderThread(block: () -> Unit) {
        if (Thread.currentThread() == thread) {
            block()
            return
        }
        val done = CountDownLatch(1)
        var failure: Throwable? = null
        handler.post {
            try {
                block()
            } catch (error: Throwable) {
                failure = error
            } finally {
                done.countDown()
            }
        }
        check(done.await(5, TimeUnit.SECONDS)) { "render thread did not respond" }
        failure?.let { throw it }
    }

    companion object {
        // highp: texture coordinates need about 12 bits of precision to address 3000+ texels exactly.
        private const val VERTEX_SHADER = """
            attribute vec4 aPosition;
            attribute vec2 aTexCoord;
            varying highp vec2 vTexCoord;
            void main() {
                gl_Position = aPosition;
                vTexCoord = aTexCoord;
            }
        """
        private const val FRAGMENT_SHADER = """
            #extension GL_OES_EGL_image_external : require
            precision highp float;
            varying highp vec2 vTexCoord;
            uniform samplerExternalOES uTexture;
            void main() {
                gl_FragColor = texture2D(uTexture, vTexCoord);
            }
        """
    }
}
