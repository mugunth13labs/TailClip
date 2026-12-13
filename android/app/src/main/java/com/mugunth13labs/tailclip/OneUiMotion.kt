package com.mugunth13labs.tailclip

import android.animation.ArgbEvaluator
import android.animation.ValueAnimator
import android.annotation.SuppressLint
import android.content.res.ColorStateList
import android.util.TypedValue
import android.view.MotionEvent
import android.view.View
import android.view.animation.DecelerateInterpolator
import androidx.core.content.ContextCompat
import androidx.dynamicanimation.animation.DynamicAnimation
import androidx.dynamicanimation.animation.SpringAnimation
import androidx.dynamicanimation.animation.SpringForce

object OneUiMotion {

    private const val PRESS_STIFFNESS = 650f
    private const val PRESS_DAMPING = 0.72f
    private const val SWITCH_STIFFNESS = 520f
    private const val SWITCH_DAMPING = 0.76f
    private const val CHEVRON_DURATION_MS = 220L

    @SuppressLint("ClickableViewAccessibility")
    fun attachSpringPress(view: View, pressedScale: Float = 0.97f) {
        val springX = SpringAnimation(view, DynamicAnimation.SCALE_X, 1f).apply {
            spring = SpringForce(1f).apply {
                stiffness = PRESS_STIFFNESS
                dampingRatio = PRESS_DAMPING
            }
        }
        val springY = SpringAnimation(view, DynamicAnimation.SCALE_Y, 1f).apply {
            spring = SpringForce(1f).apply {
                stiffness = PRESS_STIFFNESS
                dampingRatio = PRESS_DAMPING
            }
        }

        view.setOnTouchListener { _, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    springX.animateToFinalPosition(pressedScale)
                    springY.animateToFinalPosition(pressedScale)
                }
                MotionEvent.ACTION_UP,
                MotionEvent.ACTION_CANCEL -> {
                    springX.animateToFinalPosition(1f)
                    springY.animateToFinalPosition(1f)
                }
            }
            false
        }
    }

    fun animateChevron(chevron: View, expanded: Boolean, animate: Boolean = true) {
        val targetRotation = if (expanded) 180f else 0f
        if (animate) {
            chevron.animate()
                .rotation(targetRotation)
                .setDuration(CHEVRON_DURATION_MS)
                .setInterpolator(DecelerateInterpolator())
                .start()
        } else {
            chevron.animate().cancel()
            chevron.rotation = targetRotation
        }
    }

    fun updateOneUiSwitch(
        track: View,
        thumb: View,
        checked: Boolean,
        animate: Boolean = true
    ) {
        val context = track.context
        val travelPx = TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            20f,
            context.resources.displayMetrics
        )
        val targetX = if (checked) travelPx else 0f
        val offColor = ContextCompat.getColor(context, R.color.switch_track_off)
        val onColor = ContextCompat.getColor(context, R.color.switch_track_on)
        val targetColor = if (checked) onColor else offColor

        val previousChecked = track.tag as? Boolean
        track.tag = checked

        if (!animate || previousChecked == null || previousChecked == checked) {
            thumb.translationX = targetX
            track.backgroundTintList = ColorStateList.valueOf(targetColor)
            return
        }

        SpringAnimation(thumb, DynamicAnimation.TRANSLATION_X, targetX).apply {
            spring = SpringForce(targetX).apply {
                stiffness = SWITCH_STIFFNESS
                dampingRatio = SWITCH_DAMPING
            }
            start()
        }

        val startColor = if (checked) offColor else onColor
        ValueAnimator.ofObject(ArgbEvaluator(), startColor, targetColor).apply {
            duration = 200L
            addUpdateListener { anim ->
                track.backgroundTintList = ColorStateList.valueOf(anim.animatedValue as Int)
            }
            start()
        }
    }

    fun applyHeaderCollapse(
        scrollY: Int,
        heroHeader: View,
        compactTitleGroup: View,
        compactTopBarDivider: View,
        collapseRangePx: Float
    ) {
        val range = collapseRangePx.coerceAtLeast(1f)
        val progress = (scrollY / range).coerceIn(0f, 1f)

        val heroAlpha = (1f - progress * 1.35f).coerceIn(0f, 1f)
        val heroScale = 1f - (0.06f * progress)
        heroHeader.alpha = heroAlpha
        heroHeader.scaleX = heroScale
        heroHeader.scaleY = heroScale
        heroHeader.translationY = scrollY * 0.22f

        val titleProgress = ((progress - 0.52f) / 0.48f).coerceIn(0f, 1f)
        val slideOffsetPx = TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            10f,
            compactTitleGroup.resources.displayMetrics
        )
        compactTitleGroup.alpha = titleProgress
        compactTitleGroup.translationY = (1f - titleProgress) * slideOffsetPx

        val dividerAlpha = ((progress - 0.72f) / 0.28f).coerceIn(0f, 1f)
        compactTopBarDivider.alpha = dividerAlpha
    }
}
