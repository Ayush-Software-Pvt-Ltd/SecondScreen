package app.secondscreen.android

import android.content.Context
import android.util.AttributeSet
import android.widget.LinearLayout

/**
 * A LinearLayout that fills the width it is given up to android:maxWidth, so a card can be a comfortable
 * width on a tablet and still shrink to fit a phone held upright.
 */
class MaxWidthLinearLayout(context: Context, attrs: AttributeSet?) : LinearLayout(context, attrs) {
    private val maxWidth: Int

    init {
        val a = context.obtainStyledAttributes(attrs, R.styleable.MaxWidthLinearLayout)
        maxWidth = a.getDimensionPixelSize(R.styleable.MaxWidthLinearLayout_android_maxWidth, Int.MAX_VALUE)
        a.recycle()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val available = MeasureSpec.getSize(widthMeasureSpec)
        val spec = if (MeasureSpec.getMode(widthMeasureSpec) != MeasureSpec.UNSPECIFIED && available > maxWidth) {
            MeasureSpec.makeMeasureSpec(maxWidth, MeasureSpec.getMode(widthMeasureSpec))
        } else {
            widthMeasureSpec
        }
        super.onMeasure(spec, heightMeasureSpec)
    }
}
