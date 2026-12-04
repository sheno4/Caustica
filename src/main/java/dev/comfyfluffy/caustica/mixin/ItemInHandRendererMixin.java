package dev.comfyfluffy.caustica.mixin;

import com.llamalad7.mixinextras.injector.wrapmethod.WrapMethod;
import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.mojang.blaze3d.vertex.PoseStack;
import dev.comfyfluffy.caustica.rt.entity.RtEntityCollector;
import net.minecraft.client.player.AbstractClientPlayer;
import net.minecraft.client.renderer.ItemInHandRenderer;
import net.minecraft.client.renderer.SubmitNodeCollector;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.item.ItemStack;
import org.spongepowered.asm.mixin.Mixin;

@Mixin(ItemInHandRenderer.class)
public abstract class ItemInHandRendererMixin {
    @WrapMethod(method = "submitArmWithItem")
    private void caustica$captureDesktopHeldItem(AbstractClientPlayer player, float partialTick, float pitch,
            InteractionHand hand, float swing, ItemStack stack, float equip, PoseStack pose,
            SubmitNodeCollector collector, int light, Operation<Void> original) {
        if (collector instanceof RtEntityCollector rt && rt.isCapturingDesktopViewModel()) {
            int slot = hand == InteractionHand.MAIN_HAND ? RtEntityCollector.MAIN_HAND_ITEM_SLOT
                    : RtEntityCollector.OFF_HAND_ITEM_SLOT;
            rt.captureHeldItem(stack, slot, () ->
                    original.call(player, partialTick, pitch, hand, swing, stack, equip, pose, collector, light));
            return;
        }
        original.call(player, partialTick, pitch, hand, swing, stack, equip, pose, collector, light);
    }
}
