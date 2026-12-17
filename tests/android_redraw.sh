#!/bin/sh
# Compile extracted production Kotlin with a deterministic EGL substitute.
set -eu
compiler=${KOTLIN_COMPILE:-kotlinc}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
    sed '/^fun main()/,$d' tests/android_redraw.kt | sed '/    \/\/ INSERT_LEGACY/,$d'
    sed -n '/    override fun surfaceRedrawNeeded(holder:/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/override fun/fun/; s/SurfaceHolder/LegacyHolder/'
    echo '}'
    sed -n '/^private class BurinGpuPresenter(/,/^}$/p' hosts/android/BurinHostView.kt |
        sed 's/android.util.Log.w("Burin", "EGL presentation failed", e)/println(e.message)/'
    sed -n '/^internal class BurinRedrawCompletions {/,/^}$/p' hosts/android/BurinHostView.kt
    sed -n '/^fun main()/,$p' tests/android_redraw.kt
} > "$tmp/Redraw.kt"
"$compiler" "$tmp/Redraw.kt" -d "$tmp/tests.jar"
if [ -n "${KOTLIN_STDLIB:-}" ]; then
    java -cp "$tmp/tests.jar:$KOTLIN_STDLIB" RedrawKt
else
    kotlin -classpath "$tmp/tests.jar" RedrawKt
fi
