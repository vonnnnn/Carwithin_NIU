package com.example.carwithin;

import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.RadialGradient;
import android.graphics.Shader;

/**
 * Draws optional static-refresh effects directly on the encoder bitmap, preserving the
 * already composited BMS overlay and original picture orientation/aspect. Breathe/water use
 * small 10 Hz brightness/wave changes so the stream stays P-frames; the optional white glow
 * ring only appears when explicitly enabled. Dim/black are single-frame overlays followed by
 * the normal frame restore.
 */
final class NiuStaticOverlay {
    private static final double BRIGHTNESS_AMPLITUDE = 0.03;
    private static final double BRIGHTNESS_PERIOD_SECONDS = 5.0;
    private static final double ANIMATION_PERIOD_SECONDS = 8.0;
    /** Soft white radial glow: 6% centre alpha fading to transparent; never a stroked ring. */
    private static final int RING_ALPHA = (int) Math.round(0.06 * 255.0);
    private static final double WATER_RADIUS_FACTOR = 0.42;
    private static final double RING_RADIUS_FACTOR = 0.55;
    private static final int DIM_ALPHA = (int) Math.round(0.12 * 255.0);

    private NiuStaticOverlay() {}

    static int dimAlpha() {
        return DIM_ALPHA;
    }

    static int glowAlpha() {
        return RING_ALPHA;
    }

    static double phaseSeconds(long nowMs) {
        return Math.floorDiv(nowMs, 100L) / 10.0;
    }

    static double brightnessDelta(long nowMs) {
        double phase = phaseSeconds(nowMs);
        return BRIGHTNESS_AMPLITUDE * Math.sin(phase * 2.0 * Math.PI / BRIGHTNESS_PERIOD_SECONDS);
    }

    static int brightnessAlpha(long nowMs) {
        return (int) Math.max(0L, Math.min(255L,
            Math.round(Math.abs(brightnessDelta(nowMs)) * 255.0)));
    }

    static boolean brighten(long nowMs) {
        return brightnessDelta(nowMs) >= 0.0;
    }

    static double animationAngle(long nowMs) {
        double phase = phaseSeconds(nowMs);
        double wrapped = phase % ANIMATION_PERIOD_SECONDS;
        if (wrapped < 0.0) wrapped += ANIMATION_PERIOD_SECONDS;
        return wrapped / ANIMATION_PERIOD_SECONDS * 2.0 * Math.PI;
    }

    static float waterCenterX(long nowMs, int width) {
        return (float) (width / 2.0 + Math.cos(animationAngle(nowMs)) * width * 0.28);
    }

    static float waterCenterY(long nowMs, int height) {
        return (float) (height / 2.0 + Math.sin(animationAngle(nowMs)) * height * 0.22);
    }

    static float waterRadius(int width, int height) {
        return (float) (Math.min(width, height) * WATER_RADIUS_FACTOR);
    }

    static float ringCenterX(long nowMs, int width) {
        return (float) (width / 2.0 + Math.cos(animationAngle(nowMs) + Math.PI) * width * 0.32);
    }

    static float ringCenterY(long nowMs, int height) {
        return (float) (height / 2.0 + Math.sin(animationAngle(nowMs) + Math.PI) * height * 0.25);
    }

    static float ringRadius(int width, int height) {
        return (float) (Math.min(width, height) * RING_RADIUS_FACTOR);
    }

    static void draw(Canvas canvas, int width, int height, long nowMs,
                     NiuStaticRefresh.Effect effect, boolean glowEnabled) {
        if (canvas == null || width <= 0 || height <= 0 || effect == null) return;
        switch (effect) {
            case NONE, RESTORE -> {
                return;
            }
            case DIM -> {
                Paint dim = new Paint();
                dim.setColor(Color.argb(DIM_ALPHA, 0, 0, 0));
                canvas.drawRect(0f, 0f, width, height, dim);
                return;
            }
            case BLACK -> {
                Paint black = new Paint();
                black.setColor(Color.BLACK);
                canvas.drawRect(0f, 0f, width, height, black);
                return;
            }
            case BREATHE, WATER -> {
                drawBrightness(canvas, width, height, nowMs);
                if (effect == NiuStaticRefresh.Effect.WATER) drawWater(canvas, width, height, nowMs);
                if (glowEnabled) drawGlowRing(canvas, width, height, nowMs);
            }
        }
    }

    private static void drawBrightness(Canvas canvas, int width, int height, long nowMs) {
        int alpha = brightnessAlpha(nowMs);
        if (alpha <= 0) return;
        Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        paint.setColor(brighten(nowMs)
            ? Color.argb(alpha, 255, 255, 255)
            : Color.argb(alpha, 0, 0, 0));
        canvas.drawRect(0f, 0f, width, height, paint);
    }

    private static void drawWater(Canvas canvas, int width, int height, long nowMs) {
        float cx = waterCenterX(nowMs, width);
        float cy = waterCenterY(nowMs, height);
        float radius = waterRadius(width, height);
        if (radius <= 0f) return;
        Paint wave = new Paint(Paint.ANTI_ALIAS_FLAG);
        wave.setShader(new RadialGradient(
            cx, cy, radius,
            Color.argb(14, 235, 248, 255),
            Color.TRANSPARENT,
            Shader.TileMode.CLAMP));
        canvas.drawCircle(cx, cy, radius, wave);
    }

    private static void drawGlowRing(Canvas canvas, int width, int height, long nowMs) {
        float cx = ringCenterX(nowMs, width);
        float cy = ringCenterY(nowMs, height);
        float radius = ringRadius(width, height);
        if (radius <= 0f) return;
        Paint glow = new Paint(Paint.ANTI_ALIAS_FLAG);
        glow.setShader(new RadialGradient(
            cx, cy, radius,
            Color.argb(RING_ALPHA, 255, 255, 255),
            Color.TRANSPARENT,
            Shader.TileMode.CLAMP));
        canvas.drawCircle(cx, cy, radius, glow);
    }
}
