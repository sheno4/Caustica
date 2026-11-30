package dev.comfyfluffy.caustica.rt;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import org.junit.jupiter.api.Test;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * Source-level contract tests for the tracked-view-model sky ambient. The lighting math itself runs on
 * the GPU, so these tests pin the invariants the Java suite can verify: the camera-owner mask truth
 * table, the color-space conversion order, and the transparent-material occlusion rule.
 */
final class RtHandAmbientContractTest {
    private static final Path WORLD_SHADERS = Path.of("shaders", "pipelines", "world");

    private static String shader(String name) throws IOException {
        return Files.readString(WORLD_SHADERS.resolve(name));
    }

    @Test
    void cameraOwnerMaskKeepsDesktopIndirectLighting() throws IOException {
        String trace = shader("trace.slang");
        assertTrue(trace.contains("uint owner = (!viewModelPath || (vrAvatar && specularView)) ? CULL_CAMERA_OWNER : 0u;"),
                "camera-owner mask expression changed; desktop GI and VR view-model diffuse rays depend on it");

        // Evaluated truth table of the expression above. VR view-model diffuse rays are the only
        // combination that drops the owner, so the ambient and its diffuse path share one policy while
        // desktop keeps the player's indirect light and reflections.
        boolean[][] rows = {
                // vrAvatar, viewModelPath, specularView, owner included
                {false, false, false, true},
                {false, false, true, true},
                {false, true, false, false},
                {false, true, true, false},
                {true, false, false, true},
                {true, false, true, true},
                {true, true, false, false},
                {true, true, true, true},
        };
        for (boolean[] row : rows) {
            boolean included = !row[1] || (row[0] && row[2]);
            assertEquals(row[3], included,
                    "vrAvatar=" + row[0] + " viewModelPath=" + row[1] + " specularView=" + row[2]);
        }
    }

    @Test
    void skyRadianceIsConvertedBeforeTransmittance() throws IOException {
        String indirect = shader("indirect.rgen.slang");
        assertTrue(indirect.contains(
                        "bt709ToAcesCg(skyDomeRadiance(sky, dir, skyViewLut) + sky.airglowLuminance)"),
                "sky radiance must be converted to ACEScg before meeting the ACEScg transmittance");
        assertFalse(indirect.contains("bt709ToAcesCg(irradiance)"),
                "converting the irradiance product would apply the color transform to the transmittance too");
        assertFalse(indirect.contains("radiance * transmittance"),
                "the BT.709 radiance and ACEScg transmittance must not be multiplied before conversion");
    }

    @Test
    void transmissiveMaterialsOccludeTheAmbient() throws IOException {
        String indirect = shader("indirect.rgen.slang");
        assertTrue(indirect.contains("if (visibility(CULL_SECONDARY, origin, dir, 10000.0).hitAny)"),
                "the ambient must decide occlusion from the shadow ray's hit flag");
        assertFalse(indirect.contains("minTransmittance"),
                "transmittance must not decide occlusion: a white water hit can leave it at one");
        assertTrue(indirect.contains("irradiance += radiance;"),
                "only unobstructed sky radiance may enter the ambient");
    }

    @Test
    void pureWhiteWaterHitCountsAsOccluded() throws IOException {
        String anyHit = shader("any_hit.rahit.slang");
        String trace = shader("trace.slang");
        String core = shader("world_core.slang");

        // The water pass-through tints by lerp(white, tint, WATER_SHADOW_TINT). For a white water
        // colour that is exactly one, so the transmittance cannot represent the hit.
        assertTrue(anyHit.contains("lerp(float3(1.0, 1.0, 1.0), tint, WATER_SHADOW_TINT)"),
                "water tint expression changed; the white-water counterexample depends on it");
        assertTrue(anyHit.contains("payload.transmissiveHit = 1u;"),
                "transmissive pass-throughs must report the hit independently of the tint");
        assertTrue(trace.contains(
                        "result.hitAny = shadowPayload.flags != 0u || shadowPayload.transmissiveHit != 0u;"),
                "visibility() must derive hitAny from the hit flag, not from transmittance");
        assertTrue(core.contains("public bool hitAny;"));

        // Numeric counterexample: white water (1,1,1) with WATER_SHADOW_TINT = 0.5 lerps back to 1, so
        // the tinted transmittance stays exactly one while the ray did hit the water surface.
        float white = 1.0f;
        float waterTint = 0.5f;
        float transmittance = white * (1.0f - waterTint) + white * waterTint;
        assertEquals(1.0f, transmittance, 0.0f, "white water must leave the transmittance at one");
        assertFalse(ambientSkyAllowed(true),
                "a water hit must occlude the ambient even when transmittance is one");
        assertTrue(ambientSkyAllowed(false), "a clear miss must still see the sky");
    }

    /** Mirror of the ambient's rule: only a true miss contributes sky. */
    private static boolean ambientSkyAllowed(boolean hitAny) {
        return !hitAny;
    }

    @Test
    void bt709ToAcesCgPreservesWhiteAndNeutralGrey() throws IOException {
        String common = shader("world_common.slang");
        float[][] matrix = {
                {0.61309743f, 0.33952314f, 0.04737945f},
                {0.07019372f, 0.91635388f, 0.01345240f},
                {0.02061559f, 0.10956977f, 0.86981463f},
        };
        String[] constants = {"0.61309743", "0.33952314", "0.04737945",
                "0.07019372", "0.91635388", "0.01345240",
                "0.02061559", "0.10956977", "0.86981463"};
        for (String constant : constants) {
            assertTrue(common.contains(constant), "color matrix constant " + constant + " changed");
        }
        for (int channel = 0; channel < 3; channel++) {
            float white = matrix[channel][0] + matrix[channel][1] + matrix[channel][2];
            assertEquals(1.0f, white, 1.0e-4f, "every row must preserve BT.709 white");
        }
        float[] grey = {0.18f, 0.18f, 0.18f};
        float r = dot(matrix[0], grey);
        float g = dot(matrix[1], grey);
        float b = dot(matrix[2], grey);
        assertEquals(r, g, 1.0e-5f, "neutral grey must stay neutral");
        assertEquals(g, b, 1.0e-5f, "neutral grey must stay neutral");
    }

    private static float dot(float[] row, float[] color) {
        return row[0] * color[0] + row[1] * color[1] + row[2] * color[2];
    }
}
