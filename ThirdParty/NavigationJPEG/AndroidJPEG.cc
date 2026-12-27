#include "include/NavigationJPEG.h"
#include <android/bitmap.h>
#include <jni.h>

extern "C" JNIEXPORT jbyteArray JNICALL
Java_com_example_carwithin_NiuHdJpeg_encodeBitmap(JNIEnv *env, jobject, jobject bitmap,
                                                  jint hint, jint ceiling, jint limit,
                                                  jintArray metadata) {
    AndroidBitmapInfo info{};
    void *rgba = nullptr;
    uint8_t bytes[9216];
    if (!bitmap || !metadata || env->GetArrayLength(metadata) != 2 ||
        limit <= 0 || limit > 9216 ||
        AndroidBitmap_getInfo(env, bitmap, &info) != ANDROID_BITMAP_RESULT_SUCCESS ||
        info.format != ANDROID_BITMAP_FORMAT_RGBA_8888 ||
        AndroidBitmap_lockPixels(env, bitmap, &rgba) != ANDROID_BITMAP_RESULT_SUCCESS) return nullptr;
    int quality = 0, attempts = 0;
    int size = cw_navigation_jpeg(static_cast<uint8_t *>(rgba), info.width, info.height,
                                  info.stride, hint, ceiling, bytes, limit, &quality, &attempts);
    AndroidBitmap_unlockPixels(env, bitmap);
    if (size <= 0) return nullptr;
    jbyteArray result = env->NewByteArray(size);
    if (!result) return nullptr;
    const jint stats[] = {quality, attempts};
    env->SetIntArrayRegion(metadata, 0, 2, stats);
    env->SetByteArrayRegion(result, 0, size, reinterpret_cast<const jbyte *>(bytes));
    return result;
}
