package dev.comfyfluffy.caustica.mixin;

import dev.comfyfluffy.caustica.compat.VivecraftCompat;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Pseudo
@Mixin(targets = "org.vivecraft.client_vr.provider.MCVR", remap = false)
abstract class VivecraftVrProviderMixin {
    @Inject(method = "destroy", at = @At("HEAD"), require = 0, remap = false)
    private void caustica$stopHapticsBeforeVrTeardown(CallbackInfo ci) {
        VivecraftCompat.stopHapticScheduler(this);
    }
}
