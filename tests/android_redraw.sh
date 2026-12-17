#!/bin/sh
# Compile extracted production Kotlin with a deterministic EGL substitute.
set -eu
compiler=${KOTLIN_COMPILE:-kotlinc}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
    sed '/    \/\/ INSERT_POST/,$d' tests/android_redraw.kt
    sed -n '/    private fun presentCurrentFramebuffer(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    echo '}'
    sed -n '/^private class ResizeProbe/,$p' tests/android_redraw.kt | sed '/    \/\/ INSERT_RESIZE/,$d'
    sed -n '/    override fun surfaceChanged(holder:/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/override fun/fun/; s/SurfaceHolder/LegacyHolder/'
    sed -n '/    override fun surfaceRedrawNeededAsync(holder:/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/override fun/fun/; s/SurfaceHolder/LegacyHolder/'
    sed -n '/    override fun surfaceDestroyed(holder:/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/override fun/fun/; s/SurfaceHolder/LegacyHolder/'
    sed -n '/    fun onLifecycle(/,/^    }$/p' hosts/android/BurinHostView.kt
    sed -n '/    private fun fallbackToCpu(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    echo '}'
    sed -n '/^private object AccessibilityEvent/,$p' tests/android_redraw.kt | sed '/    \/\/ INSERT_FRAME/,$d'
    sed -n '/    override fun doFrame(/,/^    }$/p' hosts/android/BurinHostView.kt | sed 's/override fun/fun/'
    sed -n '/    override fun surfaceRedrawNeededAsync(holder:/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/override fun/fun/; s/SurfaceHolder/LegacyHolder/'
    sed -n '/    private fun fallbackToCpu(/,/^    }$/p' hosts/android/BurinHostView.kt | sed 's/private fun/fun/'
    sed -n '/    private fun failPresentation(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/; s/android.util.Log.e("Burin", message)/println(message)/'
    echo '}'
    sed -n '/^private class LegacyProbe/,$p' tests/android_redraw.kt | sed '/    \/\/ INSERT_LEGACY/,$d'
    sed -n '/    override fun surfaceRedrawNeeded(holder:/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/override fun/fun/; s/SurfaceHolder/LegacyHolder/'
    echo '}'
    sed -n '/^private class BurinGpuPresenter(/,/^}$/p' hosts/android/BurinHostView.kt |
        sed 's/android.util.Log.w("Burin", "EGL presentation failed", e)/println(e.message)/'
    sed -n '/^internal class BurinRedrawCompletions {/,/^}$/p' hosts/android/BurinHostView.kt
    sed -n '/^internal fun burinClampFrame(/,/^}$/p' hosts/android/BurinHostView.kt
    sed -n '/^fun main()/,$p' tests/android_redraw.kt
} > "$tmp/Redraw.kt"
"$compiler" "$tmp/Redraw.kt" -d "$tmp/tests.jar"
if [ -n "${KOTLIN_STDLIB:-}" ]; then
    java -cp "$tmp/tests.jar:$KOTLIN_STDLIB" RedrawKt
else
    kotlin -classpath "$tmp/tests.jar" RedrawKt
fi
