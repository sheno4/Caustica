package dev.comfyfluffy.caustica.mixin;

import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Redirect;

import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledThreadPoolExecutor;
import java.util.concurrent.ThreadPoolExecutor;

@Pseudo
@Mixin(targets = "org.vivecraft.client_vr.provider.HapticScheduler", remap = false)
abstract class VivecraftHapticSchedulerMixin {
    @Redirect(method = "<init>", at = @At(value = "INVOKE", target =
            "Ljava/util/concurrent/Executors;newSingleThreadScheduledExecutor()Ljava/util/concurrent/ScheduledExecutorService;"),
            require = 0, remap = false)
    private ScheduledExecutorService caustica$createHapticExecutor() {
        // Only the active VR provider needs this worker. It cannot keep a closed client alive.
        // Drop pulses submitted after provider teardown has started.
        return new ScheduledThreadPoolExecutor(1,
                Thread.ofPlatform().daemon(true).name("Vivecraft haptics").factory(),
                new ThreadPoolExecutor.DiscardPolicy());
    }
}
