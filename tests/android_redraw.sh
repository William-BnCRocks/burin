#!/bin/sh
# Compile extracted production Kotlin with a deterministic EGL substitute.
set -eu
compiler=${KOTLIN_COMPILE:-kotlinc}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# The synchronous redraw budget runs on LegacyProbe.clock, so API 25 deadline tests use virtual time.
sed -n '/^    override fun surfaceRedrawNeeded(holder:/,/^    }$/p' hosts/android/BurinHostView.kt |
    sed 's/override fun/fun/; s/SurfaceHolder/LegacyHolder/' |
    sed 's/System\.nanoTime()/clock.nanoTime()/g; s/Thread\.sleep(/clock.sleep(/g' > "$tmp/legacy.kt"
if ! grep -q 'clock\.sleep(' "$tmp/legacy.kt" || grep -q 'System\.nanoTime()\|Thread\.sleep(' "$tmp/legacy.kt"; then
    echo "surfaceRedrawNeeded time seam substitution failed" >&2
    exit 1
fi
# ResizeProbe runs the production initGpuRenderer with a substitute presenter, so the native mode
# it leaves behind cannot drift from production.
sed -n '/^    private fun initGpuRenderer(/,/^    }$/p' hosts/android/BurinHostView.kt |
    sed 's/private fun initGpuRenderer(handle: Long, surface: Surface)/fun productionInitGpuRenderer(handle: Long, surface: LegacySurface)/' |
    sed 's/BurinGpuPresenter(surface, vsSrc, fsSrc)/LegacyRenderer()/; /presenter\.retired = /d' > "$tmp/init.kt"
if ! grep -q 'fun productionInitGpuRenderer(' "$tmp/init.kt" || ! grep -q 'LegacyRenderer()' "$tmp/init.kt" ||
    grep -q 'BurinGpuPresenter\|presenter\.retired' "$tmp/init.kt"; then
    echo "initGpuRenderer substitution failed" >&2
    exit 1
fi
{
    sed '/    \/\/ INSERT_POST/,$d' tests/android_redraw.kt
    sed -n '/^    private fun presentCurrentFramebufferResult(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun presentCurrentFramebuffer(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    echo '}'
    sed -n '/^private class ResizeProbe/,$p' tests/android_redraw.kt | sed '/    \/\/ INSERT_RESIZE/,$d'
    sed -n '/^    private fun requiresSyncRedrawCpu(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun isSurfaceCpuOnly(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun markRedrawPending(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun clearGpuWaitState(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun pauseGpuWait(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun clearRecoveryState(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    fun requestRedraw(/,/^    }$/p' hosts/android/BurinHostView.kt
    sed -n '/^    private fun resizeToObservedViewport(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    fun attachNativeSession(/,/^    }$/p' hosts/android/BurinHostView.kt
    sed -n '/^    fun destroy(/,/^    }$/p' hosts/android/BurinHostView.kt
    sed -n '/^    fun setImageAtlas(/,/^    }$/p' hosts/android/BurinHostView.kt
    sed -n '/^    private fun ensureNativeSession(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun observeSurface(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun admitSurface(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    override fun surfaceCreated(holder:/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/override fun/fun/; s/SurfaceHolder/LegacyHolder/'
    sed -n '/^    override fun surfaceChanged(holder:/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/override fun/fun/; s/SurfaceHolder/LegacyHolder/'
    sed -n '/^    override fun surfaceRedrawNeededAsync(holder:/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/override fun/fun/; s/SurfaceHolder/LegacyHolder/'
    sed -n '/^    override fun surfaceDestroyed(holder:/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/override fun/fun/; s/SurfaceHolder/LegacyHolder/'
    sed -n '/^    fun onLifecycle(/,/^    }$/p' hosts/android/BurinHostView.kt
    sed -n '/^    private fun fallbackToCpu(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun failPresentation(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/; s/android.util.Log.e("Burin", message)/println(message)/'
    cat "$tmp/init.kt"
    sed -n '/^    private fun trackGpuWaitExpired(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    override fun doFrame(/,/^    }$/p' hosts/android/BurinHostView.kt | sed 's/override fun/fun/'
    for fn in rendererRetired rendererUnstalled resumeAfterStall; do
        sed -n "/^    private fun $fn(/,/^    }\$/p" hosts/android/BurinHostView.kt |
            sed 's/private fun/fun/; s/BurinGpuPresenter/LegacyRenderer/'
    done
    echo '}'
    sed -n '/^private object AccessibilityEvent/,$p' tests/android_redraw.kt | sed '/    \/\/ INSERT_FRAME/,$d'
    sed -n '/^    private fun requiresSyncRedrawCpu(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun isSurfaceCpuOnly(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun markRedrawPending(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun clearGpuWaitState(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun pauseGpuWait(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun clearRecoveryState(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun trackGpuWaitExpired(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    fun requestRedraw(/,/^    }$/p' hosts/android/BurinHostView.kt
    sed -n '/^    private fun resizeToObservedViewport(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    fun onLifecycle(/,/^    }$/p' hosts/android/BurinHostView.kt
    sed -n '/^    override fun doFrame(/,/^    }$/p' hosts/android/BurinHostView.kt | sed 's/override fun/fun/'
    sed -n '/^    override fun surfaceRedrawNeededAsync(holder:/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/override fun/fun/; s/SurfaceHolder/LegacyHolder/'
    sed -n '/^    private fun fallbackToCpu(/,/^    }$/p' hosts/android/BurinHostView.kt | sed 's/private fun/fun/'
    sed -n '/^    private fun failPresentation(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/; s/android.util.Log.e("Burin", message)/println(message)/'
    sed -n '/^    private fun rendererRetired(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/; s/BurinGpuPresenter/LegacyRenderer/'
    sed -n '/^    private fun rendererUnstalled(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/; s/BurinGpuPresenter/LegacyRenderer/'
    sed -n '/^    private fun resumeAfterStall(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    echo '}'
    sed -n '/^private class LegacyProbe/,$p' tests/android_redraw.kt | sed '/    \/\/ INSERT_LEGACY/,$d'
    sed -n '/^    private fun requiresSyncRedrawCpu(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun isSurfaceCpuOnly(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun markRedrawPending(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun clearGpuWaitState(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun trackGpuWaitExpired(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun clearRecoveryState(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    fun requestRedraw(/,/^    }$/p' hosts/android/BurinHostView.kt
    sed -n '/^    private fun resizeToObservedViewport(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun fallbackToCpu(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    sed -n '/^    private fun failPresentation(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/; s/android.util.Log.e("Burin", message)/println(message)/'
    cat "$tmp/legacy.kt"
    sed -n '/^    override fun doFrame(/,/^    }$/p' hosts/android/BurinHostView.kt | sed 's/override fun/fun/'
    sed -n '/^    private fun rendererRetired(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/; s/BurinGpuPresenter/LegacyRenderer/'
    sed -n '/^    private fun rendererUnstalled(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/; s/BurinGpuPresenter/LegacyRenderer/'
    sed -n '/^    private fun resumeAfterStall(/,/^    }$/p' hosts/android/BurinHostView.kt |
        sed 's/private fun/fun/'
    echo '}'
    sed -n '/^private class BurinGpuPresenter(/,/^}$/p' hosts/android/BurinHostView.kt |
        sed 's/android.util.Log.w("Burin", "EGL presentation failed", e)/println(e.message)/'
    sed -n '/^internal enum class BurinCpuPresentResult {/,/^}$/p' hosts/android/BurinHostView.kt
    sed -n '/^internal class BurinRedrawCompletions {/,/^}$/p' hosts/android/BurinHostView.kt
    sed -n '/^internal fun burinClampFrame(/,/^}$/p' hosts/android/BurinHostView.kt
    sed -n '/^internal class BurinBufferCycle {/,/^}$/p' hosts/android/BurinHostView.kt
    sed -n '/^fun main()/,$p' tests/android_redraw.kt
} > "$tmp/Redraw.kt"
"$compiler" "$tmp/Redraw.kt" -d "$tmp/tests.jar"
if [ -n "${KOTLIN_STDLIB:-}" ]; then
    java -cp "$tmp/tests.jar:$KOTLIN_STDLIB" RedrawKt
else
    kotlin -classpath "$tmp/tests.jar" RedrawKt
fi
