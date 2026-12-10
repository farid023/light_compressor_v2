package com.gurfdev.light_compressor_v2.lightcompressorlibrary.video

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.SurfaceTexture
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.opengl.GLUtils
import android.opengl.Matrix
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.config.WatermarkOptions
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import kotlin.math.max

class TextureRenderer(
    private val brightness: Float = 0f,
    private val contrast: Float = 1f,
    private val saturation: Float = 1f,
    private val outputWidth: Int = 0,
    private val outputHeight: Int = 0,
    private val editRotation: Int = 0,
    private val watermark: WatermarkOptions? = null,
) {

    private val floatSizeBytes = 4
    private val triangleVerticesDataStrideBytes = 5 * floatSizeBytes
    private val triangleVerticesDataPosOffset = 0
    private val triangleVerticesDataUvOffset = 3
    private var mTriangleVertices: FloatBuffer

    private val vertexShader = """uniform mat4 uMVPMatrix;
uniform mat4 uSTMatrix;
attribute vec4 aPosition;
attribute vec4 aTextureCoord;
varying vec2 vTextureCoord;
void main() {
  gl_Position = uMVPMatrix * aPosition;
  vTextureCoord = (uSTMatrix * aTextureCoord).xy;
}
"""

    private val fragmentShader = """#extension GL_OES_EGL_image_external : require
precision mediump float;
varying vec2 vTextureCoord;
uniform samplerExternalOES sTexture;
uniform float uBrightness;
uniform float uContrast;
uniform float uSaturation;
void main() {
  vec4 c = texture2D(sTexture, vTextureCoord);
  vec3 rgb = c.rgb;
  // Color adjust, CIColorControls-style order: saturation, then
  // brightness (additive), then contrast (around 0.5 mid-grey). Identity at
  // saturation=1, brightness=0, contrast=1, so the no-color path is a no-op.
  float luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
  rgb = mix(vec3(luma), rgb, uSaturation);
  rgb = rgb + uBrightness;
  rgb = (rgb - 0.5) * uContrast + 0.5;
  gl_FragColor = vec4(clamp(rgb, 0.0, 1.0), c.a);
}
"""

    private val wmVertexShader = """attribute vec4 aPosition;
attribute vec2 aTextureCoord;
varying vec2 vTextureCoord;
void main() {
  gl_Position = aPosition;
  vTextureCoord = aTextureCoord;
}
"""

    private val wmFragmentShader = """precision mediump float;
varying vec2 vTextureCoord;
uniform sampler2D uTexture;
uniform float uAlpha;
void main() {
  vec4 c = texture2D(uTexture, vTextureCoord);
  gl_FragColor = vec4(c.rgb, c.a * uAlpha);
}
"""

    private val mMVPMatrix = FloatArray(16)
    private val mSTMatrix = FloatArray(16)

    private var mProgram = 0
    private var mTextureID = -12345
    private var muMVPMatrixHandle = 0
    private var muSTMatrixHandle = 0
    private var maPositionHandle = 0
    private var maTextureHandle = 0
    private var muBrightnessHandle = 0
    private var muContrastHandle = 0
    private var muSaturationHandle = 0

    // Optional watermark overlay GL state (allocated only when watermark != null).
    private var mWmProgram = 0
    private var mWmTextureId = 0
    private var mWmPositionHandle = -1
    private var mWmTextureHandle = -1
    private var mWmSamplerHandle = -1
    private var mWmAlphaHandle = -1
    private var mWmVertices: FloatBuffer? = null
    private var mWmSchedule: WatermarkSchedule? = null
    private var mLastWmWindowIndex: Long = Long.MIN_VALUE

    init {
        val mTriangleVerticesData = floatArrayOf( // X, Y, Z, U, V
            -1.0f, -1.0f, 0f, 0f, 0f,
            1.0f, -1.0f, 0f, 1f, 0f,
            -1.0f, 1.0f, 0f, 0f, 1f,
            1.0f, 1.0f, 0f, 1f, 1f
        )
        mTriangleVertices = ByteBuffer.allocateDirect(
            mTriangleVerticesData.size * floatSizeBytes
        )
            .order(ByteOrder.nativeOrder()).asFloatBuffer()
        mTriangleVertices.put(mTriangleVerticesData).position(0)

        Matrix.setIdentityM(mSTMatrix, 0)
    }

    fun getTextureId(): Int = mTextureID

    fun drawFrame(st: SurfaceTexture, ptsUs: Long = 0L) {
        checkGlError("onDrawFrame start")
        st.getTransformMatrix(mSTMatrix)

        GLES20.glClearColor(0.0f, 1.0f, 0.0f, 1.0f)
        GLES20.glClear(GLES20.GL_DEPTH_BUFFER_BIT or GLES20.GL_COLOR_BUFFER_BIT)

        GLES20.glUseProgram(mProgram)
        checkGlError("glUseProgram")

        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, mTextureID)

        mTriangleVertices.position(triangleVerticesDataPosOffset)
        GLES20.glVertexAttribPointer(
            maPositionHandle, 3, GLES20.GL_FLOAT, false,
            triangleVerticesDataStrideBytes, mTriangleVertices
        )
        checkGlError("glVertexAttribPointer maPosition")
        GLES20.glEnableVertexAttribArray(maPositionHandle)
        checkGlError("glEnableVertexAttribArray maPositionHandle")

        mTriangleVertices.position(triangleVerticesDataUvOffset)
        GLES20.glVertexAttribPointer(
            maTextureHandle, 2, GLES20.GL_FLOAT, false,
            triangleVerticesDataStrideBytes, mTriangleVertices
        )
        checkGlError("glVertexAttribPointer maTextureHandle")
        GLES20.glEnableVertexAttribArray(maTextureHandle)
        checkGlError("glEnableVertexAttribArray maTextureHandle")

        Matrix.setIdentityM(mMVPMatrix, 0)
        GLES20.glUniformMatrix4fv(muMVPMatrixHandle, 1, false, mMVPMatrix, 0)
        GLES20.glUniformMatrix4fv(muSTMatrixHandle, 1, false, mSTMatrix, 0)

        if (muBrightnessHandle >= 0) GLES20.glUniform1f(muBrightnessHandle, brightness)
        if (muContrastHandle >= 0) GLES20.glUniform1f(muContrastHandle, contrast)
        if (muSaturationHandle >= 0) GLES20.glUniform1f(muSaturationHandle, saturation)

        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        checkGlError("glDrawArrays")

        drawWatermarkIfVisible(ptsUs)

        GLES20.glFinish()
    }

    private fun drawWatermarkIfVisible(ptsUs: Long) {
        val schedule = mWmSchedule ?: return
        val wmBuffer = mWmVertices ?: return
        if (mWmTextureId == 0 || mWmProgram == 0) return

        val eval = schedule.evaluate(ptsUs / 1000L)
        if (!eval.visible || eval.alpha <= 0f) return

        if (eval.windowIndex != mLastWmWindowIndex) {
            wmBuffer.clear()
            wmBuffer.put(eval.vertices)
            wmBuffer.position(0)
            mLastWmWindowIndex = eval.windowIndex
        }

        GLES20.glEnable(GLES20.GL_BLEND)
        GLES20.glBlendFunc(GLES20.GL_SRC_ALPHA, GLES20.GL_ONE_MINUS_SRC_ALPHA)

        GLES20.glUseProgram(mWmProgram)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, mWmTextureId)
        if (mWmSamplerHandle >= 0) GLES20.glUniform1i(mWmSamplerHandle, 0)
        if (mWmAlphaHandle >= 0) GLES20.glUniform1f(mWmAlphaHandle, eval.alpha)

        wmBuffer.position(triangleVerticesDataPosOffset)
        GLES20.glVertexAttribPointer(
            mWmPositionHandle, 3, GLES20.GL_FLOAT, false,
            triangleVerticesDataStrideBytes, wmBuffer
        )
        GLES20.glEnableVertexAttribArray(mWmPositionHandle)

        wmBuffer.position(triangleVerticesDataUvOffset)
        GLES20.glVertexAttribPointer(
            mWmTextureHandle, 2, GLES20.GL_FLOAT, false,
            triangleVerticesDataStrideBytes, wmBuffer
        )
        GLES20.glEnableVertexAttribArray(mWmTextureHandle)

        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        checkGlError("glDrawArrays watermark")

        GLES20.glDisable(GLES20.GL_BLEND)
    }

    /**
     * Initializes GL state.  Call this after the EGL surface has been created and made current.
     */
    fun surfaceCreated() {
        mProgram = createProgram()
        if (mProgram == 0) {
            throw RuntimeException("failed creating program")
        }
        maPositionHandle = GLES20.glGetAttribLocation(mProgram, "aPosition")
        checkGlError("glGetAttribLocation aPosition")
        if (maPositionHandle == -1) {
            throw RuntimeException("Could not get attrib location for aPosition")
        }
        maTextureHandle = GLES20.glGetAttribLocation(mProgram, "aTextureCoord")
        checkGlError("glGetAttribLocation aTextureCoord")
        if (maTextureHandle == -1) {
            throw RuntimeException("Could not get attrib location for aTextureCoord")
        }

        muMVPMatrixHandle = GLES20.glGetUniformLocation(mProgram, "uMVPMatrix")
        checkGlError("glGetUniformLocation uMVPMatrix")
        if (muMVPMatrixHandle == -1) {
            throw RuntimeException("Could not get attrib location for uMVPMatrix")
        }

        muSTMatrixHandle = GLES20.glGetUniformLocation(mProgram, "uSTMatrix")
        checkGlError("glGetUniformLocation uSTMatrix")
        if (muSTMatrixHandle == -1) {
            throw RuntimeException("Could not get attrib location for uSTMatrix")
        }

        // Color-adjustment uniforms. Not fatal if a driver optimizes
        // one out — drawFrame guards on a valid (>= 0) location.
        muBrightnessHandle = GLES20.glGetUniformLocation(mProgram, "uBrightness")
        muContrastHandle = GLES20.glGetUniformLocation(mProgram, "uContrast")
        muSaturationHandle = GLES20.glGetUniformLocation(mProgram, "uSaturation")

        val textures = IntArray(1)
        GLES20.glGenTextures(1, textures, 0)
        mTextureID = textures[0]
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, mTextureID)
        checkGlError("glBindTexture mTextureID")

        GLES20.glTexParameterf(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER,
            GLES20.GL_NEAREST.toFloat()
        )
        GLES20.glTexParameterf(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER,
            GLES20.GL_LINEAR.toFloat()
        )
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_S,
            GLES20.GL_CLAMP_TO_EDGE
        )
        GLES20.glTexParameteri(
            GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_T,
            GLES20.GL_CLAMP_TO_EDGE
        )
        checkGlError("glTexParameter")

        watermark?.let { setupWatermark(it) }
    }

    fun release() {
        if (mWmTextureId != 0) {
            GLES20.glDeleteTextures(1, intArrayOf(mWmTextureId), 0)
            mWmTextureId = 0
        }
        if (mWmProgram != 0) {
            GLES20.glDeleteProgram(mWmProgram)
            mWmProgram = 0
        }
        if (mProgram != 0) {
            GLES20.glDeleteProgram(mProgram)
            mProgram = 0
        }
    }

    private fun setupWatermark(options: WatermarkOptions) {
        val quarterTurn = ((editRotation % 360) + 360) % 360 == 90 ||
            ((editRotation % 360) + 360) % 360 == 270
        val dispW = if (quarterTurn) outputHeight else outputWidth
        val dispH = if (quarterTurn) outputWidth else outputHeight

        val bitmap = decodeScaledBitmap(options.imagePath, max(dispW, dispH))
            ?: throw IllegalStateException("Watermark image could not be decoded.")

        try {
            mWmSchedule = WatermarkSchedule(
                options = options,
                displayWidth = dispW,
                displayHeight = dispH,
                bitmapWidth = bitmap.width,
                bitmapHeight = bitmap.height,
                editRotation = editRotation,
            )

            mWmVertices = ByteBuffer.allocateDirect(20 * floatSizeBytes)
                .order(ByteOrder.nativeOrder())
                .asFloatBuffer()

            mWmProgram = createProgram(wmVertexShader, wmFragmentShader)
            if (mWmProgram == 0) {
                throw RuntimeException("failed creating watermark program")
            }
            mWmPositionHandle = GLES20.glGetAttribLocation(mWmProgram, "aPosition")
            mWmTextureHandle = GLES20.glGetAttribLocation(mWmProgram, "aTextureCoord")
            mWmSamplerHandle = GLES20.glGetUniformLocation(mWmProgram, "uTexture")
            mWmAlphaHandle = GLES20.glGetUniformLocation(mWmProgram, "uAlpha")

            val wmTextures = IntArray(1)
            GLES20.glGenTextures(1, wmTextures, 0)
            mWmTextureId = wmTextures[0]
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, mWmTextureId)
            GLES20.glTexParameteri(
                GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR
            )
            GLES20.glTexParameteri(
                GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR
            )
            GLES20.glTexParameteri(
                GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE
            )
            GLES20.glTexParameteri(
                GLES20.GL_TEXTURE_2D, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE
            )
            GLUtils.texImage2D(GLES20.GL_TEXTURE_2D, 0, bitmap, 0)
            checkGlError("watermark texImage2D")
        } finally {
            bitmap.recycle()
        }
    }

    private fun decodeScaledBitmap(path: String, maxTargetDim: Int): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null

        var sampleSize = 1
        if (maxTargetDim > 0) {
            val maxSrc = max(bounds.outWidth, bounds.outHeight)
            while (maxSrc / (sampleSize * 2) >= maxTargetDim) {
                sampleSize *= 2
            }
        }
        val opts = BitmapFactory.Options().apply {
            inSampleSize = sampleSize
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        return BitmapFactory.decodeFile(path, opts)
    }

    private fun loadShader(shaderType: Int, source: String): Int {
        var shader = GLES20.glCreateShader(shaderType)
        checkGlError("glCreateShader type=$shaderType")
        GLES20.glShaderSource(shader, source)
        GLES20.glCompileShader(shader)
        val compiled = IntArray(1)
        GLES20.glGetShaderiv(shader, GLES20.GL_COMPILE_STATUS, compiled, 0)
        if (compiled[0] == 0) {
            GLES20.glDeleteShader(shader)
            shader = 0
        }
        return shader
    }

    private fun createProgram(): Int = createProgram(vertexShader, fragmentShader)

    private fun createProgram(vertexSrc: String, fragmentSrc: String): Int {
        val vertexShader = loadShader(GLES20.GL_VERTEX_SHADER, vertexSrc)
        if (vertexShader == 0) {
            return 0
        }

        val pixelShader = loadShader(GLES20.GL_FRAGMENT_SHADER, fragmentSrc)
        if (pixelShader == 0) {
            return 0
        }

        var program = GLES20.glCreateProgram()
        checkGlError("glCreateProgram")
        if (program == 0) {
            return 0
        }
        GLES20.glAttachShader(program, vertexShader)
        checkGlError("glAttachShader")
        GLES20.glAttachShader(program, pixelShader)
        checkGlError("glAttachShader")
        GLES20.glLinkProgram(program)
        val linkStatus = IntArray(1)
        GLES20.glGetProgramiv(program, GLES20.GL_LINK_STATUS, linkStatus, 0)
        if (linkStatus[0] != GLES20.GL_TRUE) {
            GLES20.glDeleteProgram(program)
            program = 0
        }
        return program
    }

    fun checkGlError(op: String) {
        var error: Int
        if (GLES20.glGetError().also { error = it } != GLES20.GL_NO_ERROR) {
            throw RuntimeException("$op: glError $error")
        }
    }

}