package dev.comfyfluffy.caustica.mixin;

import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Redirect;

import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;

@Pseudo
@Mixin(targets = "org.vivecraft.server.ServerUtil", remap = false)
abstract class VivecraftServerSchedulerMixin {
    @Redirect(method = "<clinit>", at = @At(value = "INVOKE", target =
            "Ljava/util/concurrent/Executors;newSingleThreadScheduledExecutor()Ljava/util/concurrent/ScheduledExecutorService;"),
            require = 0, remap = false)
    private static ScheduledExecutorService caustica$createIntegratedServerExecutor() {
        // The client's integrated server can run pending tasks across worlds. The JVM shutdown
        // hook owns final cancellation, so the idle worker must allow JVM shutdown to begin.
        return Executors.newSingleThreadScheduledExecutor(
                Thread.ofPlatform().daemon(true).name("Vivecraft integrated server scheduler").factory());
    }
}
